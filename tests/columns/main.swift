// The decision of columns.swift, without Vision:  swiftc -o /tmp/col columns.swift tests/columns/main.swift && /tmp/col
// Text is laid out here on a grid (a font of one width) or by letters of different widths, with boxes a little off.
import Foundation

var failed = 0
func check(_ got: String?, _ want: String?, _ what: String) {
    print(got == want ? "PASS" : "FAIL", what)
    if got != want { failed += 1; print("  got:\n\(got ?? "nil")\n  want:\n\(want ?? "nil")") }
}
var seed: UInt64 = 11
func jitter(_ by: CGFloat) -> CGFloat { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return (CGFloat(seed >> 40) / CGFloat(1 << 24) * 2 - 1) * by }
/// Room beside the ink in a cell one character wide.
func bearing(_ c: Character) -> CGFloat { "il.,:;'|!()[]1".contains(c) ? 0.3 : "mwMW@_#".contains(c) ? 0.02 : 0.09 }

/// `split`: a gap that wide or wider ends one of Vision's lines and begins another.
func mono(_ text: String, m: CGFloat = 15.6, noise: CGFloat = 1.5, split: Int = 4) -> [[PlacedWord]] {
    var out: [[PlacedWord]] = []
    for (row, line) in text.components(separatedBy: "\n").enumerated() {
        var piece: [PlacedWord] = [], end = -100
        let c = Array(line); var i = 0
        while i < c.count {
            if c[i] == " " { i += 1; continue }
            let from = i; while i < c.count, c[i] != " " { i += 1 }
            if from - end >= split, !piece.isEmpty { out.append(piece); piece = [] }
            let x = (CGFloat(from) + bearing(c[from])) * m, w = (CGFloat(i - from) - bearing(c[from]) - bearing(c[i - 1])) * m
            piece.append(PlacedWord(text: String(c[from..<i]), box: CGRect(x: 50 + x + jitter(noise), y: 20 + CGFloat(row) * 36 + jitter(1.5), width: w + jitter(noise), height: 26 + jitter(2))))
            end = i
        }
        if !piece.isEmpty { out.append(piece) }
    }
    return out
}
func width(_ c: Character) -> CGFloat { "iljtfr.,:;'! I|-()".contains(c) ? 7 : "mwMWшщжюыф".contains(c) ? 21 : c.isUppercase ? 18 : 14 }
func plain(_ text: String) -> [[PlacedWord]] {
    text.components(separatedBy: "\n").enumerated().map { row, line in
        var x: CGFloat = 50
        return line.components(separatedBy: " ").compactMap { w in
            let wide = w.map(width).reduce(0, +); defer { x += wide + 7 }
            return w.isEmpty ? nil : PlacedWord(text: w, box: CGRect(x: x + jitter(1.5), y: 20 + CGFloat(row) * 36, width: wide + jitter(1.5), height: 26))
        }
    }
}

let python = """
def total(items, currency="EUR"):
    count = 0
    for item in items:
        if item.price is None:
            continue
        count += item.price * item.amount

    return round(count, 2), currency
"""
let swift = """
func fits(_ word: String, in image: CGImage) -> Bool {
    guard let box = word.box else { return false }
    let width = box.width * CGFloat(image.width)
    return count * height * 1.5 >= width   // Ещё вчера
}
"""
let ls = """
total 48
-rw-r--r--   1 anna  staff   6775 Dec 22 10:41 cli.swift
-rw-r--r--   1 anna  staff  35930 Dec 22 10:41 main.swift
drwxr-xr-x  14 anna  staff    448 Dec  9 08:02 docs
-rwxr-xr-x   1 anna  staff   1401 Nov 24 17:30 test
"""
let yaml = """
services:
  database:
    image: postgres:17
    environment:
      - POSTGRES_USER=anna
      - POSTGRES_DB=garden
  frontend:
    build: ./frontend
    depends_on: [database, cache]
    ports: [ "8080:80", "8443:443" ]
"""
for (name, text) in [("Python", python), ("Swift", swift), ("ls -l", ls), ("YAML", yaml)] {
    for m in [CGFloat(7.2), 11, 15.6, 19.3] { check(inColumns(mono(text, m: m, noise: m * 0.1)), text, "\(name), characters \(m) px wide") }
}
// The selection may start anywhere, and all of it may be indented: the leftmost line is the edge.
let inner = python.components(separatedBy: "\n")[2...5].joined(separator: "\n")
// Four lines are now and then too little to be sure of the grid: then nil, as before, but never wrong columns.
var unsure = 0, off = 0
let want = inner.components(separatedBy: "\n").map { String($0.dropFirst(4)) }.joined(separator: "\n")
for _ in 0..<500 { if let got = inColumns(mono(inner)) { if got != want { off += 1 } } else { unsure += 1 } }
print("     four lines of Python: unsure \(unsure) times of 500, wrong \(off)")
check(unsure <= 75 && off <= 5 ? "good" : "bad", "good", "a part of it, indented as a whole")
let prose = "The quick brown fox jumps over the lazy dog while a small\ncommittee of owls takes notes, disagrees about the method\nand finally asks the fox to do it again, more slowly this\ntime. Nobody had expected that, least of all the dog, who\nwas asleep through most of the afternoon and said so."
let list = "Settings     General     Privacy\nNotifications   Sounds    Focus\nAppearance    Desktop and Dock\nDisplays    Wallpaper   Battery"
var wrong = 0
for _ in 0..<300 { if inColumns(plain(prose)) != nil { wrong += 1 }; if inColumns(plain(list)) != nil { wrong += 1 } }
check("\(wrong)", "0", "an ordinary font, 600 pictures: none taken for a grid")
// Random words in an ordinary font, many pictures: a grid can appear by chance, but it must not change the text.
let pool = prose.components(separatedBy: CharacterSet(charactersIn: " \n"))
var chance = 0, harmed = 0
for _ in 0..<4000 {
    let text = (0..<4).map { _ in (0..<6).map { _ in pool[Int(abs(jitter(1)) * CGFloat(pool.count - 1))] }.joined(separator: " ") }.joined(separator: "\n")
    if let got = inColumns(plain(text)) { chance += 1; if got != text { harmed += 1 } }
}
print("     taken for a grid \(chance) times of 4000, changed by it \(harmed) times")
check(harmed <= 8 ? "rare" : "\(harmed)", "rare", "random lines in an ordinary font are not changed")
check(inColumns(mono("今日は天気が とても良い\n公園を散歩 しました")), nil, "Japanese is left as it was")
check(inColumns(mono("ls -la")), nil, "too little to tell")
check(inColumns([]), nil, "nothing")
print(failed == 0 ? "Done" : "\(failed) failed"); exit(failed == 0 ? 0 : 1)
