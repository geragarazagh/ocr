// A paragraph wrapped by a page or a window comes back as one paragraph: the line breaks its layout put in go, the ones
// its author put in stay (a list, a poem, code, an address, the end of a paragraph).
//
// The two are told apart the way they came about. A line is wrapped where the next word no longer fitted; a break with
// room left for that word was made on purpose. So the first word of every next line is measured against the room at the
// end of the line above. The longest line of a list has no room either, so the block as a whole must also read as
// prose: long lines, most breaks full, most next lines going on in lower case. In doubt the break stays, as before.

import AppKit
import NaturalLanguage

/// A line and its place in the picture, in pixels from the top left.
struct PlacedLine {
    var text: String
    var box: CGRect
}

private func isRTL(_ c: Character) -> Bool { c.unicodeScalars.contains { (0x590...0x8FF).contains($0.value) || (0xFB1D...0xFEFC).contains($0.value) } }
/// Chinese, Japanese, Thai, Lao, Khmer, Burmese: written without spaces between words.
private func isSpaceless(_ c: Character) -> Bool {
    c.unicodeScalars.contains { (0x2E80...0x30FF).contains($0.value) || (0x3400...0x9FFF).contains($0.value) || (0xF900...0xFAFF).contains($0.value)
        || (0xFF00...0xFFEF).contains($0.value) || (0x0E00...0x0EFF).contains($0.value) || (0x1000...0x109F).contains($0.value) || (0x1780...0x17FF).contains($0.value) }
}

/// «-», «•», «1.», «a)», «・», «①», «（1）», «1、», «1）», «●»: the line starts an item, whatever stands above it.
private func isItem(_ s: String) -> Bool {
    s.range(of: #"^([-–—•·▪◦*+✓☐]\s|(\d{1,3}|\p{L})[.)]\s|[・･①-⓿●■□◆◇▶►➤※]|○\s|[\d０-９]{1,3}）|[（(]([\d０-９]{1,3}|[一二三四五六七八九十]{1,3})[）)]|([\d０-９]{1,3}|[一二三四五六七八九十]{1,3})[、．])"#, options: .regularExpression) != nil
}

/// A dash, an initial or an abbreviation («— и», «А. Пушкин», «г. Москва», «(12)», «二、三») can also stand first by chance, in the middle of
/// a sentence: it starts an item only after a finished one, or where the paragraph above is an item itself. In a conversation
/// it is not: «— Приду завтра, |— сказал он», small after a capital and a comma.
private func byChance(_ s: String, after a: String, in first: String) -> Bool {
    let ended = a.last.map { ".!?…:;»”\"。！？：；」』".contains($0) } ?? true
    if ended { return false }
    if a.last == ",", s.range(of: #"^[–—]\s+\p{Ll}"#, options: .regularExpression) != nil, first.range(of: #"^[–—]\s*[«„“"]?\p{Lu}"#, options: .regularExpression) != nil { return true }
    return s.range(of: #"^([–—]\s+\p{Ll}|\p{L}\.\s|[\d０-９]{1,3}）|[（(]|[\d０-９一二三四五六七八九十]{1,3}[、．])"#, options: .regularExpression) != nil && !isItem(first)
}

/// «一、», «（一）», «1、», «1）»: in Chinese and Japanese also the way a numbered paragraph begins, its first line two characters in.
private func isNumberedParagraph(_ s: String) -> Bool {
    s.range(of: #"^([（(]([\d０-９]{1,3}|[一二三四五六七八九十]{1,3})[）)]|[\d０-９]{1,3}）|([\d０-９]{1,3}|[一二三四五六七八九十]{1,3})[、．])"#, options: .regularExpression) != nil && s.contains(where: isSpaceless)
}

private func isCode(_ s: String) -> Bool {
    if let last = s.last, ";{}\\".contains(last) { return true }
    return s.filter { "{}[];=<>_$\\|&*".contains($0) }.count * 25 >= max(s.count, 1)
}

/// How the text goes on after the break: in lower case or a script without case, or not (a capital, a digit, a sign).
private func goesOn(_ s: String) -> Bool {
    guard let c = s.first(where: { !"«„“”\"'(‘–— ".contains($0) }) else { return false }
    return c.isLetter && !c.isUppercase
}

/// Halves of words that keep their hyphen when a line ends on it («кто-|то», «well-|known»). They are also halves of words a
/// page has cut («мес-|то», «по-|следний», «ex-|ample»), so the dictionary is asked first (`isWord`). Two words that are none
/// together keep the hyphen too («long-|term»); any other between two small letters at the end of a full line was the page's.
private let hyphenAfter: Set<String> = ["well", "self", "non", "half", "ex", "all", "so", "по", "кое", "из", "во", "будь", "казна"]
private let hyphenBefore: Set<String> = ["то", "либо", "нибудь", "небудь", "ка", "за", "під", "под", "таки", "like", "based", "free", "in", "up", "to", "of", "the"]

/// Is it a word of the text's language, by macOS's own dictionaries? Nil where macOS has none for it.
/// On one queue: the checker is one for the whole process.
private let dictionary = DispatchQueue(label: "dictionary")
private var waited: Set<String> = []   // on that queue only
private func isWord(_ w: String, _ languages: [String]) -> Bool? {
    dictionary.sync {
        let checker = NSSpellChecker.shared, known = checker.availableLanguages.filter { l in languages.contains { l == $0 || l.hasPrefix($0 + "_") } }   // pt is pt_BR and pt_PT
        func right(_ w: String, _ l: String) -> Bool { checker.checkSpelling(of: w, startingAt: 0, language: l, wrap: false, inSpellDocumentWithTag: 0, wordCount: nil).location == NSNotFound }
        // A dictionary not loaded yet finds every word right, and the first hyphen of all was glued («ктото», 2026-12-24): one
        // that has nothing against a heap of letters is waited for, and after half a second not asked.
        let heap = w.contains(where: isCyr) ? "ъыщйъ" : "xqzjvk"
        let ready = known.filter { l in
            // Waited for once: of some languages macOS lists a dictionary it does not have (Polish, Greek here).
            for n in 0..<(waited.contains(l) ? 1 : 10) { if n > 0 { usleep(50_000) }; if !right(heap, l) { return true } }
            waited.insert(l)
            return false
        }
        return ready.isEmpty ? nil : ready.contains { right(w, $0) }
    }
}

/// A Cyrillic word is looked up as Russian and as Ukrainian: a short text in one passes for the other. The word's own
/// letters decide: a French one in a text with a Russian name in it is French.
private func languages(of word: String, in text: String) -> [String] {
    if word.contains(where: isCyr) { return ["ru", "uk"] }
    let r = NLLanguageRecognizer()
    r.processString(String(text.filter { !isCyr($0) }))
    return [r.dominantLanguage?.rawValue ?? "en"]
}

private func joined(_ a: String, _ b: String) -> String {
    guard let last = a.last, let first = b.first else { return a + b }
    if last == "\u{AD}" || last == "¬" { return a.dropLast() + b }
    if last == "-" || last == "‐" {
        let left = a.dropLast()
        guard let before = left.last, before.isLetter else { return a + " " + b }   // a dash after a space
        let whole = String(left.reversed().prefix { $0.isLetter }.reversed()) + b.prefix { $0.isLetter }
        let l = left.reversed().prefix { $0.isLetter }.reversed().map(String.init).joined().lowercased()
        let r = b.prefix { $0.isLetter }.lowercased()
        guard before.isLowercase && first.isLowercase && l.count > 1 && r.count > 1 else { return a + b }
        let of = languages(of: whole, in: a + " " + b)
        // As it is written too: «Portland» and every German noun are no words in small letters.
        let page = isWord(whole, of) == true || isWord(l + r, of) == true || !hyphenAfter.contains(l) && !hyphenBefore.contains(r) && !(isWord(l, of) == true && isWord(r, of) == true)
        return (page ? String(left) : a) + b
    }
    return isSpaceless(last) && isSpaceless(first) ? a + b : a + " " + b
}

/// The lines as text, one paragraph to a line. `lines` come in reading order.
func paragraphs(_ given: [PlacedLine]) -> String {
    let lines = given.filter { !$0.text.isEmpty }
    guard lines.count > 1 else { return given.map(\.text).joined(separator: "\n") }
    // Right to left is the same thing in a mirror.
    let letters = lines.flatMap(\.text).filter(\.isLetter)
    let mirrored = letters.filter(isRTL).count * 2 > letters.count
    let boxes = lines.map { mirrored ? CGRect(x: -$0.box.maxX, y: $0.box.minY, width: $0.box.width, height: $0.box.height) : $0.box }

    var out = lines[0].text
    var from = 0
    while from < lines.count {
        var to = from
        while to + 1 < lines.count, follows(boxes[to], boxes[to + 1], alike: alike(lines[to], lines[to + 1])) { to += 1 }
        let join = breaks(Array(lines[from...to]), Array(boxes[from...to]))
        for i in from..<to { out = join[i - from] ? glued(out, lines[i + 1].text) : out + "\n" + lines[i + 1].text }
        if to + 1 < lines.count { out += "\n" + lines[to + 1].text }
        from = to + 1
    }
    return out
}

/// Only the last line of what is written so far takes part, so a long text isn't walked through at every line.
private func glued(_ out: String, _ next: String) -> String {
    let at = out.lastIndex(of: "\n").map { out.index(after: $0) } ?? out.startIndex
    return out[..<at] + joined(String(out[at...]), next)
}

/// Letters of the same size, told by their width: a last short word without tall letters has a box half as high as the
/// line above, which Vision draws around a slightly slanted one (22 and 42 px, 2026-12-23).
private func alike(_ a: PlacedLine, _ b: PlacedLine) -> Bool {
    let x = a.box.width / CGFloat(max(a.text.count, 1)), y = b.box.width / CGFloat(max(b.text.count, 1))
    return min(x, y) > max(x, y) * 0.75
}

/// Does b stand right under a, in the same column and about the same size?
private func follows(_ a: CGRect, _ b: CGRect, alike: Bool) -> Bool {
    let h = max(a.height, b.height), step = b.midY - a.midY
    return min(a.height, b.height) > h * (alike ? 0.45 : 0.6) && step > h * 0.6 && step < h * 2.8
        && abs(a.minX - b.minX) < h * 5 && min(a.maxX, b.maxX) - max(a.minX, b.minX) > min(a.width, b.width) / 2
}

/// For every line but the last of one block: was the break after it made by the layout?
private func breaks(_ lines: [PlacedLine], _ boxes: [CGRect]) -> [Bool] {
    let n = lines.count - 1
    var join = [Bool](repeating: false, count: max(n, 0))
    guard n > 0 else { return join }
    let texts = lines.map(\.text)
    let spaceless = texts.joined().filter(isSpaceless).count * 2 > texts.joined().filter(\.isLetter).count
    guard texts.map(\.count).max()! >= (spaceless ? 14 : 28), texts.filter(isCode).count * 3 < texts.count else { return join }

    let right = boxes.map(\.maxX).max()!
    let steps = (0..<n).map { boxes[$0 + 1].midY - boxes[$0].midY }
    let step = steps.sorted()[n / 2 - (n % 2 == 0 ? 1 : 0)]   // the lower middle one: the gaps between paragraphs are the larger
    var plain = 0, full = 0, on = 0, start = 0
    for i in 0..<n {
        let a = boxes[i], b = boxes[i + 1], h = max(a.height, b.height), shift = b.minX - a.minX
        // A new paragraph says so itself: an item's mark, a gap, an indented first line.
        let said = isItem(texts[i + 1]) && !byChance(texts[i + 1], after: texts[i], in: texts[start]) || steps[i] > step * 1.35
            || shift > h * 0.8 && !(i == start && isItem(texts[i]))   // an item's second line hangs under its text
            // Only a first line may stand further in; an item's too in Chinese and Japanese, whose numbered paragraphs begin two characters in.
            || shift < -h * 0.8 && !(i == start && (isNumberedParagraph(texts[i]) || !isItem(texts[i])))
        if said { start = i + 1; continue }
        plain += 1
        let next = texts[i + 1]
        let word = next.first.map(isSpaceless) == true ? 1 : next.prefix { !$0.isWhitespace }.count + 1
        let wide = b.width / CGFloat(max(next.count, 1)) * CGFloat(word) * 1.1
        let long = spaceless || texts[i].split(separator: " ").count >= 3
        guard long, right - a.maxX < wide else { start = i + 1; continue }
        full += 1
        if goesOn(next) { on += 1 }
        join[i] = true
    }
    // The longest line has no room at its end whatever made it end, so it is no witness; of two lines it is the only one,
    // and then the way the second goes on decides.
    let widest = boxes.firstIndex { $0.maxX == right }!
    let mute = widest < n && join[widest] ? 1 : 0
    return (full - mute) * 3 >= (plain - mute) * 2 && on * 2 >= full ? join : [Bool](repeating: false, count: n)
}
