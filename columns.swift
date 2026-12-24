// Code and terminal text keep their columns: the indentation, the spaces inside an aligned table, the blank lines.
// Vision gives words without the empty space around them, so Python comes out flat and `ls -l` in a heap. In a font whose
// characters are all one width the space can be counted, because every character stands in a cell of one grid.
//
// The grid is looked for in the picture itself. Vision's boxes of single words are reckoned, not measured (off by up to
// half a character, 2026-12-23, macOS 27.3), and by them code and prose look alike. The ink does not: between two cells
// there is a gap on every line at once. On drawn pictures of code and tables in seven such fonts 59-100 % of the borders
// between two characters were free of ink (the least at 9 pt, where letters touch), in eight ordinary fonts at most 38 %
// (prose, menus, labels with values, two columns; 2026-12-24). Text off the grid is copied as before.

import CoreGraphics
import Foundation

/// One of Vision's lines and its place in the picture, in pixels from the top left. A row with a wide gap comes as several.
struct PlacedPiece {
    var text: String
    var box: CGRect
}

/// The picture in grey, and where in a row of it is ink.
struct Ink {
    let width: Int, height: Int
    private var grey: [UInt8]

    init?(_ image: CGImage) {
        width = image.width; height = image.height
        grey = [UInt8](repeating: 0, count: width * height)
        let w = width, h = height
        let drawn = grey.withUnsafeMutableBytes { p -> Bool in
            guard let c = CGContext(data: p.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            c.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return nil }
    }

    /// For every pixel column: is there ink between the two heights? Ink is what differs from the background, and the
    /// background is the row's own, taken where its text stands (`left` to `right`): of the whole picture it was the page
    /// around a dark block of code, and then the block was all ink and lost its indentation (2026-12-24).
    func columns(from top: Int, to bottom: Int, left: Int, right: Int) -> [Bool] {
        var out = [Bool](repeating: false, count: width)
        let ys = max(top, 0)..<max(min(bottom, height), max(top, 0)), xs = max(left, 0)..<max(min(right, width), max(left, 0))
        var shades = [Int](repeating: 0, count: 256)
        for y in ys { for x in xs { shades[Int(grey[y * width + x])] += 1 } }
        let ground = shades.firstIndex(of: shades.max()!)!
        for y in ys { for x in 0..<width where abs(Int(grey[y * width + x]) - ground) > 50 { out[x] = true } }
        return out
    }
}

/// The text with its columns, or nil when the picture isn't set in a font of one width (or too little of it to tell).
func inColumns(_ given: [PlacedPiece], ink: () -> Ink?) -> String? {
    // Vision reads the dashes of `ls -l` as the Japanese ー or the Chinese 一 (one); next to Latin letters they are dashes,
    // and so are they alone in a cell of a table that has no other such character.
    let latin = given.contains { $0.text.contains { $0.isASCII && $0.isLetter } } && !given.contains { $0.text.contains { isForeign($0) && !"ー一".contains($0) } }
    let pieces = given.map { p in
        PlacedPiece(text: latin || p.text.contains { $0.isASCII && $0.isLetter } ? String(p.text.map { "ー一".contains($0) ? "-" : $0 }) : p.text, box: p.box)
    }.filter { !$0.text.isEmpty }
    /// The zero of such fonts has a stroke through it, and Vision reads ø (Menlo, 27.3): beside a digit or with no letter
    /// beside it, it is the zero.
    func zeros(_ row: String) -> String {
        guard row.contains("ø") || row.contains("Ø") else { return row }
        // In a row with other Danish or Norwegian letters it is the letter, but for one after a digit («Håndtag 100»); before one it is the sign of a diameter («Ø110»).
        let danish = row.contains { "æåÆÅ".contains($0) }
        var c = Array(row)
        for i in c.indices where "øØ".contains(c[i]) {
            let beside = [i - 1, i + 1].filter(c.indices.contains).map { c[$0] }
            if danish ? i > 0 && c[i - 1].isNumber : beside.contains(where: \.isNumber) || !beside.contains(where: \.isLetter) { c[i] = "0" }
        }
        return String(c)
    }
    // Chinese, Japanese and Korean characters take two cells, Arabic or Thai none that can be counted.
    guard !pieces.contains(where: { $0.box.width <= 0 || $0.text.unicodeScalars.contains { $0.properties.isAlphabetic && $0.value >= 0x530 && !(0x1E00...0x1FFF).contains($0.value) && !(0x2100...0x24FF).contains($0.value) } }) else { return nil }
    // About the width of a character: Vision's lines, unlike its words, are measured.
    let widths = pieces.filter { $0.text.count >= 5 }.map { (each: $0.box.width / (CGFloat($0.text.count) - 0.2), n: $0.text.count) }.sorted { $0.each < $1.each }
    let all = widths.map(\.n).reduce(0, +)
    guard all >= 20 else { return nil }
    var seen = 0
    let about = widths.first { seen += $0.n; return seen * 2 >= all }!.each

    var rows: [(y: CGFloat, pieces: [PlacedPiece])] = []
    for p in pieces.sorted(by: { $0.box.midY < $1.box.midY }) {
        if let last = rows.last, p.box.midY - last.y < about * 0.8 { rows[rows.count - 1].pieces.append(p) } else { rows.append((p.box.midY, [p])) }
    }
    guard rows.count > 1, about > 4, let ink = ink() else { return nil }

    // The ink of every row, kept to where Vision saw text: a border or a cursor beside it is none.
    var lines: [(ink: [Bool], from: Int, to: Int, y: CGFloat, text: [Character], pieces: [PlacedPiece])] = []
    for r in rows {
        let y = r.pieces.map(\.box.midY).reduce(0, +) / CGFloat(r.pieces.count), sorted = r.pieces.sorted { $0.box.minX < $1.box.minX }
        var line = ink.columns(from: Int(y - about * 0.85), to: Int(y + about * 0.85), left: Int(sorted[0].box.minX - about), right: Int(sorted.map(\.box.maxX).max()! + about))
        let near = sorted.map { ($0.box.minX - about * 0.6)...($0.box.maxX + about * 0.6) }
        for x in line.indices where line[x] && !near.contains(where: { $0.contains(CGFloat(x)) }) { line[x] = false }
        guard let from = line.firstIndex(of: true), let to = line.lastIndex(of: true) else { return nil }
        lines.append((line, from, to + 1, y, sorted.flatMap { Array($0.text.filter { !$0.isWhitespace }) }, sorted))
    }
    guard let grid = grid(lines.prefix(60).map { ($0.ink, $0.from, $0.to) }, about: about) else { return nil }
    let cell = grid.cell, origin = grid.origin

    // Which cells of a row hold a character.
    func filled(_ n: Int) -> [Int] {
        let l = lines[n], first = Int(((CGFloat(l.from) - origin) / cell).rounded(.down)), last = Int(((CGFloat(l.to) - origin) / cell).rounded(.down))
        return (first...max(first, last)).filter { k in
            // Not the cell's very edges: a wide letter may lean over its border.
            let a = Int(origin + CGFloat(k) * cell + cell * 0.15), b = Int(origin + CGFloat(k + 1) * cell - cell * 0.15)
            return (max(a, 0)...max(a, b, 0)).contains { $0 < l.ink.count && l.ink[$0] }
        }
    }
    let cells = lines.indices.map(filled)
    guard cells.allSatisfy({ !$0.isEmpty }) else { return nil }
    let left = cells.map { $0[0] }.min()!
    let steps = lines.indices.dropFirst().map { lines[$0].y - lines[$0 - 1].y }.sorted()
    let step = steps[steps.count / 4]   // blank lines only make a step larger

    var out = ""
    for n in lines.indices {
        if n > 0 { out += String(repeating: "\n", count: Int(min(max(((lines[n].y - lines[n - 1].y) / step).rounded(), 1), 4))) }
        out += zeros(laid(lines[n].text, lines[n].pieces, in: cells[n], from: left, at: { ($0 - origin) / cell }))
    }
    return out
}

/// One row: every character into its cell when there are as many of them; else Vision's words, each run of filled cells one;
/// else Vision's own text, begun at the right cell.
private func laid(_ characters: [Character], _ pieces: [PlacedPiece], in cells: [Int], from left: Int, at: (CGFloat) -> CGFloat) -> String {
    func space(_ n: Int) -> String { String(repeating: " ", count: max(n, 0)) }
    if characters.count == cells.count {
        var out = "", next = left
        for (c, k) in zip(characters, cells) { out += space(k - next) + String(c); next = k + 1 }
        return out
    }
    let words = pieces.flatMap { $0.text.split(whereSeparator: \.isWhitespace).map(String.init) }
    var runs: [(from: Int, to: Int)] = []
    for k in cells { if let last = runs.last, last.to == k { runs[runs.count - 1].to = k + 1 } else { runs.append((k, k + 1)) } }
    if words.count == runs.count {
        var out = space(runs[0].from - left) + words[0]
        // The gap as it is in the picture, so a character Vision missed or made up does not move the words after it more
        // than itself.
        for n in words.indices.dropFirst() { out += space(max(runs[n].from - runs[n - 1].to, 1)) + words[n] }
        return out
    }
    var out = space(cells[0] - left) + pieces[0].text
    for (a, b) in zip(pieces, pieces.dropFirst()) { out += space(max(Int((at(b.box.minX) - at(a.box.maxX)).rounded()), 1)) + b.text }
    return out
}

/// The grid all rows stand on: the width of a cell and where one begins. Every width near `about` is tried at every
/// place; the best has the most borders between two cells free of ink. Nil when even the best has too few.
private func grid(_ rows: [(ink: [Bool], from: Int, to: Int)], about: CGFloat) -> (cell: CGFloat, origin: CGFloat)? {
    // How much ink stands left of every pixel column, so that a cell is asked in one step.
    let sums = rows.map { r in r.ink.reduce(into: [0]) { $0.append($0.last! + ($1 ? 1 : 0)) } }
    // Two counts. `pairs`: borders between two cells that both hold a character. Only they say anything of the font: one in a
    // gap is free in any, and a window's labels and values, a menu or a table of contents passed for code by their gaps
    // (2026-12-24). `all`: those in the gaps too, for two or three short lines, which have too few pairs to tell by.
    typealias Count = (share: CGFloat, of: Int)
    func free(_ cell: CGFloat, _ origin: CGFloat) -> (pairs: Count, all: Count) {
        var pairs = (free: 0, of: 0), all = (free: 0, of: 0)
        for (r, sum) in zip(rows, sums) {
            func held(_ from: CGFloat) -> Bool {
                let a = min(max(Int(from + cell * 0.15), 0), r.ink.count), b = min(max(Int(from + cell * 0.85) + 1, a), r.ink.count)
                return sum[b] > sum[a]
            }
            var k = ((CGFloat(r.from) + cell * 0.3 - origin) / cell).rounded(.up)
            while true {
                let x = Int((origin + k * cell).rounded())
                if CGFloat(x) > CGFloat(r.to) - cell * 0.3 || x >= r.ink.count { break }
                if x >= 0 {
                    let clear = r.ink[x] ? 0 : 1
                    all.of += 1; all.free += clear
                    if held(origin + (k - 1) * cell), held(origin + k * cell) { pairs.of += 1; pairs.free += clear }
                }
                k += 1
            }
        }
        func count(_ c: (free: Int, of: Int)) -> Count { (c.of == 0 ? 0 : CGFloat(c.free) / CGFloat(c.of), c.of) }
        return (count(pairs), count(all))
    }
    func best(_ count: (CGFloat, CGFloat) -> Count, least: CGFloat) -> (cell: CGFloat, origin: CGFloat)? {
        var best: (share: CGFloat, cell: CGFloat, origin: CGFloat) = (0, about, 0)
        func look(_ cells: StrideThrough<CGFloat>, _ origins: (CGFloat) -> StrideTo<CGFloat>) {
            for c in cells {
                for o in origins(c) {
                    let f = count(c, o)
                    if f.of >= 20, f.share > best.share { best = (f.share, c, o) }
                }
            }
        }
        look(stride(from: about * 0.9, through: about * 1.07, by: 0.04)) { stride(from: 0, to: $0, by: 1) }
        guard best.share >= least else { return nil }
        let (c, o) = (best.cell, best.origin)
        look(stride(from: c - 0.04, through: c + 0.04, by: 0.01)) { _ in stride(from: o - 1, to: o + 1.1, by: 0.25) }
        // Many places can be equally free: the middle of them, so that a cell's own characters stand in its middle.
        let as1 = stride(from: best.origin - best.cell / 3, through: best.origin + best.cell / 3, by: 0.25).filter { count(best.cell, $0).share >= best.share - 0.001 }
        return (best.cell, as1.isEmpty ? best.origin : as1.reduce(0, +) / CGFloat(as1.count))
    }
    if free(about, 0).pairs.of >= 40 { return best({ free($0, $1).pairs }, least: 0.5) }
    guard let few = best({ free($0, $1).all }, least: 0.7), free(few.cell, few.origin).pairs.share >= 0.6 else { return nil }
    return few
}
