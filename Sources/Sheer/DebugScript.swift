import AppKit
import SheerCore

// Development aid: SHEER_SCRIPT="wait=1;seek=2.5;pause;snapshot=/tmp/a.png;quit" drives the app and
// saves pictures of the window, so the interface can be checked without screen-recording permission.
extension AppDelegate {
    func runDebugScript(_ script: String) {
        runSteps(ArraySlice(script.split(separator: ";").map(String.init)))
    }

    private func runSteps(_ steps: ArraySlice<String>) {
        guard let step = steps.first else { return }
        let parts = step.split(separator: "=", maxSplits: 1).map(String.init)
        let name = parts[0], arg = parts.count > 1 ? parts[1] : ""
        var delay = 0.05
        switch name {
        case "wait": delay = Double(arg) ?? 0.5
        case "seek": model.seek(to: Double(arg) ?? 0); delay = 0.5
        case "pause": model.player.pause(); delay = 0.2
        case "play": model.player.play()
        case "controls":
            if arg == "0" { model.controlsVisible = false } else { playerView.showControls() }
            delay = 0.4
        case "stats": model.toggleStats(); delay = 0.9
        case "sub": model.selectSubtitle(Int(arg) ?? -1); delay = 0.6
        case "osd": model.flash(arg); delay = 0.3
        case "rate": model.setRate(Float(arg) ?? 1); delay = 0.4
        case "hover": model.debugHover = Double(arg); model.hover(at: Double(arg)); delay = 0.5
        case "size":
            let wh = arg.split(separator: "x").compactMap { Double($0) }
            if wh.count == 2 { window.setContentSize(NSSize(width: wh[0], height: wh[1])) }
            delay = 0.4
        case "language":
            model.setLanguage(Language(rawValue: arg))
            buildMenus()
            delay = 0.3
        case "menus":
            // Every menu title and item, to check translations and shortcuts as the app really shows them.
            func dump(_ menu: NSMenu, _ depth: Int) {
                for item in menu.items where !item.isSeparatorItem {
                    print(String(repeating: "  ", count: depth) + item.title)
                    if let sub = item.submenu { dump(sub, depth + 1) }
                }
            }
            if let main = NSApp.mainMenu { dump(main, 0) }
        case "open": model.open(URL(fileURLWithPath: arg)); delay = 1.0
        case "key":
            // "key=space", "key=right", "key=s", "key=cmd+s": sent the way a real key press travels.
            var mods: NSEvent.ModifierFlags = []
            var keyName = arg
            for (prefix, flag) in [("cmd+", NSEvent.ModifierFlags.command), ("opt+", .option), ("shift+", .shift)] where keyName.hasPrefix(prefix) {
                mods.insert(flag); keyName.removeFirst(prefix.count)
            }
            let named: [String: String] = ["space": " ", "right": String(UnicodeScalar(NSRightArrowFunctionKey)!),
                                           "left": String(UnicodeScalar(NSLeftArrowFunctionKey)!),
                                           "up": String(UnicodeScalar(NSUpArrowFunctionKey)!),
                                           "down": String(UnicodeScalar(NSDownArrowFunctionKey)!), "esc": "\u{1B}"]
            let chars = named[keyName] ?? keyName
            if let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: mods, timestamp: ProcessInfo.processInfo.systemUptime,
                                        windowNumber: window.windowNumber, context: nil, characters: chars,
                                        charactersIgnoringModifiers: chars, isARepeat: false, keyCode: 0) {
                if NSApp.mainMenu?.performKeyEquivalent(with: e) != true { playerView.keyDown(with: e) }
            }
            delay = 0.5
        case "report":
            print("badges=\(model.badges) route=[\(model.player.audioRoute)] system=\(model.player.usesSystemAudio)")
            print("state=\(model.state.rawValue) time=\(String(format: "%.2f", model.player.currentTime)) rate=\(model.rate) vol=\(model.volume) muted=\(model.muted) sub=\(model.selectedSubtitle) audio=\(model.selectedAudio) title=\(model.title) idx=\(model.playlistIndex)/\(model.playlist.count) osd=\(model.osd ?? "-")")
        case "snapshot": playerView.snapshot(to: arg)
        case "quit": NSApp.terminate(nil)
        default: break
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { self.runSteps(steps.dropFirst()) }
    }
}

extension PlayerView {
    /// The window's content as a picture: the current video frame with subtitles and controls on top.
    func snapshot(to path: String) {
        // A process may photograph its own window; this is the true composite, video and glass included.
        typealias Capture = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
        if let window, let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage") {
            let capture = unsafeBitCast(sym, to: Capture.self)
            if let image = capture(.null, 1 << 3, UInt32(window.windowNumber), (1 << 0) | (1 << 3))?.takeRetainedValue(),
               image.width > 16 {
                let rep = NSBitmapImageRep(cgImage: image)
                if let data = rep.representation(using: .png, properties: [:]) {
                    try? data.write(to: URL(fileURLWithPath: path))
                    print("snapshot window \(image.width)x\(image.height)")
                    return
                }
            }
        }
        let size = bounds.size
        let scale = window?.backingScaleFactor ?? 2
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let g = NSGraphicsContext(bitmapImageRep: rep) else { return }
        rep.size = size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = g
        g.cgContext.scaleBy(x: scale, y: scale)
        NSColor.black.setFill()
        NSRect(origin: .zero, size: size).fill()
        if let img = model.player.copyCurrentFrameImage() {
            g.cgContext.interpolationQuality = .high
            g.cgContext.draw(img, in: subtitleView.videoRect)
        }
        for v in [subtitleView, overlay] as [NSView] {
            guard let layerRep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { continue }
            v.cacheDisplay(in: v.bounds, to: layerRep)
            layerRep.draw(in: NSRect(origin: .zero, size: size), from: .zero, operation: .sourceOver,
                          fraction: 1, respectFlipped: false, hints: nil)
        }
        NSGraphicsContext.restoreGraphicsState()
        if let data = rep.representation(using: .png, properties: [:]) {
            try? data.write(to: URL(fileURLWithPath: path))
        }
    }
}
