// The decision of paragraphs.swift, without Vision:  swiftc -o /tmp/par paragraphs.swift tests/paragraphs/main.swift && /tmp/par
// Text is laid out here as a page does it, with letters of different widths and boxes a little off, as Vision's are.
import Foundation

var failed = 0
func check(_ got: String, _ want: String, _ what: String) {
    print(got == want ? "PASS" : "FAIL", what)
    if got != want { failed += 1; print("  got:  \(got.debugDescription)\n  want: \(want.debugDescription)") }
}
func width(_ c: Character) -> CGFloat {
    if c.unicodeScalars.first!.value > 0x2E80 { return 20 }
    if "iljtfr.,:;'! I|-".contains(c) { return 5.5 }
    if "mwMWшщжюыф".contains(c) { return 16 }
    return c.isUppercase ? 13.5 : 10.5
}
func width(_ s: String) -> CGFloat { s.map(width).reduce(0, +) }
var seed: UInt64 = 7
func jitter(_ by: CGFloat) -> CGFloat { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return (CGFloat(seed >> 40) / CGFloat(1 << 24) * 2 - 1) * by }

/// Paragraphs wrapped at `column`; `indent` for first lines, `gap` between paragraphs, `hang` for the lines of an item.
func page(_ paragraphs: [String], column: CGFloat, x: CGFloat = 40, indent: CGFloat = 0, gap: CGFloat = 0, hang: CGFloat = 0, rtl: Bool = false) -> [PlacedLine] {
    var out: [PlacedLine] = [], y: CGFloat = 30
    func put(_ s: String, _ at: CGFloat) {
        let w = width(s), left = rtl ? x + column - at - w : x + at
        out.append(PlacedLine(text: s, box: CGRect(x: left + jitter(2), y: y + jitter(1.5), width: w + jitter(2), height: 22 + jitter(2))))
        y += 28
    }
    for p in paragraphs {
        var line = "", at = indent
        let spaceless = !p.contains(" ")
        for w in spaceless ? p.map(String.init) : p.split(separator: " ").map(String.init) {
            let more = line.isEmpty || spaceless ? line + w : line + " " + w
            if at + width(more) > column, !line.isEmpty { put(line, at); line = w; at = hang } else { line = more }
        }
        put(line, at); y += gap
    }
    return out
}
/// Lines ended by hand; spaces at the start only move the line, as in a picture.
func lines(_ s: [String]) -> [PlacedLine] {
    s.enumerated().map { n, l in
        let text = String(l.drop { $0 == " " }), at = CGFloat(l.count - text.count) * 12
        return PlacedLine(text: text, box: CGRect(x: 40 + at + jitter(2), y: 30 + CGFloat(n) * 28 + jitter(1.5), width: width(text) + jitter(2), height: 22 + jitter(2)))
    }
}
func same(_ s: [String], _ what: String) { check(paragraphs(lines(s)), s.map { String($0.drop { $0 == " " }) }.joined(separator: "\n"), what) }

let en = "The quick brown fox jumps over the lazy dog while a small committee of owls takes notes, disagrees about the method and finally asks the fox to do it again, more slowly this time. Nobody had expected that, least of all the dog."
let en2 = "Later that evening the committee published its findings. They were short, and they were wrong in every detail that mattered to anyone present."
let ru = "Ещё вчера съёмка шла по плану, жёлтый свет ложился на стены ровно так, как было задумано, и никто не думал, что утром придётся всё начинать сначала. Оператор молчал, режиссёр тоже молчал, хотя и по другой причине."
let ja = "今日は天気がとても良いので公園を散歩しました。桜はまだ咲いていませんが、もうすぐ春が来ると思うと少し嬉しくなります。帰りに古い本屋へ寄りました。"
let ar = "الطقس جميل جدا اليوم لذلك ذهبنا إلى الحديقة مع الأصدقاء وجلسنا تحت الشجرة الكبيرة وتحدثنا طويلا عن السفر والكتب والموسيقى حتى غابت الشمس"

for column in stride(from: CGFloat(330), through: 900, by: 95) {
    check(paragraphs(page([en], column: column)), en, "English, a column of \(Int(column))")
    check(paragraphs(page([ru], column: column)), ru, "Russian, a column of \(Int(column))")
    check(paragraphs(page([en, en2], column: column, gap: 14)), en + "\n" + en2, "two paragraphs, a gap between, \(Int(column))")
    check(paragraphs(page([en, en2, en], column: column, indent: 30)), [en, en2, en].joined(separator: "\n"), "three paragraphs, indented first lines, \(Int(column))")
    check(paragraphs(page([ja], column: column)), ja, "Japanese, no spaces, \(Int(column))")
    check(paragraphs(page([ar], column: column, rtl: true)), ar, "Arabic, right to left, \(Int(column))")
}
check(paragraphs(page(["• " + en, "• " + en2], column: 500, hang: 22)), "• " + en + "\n• " + en2, "items of a list, their lines hanging")
let two = page([en], column: 420) + page([ru], column: 420, x: 520)
check(paragraphs(two), en + "\n" + ru, "two columns side by side")
same(["Milk", "Bread and butter", "Six eggs, the large ones", "Coffee"], "a shopping list")
same(["open the settings of the printer", "print a test page on both sides", "check the colours", "throw the page away"], "a list in lower case")
same(["The woods are quiet, and the road is white,", "The lamps are burning low along the shore,", "And someone I had hoped to see tonight", "Has gone and will not come here any more."], "a poem")
same(["func fits(_ word: String, in image: CGImage) -> Bool {", "    let width = box.width * CGFloat(image.width)", "    return count * height * 1.5 >= width", "}"], "code")
same(["authentication-service-config.yaml", "authentication-service.yaml", "billing-service-config.yaml"], "file names")
same(["Anna Petrenko", "12 Shevchenko Street, apartment 4", "79000 Lviv", "Ukraine"], "an address")
same(["def total(items):", "    count = 0", "    for item in items:", "        count += item.price", "    return count"], "Python")
same(["Dear Anna,", "thank you for the letter, I read it twice and then once more to my mother.", "See you on Friday,", "Herman"], "a short letter")
same(["Show all windows of the current application", "Hide the Dock while working", "Ask before closing changed documents"], "a page of settings")
same(["$ git status --short --branch and more", "$ git log --oneline --graph and more"], "a terminal")
same(["error: could not find the file named config in the folder", "error: no such module", "error: build stopped after two errors", "error: exit"], "a log")
same(["Run this in Terminal:", "brew install geragarazagh/tap/ocr"], "the two lines of ./test")
func box(_ s: String, _ y: CGFloat, _ w: CGFloat) -> PlacedLine { PlacedLine(text: s, box: CGRect(x: 40, y: y, width: w, height: 22)) }
check(paragraphs([box("a long line of ordinary text with a recog-", 0, 400), box("nition in it and with something well-", 28, 398), box("known at the end, and кто-", 56, 396), box("то ещё", 84, 60)]),
      "a long line of ordinary text with a recognition in it and with something well-known at the end, and кто-то ещё", "hyphens: the page's go, the word's own stay")
check(paragraphs([]), "", "nothing"); check(paragraphs([box("One line", 0, 90)]), "One line", "one line")
print(failed == 0 ? "Done" : "\(failed) failed"); exit(failed == 0 ? 0 : 1)
