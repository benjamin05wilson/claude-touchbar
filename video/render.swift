// Renders the promo video from Touch Bar frames recorded during `--demo-tour`.
//   swiftc -O video/render.swift -o build/render && build/render <frames dir> <out.mp4>
// Frames are PNGs named by seconds into the tour plus one (e.g. 0012.345.png = 11.345s).
import AppKit
import AVFoundation

let W = 1920, H = 1080, FPS = 30
let intro = 2.6, tourLength = 33.8, outro = 4.5
let total = intro + tourLength + outro

// MARK: Input frames

let dir = CommandLine.arguments[1]
let outURL = URL(fileURLWithPath: CommandLine.arguments[2])
let frames: [(t: Double, img: CGImage)] = try! FileManager.default.contentsOfDirectory(atPath: dir)
    .filter { $0.hasSuffix(".png") }
    .compactMap { name in
        guard let t = Double(name.dropLast(4)),
              let img = NSImage(contentsOfFile: dir + "/" + name)?.cgImage(forProposedRect: nil, context: nil, hints: nil)
        else { return nil }
        return (t - 1, img)
    }
    .sorted { $0.t < $1.t }
let srcW = CGFloat(frames[0].img.width), srcH = CGFloat(frames[0].img.height)

func frame(at t: Double) -> CGImage {
    var best = frames[0].img
    for f in frames where f.t <= t { best = f.img }
    return best
}

// MARK: Story

struct Scene { let start: Double; let title: String; let sub: String }
let scenes = [
    Scene(start: 0, title: "See what Claude is doing", sub: "Live tool, timer, lines changed, cost, and its latest words scrolling by"),
    Scene(start: 9, title: "Approve from any app", sub: "Another session needs permission? Tap Allow without switching windows"),
    Scene(start: 13.6, title: "Answer Claude's questions", sub: "Every option becomes a button"),
    Scene(start: 18.3, title: "Every session at a glance", sub: "Each one gets its own mascot. Tap to jump there"),
    Scene(start: 22.4, title: "Switch model and effort", sub: "Every model, one tap away"),
    Scene(start: 29, title: "Know when it's done", sub: "Mascot celebrates, PR checks go green"),
]

// Camera: (time, centre x in source px, source width shown).
let camera: [(Double, CGFloat, CGFloat)] = [
    (0, 740, 900), (8.6, 740, 900), (9.2, 900, 1560), (13.0, 900, 1560), (13.5, 740, 900),
    (13.9, 720, 1300), (17.9, 720, 1300), (18.3, 1100, 1300), (19.2, 1000, 2008), (22.2, 1000, 2008),
    (22.5, 1600, 900), (23.2, 800, 1560), (26.3, 800, 1560), (26.8, 900, 1640), (28.8, 900, 1640),
    (29.3, 740, 900), (40, 740, 900),
]

// Taps: (time, x in source px).
let taps: [(Double, CGFloat)] = [(12.45, 1140), (17.45, 985), (18.75, 1232), (22.65, 1955), (26.05, 790), (28.3, 1055)]

func ease(_ x: Double) -> Double { x < 0.5 ? 4 * x * x * x : 1 - pow(-2 * x + 2, 3) / 2 }

func cameraAt(_ t: Double) -> (CGFloat, CGFloat) {
    for i in 0..<(camera.count - 1) {
        let (t0, x0, w0) = camera[i], (t1, x1, w1) = camera[i + 1]
        if t >= t0 && t <= t1 {
            let k = CGFloat(ease((t - t0) / max(t1 - t0, 0.001)))
            return (x0 + (x1 - x0) * k, w0 + (w1 - w0) * k)
        }
    }
    return (camera.last!.1, camera.last!.2)
}

// MARK: Drawing helpers (y-down coordinates)

func color(_ hex: UInt32, _ a: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: a)
}
let orange = color(0xD97757)

func text(_ s: String, size: CGFloat, weight: NSFont.Weight, color c: NSColor, centerX: CGFloat, y: CGFloat,
          mono: Bool = false, kern: CGFloat = 0) {
    let font = mono ? NSFont.monospacedSystemFont(ofSize: size, weight: weight) : NSFont.systemFont(ofSize: size, weight: weight)
    let a = NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: c, .kern: kern])
    a.draw(at: NSPoint(x: centerX - a.size().width / 2, y: y))
}

func drawImage(_ ctx: CGContext, _ img: CGImage, _ r: CGRect) {
    ctx.saveGState()
    ctx.translateBy(x: r.minX, y: r.maxY)
    ctx.scaleBy(x: 1, y: -1)
    ctx.interpolationQuality = .high
    ctx.draw(img, in: CGRect(x: 0, y: 0, width: r.width, height: r.height))
    ctx.restoreGState()
}

/// The pixel mascot, walking.
func mascot(_ ctx: CGContext, x: CGFloat, y: CGFloat, px: CGFloat, step: Bool, c: NSColor) {
    let body = ["000111111111111000", "000110111111011000", "011111111111111110", "000111111111111000"]
    let legs = step ? "000001010010100000" : "000010100000010100"
    let ph = px * 1.9
    ctx.setFillColor(c.cgColor)
    for (r, row) in (body + [legs]).enumerated() {
        for (i, ch) in row.enumerated() where ch == "1" {
            ctx.fill(CGRect(x: x + CGFloat(i) * px, y: y + CGFloat(r) * ph, width: px + 0.5, height: ph + 0.5))
        }
    }
}

// MARK: One frame

func render(_ ctx: CGContext, v: Double) {
    NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
    let full = CGRect(x: 0, y: 0, width: W, height: H)

    // Background: warm black with a glow behind the bar.
    ctx.setFillColor(color(0x0E0B0A).cgColor); ctx.fill(full)
    let glow = CGGradient(colorsSpace: nil, colors: [orange.withAlphaComponent(0.20).cgColor, orange.withAlphaComponent(0).cgColor] as CFArray,
                          locations: [0, 1])!
    ctx.drawRadialGradient(glow, startCenter: CGPoint(x: 960, y: 560), startRadius: 0,
                           endCenter: CGPoint(x: 960, y: 560), endRadius: 900, options: [])

    let tt = v - intro                        // time in the tour
    let tourAlpha = CGFloat(min(1, max(0, (v - intro + 0.6) / 0.6)) * min(1, max(0, (intro + tourLength + 0.4 - v) / 0.6)))
    let bar = frame(at: min(max(tt, 0), tourLength))

    // Laptop deck with the full Touch Bar.
    ctx.saveGState()
    ctx.setAlpha(max(tourAlpha, v > intro + tourLength ? 0.35 : tourAlpha))
    let deck = CGRect(x: 70, y: 770, width: 1780, height: 420)
    ctx.addPath(CGPath(roundedRect: deck, cornerWidth: 36, cornerHeight: 36, transform: nil))
    ctx.clip()
    let deckGrad = CGGradient(colorsSpace: nil, colors: [color(0x2C2B2E).cgColor, color(0x161518).cgColor] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(deckGrad, start: CGPoint(x: 0, y: 770), end: CGPoint(x: 0, y: 1080), options: [])
    ctx.resetClip()
    let miniScale: CGFloat = 0.80
    let mini = CGRect(x: 960 - srcW * miniScale / 2 + 40, y: 806, width: srcW * miniScale, height: srcH * miniScale)
    let escKey = CGRect(x: mini.minX - 92, y: mini.minY, width: 80, height: mini.height)
    ctx.setFillColor(NSColor.black.cgColor)
    ctx.addPath(CGPath(roundedRect: CGRect(x: escKey.minX - 10, y: mini.minY - 8, width: mini.maxX - escKey.minX + 20, height: mini.height + 16),
                       cornerWidth: 10, cornerHeight: 10, transform: nil))
    ctx.fillPath()
    text("esc", size: 15, weight: .medium, color: color(0xBBBBBB), centerX: escKey.midX, y: escKey.midY - 10)
    drawImage(ctx, bar, mini)
    // Keys under the bar, fading into the dark.
    let keyW: CGFloat = 104, gap: CGFloat = 14
    for row in 0..<3 {
        let y = 888 + CGFloat(row) * (keyW * 0.92 + gap)
        var x = deck.minX + 34 + CGFloat(row) * 26
        while x + keyW < deck.maxX - 30 {
            ctx.setFillColor(color(0x0B0B0C).cgColor)
            ctx.addPath(CGPath(roundedRect: CGRect(x: x, y: y, width: keyW, height: keyW * 0.92), cornerWidth: 10, cornerHeight: 10, transform: nil))
            ctx.fillPath()
            x += keyW + gap
        }
    }
    let fade = CGGradient(colorsSpace: nil, colors: [color(0x0E0B0A, 0).cgColor, color(0x0E0B0A).cgColor] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(fade, start: CGPoint(x: 0, y: 900), end: CGPoint(x: 0, y: 1080), options: [])

    // Where the camera is looking, outlined on the small bar.
    let (cx, cw) = cameraAt(max(tt, 0))
    if v < intro + tourLength {
        let hl = CGRect(x: mini.minX + (cx - cw / 2) * miniScale, y: mini.minY - 4, width: cw * miniScale, height: mini.height + 8)
        ctx.setStrokeColor(orange.withAlphaComponent(0.85).cgColor); ctx.setLineWidth(2)
        ctx.addPath(CGPath(roundedRect: hl, cornerWidth: 8, cornerHeight: 8, transform: nil)); ctx.strokePath()
    }
    ctx.restoreGState()

    // Zoomed view of the bar.
    if tourAlpha > 0 {
        ctx.saveGState()
        ctx.setAlpha(tourAlpha)
        let viewW: CGFloat = 1760
        let scale = viewW / cw
        let viewH = srcH * scale
        let view = CGRect(x: 80, y: 545 - viewH / 2, width: viewW, height: viewH)
        let panel = view.insetBy(dx: -22, dy: -22)
        ctx.setShadow(offset: CGSize(width: 0, height: 18), blur: 50, color: NSColor.black.withAlphaComponent(0.7).cgColor)
        ctx.setFillColor(NSColor.black.cgColor)
        ctx.addPath(CGPath(roundedRect: panel, cornerWidth: 22, cornerHeight: 22, transform: nil)); ctx.fillPath()
        ctx.setShadow(offset: .zero, blur: 0, color: nil)
        ctx.setStrokeColor(color(0xFFFFFF, 0.08).cgColor); ctx.setLineWidth(1.5)
        ctx.addPath(CGPath(roundedRect: panel, cornerWidth: 22, cornerHeight: 22, transform: nil)); ctx.strokePath()
        ctx.saveGState()
        ctx.clip(to: view)
        drawImage(ctx, bar, CGRect(x: view.minX - (cx - cw / 2) * scale, y: view.minY, width: srcW * scale, height: viewH))
        // Soft edges, so neighbouring buttons fade out instead of being cut.
        let edge = CGGradient(colorsSpace: nil, colors: [NSColor.black.cgColor, NSColor.black.withAlphaComponent(0).cgColor] as CFArray, locations: [0, 1])!
        ctx.drawLinearGradient(edge, start: CGPoint(x: view.minX, y: 0), end: CGPoint(x: view.minX + 70, y: 0), options: [])
        ctx.drawLinearGradient(edge, start: CGPoint(x: view.maxX, y: 0), end: CGPoint(x: view.maxX - 70, y: 0), options: [])
        ctx.restoreGState()

        // Tap ripples.
        for (t0, x) in taps where tt >= t0 && tt < t0 + 0.6 {
            let k = CGFloat((tt - t0) / 0.6)
            let p = CGPoint(x: view.minX + (x - (cx - cw / 2)) * scale, y: view.midY)
            let r = 18 + 50 * k
            ctx.setFillColor(NSColor.white.withAlphaComponent(0.35 * (1 - k)).cgColor)
            ctx.fillEllipse(in: CGRect(x: p.x - 20, y: p.y - 20, width: 40, height: 40))
            ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.8 * (1 - k)).cgColor); ctx.setLineWidth(3)
            ctx.strokeEllipse(in: CGRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r))
        }
        ctx.restoreGState()

        // Caption, crossfading between scenes.
        if v < intro + tourLength {
            let i = scenes.lastIndex { tt >= $0.start - 0.2 } ?? 0
            let since = tt - (scenes[i].start - 0.2)
            let a = CGFloat(min(1, since / 0.45)) * tourAlpha
            let rise = CGFloat(max(0, 1 - since / 0.45)) * 14
            text(scenes[i].title, size: 68, weight: .bold, color: color(0xF5EFEA, a), centerX: 960, y: 150 + rise, kern: -0.5)
            text(scenes[i].sub, size: 30, weight: .regular, color: color(0xB9ADA5, a), centerX: 960, y: 250 + rise)
        }
        ctx.setAlpha(1)
    }

    // Intro card.
    if v < intro + 0.6 {
        let a = CGFloat(min(1, v / 0.4) * min(1, max(0, (intro + 0.6 - v) / 0.6)))
        ctx.saveGState(); ctx.setAlpha(a)
        mascot(ctx, x: 960 - 18 * 14 / 2, y: 250 - CGFloat(Int(v * 4) % 2) * 6, px: 14, step: Int(v * 4) % 2 == 0, c: orange)
        text("ClaudeTouchBar", size: 104, weight: .heavy, color: color(0xF5EFEA), centerX: 960, y: 430, kern: -2)
        text("Claude Code, live on your MacBook's Touch Bar", size: 36, weight: .regular, color: color(0xB9ADA5), centerX: 960, y: 570)
        ctx.restoreGState()
    }

    // Outro card.
    if v > intro + tourLength - 0.2 {
        let a = CGFloat(min(1, (v - intro - tourLength + 0.2) / 0.6))
        ctx.saveGState(); ctx.setAlpha(a)
        let jump = Int(v * 4) % 2 == 0 ? CGFloat(0) : 10
        mascot(ctx, x: 960 - 18 * 12 / 2, y: 150 - jump, px: 12, step: false, c: orange)
        text("ClaudeTouchBar", size: 92, weight: .heavy, color: color(0xF5EFEA), centerX: 960, y: 300, kern: -2)
        text("Free and open source", size: 34, weight: .regular, color: color(0xB9ADA5), centerX: 960, y: 420)
        let url = "github.com/benjamin05wilson/claude-touchbar"
        let pill = CGRect(x: 960 - 560, y: 505, width: 1120, height: 84)
        ctx.setFillColor(orange.withAlphaComponent(0.16).cgColor)
        ctx.addPath(CGPath(roundedRect: pill, cornerWidth: 42, cornerHeight: 42, transform: nil)); ctx.fillPath()
        ctx.setStrokeColor(orange.withAlphaComponent(0.7).cgColor); ctx.setLineWidth(2)
        ctx.addPath(CGPath(roundedRect: pill, cornerWidth: 42, cornerHeight: 42, transform: nil)); ctx.strokePath()
        text(url, size: 33, weight: .semibold, color: orange, centerX: 960, y: 527, mono: true)
        text("Unofficial · not affiliated with Anthropic", size: 22, weight: .regular, color: color(0x7F736C), centerX: 960, y: 640)
        ctx.restoreGState()
    }
}

// MARK: Encode

try? FileManager.default.removeItem(at: outURL)
let writer = try! AVAssetWriter(outputURL: outURL, fileType: .mp4)
let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
    AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: W, AVVideoHeightKey: H,
    AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 14_000_000, AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel],
])
let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: W, kCVPixelBufferHeightKey as String: H,
])
writer.add(input)
writer.startWriting()
writer.startSession(atSourceTime: .zero)

let count = Int(total * Double(FPS))
for i in 0..<count {
    while !input.isReadyForMoreMediaData { usleep(2000) }
    var pb: CVPixelBuffer?
    CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &pb)
    let buf = pb!
    CVPixelBufferLockBaseAddress(buf, [])
    let ctx = CGContext(data: CVPixelBufferGetBaseAddress(buf), width: W, height: H, bitsPerComponent: 8,
                        bytesPerRow: CVPixelBufferGetBytesPerRow(buf), space: CGColorSpace(name: CGColorSpace.sRGB)!,
                        bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
    ctx.translateBy(x: 0, y: CGFloat(H)); ctx.scaleBy(x: 1, y: -1)   // y-down
    render(ctx, v: Double(i) / Double(FPS))
    CVPixelBufferUnlockBaseAddress(buf, [])
    adaptor.append(buf, withPresentationTime: CMTime(value: CMTimeValue(i), timescale: CMTimeScale(FPS)))
    if CommandLine.arguments.count > 3, i % 30 == 0 {
        // Also save a still every second, for checking.
        let img = ctx.makeImage()!
        try? NSBitmapImageRep(cgImage: img).representation(using: .jpeg, properties: [:])?
            .write(to: URL(fileURLWithPath: CommandLine.arguments[3] + "/s\(String(format: "%02d", i / 30)).jpg"))
    }
}
input.markAsFinished()
let done = DispatchSemaphore(value: 0)
writer.finishWriting { done.signal() }
done.wait()
print(writer.status == .completed ? "wrote \(outURL.path) (\(count) frames)" : "failed: \(String(describing: writer.error))")
