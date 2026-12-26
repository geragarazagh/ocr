// OCR: a hot key -> Apple's own selection crosshair -> text (or, in an area with no text, a QR code's payload) to the
// clipboard.
// Apple parts only: /usr/sbin/screencapture for the selection, Vision for recognition.
// No logs; the only network call is Sparkle's update check (updates.swift), which asks before installing anything.
// The only things it keeps are the chosen hot key and Vision's model cache.
//
// Self-test / test on files (prints instead of copying; --file from a terminal only):
//   OCR.app/Contents/MacOS/OCR --selftest
//   OCR.app/Contents/MacOS/OCR --file a.png b.png
//
// Why it is built this way (macOS 27.0.1, measured):
// - The legacy VNRecognizeTextRequest path stalls and fails on macOS 27 (TRex #92,
//   macshot #439); the Swift RecognizeTextRequest API exists only from macOS 15. So: Swift API
//   from 15, legacy on 13 and 14. Below 13 Vision has no Cyrillic and no language detection.
// - No list of languages anywhere: Vision's automatic detection picks the language line by line,
//   and with it on the language list changes nothing (every language, 4 looks, measured). What
//   Apple adds to Vision works here without a new build.
// - Detection takes one language per line, so a word in another script inside a Latin or Cyrillic
//   line comes out as confident nonsense ("The word low means hello"). Vision's other models
//   point at such words, and Vision's detection on the word alone has the last word.
// - Vision compiles its model per program into ~/Library/Caches/<id>/com.apple.e5rt.e5bundlecache.
//   The first request after that takes ~33 s, and a bad compile can make every later
//   request silently drop whole lines. So the model is warmed and checked at launch on a
//   known card; on failure the cache is removed and compiled again.
// - .fast recognition has no Cyrillic ("CKa4aki yepe3"), so there is no .fast fallback.
// - usesLanguageCorrection must stay on: off, Russian turns into noise.
// - 1.5x upscaling gave the fewest errors (code braces, small text); a 1x pass runs too
//   and wins only if it found clearly more, as insurance against dropped lines; lines that only the
//   other pass saw are added to the winner's.

import AppKit
import Carbon.HIToolbox
import CoreImage
import Vision

// MARK: recognition

/// A line as Vision read it, whichever API did. Boxes are normalized, origin at the bottom left.
struct Line {
    var text: String
    var box: CGRect
    var boxOf: (Range<String.Index>) -> CGRect?
    /// Vision's own word for it: 0.3 is what it says of an icon read as letters.
    var sure = true
}

func alnum(_ lines: [Line]) -> Int {
    lines.map(\.text).joined().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.count
}

// No cached intermediates, and the caches cleared after each press (Engine.run): a 12 000 px picture upscaled 1.5 x left
// Core Image's buffers behind, and the app sat at 750 MB-1.5 GB after a burst of captures (stress matrix 2026-11-27).
let ciContext = CIContext(options: [.cacheIntermediates: false])

func upscaled(_ image: CGImage, _ scale: CGFloat) -> CGImage {
    let f = CIFilter(name: "CILanczosScaleTransform")!
    f.setValue(CIImage(cgImage: image), forKey: kCIInputImageKey)
    f.setValue(scale, forKey: kCIInputScaleKey)
    let out = f.outputImage!
    return ciContext.createCGImage(out, from: out.extent.integral) ?? image
}

/// The legacy API gets one queue of its own, for the reason below. A request that never comes back would hold it, and with
/// it every request after, until the app is started again: after two minutes (the first one compiles Vision's model, half a
/// minute on a slow Mac) its caller gets an error, the next one a new queue, and only the stuck thread stays behind.
final class VisionQueue: @unchecked Sendable {   // everything below is read and written under `lock`
    static let shared = VisionQueue()
    private let lock = NSLock()
    private let limit: Double
    private var queue = DispatchQueue(label: "vision")
    private var waiting: [(id: Int, run: () -> Void, fail: (Error) -> Void)] = []
    private var current: Int?
    private var last = 0
    init(limit: Double = 120) { self.limit = limit }

    func run<T>(_ work: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { c in
            lock.lock()
            last += 1
            let id = last
            waiting.append((id, { let r = Result { try work() }; if self.ended(id) { c.resume(with: r) } }, { c.resume(throwing: $0) }))
            lock.unlock()
            next()
        }
    }

    private func next() {
        lock.lock(); defer { lock.unlock() }
        guard current == nil, !waiting.isEmpty else { return }
        let job = waiting.removeFirst()
        current = job.id
        queue.async(execute: job.run)
        DispatchQueue.global().asyncAfter(deadline: .now() + limit) {
            guard self.ended(job.id, stuck: true) else { return }
            job.fail(NSError(domain: "Vision", code: 1, userInfo: [NSLocalizedDescriptionKey: "Vision did not answer"]))
        }
    }

    /// True for whoever comes first, the request's answer or its time limit; the next request then starts.
    private func ended(_ id: Int, stuck: Bool = false) -> Bool {
        lock.lock()
        let first = current == id
        if first {
            current = nil
            if stuck { queue = DispatchQueue(label: "vision") }
        }
        lock.unlock()
        if first { next() }
        return first
    }
}

func onVisionQueue<T>(_ work: @escaping () throws -> T) async throws -> T { try await VisionQueue.shared.run(work) }

/// Vision blocks the thread it runs on. Enough requests at once use up Swift's thread pool, which is as
/// wide as the Mac has cores, and then all of them hang for good: measured on 4 cores on macOS 13 and
/// 15, never seen on 12. So never more than two at a time, on any Mac.
actor Gate {
    // A stalled request keeps its slot, so a new one enters after waiting 15 s however full it looks.
    private var free = 2
    // Requests let in past the two by expire(): they took no slot, so their leave() gives none back. Without this
    // count every such entry added a slot for good (free rose to 3, 4, ... once they left) and the limit was lost.
    private var over = 0
    private var waiting: [(id: Int, c: CheckedContinuation<Void, Never>)] = []
    private var last = 0
    private var moved = Date()   // when a request last came in or left: with none for 15 s Vision has stalled
    func enter() async {
        if free > 0 { free -= 1; moved = Date(); return }
        await withCheckedContinuation { c in
            last += 1
            let id = last
            waiting.append((id, c))
            Task {
                // Counted from the last movement, not from its own arrival: a full 5K screen queues twelve tiles, and on a
                // Mac that is only slow all of them used to be let in at once.
                while let left = self.stillWaiting(id) { try? await Task.sleep(nanoseconds: UInt64(left * 1e9)) }
            }
        }
    }
    func leave() {
        moved = Date()
        if over > 0 { over -= 1; return }
        if waiting.isEmpty { free += 1 } else { waiting.removeFirst().c.resume() }
    }
    /// Seconds until this waiter is let in past the two, nil when it is in. Its own timer lets in it alone.
    private func stillWaiting(_ id: Int) -> Double? {
        guard let n = waiting.firstIndex(where: { $0.id == id }) else { return nil }
        let left = 15 - Date().timeIntervalSince(moved)
        if left > 0 { return left }
        moved = Date()
        over += 1; waiting.remove(at: n).c.resume()
        return nil
    }
}
let gate = Gate()

struct VisionStalled: Error {}

/// Seconds a request may take. Long while models compile at launch (30 s and more each), short after.
/// Vision has stalled for good once in about 3 000 requests here, with nothing running: without a
/// limit the app then ignores its hot key until restarted. A stalled request is abandoned.
nonisolated(unsafe) var visionLimit: UInt64 = 300

/// `language` nil: Vision detects it, line by line. Otherwise that language's model reads everything.
func read(_ image: CGImage, language: String? = nil) async throws -> [Line] {
    let limit = visionLimit
    return try await withCheckedThrowingContinuation { (c: CheckedContinuation<[Line], Error>) in
        let once = Once()
        // The clock starts when Vision does: the last tiles of a full 5K screen spent their time waiting for a turn, ran out
        // and were left out of the text without a word.
        let clock: @Sendable () -> Void = {
            _ = Task.detached {
                try? await Task.sleep(nanoseconds: limit * 1_000_000_000)
                if once.first() { c.resume(throwing: VisionStalled()) }
            }
        }
        Task.detached {
            do { let lines = try await readNow(image, language: language, started: clock); if once.first() { c.resume(returning: lines) } }
            catch { if once.first() { c.resume(throwing: error) } }
        }
    }
}

final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func first() -> Bool { lock.lock(); defer { lock.unlock() }; defer { done = true }; return !done }
}

func readNow(_ image: CGImage, language: String?, started: @escaping @Sendable () -> Void) async throws -> [Line] {
    if #available(macOS 15, *) {
        await gate.enter()
        started()
        defer { Task { await gate.leave() } }
        var r = RecognizeTextRequest()
        r.recognitionLevel = .accurate
        r.usesLanguageCorrection = true
        r.minimumTextHeightFraction = 0
        r.automaticallyDetectsLanguage = language == nil
        if let language { r.recognitionLanguages = [Locale.Language(identifier: language)] }
        return try await r.perform(on: image).compactMap { o in
            guard let t = o.topCandidates(1).first else { return nil }
            return Line(text: t.string, box: o.boundingBox.cgRect, boxOf: { t.boundingBox(for: $0)?.boundingBox.cgRect }, sure: t.confidence >= 0.5)
        }
    }
    return try await onVisionQueue {
        started()
        let r = VNRecognizeTextRequest()
        r.recognitionLevel = .accurate
        r.usesLanguageCorrection = true
        r.minimumTextHeight = 0
        r.automaticallyDetectsLanguage = language == nil
        if let language { r.recognitionLanguages = [language] }
        try VNImageRequestHandler(cgImage: image).perform([r])
        return (r.results ?? []).compactMap { o in
            guard let t = o.topCandidates(1).first else { return nil }
            return Line(text: t.string, box: o.boundingBox, boxOf: { (try? t.boundingBox(for: $0))?.boundingBox }, sure: t.confidence >= 0.5)
        }
    }
}

func visionLanguages() -> [String] {
    if #available(macOS 15, *) {
        var r = RecognizeTextRequest()
        r.recognitionLevel = .accurate
        return r.supportedRecognitionLanguages.map(\.maximalIdentifier)
    }
    let r = VNRecognizeTextRequest()
    r.recognitionLevel = .accurate
    return ((try? r.supportedRecognitionLanguages()) ?? []).map { Locale.Language(identifier: $0).maximalIdentifier }
}

/// One language per model outside the Latin + Cyrillic one, which detection reads anyway. Models go
/// by script, so a script Apple adds gets its pass by itself. Chinese, Cantonese and Japanese share one.
let otherModels: [String] = {
    var seen: Set<String> = ["Latn", "Cyrl"]
    return visionLanguages().filter { id in
        let parts = id.split(separator: "-").map(String.init)
        guard parts.count > 1 else { return false }
        return seen.insert(["Hans", "Hant", "Jpan", "Hani"].contains(parts[1]) ? "Han" : parts[1]).inserted
    }
}()

/// Letters from outside the Latin, Greek and Cyrillic blocks (the Latin + Cyrillic model's own).
func isForeign(_ c: Character) -> Bool {
    c.isLetter && !c.unicodeScalars.allSatisfy { $0.value < 0x530 || (0x1E00...0x1FFF).contains($0.value) }
}

/// Runs of foreign letters in a line, with the brackets around them; spaces inside a run stay in it.
func foreignRuns(_ text: String) -> [Range<String.Index>] {
    let open = "([{«（「", close = ")]}»）」"
    var runs: [Range<String.Index>] = []
    var start: String.Index?, end = text.startIndex
    func flush() {
        guard var s = start else { return }
        if s > text.startIndex, open.contains(text[text.index(before: s)]) { s = text.index(before: s) }
        if end < text.endIndex, close.contains(text[end]) { end = text.index(after: end) }
        runs.append(s..<end); start = nil
    }
    for i in text.indices {
        if isForeign(text[i]) {
            if start == nil { start = i }
            end = text.index(after: i)
        } else if !text[i].isWhitespace {
            flush()
        }
    }
    flush()
    return runs
}

/// Does a reading fill the box it came from? Characters of every script Vision has are at least a
/// third of the line's height wide. A few letters over a long stretch are noise: detection does
/// see kana in a crop of plain English now and then, and this is what stops it (600 pictures).
func fits(_ word: String, _ box: CGRect, in image: CGImage) -> Bool {
    let width = box.width * CGFloat(image.width), height = box.height * CGFloat(image.height)
    return CGFloat(word.filter { !$0.isWhitespace }.count) * height * 1.5 >= width
}

func crop(_ image: CGImage, _ box: CGRect) -> CGImage? {
    let w = CGFloat(image.width), h = CGFloat(image.height)
    // Room above and below for detection; little sideways, or neighbours' letters get in.
    let padY = box.height * h * 0.35, padX = box.height * h * 0.12
    let r = CGRect(x: box.minX * w - padX, y: (1 - box.maxY) * h - padY, width: box.width * w + padX * 2, height: box.height * h + padY * 2)
    guard let piece = image.cropping(to: r.integral.intersection(CGRect(x: 0, y: 0, width: w, height: h))) else { return nil }
    // Two small characters alone are too few pixels for detection to be sure of the script.
    return piece.height < 120 ? upscaled(piece, 120 / CGFloat(piece.height)) : piece
}

/// Puts words of another script back into lines Vision read as Latin or Cyrillic throughout.
/// The other models see such words in a Latin line, and every model reads Latin, so two independent
/// reads must agree: the model's and detection's on the word alone. No model but the main one reads
/// Cyrillic, so in a Cyrillic line the suspects are its words without Cyrillic letters, and
/// detection on the word alone decides by itself.
func restoreForeign(_ lines: [Line], in image: CGImage) async throws -> [String] {
    // All at once for speed, then in Vision's order so the same picture always gives the same text.
    // A model that fails here costs only its own second look; the capture stands.
    let reads = await withTaskGroup(of: (Int, [Line]).self) { group in
        for (i, model) in otherModels.enumerated() { group.addTask { (i, (try? await read(image, language: model)) ?? []) } }
        return await group.reduce(into: [(Int, [Line])]()) { $0.append($1) }.sorted { $0.0 < $1.0 }.map(\.1)
    }
    var fixes: [Int: [Fix]] = [:]
    for found in reads.flatMap({ $0 }) {
        for run in foreignRuns(found.text) {
            guard let box = found.boxOf(run), box.width > 0, box.height > 0,
                  let n = lines.indices.first(where: {
                      !lines[$0].text.contains(where: isForeign)
                          && lines[$0].box.intersection(box).height > box.height / 2 }),
                  // A model that doesn't know the script sees pieces of the word: the widest reading stays.
                  fixes[n, default: []].allSatisfy({ !$0.box.intersects(box) || $0.box.width < box.width }) else { continue }
            let word = String(found.text[run]).replacingOccurrences(of: "（", with: "(").replacingOccurrences(of: "）", with: ")")
            guard fits(word, box, in: image), let piece = crop(image, box), let alone = try? await read(piece).first?.text,
                  word.filter({ $0.isLetter && alone.contains($0) }).count * 2 >= word.filter(\.isLetter).count else { continue }
            fixes[n, default: []].removeAll { $0.box.intersects(box) }
            fixes[n, default: []].append(Fix(box: box, word: word, seen: Set(found.text.split(separator: " ").map(String.init))))
        }
    }
    let alones = await withTaskGroup(of: (Int, CGRect, String?).self) { group in
        for (n, line) in lines.enumerated() where line.text.contains(where: isCyr) && !line.text.contains(where: isForeign) {
            for box in suspects(line) where fixes[n, default: []].allSatisfy({ !$0.box.intersects(box) }) {
                group.addTask { (n, box, (try? await crop(image, box).asyncMap { try await read($0).first?.text }) ?? nil) }
            }
        }
        return await group.reduce(into: [(Int, CGRect, String?)]()) { $0.append($1) }.sorted { ($0.0, $0.1.minX) < ($1.0, $1.1.minX) }
    }
    for case let (n, box, alone?) in alones where alone.contains(where: isForeign) && !alone.contains(where: { $0.isLetter && !isForeign($0) }) && fits(alone, box, in: image) {
        // Alone it has no second model to agree with, so it must read the same at another size.
        guard let piece = crop(image, box), let again = try? await read(upscaled(piece, 1.5)).first?.text,
              alone.filter({ $0.isLetter && again.contains($0) }).count * 2 >= alone.filter(\.isLetter).count else { continue }
        fixes[n, default: []].append(Fix(box: box, word: alone.trimmingCharacters(in: CharacterSet.letters.union(CharacterSet(charactersIn: "()[]{}«»")).inverted), seen: []))
    }
    var texts = lines.map(\.text)
    for (n, f) in fixes { texts[n] = withWords(f, in: lines[n], aspect: CGFloat(image.width) / CGFloat(image.height)) }
    return texts
}

/// Boxes of the stretches of a Cyrillic line whose words have no Cyrillic letters.
func suspects(_ line: Line) -> [CGRect] {
    var out: [CGRect] = []
    var open = false
    for w in words(of: line) {
        if w.text.contains(where: isCyr) { open = false; continue }
        guard let b = w.box else { continue }
        if open, let last = out.popLast() { out.append(last.union(b)) } else { out.append(b) }
        open = true
    }
    return out
}

func words(of line: Line) -> [(text: String, box: CGRect?)] {
    var out: [(text: String, box: CGRect?)] = []
    var i = line.text.startIndex
    while i < line.text.endIndex {
        guard !line.text[i].isWhitespace else { i = line.text.index(after: i); continue }
        let from = i
        while i < line.text.endIndex, !line.text[i].isWhitespace { i = line.text.index(after: i) }
        out.append((String(line.text[from..<i]), line.boxOf(from..<i)))
    }
    return out
}

extension Optional {
    func asyncMap<T>(_ f: (Wrapped) async throws -> T) async rethrows -> T? {
        if let v = self { return try await f(v) }
        return nil
    }
}

struct Fix { var box: CGRect; var word: String; var seen: Set<String> }

/// A word under the box was a misreading of what the box holds and gives way, unless the other
/// model read that same word too: then it is real and the box was only too wide. Punctuation
/// after the misread word is real as well.
func withWords(_ fixes: [Fix], in line: Line, aspect: CGFloat) -> String {
    let all = words(of: line)
    var list = all.map { (text: $0.text, midX: $0.box?.midX ?? -1) }
    for f in fixes.sorted(by: { $0.box.minX > $1.box.minX }) {
        let under = list.indices.filter { f.box.minX...f.box.maxX ~= list[$0].midX && !f.seen.contains(list[$0].text) }
        // With nothing under it, a word Vision dropped needs a gap of at least a character's width between
        // two words: the other models also see things in plain spaces and past line ends (Thai in Russian).
        if under.isEmpty {
            guard let left = all.compactMap(\.box).filter({ $0.midX < f.box.midX }).map(\.maxX).max(),
                  let right = all.compactMap(\.box).filter({ $0.midX > f.box.midX }).map(\.minX).min(),
                  (right - left) * aspect > line.box.height * 1.3 else { continue }
        }
        let at = under.first ?? list.firstIndex { $0.midX > f.box.midX } ?? list.count
        var word = f.word
        if let last = under.last, let c = list[last].text.last, ",.:;!?".contains(c), word.last != c { word.append(c) }
        for u in under.reversed() { list.remove(at: u) }
        list.insert((word, f.box.midX), at: at)
    }
    return list.map(\.text).joined(separator: " ")
}

// MARK: big pictures

/// Vision shrinks a big picture before it looks: small text on a full screen loses lines and first
/// letters ("щё вчера", measured). Tiles are read at full size; a tile's line that the whole
/// picture missed is added, one it cut short loses to the longer reading. Vision's order stays.
func withTiles(_ lines: [Line], of image: CGImage) async throws -> [Line] {
    let w = image.width, h = image.height, tileW = 2000, tileH = 1300
    guard w > tileW || h > tileH else { return lines }
    var tiles: [CGRect] = []
    for y in stride(from: 0, to: max(h - tileH / 4, 1), by: tileH * 3 / 4) {
        for x in stride(from: 0, to: max(w - tileW / 4, 1), by: tileW * 3 / 4) {
            tiles.append(CGRect(x: x, y: y, width: min(tileW, w - x), height: min(tileH, h - y)))
        }
    }
    let found = try await withThrowingTaskGroup(of: (Int, [Line]).self) { group in
        for (i, t) in tiles.enumerated() {
            group.addTask {
                guard let c = image.cropping(to: t) else { return (i, []) }
                let map = { (b: CGRect) in CGRect(x: (t.minX + b.minX * t.width) / CGFloat(w), y: 1 - (t.minY + (1 - b.minY) * t.height) / CGFloat(h),
                                                  width: b.width * t.width / CGFloat(w), height: b.height * t.height / CGFloat(h)) }
                let inTile = (try? await readRetrying(upscaled(c, 1.5))) ?? []
                return (i, inTile.map { l in Line(text: l.text, box: map(l.box), boxOf: { l.boxOf($0).map(map) }, sure: l.sure) })
            }
        }
        return try await group.reduce(into: [(Int, [Line])]()) { $0.append($1) }.sorted { $0.0 < $1.0 }.flatMap(\.1)
    }
    return adding(found, to: lines, longerWins: true)
}

/// The lines of another reading of the same picture that this one missed, each in its place.
func adding(_ found: [Line], to lines: [Line], longerWins: Bool) -> [Line] {
    func same(_ a: CGRect, _ b: CGRect) -> Bool {
        let i = a.intersection(b)
        return !i.isNull && i.width * i.height > 0.5 * min(a.width * a.height, b.width * b.height)
    }
    var out = lines
    // Not an icon taken for a Chinese or Arabic letter: in a text without such letters one of them switches the columns off.
    func foreign(_ l: Line) -> Bool { l.text.contains(where: isForeign) }
    let others = lines.contains { $0.sure && foreign($0) }
    for l in found.sorted(by: { $0.text.count > $1.text.count }) where l.sure || others || !foreign(l) {
        if let n = out.firstIndex(where: { same($0.box, l.box) }) {
            if longerWins, l.sure || !out[n].sure, l.text.count > out[n].text.count { out[n] = l }
        } else {
            // A new line goes under the nearest line above it in its column.
            let above = out.lastIndex { $0.box.midY > l.box.midY && $0.box.minX < l.box.maxX && l.box.minX < $0.box.maxX }
            // With none above, over the nearest below: the first number of a column of them stood before the whole text.
            let below = out.firstIndex { $0.box.midY < l.box.midY && $0.box.minX < l.box.maxX && l.box.minX < $0.box.maxX }
            var at = above.map { $0 + 1 } ?? below ?? out.firstIndex { $0.box.midY < l.box.midY } ?? out.count
            func beside(_ n: Int, _ o: CGRect) -> Bool { abs(out[n].box.midY - o.midY) < min(out[n].box.height, o.height) / 2 }
            if let below, below > 0, !beside(below - 1, out[below].box), !beside(below - 1, l.box) {
                at = max(at, below)   // read column by column: right over the next line of its own, not under the heading of both
            } else {
                // Read row by row (a contents page), a line goes among its own row: behind the whole row above it, before the whole row below.
                if let above { while at < out.count, beside(at, out[above].box), out[at].box.minX >= out[above].box.maxX { at += 1 } }
                else if let below { while at > 0, beside(at - 1, out[below].box), out[at - 1].box.maxX <= out[below].box.minX { at -= 1 } }
                while at < out.count, beside(at, l.box), out[at].box.maxX <= l.box.minX { at += 1 }
                while at > 0, beside(at - 1, l.box), out[at - 1].box.minX >= l.box.maxX { at -= 1 }
            }
            out.insert(l, at: at)
        }
    }
    return out
}

/// Vision can fail once while it compiles a model ("Unable to compile network", macOS 15); once more is enough.
func readRetrying(_ image: CGImage) async throws -> [Line] {
    do { return try await read(image) } catch { return try await read(image) }
}

func recognizeBest(_ image: CGImage) async throws -> [Line] { try await reading(image, tables: false).lines }

/// `tables`: also by the document's structure (tables.swift).
func reading(_ image: CGImage, tables: Bool = true) async throws -> Reading {
    let big = upscaled(image, 1.5)
    async let found = tables ? await layout(of: image) : nil
    async let bigLines = readRetrying(big)
    async let plainLines = readRetrying(image)
    let (a, b) = try await (bigLines, plainLines)
    // Whichever pass won, small lines and words in another script are looked for: the boxes are in parts of the picture.
    let plainWon = b.count > a.count && Double(alnum(b)) > Double(alnum(a)) * 1.15
    // A short line («s = 0», the «3» of a contents page) is seen in one pass and not in the other: before, it was lost with
    // the pass that lost, and the text had a hole nobody was told of (2026-12-24).
    let both = plainWon ? adding(a, to: b, longerWins: false) : adding(b, to: a, longerWins: false)
    var lines = try await withTiles(both, of: image)
    let doc = await found, aspect = CGFloat(image.width) / CGFloat(image.height)
    // Cut at the cells before words in another script are put back: Vision's boxes of words count by its own text. Kept only
    // when a table or a pair came of it; any other picture's lines stay whole and in their order.
    var slots: [Slot?]?
    var pairs = true
    if let doc {
        let pieces = split(lines, by: doc, aspect: aspect)
        func rows() -> [TextRow] { arrange(pieces.map(\.line), pieces.map(\.slot), pieces.map(\.line.text), by: doc, aspect: aspect, pairs: pairs) }
        // A receipt or a list of settings is made of pairs. A few among many lines are two columns of a page, or a window's
        // sidebar and its text, that stand level by chance (article-uk-3col, split-pane).
        let all = rows()
        pairs = all.filter { $0.kind == .pair }.count * 3 >= all.filter { $0.kind != .cells }.count
        // Asked last, it reads the whole picture. Digits are of one width in any font, so a table of figures passes for text
        // set in such a font: the words tell (evenlySet).
        if rows().contains(where: { $0.piece == nil }), !(evenlySet(placed(lines, in: image)) && inColumns(placed(lines, in: image), ink: { Ink(image) }) != nil) {
            lines = pieces.map(\.line); slots = pieces.map(\.slot)
        }
    }
    let texts = try await restoreForeign(lines, in: big)
    let rows = slots.map { arrange(lines, $0, texts.map(clean), by: doc, aspect: aspect, pairs: pairs) }
    for (n, text) in texts.enumerated() { lines[n].text = text }
    return Reading(lines: lines, rows: rows)
}

/// The lines cleaned of Vision's slips, in pixels from the top left.
func placed(_ lines: [Line], in image: CGImage) -> [PlacedPiece] {
    let w = CGFloat(image.width), h = CGFloat(image.height)
    return lines.map { l in
        PlacedPiece(text: clean(l.text), box: CGRect(x: l.box.minX * w, y: (1 - l.box.maxY) * h, width: l.box.width * w, height: l.box.height * h))
    }
}

func barcodes(_ image: CGImage) async -> [String] {
    var payloads: [String] = []
    if #available(macOS 15, *) {
        await gate.enter()
        defer { Task { await gate.leave() } }
        let r = DetectBarcodesRequest()
        payloads = ((try? await r.perform(on: image)) ?? []).compactMap { $0.payloadString }
    } else {
        payloads = (try? await onVisionQueue {
            let r = VNDetectBarcodesRequest()
            try VNImageRequestHandler(cgImage: image).perform([r])
            return (r.results ?? []).compactMap { $0.payloadStringValue }
        }) ?? []
    }
    var seen = Set<String>()
    return payloads.filter { !$0.isEmpty && seen.insert($0).inserted }
}

// MARK: cleanup of Vision's typical slips

let latinToCyr: [Character: Character] = ["a": "а", "e": "е", "o": "о", "p": "р", "c": "с", "y": "у", "x": "х", "i": "і",
    "A": "А", "B": "В", "E": "Е", "K": "К", "M": "М", "H": "Н", "O": "О", "P": "Р", "C": "С", "T": "Т", "X": "Х", "I": "І"]
let cyrToLatin: [Character: Character] = Dictionary(latinToCyr.map { ($1, $0) }, uniquingKeysWith: { a, _ in a })

func isCyr(_ c: Character) -> Bool { c.unicodeScalars.allSatisfy { (0x400...0x4FF).contains($0.value) } }
func isLat(_ c: Character) -> Bool { c.isLetter && c.unicodeScalars.allSatisfy { $0.value < 0x250 } }

// A word mixing Latin and Cyrillic letters is an OCR slip: bring lookalikes to the word's main script.
func fixWord(_ w: Substring) -> String {
    let cyr = w.filter(isCyr).count, lat = w.filter(isLat).count
    guard cyr > 0, lat > 0 else { return String(w) }
    let map = cyr >= lat ? latinToCyr : cyrToLatin
    let fixed = String(w.map { map[$0] ?? $0 })
    return (fixed.filter(isCyr).count == 0 || fixed.filter(isLat).count == 0) ? fixed : String(w)
}

// A one-letter Latin word before a Cyrillic one is a Cyrillic preposition ("request y гілці"). Lowercase
// only: "Vitamin C для" keeps its Latin C. And only letters that are such words (а, і, о, с, у): the x of «переменная x
// равна» came out a Cyrillic х.
func fixLoneLetters(_ line: String) -> String {
    var words = line.components(separatedBy: " ")
    for i in words.indices.dropLast() where words[i].count == 1 && words[i + 1].first.map(isCyr) == true {
        if let c = words[i].first, "aiocy".contains(c), let cyr = latinToCyr[c] { words[i] = String(cyr) }
    }
    return words.joined(separator: " ")
}

func clean(_ line: String) -> String {
    var out = ""
    var start = line.startIndex
    for i in line.indices where !line[i].isLetter {
        out += fixWord(line[start..<i]); out.append(line[i]); start = line.index(after: i)
    }
    out += fixWord(line[start...])
    out = fixLoneLetters(out)
    if out.contains(where: isCyr) { out = out.replacingOccurrences(of: "Nº", with: "№").replacingOccurrences(of: "N°", with: "№") }
    return out.trimmingCharacters(in: .whitespaces)
}

// Text the person can see wins: a barcode's payload is copied only when the area holds no text, so a faint QR code
// inside a selected passage can't swap what they meant to copy (Pixlift's security pass 2026-11-14: a QR at 2 %
// contrast decodes, and its payload used to replace the text).
func textFor(_ image: CGImage) async throws -> String {
    async let codes = barcodes(image)
    let read = try await reading(image), pieces = placed(read.lines, in: image)
    func joined(_ some: [PlacedPiece]) -> String { paragraphs(some.map { PlacedLine(text: $0.text, box: $0.box) }) }
    let text: String
    if let rows = read.rows {
        // Between the rows of cells the lines are lines as anywhere: a wrapped paragraph is one.
        var out: [String] = [], run: [PlacedPiece] = []
        for row in rows {
            if let n = row.piece { run.append(pieces[n]); continue }
            if !run.isEmpty { out.append(joined(run)); run = [] }
            out.append(row.text)
        }
        if !run.isEmpty { out.append(joined(run)) }
        text = out.joined(separator: "\n")
    } else {
        text = inColumns(pieces, ink: { Ink(image) }) ?? joined(pieces)
    }
    let qr = await codes
    if qr.isEmpty || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return text }
    return qr.joined(separator: "\n")
}

// MARK: self-test and cache repair

func card(_ text: String, points: CGFloat, canvas: CGSize? = nil) -> CGImage {
    let a = NSAttributedString(string: text, attributes: [.font: NSFont(name: "Helvetica Neue", size: points * 2) ?? NSFont.systemFont(ofSize: points * 2), .foregroundColor: NSColor.black])
    let s = a.boundingRect(with: NSSize(width: 6000, height: 6000), options: [.usesLineFragmentOrigin]).size
    let size = canvas ?? CGSize(width: s.width + 80, height: s.height + 60)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSColor.white.setFill(); NSRect(origin: .zero, size: size).fill()
    a.draw(in: NSRect(x: 40, y: 30, width: s.width + 2, height: s.height + 2))
    NSGraphicsContext.restoreGraphicsState()
    return rep.cgImage!
}

func distance(_ a: [Character], _ b: [Character]) -> Int {
    if a.isEmpty || b.isEmpty { return max(a.count, b.count) }
    var p = Array(0...b.count)
    for i in 1...a.count {
        var c = [i]
        for j in 1...b.count { c.append(min(p[j] + 1, c[j - 1] + 1, p[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))) }
        p = c
    }
    return p[b.count]
}

// Lines for the self-test, one for each model; a model this system's Vision lacks is left out.
// Four to a card: macOS 27.3 leaves the Korean line out of eight scripts on one card at 13 pt, and reads it with three
// others. That is this Vision and no bad compile, but the app compiled the model three times and warned at every launch
// (2026-12-22).
let cardTexts: [String] = {
    let scripts = Set(visionLanguages().compactMap { $0.split(separator: "-").dropFirst().first.map(String.init) })
    let others = [("Jpan", "今日は天気がとても良いので公園を散歩しました。"), ("Kore", "오늘 날씨가 정말 좋아서 공원을 산책했습니다."),
                  ("Thai", "วันนี้อากาศดีมาก เราจึงไปเดินเล่นในสวน"), ("Arab", "الطقس جميل جدا اليوم لذلك ذهبنا إلى الحديقة."),
                  ("Deva", "आज मौसम बहुत अच्छा है इसलिए हम घूमने गए।")]
    return (["Ещё вчера съёмка шла по плану, жёлтый свет.", "Їжак ґречно просив у бджоли ще трохи меду.",
             "The quick brown fox jumps over the lazy dog."] + others.filter { scripts.contains($0.0) }.map(\.1)).chunks(of: 4).map { $0.joined(separator: "\n") }
}()

extension Array {
    func chunks(of n: Int) -> [[Element]] { stride(from: 0, to: count, by: n).map { Array(self[$0..<Swift.min($0 + n, count)]) } }
}

// Returns nil when Vision reads the card right, else a description of what went wrong.
func selfTest() async -> String? {
    // Two ordinary sizes. A card of small text on a whole empty screen was tried too: Vision itself misreads
    // it on macOS 13 and 15 (measured), so it warned at every launch about nothing.
    let cases = [13.0, 20.0].flatMap { points in cardTexts.map { ($0, card($0, points: points)) } }
    for (n, (text, img)) in cases.enumerated() {
        let want = Array(text.replacingOccurrences(of: "\n", with: " "))
        let count = text.split(separator: "\n").count
        do {
            let got = try await recognizeBest(img).map(\.text)
            let text = Array(got.joined(separator: " "))
            let errors = distance(want, text)
            if got.count != count || errors > want.count / 20 {
                return "card \(n + 1) (\(img.width)x\(img.height)): \(got.count) of \(count) lines, \(errors) wrong characters\n" + got.joined(separator: "\n")
            }
        } catch {
            return "card \(n + 1): \(error)"
        }
    }
    return nil
}

func modelCache() -> URL {
    let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
    return caches.appendingPathComponent(Bundle.main.bundleIdentifier ?? "OCR").appendingPathComponent("com.apple.e5rt.e5bundlecache")
}

// MARK: capture

func captureSelection() async -> CGImage? {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("ocr-\(UUID().uuidString).png")
    defer { try? FileManager.default.removeItem(at: file) }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    p.arguments = ["-i", "-x", "-o", "-r", "-J", "selection", file.path]
    await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
        p.terminationHandler = { _ in c.resume() }
        do { try p.run() } catch { c.resume() }
    }
    // Read the bytes and decode now: an image made from the URL decodes lazily, after the defer
    // has deleted the file, and Vision then gets a blank picture (no text, no error). 2026-10-22.
    guard let data = try? Data(contentsOf: file), // Esc: no file
          let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
    return CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
}

/// A picture of somebody's screen left by a quit or a crash between the capture and its reading.
func removeLeftCaptures() {
    let dir = FileManager.default.temporaryDirectory
    for f in (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
    where f.pathExtension == "png" && f.lastPathComponent.hasPrefix("ocr-")
        && UUID(uuidString: String(f.deletingPathExtension().lastPathComponent.dropFirst(4))) != nil { try? FileManager.default.removeItem(at: f) }
}

// MARK: app

actor Engine {
    var ready = false
    var failure: String?
    // One warm-up, however many ask: the actor is free at every await inside it, so a hot key pressed during the
    // launch's warm-up found ready false and ran a second self-test beside the first (the model cache it may remove
    // being compiled by the other), and the press waited for both.
    private var warming: Task<Void, Never>?

    /// `anew`: the self-test was asked for (`ocr-cli --selftest`), so a failure told before is no reason to skip the repair and say ok.
    func warmUp(anew: Bool = false) async {
        if warming == nil { warming = Task { await self.warmUpOnce(anew: anew) } }
        await warming?.value
    }

    private func warmUpOnce(anew: Bool) async {
        // A macOS that reads the card its own way fails it with sound models too (27.3, 2026-12-22), and then every launch threw the
        // models away and compiled them three times, with Copy Text waiting. Rebuilt in vain once, not again on this macOS
        // for a week: a full disk fails it too, and a cache may break later.
        let system = ProcessInfo.processInfo.operatingSystemVersionString, key = "selfTestFailedOn"   // nosemgrep (the name of a settings key, not a secret)
        let failed = UserDefaults.standard.dictionary(forKey: key)
        let inVain = !anew && failed?["system"] as? String == system && (failed?["date"] as? Date).map { Date().timeIntervalSince($0) < 7 * 86400 } ?? false
        for attempt in 1...3 {
            if let problem = await selfTest() {
                if inVain { break }
                failure = "Self-test failed (attempt \(attempt) of 3), model cache rebuilt.\n\(problem)"
                try? FileManager.default.removeItem(at: modelCache())
            } else {
                failure = nil
                UserDefaults.standard.removeObject(forKey: key)
                break
            }
        }
        if failure != nil, !anew { UserDefaults.standard.set(["system": system, "date": Date()], forKey: key) }   // nosemgrep (the macOS build and a date in the app's own defaults, nothing private)
        ready = true
        visionLimit = 20
        // The document reader's model compiles as long as the others the first time: beside, and until it is there a capture
        // comes without its tables instead of waiting for it.
        documentsReady = false
        Task.detached { _ = await layout(of: card("Table 1", points: 24), limit: 300, first: true); documentsReady = true }
    }

    /// nil: the person left the selection (Esc).
    func run() async -> Result<String?, Error> {
        // The crosshair first: choosing an area needs no model, and after an install the press waited half a minute for one,
        // then opened the crosshair in the middle of something else.
        guard let image = await captureSelection() else { return .success(nil) }
        if !ready { await warmUp() }
        defer { ciContext.clearCaches() }
        do { return .success(try await textFor(image)) }
        catch {
            do { return .success(try await textFor(image)) } catch { return .failure(error) }
        }
    }
}

struct Message: Error, CustomStringConvertible { let description: String }

@MainActor final class App: NSObject, NSApplicationDelegate {
    let engine = Engine()
    var busy = false
    var window: AppWindow?

    func applicationDidFinishLaunching(_ n: Notification) {
        window = AppWindow(name: "OCR", github: "https://github.com/geragarazagh/ocr", does: L("Copy Text"),
                           defaultShortcut: Shortcut(key: kVK_ANSI_6, mods: cmdKey | optionKey)) { [weak self] in self?.pressed() }
        if !CGPreflightScreenCaptureAccess() { CGRequestScreenCaptureAccess() }
        removeLeftCaptures()
        Task {
            await engine.warmUp()
            while busy { try? await Task.sleep(nanoseconds: 300_000_000) }   // not over a selection under way
            if let f = await engine.failure { report(L("OCR: self-test"), f) }
        }
    }

    func applicationShouldHandleReopen(_ a: NSApplication, hasVisibleWindows: Bool) -> Bool {
        window?.show()
        return false
    }

    // macOS asks only once, at the first launch. Whoever missed that gets this at every press.
    func askForScreenAccess() {
        busy = true   // a press while the alert is open must not open a second one
        defer { busy = false }
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = L("OCR needs screen access")
        a.informativeText = L("Privacy & Security > Screen & System Audio Recording")
        a.addButton(withTitle: L("Open System Settings"))
        a.addButton(withTitle: L("Cancel"))
        a.window.level = .floating
        if a.runModal() == .alertFirstButtonReturn {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
        }
    }

    func pressed() {
        guard !busy else { return }
        if !CGPreflightScreenCaptureAccess() {
            askForScreenAccess()
            return
        }
        busy = true
        Task {
            let result = await engine.run()
            // Free again only once the alert below is closed: a hot key pressed while it was open ran inside its modal
            // loop, started another capture and stacked alert on alert (stress matrix 2026-11-27, macOS 27: 3 s hangs).
            defer { busy = false }
            switch result {
            case .success(nil): break
            // No text in the area looked like a copy, and the old clipboard was pasted for it: macOS's own sound for «no».
            case .success(let text?) where text.isEmpty: NSSound.beep()
            case .success(let text?):
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(text, forType: .string)
            case .failure(let e):
                report(L("OCR: recognition failed"), "\(e)")
            }
        }
    }
}

// MARK: main

startInBackgroundIfAtLogin()

// True when macOS counts this process as its own responsible program, so its permissions are the app's own: launched as
// an app (`open -n -a OCR --args …`), as a launchd job, or with responsibility disclaimed. Run from Terminal, the
// responsible program is Terminal and its permissions apply. The lookup is libsystem's
// responsibility_get_pid_responsible_for_pid (in no header, present since macOS 10.14); without it, a parent of launchd
// counts as the same. STT's cli.swift, security pass 2026-11-10; Pixlift's 45858f5.
func answersForItself() -> Bool {
    typealias Lookup = @convention(c) (pid_t) -> pid_t
    let me = getpid()
    if let f = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid") {   // RTLD_DEFAULT
        let r = unsafeBitCast(f, to: Lookup.self)(me)
        if r > 0 { return r == me }
    }
    return getppid() == 1
}

let args = CommandLine.arguments
_ = MainActor.assumeIsolated { runOCRCLI(args) }

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = App()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}
