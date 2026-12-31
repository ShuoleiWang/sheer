import AppKit
import Combine
import SwiftUI
import AVFoundation
import SheerCore

/// The SwiftUI overlay only takes pointer input where it has controls; everywhere else the click
/// belongs to the picture (pause, full screen, dragging the window).
final class OverlayHostingView: NSHostingView<OverlayView> {
    weak var model: PlayerModel?

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let model, model.hasMedia, model.controlsVisible else { return nil }
        let p = convert(point, from: superview)
        let fromBottom = isFlipped ? bounds.height - p.y : p.y
        return fromBottom <= controlStripHeight ? super.hitTest(point) : nil
    }
    override var mouseDownCanMoveWindow: Bool { false }
}

final class PlayerView: NSView {
    let model: PlayerModel
    private let videoHost = CALayer()
    let subtitleView = SubtitleView(frame: .zero)
    private(set) var overlay: OverlayHostingView!
    private var link: CADisplayLink?
    private var hideTimer: Timer?
    private var tracking: NSTrackingArea?
    private var cursorHidden = false
    private var pointerInStrip = false
    private var swipeAccum: CGFloat = 0
    private var swipeBase: Double?
    private var swipeEnd: Timer?
    private var dragStart: NSPoint?
    private var didDrag = false
    private var stateWatch: AnyCancellable?
    var onControlsVisibility: ((Bool) -> Void)?

    init(model: PlayerModel) {
        self.model = model
        super.init(frame: NSRect(x: 0, y: 0, width: 960, height: 540))
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        videoHost.frame = bounds
        layer?.addSublayer(videoHost)
        videoHost.addSublayer(model.player.videoLayer)

        subtitleView.frame = bounds
        subtitleView.autoresizingMask = [.width, .height]
        addSubview(subtitleView)

        overlay = OverlayHostingView(rootView: OverlayView(model: model))
        overlay.model = model
        overlay.frame = bounds
        overlay.autoresizingMask = [.width, .height]
        overlay.sizingOptions = []
        overlay.safeAreaRegions = []
        overlay.layer?.backgroundColor = .clear
        addSubview(overlay)

        registerForDraggedTypes([.fileURL, .URL])
        // Playback starting (a file opened, or resumed from the keyboard) starts the countdown to hide the controls.
        stateWatch = model.$state.removeDuplicates().sink { [weak self] state in
            if state == .playing { self?.scheduleHide() }
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        link?.invalidate()
        link = nil
        guard window != nil else { return }
        let l = displayLink(target: self, selector: #selector(frame(_:)))
        l.add(to: .main, forMode: .common)
        link = l
    }

    override func layout() {
        super.layout()
        layoutVideo()
    }

    /// Positions the picture, turned as the file asks, and tells the subtitle view where it ended up.
    func layoutVideo() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        videoHost.frame = bounds
        let v = model.player.videoLayer
        let rot = model.info?.rotation ?? 0
        let turned = rot == 90 || rot == 270
        v.setAffineTransform(.identity)
        v.bounds = CGRect(x: 0, y: 0, width: turned ? bounds.height : bounds.width, height: turned ? bounds.width : bounds.height)
        v.position = CGPoint(x: bounds.midX, y: bounds.midY)
        if rot != 0 { v.setAffineTransform(CGAffineTransform(rotationAngle: -CGFloat(rot) * .pi / 180)) }
        CATransaction.commit()

        var rect = bounds
        if let size = model.info?.displaySize, size.width > 0, size.height > 0, model.player.hasVideo {
            rect = AVMakeRect(aspectRatio: size, insideRect: bounds)
        }
        // SubtitleView is flipped; the picture is centred, so the rectangle is the same either way up.
        subtitleView.videoRect = rect
    }

    @objc private func frame(_ link: CADisplayLink) {
        model.frameTick()
        guard model.hasMedia else { subtitleView.clear(); return }
        subtitleView.userScale = model.subtitleScale
        subtitleView.bottomInset = model.controlsVisible ? controlStripHeight : 0
        if model.selectedSubtitle >= 0 {
            subtitleView.update(time: model.player.currentTime, player: model.player)
        } else {
            subtitleView.clear()
        }
    }

    // MARK: controls visibility

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let t = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                               owner: self, userInfo: nil)
        addTrackingArea(t)
        tracking = t
    }

    func showControls() {
        if !model.controlsVisible {
            model.controlsVisible = true
            onControlsVisibility?(true)
        }
        if cursorHidden { NSCursor.setHiddenUntilMouseMoves(false); cursorHidden = false }
        if !model.isPlaying { model.player.warmUp() }
        scheduleHide()
    }

    private func scheduleHide() {
        hideTimer?.invalidate()
        hideTimer = Timer.scheduledTimer(withTimeInterval: 2.2, repeats: false) { [weak self] _ in self?.hideControlsIfIdle() }
    }

    private func hideControlsIfIdle() {
        // Stay up while paused, while the pointer rests on the controls, or mid-drag on the timeline.
        guard model.isPlaying, !pointerInStrip, model.scrubTime == nil else { scheduleHide(); return }
        model.controlsVisible = false
        onControlsVisibility?(false)
        if window?.isKeyWindow == true, let w = window, w.frame.contains(NSEvent.mouseLocation) {
            NSCursor.setHiddenUntilMouseMoves(true)
            cursorHidden = true
        }
    }

    override func mouseMoved(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        pointerInStrip = p.y <= controlStripHeight
        showControls()
    }
    override func mouseEntered(with event: NSEvent) { showControls() }
    override func mouseExited(with event: NSEvent) {
        pointerInStrip = false
        if model.isPlaying { hideTimer?.invalidate(); hideTimer = Timer.scheduledTimer(withTimeInterval: 0.6, repeats: false) { [weak self] _ in self?.hideControlsIfIdle() } }
    }

    // MARK: pointer

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        dragStart = event.locationInWindow
        didDrag = false
        if event.clickCount == 2 {
            // The first click of the pair already toggled play; undo that and go full screen instead.
            model.togglePlay()
            model.onRequestFullScreen?()
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = dragStart, let window else { return }
        let dx = event.locationInWindow.x - start.x, dy = event.locationInWindow.y - start.y
        if !didDrag && hypot(dx, dy) > 3 {
            didDrag = true
            if !window.styleMask.contains(.fullScreen) { window.performDrag(with: event) }
        }
    }

    override func mouseUp(with event: NSEvent) {
        defer { dragStart = nil }
        guard !didDrag, event.clickCount == 1 else { return }
        model.togglePlay()
        showControls()
    }

    override func rightMouseDown(with event: NSEvent) {
        if let menu = (NSApp.delegate as? AppDelegate)?.contextMenu() {
            NSMenu.popUpContextMenu(menu, with: event, for: self)
        }
    }

    override func scrollWheel(with event: NSEvent) {
        guard model.hasMedia else { return }
        let dx = event.scrollingDeltaX, dy = event.scrollingDeltaY
        let precise = event.hasPreciseScrollingDeltas
        if abs(dx) > abs(dy) * 1.2 && precise {
            // Two fingers sideways on the trackpad scrub through the video.
            if event.phase == .began || swipeBase == nil {
                swipeBase = model.player.currentTime
                swipeAccum = 0
                model.beginScrub()
            }
            swipeAccum += dx
            let secondsPerPoint = max(0.05, min(0.6, model.duration / 4000))
            let target = (swipeBase ?? 0) - Double(swipeAccum) * secondsPerPoint
            model.scrub(to: target)
            model.flash(formatTime(max(0, min(model.duration, target))))
            showControls()
            swipeEnd?.invalidate()
            if event.phase == .ended || event.phase == .cancelled || event.momentumPhase == .ended {
                finishSwipe()
            } else {
                swipeEnd = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: false) { [weak self] _ in self?.finishSwipe() }
            }
        } else if abs(dy) > 0 && swipeBase == nil {
            let step = precise ? Float(dy) * 0.004 : Float(dy) * 0.02
            if abs(step) > 0.0005 { model.setVolume(model.volume + step) }
        }
    }

    private func finishSwipe() {
        swipeEnd?.invalidate()
        swipeEnd = nil
        guard swipeBase != nil else { return }
        swipeBase = nil
        model.endScrub()
    }

    override func magnify(with event: NSEvent) {
        if event.phase == .ended {
            // Pinch out goes full screen, pinch in comes back.
        } else if event.phase == .began || event.phase == .changed {
            if event.magnification > 0.25, window?.styleMask.contains(.fullScreen) == false { model.onRequestFullScreen?() }
            if event.magnification < -0.25, window?.styleMask.contains(.fullScreen) == true { model.onRequestFullScreen?() }
        }
    }

    // MARK: keyboard

    override func keyDown(with event: NSEvent) {
        // Menu key equivalents cover almost everything; these are the keys a menu cannot carry.
        guard let chars = event.charactersIgnoringModifiers else { return super.keyDown(with: event) }
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if mods.isEmpty || mods == .shift {
            switch chars {
            case "\u{1B}":
                if window?.styleMask.contains(.fullScreen) == true { model.onRequestFullScreen?() }
                return
            case "0", "1", "2", "3", "4", "5", "6", "7", "8", "9":
                if model.hasMedia, let d = Double(chars) { model.seek(to: model.duration * d / 10) }
                return
            case "k", "K":
                model.togglePlay(); return
            case "j", "J":
                model.seek(by: -10); return
            case "l":
                model.seek(by: 10); return
            default: break
            }
        }
        super.keyDown(with: event)
    }

    // MARK: drag and drop

    private func urls(from info: NSDraggingInfo) -> [URL] {
        (info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: nil) as? [URL]) ?? []
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        urls(from: sender).isEmpty ? [] : .copy
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let list = urls(from: sender)
        guard !list.isEmpty else { return false }
        model.open(urls: list)
        return true
    }
}
