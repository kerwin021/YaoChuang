import AppKit

typealias Point = NSPoint
func ink(_ hex: Int, _ alpha: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat(hex >> 16) / 255, green: CGFloat((hex >> 8) & 255) / 255,
            blue: CGFloat(hex & 255) / 255, alpha: alpha)
}
func box(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ r: CGFloat) -> NSBezierPath {
    NSBezierPath(roundedRect: NSRect(x: x, y: y, width: w, height: h), xRadius: r, yRadius: r)
}
func paint(_ path: NSBezierPath, _ colors: [Int], _ angle: CGFloat = 90) {
    NSGradient(colors: colors.map { ink($0) })!.draw(in: path, angle: angle)
}
func layer(_ draw: () -> Void) {
    NSGraphicsContext.saveGraphicsState()
    draw()
    NSGraphicsContext.restoreGraphicsState()
}
func shade(_ blur: CGFloat, _ offset: CGFloat, _ alpha: CGFloat, _ draw: () -> Void) {
    layer {
        let shadow = NSShadow()
        shadow.shadowColor = ink(0x072556, alpha)
        shadow.shadowBlurRadius = blur
        shadow.shadowOffset = NSSize(width: 0, height: -offset)
        shadow.set()
        draw()
    }
}
func wallpaper(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, warm: Bool) {
    layer {
        let context = NSGraphicsContext.current!.cgContext
        context.translateBy(x: x, y: y)
        context.scaleBy(x: w / 160, y: h / 100)
        let screen = box(0, 0, 160, 100, 5)
        screen.addClip()
        paint(screen, warm ? [0x6275ed,0xf59ba8,0xffcf92,0xffe1b3] : [0x2879ef,0x5ebeff,0xbeebff,0xc4efff], 70)
        if warm {
            ink(0xfff3c9).setFill()
            NSBezierPath(ovalIn: NSRect(x: 89, y: 22, width: 25, height: 25)).fill()
        }
        func hill(_ colors: [Int], _ y: CGFloat, _ numbers: [CGFloat], _ angle: CGFloat) {
            let path = NSBezierPath()
            path.move(to: Point(x: 0, y: y))
            for i in stride(from: 0, to: numbers.count, by: 6) {
                path.curve(to: Point(x: numbers[i+4], y: numbers[i+5]),
                           controlPoint1: Point(x: numbers[i], y: numbers[i+1]),
                           controlPoint2: Point(x: numbers[i+2], y: numbers[i+3]))
            }
            path.line(to: Point(x: 160, y: 100))
            path.line(to: Point(x: 0, y: 100))
            path.close()
            paint(path, colors, angle)
        }
        if warm {
            hill([0xf48185,0xa460b9], 52, [30,57,46,29,68,40,89,51,126,39,160,27], 15)
            hill([0x9354c9,0x643db9], 39, [55,40,72,85,117,58,133,50,138,47,160,46], 60)
            hill([0x584bcc,0x242e98], 88, [56,60,94,85,128,67,142,58,150,59,160,56], 0)
        } else {
            hill([0x47c7ed,0x0087c9], 29, [42,31,57,71,104,62,123,58,143,57,160,58], 50)
            hill([0x6880ff,0x2457e7,0x062bd5], 78, [80,79,101,15,160,21], 120)
            hill([0x215aea,0x101e9a], 55, [63,56,96,104,160,69], 25)
            hill([0x063ccd,0x179cff], 103, [99,103,119,49,160,45], 305)
        }
    }
}

func computers() {
    let metal = [0x8995a8,0xe3e9ef,0xf9fafb,0xb8c4d4,0x78879b]
    paint(box(114, 92, 27, 22, 1), [0x768194,0xedf1f3,0x9faabb])
    paint(box(104, 112, 47, 3, 1.5), metal, 0)
    let frame = box(53, 6, 149, 96, 7)
    shade(16, 6, 0.22) { paint(frame, metal, 125) }
    ink(0x182135).setFill()
    box(54, 7, 147, 94, 6.5).fill()
    wallpaper(57, 10, 141, 88, warm: true)
    let laptop = box(21, 49, 106, 69, 5)
    shade(14, 5, 0.32) { paint(laptop, metal, 60) }
    ink(0x111827).setFill()
    box(22, 50, 104, 68, 4.5).fill()
    wallpaper(24, 52, 100, 63, warm: false)
    box(67, 51, 14, 3.5, 1.2).fill()
    let base = box(11, 117, 126, 5, 2.5)
    shade(8, 3, 0.38) { paint(base, [0xf1f4fb,0xb9c2d1,0x657084]) }
    ink(0x8894a5).setFill()
    box(63, 117, 22, 1.8, 0.9).fill()
}
func png(_ path: String, _ w: Int, _ h: Int, _ factor: CGFloat, _ draw: () -> Void) throws {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h, bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
        bytesPerRow: 0, bitsPerPixel: 0)!
    let context = NSGraphicsContext(bitmapImageRep: rep)!
    layer {
        NSGraphicsContext.current = context
        context.cgContext.translateBy(x: 0, y: CGFloat(h))
        context.cgContext.scaleBy(x: factor, y: -factor)
        draw()
    }
    try rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
}
try png("Resources/Desktops.png", 864, 528, 4) { computers() }
for n in [16,32,128,256,512] {
    for scale in [1,2] {
        let size = n * scale
        let path = ".build/AppIcon.iconset/icon_\(n)x\(n)" + (scale == 2 ? "@2x" : "") + ".png"
        try png(path, size, size, CGFloat(size)/256) {
            let tile = box(23,22,210,210,48)
            shade(10,4,0.25) { paint(tile, [0xeef8ff,0xaccfff,0x558aff], 63) }
            let c = NSGraphicsContext.current!.cgContext
            c.translateBy(x: 22, y: 61)
            c.scaleBy(x: 0.98, y: 0.98)
            computers()
        }
    }
}
