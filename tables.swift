// A table is copied by its cells: a row a line, the cells joined by tabs, so it falls into place in Numbers or Excel; a label
// and its value a little apart («Memory    36 GB», an item and its price) are one line, joined by a tab too.
//
// Vision's line reader gives a table as a pile of cells. Its document reader (macOS 26) knows tables, their rows, columns and
// merged cells, and which text is a paragraph of its own, but reads characters worse and orders the rest worse. So only
// its geometry is used, on the lines read as ever. With no document reading (macOS 13-15, a failure, a stall), with no
// table or such pair in it, or in a font of one width (columns.swift), the text is what it was.
//
// The rules are Pixlift's (its ocr.swift, «tables and columns», measured on 28 pictures; same author, MIT): a fix there is
// copied here, and the other way round.

import CoreGraphics
import Foundation
import Vision

/// A line of the result. `piece` nil: a table's row or a label with its value, never joined to the line under it.
struct TextRow {
    enum Kind { case line, cells, pair }
    var text: String
    var piece: Int?
    var kind = Kind.line
}

/// Whether the lines with words in them are as wide as their number of characters: a font of one width. In pictures of such
/// fonts the width of a character differs between lines by 1-4 %, in the others by 6 % and more (2026-12-26).
func evenlySet(_ pieces: [PlacedPiece]) -> Bool {
    let widths = pieces.filter { $0.text.count >= 6 && $0.text.filter(\.isLetter).count * 2 > $0.text.count }.map { $0.box.width / CGFloat($0.text.count) }
    guard widths.count > 1 else { return true }
    let mean = widths.reduce(0, +) / CGFloat(widths.count)
    return (widths.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / CGFloat(widths.count)).squareRoot() < mean * 0.05
}

/// What the picture's text is made of: the lines as read, each in its slot of the document. `rows` nil: no table in it.
struct Reading {
    var lines: [Line]
    var rows: [TextRow]?
}

/// The document's structure, geometry only. Boxes are normalized, origin at the bottom left, as Line's.
struct Layout: Sendable, Codable {
    struct Span: Sendable, Codable { var rows: ClosedRange<Int>; var columns: ClosedRange<Int>; var text: String }
    struct Table: Sendable, Codable {
        var box: CGRect
        var rows: [ClosedRange<CGFloat>?]      // y extent of each row's text, top row first
        var columns: [ClosedRange<CGFloat>?]   // x extent of each column's text
        var cells: [Span]
    }
    var tables: [Table]
    var paragraphs: [CGRect]                   // outside the tables
}

/// False only while its model is made ready at launch (Engine.warmUpOnce).
nonisolated(unsafe) var documentsReady = true

func layout(of image: CGImage, limit: UInt64 = visionLimit, first: Bool = false) async -> Layout? {
    guard #available(macOS 26, *), documentsReady || first else { return nil }
    return await withCheckedContinuation { (c: CheckedContinuation<Layout?, Never>) in
        let once = Once()
        Task.detached {
            await gate.enter()
            // As in `read`: the clock starts when Vision does.
            Task.detached {
                try? await Task.sleep(nanoseconds: limit * 1_000_000_000)
                if once.first() { c.resume(returning: nil) }
            }
            var r = RecognizeDocumentsRequest()
            r.textRecognitionOptions.minimumTextHeightFraction = 0
            r.textRecognitionOptions.automaticallyDetectLanguage = true
            r.barcodeDetectionOptions.enabled = false
            let docs = try? await r.perform(on: image).map(\.document)
            await gate.leave()
            if once.first() { c.resume(returning: docs.flatMap { layout(from: $0) }) }
        }
    }
}

@available(macOS 26, *)
func layout(from docs: [DocumentObservation.Container]) -> Layout? {
    var out = Layout(tables: [], paragraphs: [])
    for doc in docs {
        for t in doc.tables {
            // A merged cell is listed once, in its first row.
            var seen = Set<[Int]>()
            let cells = t.rows.flatMap { $0 }.filter { seen.insert([$0.rowRange.lowerBound, $0.rowRange.upperBound, $0.columnRange.lowerBound, $0.columnRange.upperBound]).inserted }
            guard let nr = cells.map(\.rowRange.upperBound).max(), let nc = cells.map(\.columnRange.upperBound).max() else { continue }
            var rows = [ClosedRange<CGFloat>?](repeating: nil, count: nr + 1), cols = [ClosedRange<CGFloat>?](repeating: nil, count: nc + 1)
            func widen(_ r: ClosedRange<CGFloat>?, _ lo: CGFloat, _ hi: CGFloat) -> ClosedRange<CGFloat> { r.map { min($0.lowerBound, lo)...max($0.upperBound, hi) } ?? lo...hi }
            // Extents come from cells of one row or column, so a merged header does not stretch its neighbours.
            for cell in cells where !cell.content.text.transcript.isEmpty {
                let b = cell.content.text.boundingRegion.boundingBox.cgRect
                guard b.width > 0, b.height > 0 else { continue }
                if cell.rowRange.count == 1 { rows[cell.rowRange.lowerBound] = widen(rows[cell.rowRange.lowerBound], b.minY, b.maxY) }
                if cell.columnRange.count == 1 { cols[cell.columnRange.lowerBound] = widen(cols[cell.columnRange.lowerBound], b.minX, b.maxX) }
            }
            out.tables.append(.init(box: t.boundingRegion.boundingBox.cgRect, rows: rows, columns: cols,
                                    cells: cells.map { .init(rows: $0.rowRange, columns: $0.columnRange,
                                                             text: $0.content.text.transcript.replacingOccurrences(of: "\n", with: " ")) }))
        }
    }
    for doc in docs {
        for p in doc.paragraphs {
            let b = p.boundingRegion.boundingBox.cgRect
            if !out.tables.contains(where: { $0.box.contains(CGPoint(x: b.midX, y: b.midY)) }) { out.paragraphs.append(b) }
        }
    }
    return out.paragraphs.isEmpty && out.tables.isEmpty ? nil : out
}

/// Where a piece of a line goes: a table's cell, or the paragraph outside tables that holds it, or nowhere known.
enum Slot: Hashable { case cell(table: Int, row: Int, column: Int), paragraph(Int) }

func gap(_ v: CGFloat, _ r: ClosedRange<CGFloat>) -> CGFloat { v < r.lowerBound ? r.lowerBound - v : v > r.upperBound ? v - r.upperBound : 0 }

func slot(of box: CGRect, in doc: Layout) -> Slot? {
    let p = CGPoint(x: box.midX, y: box.midY)
    for (n, t) in doc.tables.enumerated() where t.box.contains(p) {
        func nearest(_ v: CGFloat, _ spans: [ClosedRange<CGFloat>?]) -> Int? {
            spans.enumerated().compactMap { n, s in s.map { (n, gap(v, $0)) } }.min { $0.1 < $1.1 }?.0
        }
        guard let row = nearest(p.y, t.rows), let column = nearest(p.x, t.columns) else { continue }
        // Text under a merged cell belongs to the cell.
        let cell = t.cells.first { $0.rows.contains(row) && $0.columns.contains(column) }
        return .cell(table: n, row: cell?.rows.lowerBound ?? row, column: cell?.columns.lowerBound ?? column)
    }
    return doc.paragraphs.indices.first { doc.paragraphs[$0].contains(p) }.map(Slot.paragraph)
}

func sameTable(_ a: Slot?, _ b: Slot?) -> Bool {
    if case .cell(let t, _, _)? = a, case .cell(t, _, _)? = b { return true }
    return false
}

/// A run of prose rather than a cell's value: four words or more, at least half of them letters; in a script written
/// without spaces (Chinese, Japanese, Thai and the like) two letters count as a word. Two such pieces side by side are
/// two columns of text (a page in columns, which the document reader also takes for one-line paragraphs or a table),
/// never one row: they are not joined.
func prose(_ s: String) -> Bool {
    let chars = s.filter { !$0.isWhitespace }
    let unspaced = chars.filter { $0.unicodeScalars.contains { v in
        [0x0E00...0x0EFF, 0x1000...0x109F, 0x1780...0x17FF, 0x3040...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF].contains { $0.contains(v.value) } } }.count
    return s.split(separator: " ").count + unspaced / 2 >= 4 && Double(chars.filter(\.isLetter).count) >= Double(chars.count) * 0.5
}

/// Letters and digits only, lowercased: what two readings of the same text share.
func bare(_ s: String) -> String { String(s.lowercased().filter { $0.isLetter || $0.isNumber }) }

/// A text's words as the two readers can agree on them: each word bare, or as it is when it holds no letter or digit
/// ("<=", "—"), so a cell of signs counts as text.
func keys(_ s: String) -> [String] {
    s.split(whereSeparator: \.isWhitespace).map { w in bare(String(w)).isEmpty ? String(w) : bare(String(w)) }
}

/// Two readings of one word: the same, or one slip apart in a word of four characters or more ("1" is not "10").
func alike(_ a: String, _ b: String) -> Bool { a == b || (min(a.count, b.count) >= 4 && distance(Array(a), Array(b)) <= 1) }

/// The words left of `words` after one alike word is taken out for each of `known`.
func minus(_ words: [String], _ known: [String]) -> [String] {
    var left = words
    for k in known { if let i = left.firstIndex(where: { alike($0, k) }) { left.remove(at: i) } }
    return left
}

/// The text of the document reader's cell that a slot names (a slot holds a merged cell's first row and column).
func docText(_ s: Slot?, in doc: Layout) -> String {
    guard case .cell(let t, let r, let c)? = s else { return "" }
    return doc.tables[t].cells.first { $0.rows.lowerBound == r && $0.columns.lowerBound == c }?.text ?? ""
}

/// Lines cut where they cross a table's cells or paragraphs, each piece with its slot. In a table a line is cut where
/// its words go from one cell to another (Vision's word boxes in a line read across a cell gap spread over the gap, so
/// the gap itself cannot be measured there), unless a word lies across the border between the two columns. Outside tables a line is cut where its words leave one paragraph for another
/// across a real gap, half the line's height or more (a word space is about a quarter), so justified prose never
/// splits. `aspect` is the picture's width over its height.
func split(_ lines: [Line], by doc: Layout?, aspect: CGFloat) -> [(line: Line, slot: Slot?)] {
    guard let doc else { return lines.map { ($0, nil) } }
    return lines.flatMap { line -> [(line: Line, slot: Slot?)] in
        var groups: [(slot: Slot?, range: Range<String.Index>, right: CGFloat?)] = []
        var i = line.text.startIndex
        while i < line.text.endIndex {
            guard !line.text[i].isWhitespace else { i = line.text.index(after: i); continue }
            let from = i
            while i < line.text.endIndex, !line.text[i].isWhitespace { i = line.text.index(after: i) }
            // A word Vision gave no box stays with the word before it.
            let box = line.boxOf(from..<i), s = box.flatMap { slot(of: $0, in: doc) }
            if let last = groups.last, let box, let right = last.right, last.slot != s, s != nil,
               sameTable(last.slot, s) || (box.minX - right) * aspect >= line.box.height * 0.5 {
                groups.append((s, from..<i, box.maxX))
            } else if let last = groups.last {
                groups[groups.count - 1] = (last.slot ?? s, last.range.lowerBound..<i, box?.maxX ?? last.right)
            } else {
                groups.append((s, from..<i, box?.maxX))
            }
        }
        guard groups.count > 1 else { return [(line, groups.first?.slot ?? slot(of: line.box, in: doc))] }
        // Text that runs across a column border (a word with a quarter or more on each side) is one cell's text that
        // the document reader cut, as an address in a receipt's header or a header over several columns whose span the
        // document reader lost: it stays whole, in the cell where it starts. Every border between neighbouring columns
        // under the line is checked, not only where its pieces meet: a header's word can lie across a border inside its
        // own piece ("Население," in "Население, тыс. человек", wiki-ru-cities).
        if case .cell(let t, _, _)? = groups[0].slot, groups.allSatisfy({ sameTable($0.slot, groups[0].slot) }) {
            let columns = doc.tables[t].columns
            let borders = zip(columns, columns.dropFirst()).compactMap { a, b -> CGFloat? in
                guard let a, let b else { return nil }
                let x = (a.upperBound + b.lowerBound) / 2
                return line.box.minX < x && x < line.box.maxX ? x : nil
            }
            let across = words(of: line).compactMap(\.box).contains { w in
                borders.contains { w.minX + w.width / 4 <= $0 && $0 <= w.maxX - w.width / 4 }
            }
            if across { return [(line, groups[0].slot)] }
            // The same when the document reader read the whole line in the cell where it starts and nothing in the
            // cells it would be cut into: running text it took for a table (a terminal's command line).
            let own = keys(docText(groups[0].slot, in: doc)), all = keys(line.text)
            if !own.isEmpty, minus(all, own).count * 5 <= all.count,
               groups.dropFirst().allSatisfy({ keys(docText($0.slot, in: doc)).isEmpty }) {
                return [(line, groups[0].slot)]
            }
        }
        return groups.map { g in
            let text = String(line.text[g.range])
            // Ranges in the piece map back to the line by character offsets.
            func back(_ r: Range<String.Index>) -> Range<String.Index>? {
                let a = text.distance(from: text.startIndex, to: r.lowerBound), n = text.distance(from: r.lowerBound, to: r.upperBound)
                guard let lo = line.text.index(g.range.lowerBound, offsetBy: a, limitedBy: g.range.upperBound),
                      let hi = line.text.index(lo, offsetBy: n, limitedBy: g.range.upperBound) else { return nil }
                return lo..<hi
            }
            return (Line(text: text, box: line.boxOf(g.range) ?? line.box, boxOf: { back($0).flatMap(line.boxOf) }, sure: line.sure), g.slot)
        }
    }
}

/// The pieces' texts in Vision's order, except: a table comes out whole where its first piece was, row by row, the
/// pieces of one cell joined by spaces and the cells by tabs (an empty cell keeps its tab, so the columns stay in
/// place when the row is pasted into a spreadsheet); and one-line paragraphs side by side on one row are one line,
/// left to right, joined by tabs. Lines of prose (paragraphs of several lines) are never joined: two columns of an
/// article stay one after the other.
func arrange(_ pieces: [Line], _ slots: [Slot?], _ texts: [String], by doc: Layout?, aspect: CGFloat, pairs: Bool) -> [TextRow] {
    func row(_ i: Int) -> TextRow { TextRow(text: texts[i], piece: i) }
    guard let doc else { return pieces.indices.map(row) }
    let alone = pieces.indices.map { i -> Bool in
        guard case .paragraph(let n)? = slots[i] else { return false }
        return doc.paragraphs[n].height < pieces[i].box.height * 1.6
    }
    func apart(_ a: CGRect, _ b: CGRect) -> Bool { a.maxX <= b.minX || b.maxX <= a.minX }
    func sameRow(_ a: CGRect, _ b: CGRect) -> Bool {
        let overlap = min(a.maxY, b.maxY) - max(a.minY, b.minY)
        return overlap >= min(a.height, b.height) * 0.5 && max(a.height, b.height) <= min(a.height, b.height) * 2 && apart(a, b)
    }
    var done = Set<Int>(), tables = Set<Int>(), out: [TextRow] = []
    for i in pieces.indices where !done.contains(i) {
        if case .cell(let t, _, _)? = slots[i] {
            guard tables.insert(t).inserted else { continue }
            let mine = pieces.indices.filter { if case .cell(t, _, _)? = slots[$0] { return true }; return false }
            out += rows(of: t, doc.tables[t], pieces, slots, texts, aspect: aspect)?.map { TextRow(text: $0, kind: .cells) } ?? mine.map(row)
            done.formUnion(mine)
            continue
        }
        var beside = [i]
        if pairs, alone[i] {
            beside += pieces.indices.filter { $0 != i && !done.contains($0) && alone[$0] && sameRow(pieces[i].box, pieces[$0].box) }
            if beside.filter({ prose(texts[$0]) }).count > 1 { beside = [i] }
        }
        beside.forEach { done.insert($0) }
        out.append(beside.count == 1 ? row(i)
            : TextRow(text: beside.sorted { pieces[$0].box.minX < pieces[$1].box.minX }.map { texts[$0] }.joined(separator: "\t"), kind: .pair))
    }
    return out
}

/// One table's rows. Pieces that the document reader put in one cell merged over several columns but that Vision read
/// a column's gap apart (an item and its price, not two halves of a header) go to their own columns; so do pieces it put in one column that Vision
/// read apart at the same place in several rows (a receipt's quantity and price that it read as one cell, "2 780,00").
/// A piece in a cell the document reader found empty, whose words are those its cell on the left has and the line
/// reader there lacks, is the end of that cell's text (a terminal line that Vision broke in two). A cell the line reader
/// found nothing in takes the document reader's text, unless the row already holds those words outside the cells that
/// account for them (a quantity read together with a price); a word of signs ("<=") counts as a word.
func rows(of t: Int, _ table: Layout.Table, _ pieces: [Line], _ slots: [Slot?], _ texts: [String], aspect: CGFloat) -> [String]? {
    // Two pieces on one row with a column's gap between them, p on the left. A gap counts from one and a half times the
    // taller piece's height: a word space is about a quarter of it, a flag before a name or a terminal's two aligning
    // spaces about one, a receipt's quantity and price two (measured 2026-12-13: wiki-ru-countries, terminal, receipt-ru).
    func wide(_ p: CGRect, _ q: CGRect) -> Bool {
        min(p.maxY, q.maxY) - max(p.minY, q.minY) >= min(p.height, q.height) * 0.5 && (q.minX - p.maxX) * aspect >= max(p.height, q.height) * 1.5
    }
    func column(_ x: CGFloat) -> Int? {
        table.columns.enumerated().compactMap { n, s in s.map { (n, gap(x, $0)) } }.min { $0.1 < $1.1 }?.0
    }
    func inCell(_ j: Int, _ row: Int, _ c: Int) -> Bool { if case .cell(t, row, c)? = slots[j] { return true }; return false }
    let single = Set(table.cells.filter { $0.columns.count == 1 }.map { [$0.rows.lowerBound, $0.columns.lowerBound] })
    // Where a column splits in two: the place shared by the most wide gaps between pieces of one row, in two rows or
    // more and in more rows than pieces lying across it.
    var cuts: [Int: CGFloat] = [:]
    for c in table.columns.indices where table.columns[c] != nil {
        var gaps: [(row: Int, span: ClosedRange<CGFloat>)] = []
        for row in table.rows.indices where single.contains([row, c]) {
            let mine = pieces.indices.filter { inCell($0, row, c) }.sorted { pieces[$0].box.minX < pieces[$1].box.minX }
            for (a, b) in zip(mine, mine.dropFirst()) {
                let p = pieces[a].box, q = pieces[b].box
                if wide(p, q) { gaps.append((row, p.maxX...q.minX)) }
            }
        }
        let best = gaps.map { g -> (x: CGFloat, rows: Int, span: ClosedRange<CGFloat>) in
            let x = (g.span.lowerBound + g.span.upperBound) / 2, with = gaps.filter { $0.span.contains(x) }
            let span = with.reduce(g.span) { max($0.lowerBound, $1.span.lowerBound)...min($0.upperBound, $1.span.upperBound) }   // all hold x
            return (x, Set(with.map(\.row)).count, span)
        }.max { $0.rows < $1.rows }
        guard let best, best.rows >= 2 else { continue }
        let cut = (best.span.lowerBound + best.span.upperBound) / 2
        let lying = Set(pieces.indices.compactMap { j -> Int? in
            guard case .cell(t, let row, c)? = slots[j], single.contains([row, c]), pieces[j].box.minX < cut, cut < pieces[j].box.maxX else { return nil }
            return row
        })
        if best.rows > lying.count { cuts[c] = cut }
    }
    // A column's place among the fields: after the halves of the columns cut before it, its right half one further.
    func field(_ c: Int, _ x: CGFloat) -> Int {
        c + cuts.keys.filter { $0 < c }.count + (cuts[c].map { x >= $0 ? 1 : 0 } ?? 0)
    }
    let width = table.columns.count + cuts.count
    var grid: [[String]] = []
    for row in table.rows.indices {
        var fields = [[String]](repeating: [], count: width)
        for (j, s) in slots.enumerated() {
            guard case .cell(t, row, var c)? = s else { continue }
            let merged = table.cells.first { $0.rows.lowerBound == row && $0.columns.lowerBound == c }.map { $0.columns.count > 1 } ?? false
            if merged, pieces.indices.contains(where: { k in k != j && slots[k] == s && (wide(pieces[k].box, pieces[j].box) || wide(pieces[j].box, pieces[k].box)) }),
               let own = column(pieces[j].box.midX) { c = own }
            fields[field(c, pieces[j].box.midX)].append(texts[j])
        }
        // The fields each of the document reader's cells in this row covers, and its words.
        let cells = table.cells.filter { $0.rows.lowerBound == row }.map { cell in
            (fields: field(cell.columns.lowerBound, -.infinity)...field(cell.columns.upperBound, .infinity), words: keys(cell.text), text: cell.text)
        }
        func owner(_ f: Int) -> (fields: ClosedRange<Int>, words: [String], text: String)? { cells.first { $0.fields.contains(f) } }
        for f in fields.indices where !fields[f].isEmpty && owner(f).map({ $0.words.isEmpty }) ?? false {
            guard let l = fields.indices.last(where: { $0 < f && !fields[$0].isEmpty }), let left = owner(l), !left.words.isEmpty else { continue }
            let mine = keys(fields[f].joined(separator: " "))
            if minus(mine, minus(left.words, keys(fields[l].joined(separator: " ")))).isEmpty { fields[l] += fields[f]; fields[f] = [] }
        }
        // Words the line reader read in this row beyond what the document reader's cell there accounts for.
        let loose = cells.flatMap { cell in minus(keys(cell.fields.flatMap { fields[$0] }.joined(separator: " ")), cell.words) }
            + fields.indices.filter { owner($0) == nil }.flatMap { keys(fields[$0].joined(separator: " ")) }
        for cell in cells where !cell.words.isEmpty && cell.fields.allSatisfy({ fields[$0].isEmpty }) {
            if minus(cell.words, loose).count * 2 > cell.words.count { fields[cell.fields.lowerBound] = [cell.text.trimmingCharacters(in: .whitespaces)] }
        }
        grid.append(fields.map { $0.joined(separator: " ") })
    }
    // A column empty in every row says nothing and is left out. With one column left, or with rows of nothing but prose
    // side by side in most rows, it is no table (plain text or a page in columns that the document reader took for
    // one): nil, its lines come out as Vision read them, as before. A row with a value beside its prose (a method and what
    // it does) is a table's.
    let used = grid.first.map { $0.indices.filter { c in grid.contains { !$0[c].isEmpty } } } ?? []
    let filled = grid.map { $0.filter { !$0.isEmpty } }
    let rowsOfProse = filled.filter { $0.count > 1 && $0.allSatisfy(prose) }.count, rowsOfCells = filled.filter { $0.count > 1 }.count
    if used.count < 2 || rowsOfProse * 2 > rowsOfCells { return nil }
    var out: [String] = []
    for fields in grid {
        let line = used.map { fields[$0] }.joined(separator: "\t").replacingOccurrences(of: "\t+$", with: "", options: .regularExpression)
        if !line.trimmingCharacters(in: .whitespaces).isEmpty { out.append(line) }
    }
    return out
}
