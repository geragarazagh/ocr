// Code and terminal text keep their columns: the indentation, the spaces inside an aligned table, the blank lines.
// Vision gives words without the empty space around them, so Python comes out flat and `ls -l` in a heap. In a font whose
// characters are all one width the space can be counted, because every word stands a whole number of characters from the
// left edge. That is also how such a font is known here: nothing asks what the text is, only whether it fits the grid.
// Text in any other font doesn't, and is copied as before.

import Foundation

/// A word and its place in the picture, in pixels from the top left.
struct PlacedWord {
    var text: String
    var box: CGRect
}

/// The text with its columns, or nil when the picture isn't set in a font of one width (or too little of it to tell).
/// `lines` are Vision's: a row with a wide gap in it comes as several.
func inColumns(_ lines: [[PlacedWord]]) -> String? {
    let pieces = lines.filter { !$0.isEmpty }, words = pieces.flatMap { $0 }
    // Chinese, Japanese and Korean characters take two columns and Arabic or Thai none that can be counted.
    guard !words.contains(where: { $0.box.width <= 0 || $0.text.unicodeScalars.contains { $0.properties.isAlphabetic && $0.value >= 0x530 && !(0x1E00...0x1FFF).contains($0.value) } }) else { return nil }
    guard let m = characterWidth(pieces) else { return nil }

    // A word's middle and not its left edge: a thin letter stands in the middle of its cell, with room on either side.
    func start(_ w: PlacedWord) -> CGFloat { w.box.midX / m - CGFloat(w.text.count) / 2 }
    let heights = pieces.map { $0.map(\.box.height).max()! }.sorted(), high = heights[heights.count / 2]
    func middle(_ p: [PlacedWord]) -> CGFloat { p.map(\.box.midY).reduce(0, +) / CGFloat(p.count) }

    var rows: [(y: CGFloat, words: [PlacedWord])] = []
    for p in pieces.sorted(by: { middle($0) < middle($1) }) {
        if let last = rows.last, middle(p) - last.y < high * 0.5 { rows[rows.count - 1].words += p } else { rows.append((middle(p), p)) }
    }
    guard rows.count > 1 else { return nil }
    for n in rows.indices { rows[n].words.sort { $0.box.minX < $1.box.minX } }
    let starts: [CGFloat] = rows.map { start($0.words[0]) }, least = starts.min()!
    let edge = starts.filter { $0 < least + 0.4 }, left = edge.reduce(0, +) / CGFloat(edge.count)
    let steps: [CGFloat] = rows.indices.dropFirst().map { rows[$0].y - rows[$0 - 1].y }.sorted()
    let step = steps[steps.count / 4]   // blank lines only make a step larger

    let ink = rows.map { $0.words[0].box.minX }.min()!

    var out = ""
    for (n, row) in rows.enumerated() {
        if n > 0 {
            let down = ((row.y - rows[n - 1].y) / step).rounded()
            out += String(repeating: "\n", count: Int(min(max(down, 1), 4)))
        }
        // A line whose ink begins where the leftmost one does isn't indented, whatever its first word's length says.
        let indent = row.words[0].box.minX - ink < m * 0.6 ? 0 : (starts[n] - left).rounded()
        out += String(repeating: " ", count: Int(max(indent, 0))) + row.words[0].text
        for (before, w) in zip(row.words, row.words.dropFirst()) {
            // One space is what stands between words; more only where the gap is clearly wider, since a character Vision
            // missed or made up moves a word by half a column.
            let gap = start(w) - start(before) - CGFloat(before.text.count)
            out += String(repeating: " ", count: gap < 1.6 ? 1 : Int(gap.rounded())) + w.text
        }
    }
    return out
}

/// The width of one character if all have the same, else nil. Two things must hold: words are as wide as they are long,
/// and words far along a line stand on the grid that its first word begins.
private func characterWidth(_ pieces: [[PlacedWord]]) -> CGFloat? {
    // The ink stops short of the cell at both ends, by about a sixth of a character together.
    let long: [PlacedWord] = pieces.joined().filter { $0.text.count >= 5 }
    let sizes: [CGFloat] = long.map { (w: PlacedWord) -> CGFloat in w.box.width / (CGFloat(w.text.count) - 0.16) }.sorted()
    guard sizes.count >= 4 else { return nil }
    let middle = sizes[sizes.count / 2]
    let alike = sizes.filter { (s: CGFloat) -> Bool in abs(s - middle) <= middle * 0.08 }.count
    guard alike * 100 >= sizes.count * 80 else { return nil }

    // How far each word's middle is from its line's first, in pixels, and how much of that is the words' own half lengths.
    var far: [(px: CGFloat, half: CGFloat)] = []
    for p in pieces {
        for w in p.dropFirst() where w.box.midX - p[0].box.midX > middle * 8 {
            far.append((w.box.midX - p[0].box.midX, CGFloat(w.text.count - p[0].text.count) / 2))
        }
    }
    guard far.count >= 5 else { return nil }
    var best: (off: CGFloat, on: Int, m: CGFloat) = (.infinity, 0, middle)
    for n in -20...20 {
        let m = middle * (1 + CGFloat(n) * 0.002)
        var sum: CGFloat = 0, on = 0
        for f in far {
            let c = f.px / m - f.half, off = abs(c - c.rounded())
            sum += off
            if off <= 0.3 { on += 1 }
        }
        if on > best.on || on == best.on && sum < best.off { best = (sum, on, m) }
    }
    guard best.on * 100 >= far.count * 85 else { return nil }
    // The steps above are coarse: the width that puts all the words nearest to their columns, the far ones telling most.
    var above: CGFloat = 0, below: CGFloat = 0
    for f in far {
        let c = f.px / best.m - f.half
        guard abs(c - c.rounded()) <= 0.3 else { continue }
        let k = c.rounded() + f.half
        above += f.px * k; below += k * k
    }
    guard below > 0 else { return nil }
    let m = above / below
    // A few words can stand on some grid by chance; then their own widths, measured by it, are off by more than the ink's
    // half a character.
    let whole = long.filter { (w: PlacedWord) -> Bool in abs(w.box.width / m - (CGFloat(w.text.count) - 0.2)) <= 0.5 }.count
    return whole * 100 >= long.count * 90 ? m : nil
}
