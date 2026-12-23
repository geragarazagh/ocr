// Pictures for ./test: pictures <dir> writes mixed.png (text beside a QR at 2 % contrast, 250 on 255, which Vision
// still decodes), faint.png (that QR alone) and solid.png (a black QR alone). Payload and text are in ./test.
import AppKit
import CoreImage

let dir = URL(fileURLWithPath: CommandLine.arguments[1])
let payload = "https://example.com/not-what-was-selected"
let gen = CIFilter(name: "CIQRCodeGenerator")!
gen.setValue(Data(payload.utf8), forKey: "inputMessage")
let qrImage = gen.outputImage!.transformed(by: CGAffineTransform(scaleX: 12, y: 12))
let ctx = CIContext()

func draw(text: String?, qrShade: CGFloat, to name: String) {
    let size = CGSize(width: 1400, height: 520)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSColor.white.setFill(); NSRect(origin: .zero, size: size).fill()
    if let text {
        NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 40), .foregroundColor: NSColor.black])
            .draw(in: NSRect(x: 40, y: 40, width: 900, height: 440))
    }
    // The QR's dark modules in a near-white grey, its light ones in white.
    let tinted = qrImage.applyingFilter("CIFalseColor", parameters: [
        "inputColor0": CIColor(red: qrShade, green: qrShade, blue: qrShade), "inputColor1": CIColor.white])
    let cg = ctx.createCGImage(tinted, from: tinted.extent)!
    NSGraphicsContext.current!.cgContext.draw(cg, in: CGRect(x: 980, y: 60, width: tinted.extent.width, height: tinted.extent.height))
    NSGraphicsContext.restoreGraphicsState()
    try! rep.representation(using: .png, properties: [:])!.write(to: dir.appendingPathComponent(name))
}

draw(text: "Run this in Terminal:\nbrew install geragarazagh/tap/ocr", qrShade: 250 / 255, to: "mixed.png")
draw(text: nil, qrShade: 250 / 255, to: "faint.png")
draw(text: nil, qrShade: 0, to: "solid.png")

// upright.jpg: a page as a phone keeps it, lying on its side with a note to turn it. pages.tiff: a scan of two pages.
func page(_ text: String) -> CGImage {
    let c = CGContext(data: nil, width: 1200, height: 400, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    c.setFillColor(.white); c.fill(CGRect(x: 0, y: 0, width: 1200, height: 400))
    NSGraphicsContext.current = NSGraphicsContext(cgContext: c, flipped: false)
    NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 60), .foregroundColor: NSColor.black]).draw(at: NSPoint(x: 60, y: 150))
    return c.makeImage()!
}
func write(_ name: String, _ type: String, _ images: [CGImage], _ note: [CFString: Any] = [:]) {
    let d = CGImageDestinationCreateWithURL(dir.appendingPathComponent(name) as CFURL, type as CFString, images.count, nil)!
    images.forEach { CGImageDestinationAddImage(d, $0, note as CFDictionary) }
    CGImageDestinationFinalize(d)
}
let side = CGContext(data: nil, width: 400, height: 1200, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
side.translateBy(x: 400, y: 0); side.rotate(by: .pi / 2)
side.draw(page("An upright photo"), in: CGRect(x: 0, y: 0, width: 1200, height: 400))
write("upright.jpg", "public.jpeg", [side.makeImage()!], [kCGImagePropertyOrientation: 6])
write("pages.tiff", "public.tiff", [page("Page one"), page("Page two")])

// code.png and table.png: a font of one width, whose columns must come back; prose.png: a wrapped paragraph.
func typed(_ name: String, _ text: String, _ font: NSFont, width: CGFloat = 1600) {
    let a = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: NSColor.black])
    let r = a.boundingRect(with: NSSize(width: width, height: 4000), options: .usesLineFragmentOrigin)
    let c = CGContext(data: nil, width: Int(width) + 80, height: Int(r.height) + 80, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    c.setFillColor(.white); c.fill(CGRect(x: 0, y: 0, width: c.width, height: c.height))
    NSGraphicsContext.current = NSGraphicsContext(cgContext: c, flipped: false)
    a.draw(with: CGRect(x: 40, y: 40, width: width, height: r.height), options: .usesLineFragmentOrigin)
    write(name, "public.png", [c.makeImage()!])
}
let menlo = NSFont(name: "Menlo", size: 26)!
typed("code.png", "def total(items):\n    count = 0\n    for item in items:\n        if item.price is None:\n            continue\n        count += item.price\n\n    return count", menlo)
typed("table.png", "NAME          READY   STATUS    AGE\nweb-front     1/1     Running   12d\nworker-mail   0/1     Pending   3m", menlo)
typed("prose.png", "The owls take notes, disagree about the method and finally ask the fox to do it all over again, more slowly this time.", NSFont.systemFont(ofSize: 30), width: 700)
