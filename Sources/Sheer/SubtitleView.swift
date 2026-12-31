import AppKit
import SheerCore

/// Draws the current subtitle cues over the picture, at screen resolution (never scaled with the video).
final class SubtitleView: NSView {
    /// Where the picture sits inside this view.
    var videoRect: CGRect = .zero { didSet { if videoRect != oldValue { key = "" } } }
    var userScale: CGFloat = 1 { didSet { if userScale != oldValue { key = "" } } }
    /// Space at the bottom taken by the controls; bottom subtitles move up out of their way.
    var bottomInset: CGFloat = 0 { didSet { if bottomInset != oldValue { key = "" } } }

    private var cues: [SheerSubtitleCue] = []
    private var time = 0.0
    private var key = ""

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
    }
    required init?(coder: NSCoder) { fatalError() }

    func update(time: Double, player: SheerPlayer) {
        let now = player.subtitleCues(atTime: time)
        var k = ""
        for c in now {
            k += "\(c.serial):\(Int(alpha(of: c, at: time) * 16));"
        }
        k += "\(player.subtitleGeneration)"
        if k != key || now.count != cues.count {
            key = k
            cues = now
            self.time = time
            needsDisplay = true
        }
    }

    func clear() {
        if !cues.isEmpty { cues = []; key = ""; needsDisplay = true }
    }

    private func alpha(of cue: SheerSubtitleCue, at t: Double) -> CGFloat {
        var a: CGFloat = 1
        if cue.fadeIn > 0 { a = min(a, CGFloat((t - cue.start) / cue.fadeIn)) }
        if cue.fadeOut > 0 { a = min(a, CGFloat((cue.end - t) / cue.fadeOut)) }
        return max(0, min(1, a))
    }

    private func color(_ argb: UInt32, alpha: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: CGFloat((argb >> 16) & 0xFF) / 255, green: CGFloat((argb >> 8) & 0xFF) / 255,
                blue: CGFloat(argb & 0xFF) / 255, alpha: CGFloat((argb >> 24) & 0xFF) / 255 * alpha)
    }

    private func font(name: String?, size: CGFloat, bold: Bool, italic: Bool, styled: Bool) -> NSFont {
        var f: NSFont
        if styled, let name, let named = NSFont(name: name, size: size) ?? NSFontManager.shared.font(withFamily: name, traits: [], weight: 5, size: size) {
            // ASS sizes are line heights, not em sizes: shrink so ascent + descent equals the asked size.
            let line = named.ascender - named.descender
            f = line > 0 ? (NSFont(descriptor: named.fontDescriptor, size: size * size / line) ?? named) : named
            if bold { f = NSFontManager.shared.convert(f, toHaveTrait: .boldFontMask) }
        } else {
            f = NSFont.systemFont(ofSize: size, weight: bold ? .bold : .semibold)
        }
        if italic { f = NSFontManager.shared.convert(f, toHaveTrait: .italicFontMask) }
        return f
    }

    /// One cue as two strings: the outline to stroke first, and the fill that goes on top.
    private func strings(for cue: SheerSubtitleCue, scale: CGFloat, fade: CGFloat) -> (outline: NSAttributedString, fill: NSAttributedString) {
        let outline = NSMutableAttributedString(), fill = NSMutableAttributedString()
        let para = NSMutableParagraphStyle()
        let column = (cue.alignment - 1) % 3
        para.alignment = column == 0 ? .left : (column == 2 ? .right : .center)
        para.lineBreakMode = .byWordWrapping
        let plainSize = max(13, videoRect.height * 0.054 * userScale)

        for run in cue.runs {
            let size: CGFloat = cue.styled && run.fontSize > 0 ? max(6, CGFloat(run.fontSize) * scale * userScale) : plainSize
            let f = font(name: run.fontName, size: size, bold: run.bold, italic: run.italic, styled: cue.styled)
            let border: CGFloat = cue.styled && run.outline >= 0 ? CGFloat(run.outline) * scale : max(1.2, size * 0.065)
            let depth: CGFloat = cue.styled && run.shadow >= 0 ? CGFloat(run.shadow) * scale : size * 0.03
            let fillColor = run.hasColor ? color(run.primaryColor, alpha: fade) : NSColor(white: 1, alpha: fade)
            let lineColor = cue.styled ? color(run.outlineColor, alpha: fade) : NSColor(white: 0, alpha: 0.92 * fade)

            var base: [NSAttributedString.Key: Any] = [.font: f, .paragraphStyle: para]
            if run.underline { base[.underlineStyle] = NSUnderlineStyle.single.rawValue }
            if run.strikeout { base[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            // No italic face (most CJK fonts): slant the upright one.
            if run.italic && !f.fontDescriptor.symbolicTraits.contains(.italic) { base[.obliqueness] = 0.18 }

            var o = base
            o[.foregroundColor] = NSColor.clear
            o[.strokeColor] = lineColor
            o[.strokeWidth] = border > 0 ? (2 * border / f.pointSize * 100) : 0
            if depth > 0 || !cue.styled {
                let sh = NSShadow()
                sh.shadowColor = cue.styled ? color(run.shadowColor, alpha: fade) : NSColor(white: 0, alpha: 0.55 * fade)
                sh.shadowOffset = NSSize(width: cue.styled ? depth : 0, height: -(cue.styled ? depth : size * 0.03))
                sh.shadowBlurRadius = cue.styled ? max(0.5, depth * 0.4) : size * 0.09
                o[.shadow] = sh
            }
            outline.append(NSAttributedString(string: run.text, attributes: border > 0 || depth > 0 ? o : base.merging([.foregroundColor: NSColor.clear]) { $1 }))

            var fl = base
            fl[.foregroundColor] = fillColor
            fill.append(NSAttributedString(string: run.text, attributes: fl))
        }
        return (outline, fill)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard !cues.isEmpty, videoRect.width > 1, videoRect.height > 1,
              let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.setLineJoin(.round)
        var bottomStack: CGFloat = 0, topStack: CGFloat = 0
        let options: NSString.DrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading]

        for cue in cues {
            let fade = alpha(of: cue, at: time)
            if fade <= 0.01 { continue }
            let script = cue.scriptSize.width > 0 && cue.scriptSize.height > 0 ? cue.scriptSize : CGSize(width: 384, height: 288)
            let sx = videoRect.width / script.width, sy = videoRect.height / script.height

            if let image = cue.image {
                let r = cue.imageRect
                let dest = CGRect(x: videoRect.minX + r.minX * sx, y: videoRect.minY + r.minY * sy,
                                  width: r.width * sx, height: r.height * sy)
                NSImage(cgImage: image, size: dest.size).draw(in: dest, from: .zero, operation: .sourceOver,
                                                              fraction: fade, respectFlipped: true,
                                                              hints: [.interpolation: NSImageInterpolation.high.rawValue])
                continue
            }

            let (outline, fill) = strings(for: cue, scale: sy, fade: fade)
            let marginL = cue.styled ? CGFloat(cue.marginL) * sx : videoRect.width * 0.05
            let marginR = cue.styled ? CGFloat(cue.marginR) * sx : videoRect.width * 0.05
            let marginV = cue.styled ? CGFloat(cue.marginV) * sy : videoRect.height * 0.05
            let maxWidth = max(50, videoRect.width - marginL - marginR)
            let bounds = fill.boundingRect(with: CGSize(width: maxWidth, height: .greatestFiniteMagnitude), options: options)
            let w = ceil(bounds.width) + 2, h = ceil(bounds.height)
            let column = (cue.alignment - 1) % 3, row = (cue.alignment - 1) / 3   // row 0 bottom, 1 middle, 2 top

            var x: CGFloat, y: CGFloat
            if cue.hasPosition {
                let ax = videoRect.minX + cue.position.x * sx, ay = videoRect.minY + cue.position.y * sy
                x = column == 0 ? ax : (column == 2 ? ax - w : ax - w / 2)
                y = row == 0 ? ay - h : (row == 2 ? ay : ay - h / 2)
            } else {
                x = column == 0 ? videoRect.minX + marginL : (column == 2 ? videoRect.maxX - marginR - w : videoRect.midX - w / 2)
                switch row {
                case 0:
                    let floor = min(videoRect.maxY - marginV, bounds.height > 0 ? self.bounds.maxY - bottomInset - 6 : videoRect.maxY)
                    y = floor - h - bottomStack
                    bottomStack += h + 4
                case 2:
                    y = videoRect.minY + marginV + topStack
                    topStack += h + 4
                default:
                    y = videoRect.midY - h / 2
                }
            }
            // The text box is laid out at `w`; give both passes the same box so they register exactly.
            let box = CGRect(x: x, y: y, width: w, height: h + 2)
            outline.draw(with: box, options: options)
            fill.draw(with: box, options: options)
        }
    }
}
