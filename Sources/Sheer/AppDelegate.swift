import AppKit
import Combine
import AVFoundation
import MediaPlayer
import SheerCore
import UniformTypeIdentifiers

/// A menu item that runs a closure.
final class ActionItem: NSMenuItem {
    private let handler: () -> Void
    var isOn: (() -> Bool)?
    var isEnabledWhen: (() -> Bool)?

    init(_ title: String, key: String = "", mods: NSEvent.ModifierFlags = [], handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(fire), keyEquivalent: key)
        keyEquivalentModifierMask = mods
        target = self
    }
    required init(coder: NSCoder) { fatalError() }
    @objc private func fire() { handler() }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate, NSMenuItemValidation {
    let model = PlayerModel()
    var window: NSWindow!
    var playerView: PlayerView!
    private var audioMenu: NSMenu!
    private var subtitleMenu: NSMenu!
    private var recentMenu: NSMenu!
    private var pendingURLs: [URL] = []
    private var launched = false
    private var floatOnTop = false
    private var controlsWatch: AnyCancellable?

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildWindow()
        buildMenus()
        launched = true
        NowPlaying.shared.attach(model: model)
        model.onVideoSize = { [weak self] size in self?.fitWindow(to: size, animated: true) }
        model.onRequestFullScreen = { [weak self] in self?.window.toggleFullScreen(nil) }

        var urls = pendingURLs
        pendingURLs = []
        // `Sheer file.mkv` from a terminal.
        var skipValue = false
        for arg in CommandLine.arguments.dropFirst() {
            // "-AppleLanguages (en)" and the like are settings, not files.
            if skipValue { skipValue = false; continue }
            if arg.hasPrefix("-") { skipValue = true; continue }
            urls.append(arg.contains("://") ? (URL(string: arg) ?? URL(fileURLWithPath: arg)) : URL(fileURLWithPath: arg))
        }
        if !urls.isEmpty { model.open(urls: urls) }
        if let script = ProcessInfo.processInfo.environment["SHEER_SCRIPT"] {
            runDebugScript(script)
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        if launched {
            model.open(urls: urls)
            window.makeKeyAndOrderFront(nil)
        } else {
            pendingURLs.append(contentsOf: urls)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationWillTerminate(_ notification: Notification) { model.closeMedia() }
    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }

    // MARK: window

    private func buildWindow() {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 540),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                         backing: .buffered, defer: false)
        w.titlebarAppearsTransparent = true
        w.titleVisibility = .hidden
        w.backgroundColor = .black
        w.appearance = NSAppearance(named: .darkAqua)
        w.minSize = NSSize(width: 360, height: 203)
        w.collectionBehavior = [.fullScreenPrimary]
        w.isReleasedWhenClosed = false
        w.delegate = self
        w.tabbingMode = .disallowed
        w.title = "Sheer"
        playerView = PlayerView(model: model)
        // The window buttons come and go with the controls, whatever made the controls appear.
        controlsWatch = model.$controlsVisible.removeDuplicates().sink { [weak self] visible in self?.setTitleBar(visible: visible) }
        w.contentView = playerView
        w.center()
        w.setFrameAutosaveName("SheerMain")
        w.makeKeyAndOrderFront(nil)
        w.makeFirstResponder(playerView)
        window = w
        model.window = w
    }

    private func setTitleBar(visible: Bool) {
        guard let window, let container = window.standardWindowButton(.closeButton)?.superview else { return }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            container.animator().alphaValue = visible ? 1 : 0
        }
    }

    /// Sizes the window to the picture: its natural size when that fits, otherwise as large as 80% of the screen.
    private func fitWindow(to size: CGSize, animated: Bool, scale: CGFloat? = nil) {
        playerView.layoutVideo()
        guard size.width > 0, size.height > 0 else { return }
        window.contentAspectRatio = size
        if window.styleMask.contains(.fullScreen) { return }
        let screen = (window.screen ?? NSScreen.main)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        var target = size
        if let scale {
            target = CGSize(width: size.width * scale, height: size.height * scale)
        } else {
            // Video pixels map to screen pixels at 1:1 where that is a sensible window.
            let backing = window.backingScaleFactor
            target = CGSize(width: size.width / backing, height: size.height / backing)
            let minW: CGFloat = 640
            if target.width < minW { target = CGSize(width: minW, height: minW * size.height / size.width) }
        }
        let limit = CGSize(width: screen.width * (scale == nil ? 0.8 : 1), height: screen.height * (scale == nil ? 0.8 : 1))
        let k = min(1, limit.width / target.width, limit.height / target.height)
        target = CGSize(width: (target.width * k).rounded(), height: (target.height * k).rounded())
        let old = window.frame
        var frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: target))
        frame.origin = NSPoint(x: old.midX - frame.width / 2, y: old.midY - frame.height / 2)
        frame.origin.x = max(screen.minX, min(screen.maxX - frame.width, frame.origin.x))
        frame.origin.y = max(screen.minY, min(screen.maxY - frame.height, frame.origin.y))
        window.setFrame(frame, display: true, animate: animated)
    }

    func windowWillEnterFullScreen(_ notification: Notification) { model.isFullScreen = true }
    func windowDidExitFullScreen(_ notification: Notification) {
        model.isFullScreen = false
        if let size = model.info?.displaySize, size.width > 0 { window.contentAspectRatio = size }
    }
    func windowWillClose(_ notification: Notification) { model.closeMedia() }
    func windowDidResize(_ notification: Notification) { playerView.layoutVideo() }

    // MARK: actions

    private func openPanel() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.movie, .video, .audio, .mpeg4Movie, .quickTimeMovie, .data]
        if panel.runModal() == .OK { model.open(urls: panel.urls) }
    }

    private func openSubtitlePanel() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = subtitleExtensions.compactMap { UTType(filenameExtension: $0) } + [.plainText]
        if let dir = model.player.url?.deletingLastPathComponent() { panel.directoryURL = dir }
        if panel.runModal() == .OK, let url = panel.url { model.addSubtitle(url) }
    }

    private func openURLDialog() {
        let alert = NSAlert()
        alert.messageText = L("Open URL")
        alert.informativeText = L("Enter a video or stream address (http, https, rtsp, HLS…)")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 360, height: 24))
        if let s = NSPasteboard.general.string(forType: .string), s.contains("://"), s.count < 2000 {
            field.stringValue = s.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        alert.accessoryView = field
        alert.addButton(withTitle: L("Open"))
        alert.addButton(withTitle: L("Cancel"))
        alert.window.initialFirstResponder = field
        if alert.runModal() == .alertFirstButtonReturn,
           let url = URL(string: field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)), url.scheme != nil {
            model.open(url)
        }
    }

    private func toggleFloat() {
        floatOnTop.toggle()
        window.level = floatOnTop ? .floating : .normal
        model.flash(floatOnTop ? L("Float on top: on") : L("Float on top: off"))
    }

    private func scaleWindow(_ scale: CGFloat) {
        guard let size = model.info?.displaySize, size.width > 0 else { return }
        if window.styleMask.contains(.fullScreen) { return }
        let backing = window.backingScaleFactor
        fitWindow(to: size, animated: true, scale: scale / backing)
    }

    // MARK: menus

    func buildMenus() {
        let main = NSMenu()

        let app = NSMenu()
        app.addItem(withTitle: L("About Sheer"), action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        app.addItem(.separator())
        let language = NSMenuItem(title: L("Language"), action: nil, keyEquivalent: "")
        language.image = NSImage(systemSymbolName: "globe", accessibilityDescription: nil)     // findable in any language
        language.submenu = languageMenu()
        app.addItem(language)
        app.addItem(.separator())
        app.addItem(withTitle: L("Hide Sheer"), action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let others = app.addItem(withTitle: L("Hide Others"), action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        others.keyEquivalentModifierMask = [.command, .option]
        app.addItem(.separator())
        app.addItem(withTitle: L("Quit Sheer"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        add(app, title: "Sheer", to: main)

        let file = NSMenu()
        file.addItem(ActionItem(L("Open…"), key: "o", mods: .command) { [unowned self] in openPanel() })
        file.addItem(ActionItem(L("Open URL…"), key: "u", mods: .command) { [unowned self] in openURLDialog() })
        let recent = NSMenuItem(title: L("Open Recent"), action: nil, keyEquivalent: "")
        recentMenu = NSMenu()
        recentMenu.delegate = self
        recent.submenu = recentMenu
        file.addItem(recent)
        file.addItem(.separator())
        file.addItem(media(L("Previous"), key: String(UnicodeScalar(NSLeftArrowFunctionKey)!), mods: .command) { $0.playPrevious() })
        file.addItem(media(L("Next"), key: String(UnicodeScalar(NSRightArrowFunctionKey)!), mods: .command) { $0.playNext() })
        file.addItem(.separator())
        file.addItem(withTitle: L("Close"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        add(file, title: L("File"), to: main)

        let left = String(UnicodeScalar(NSLeftArrowFunctionKey)!), right = String(UnicodeScalar(NSRightArrowFunctionKey)!)
        let up = String(UnicodeScalar(NSUpArrowFunctionKey)!), down = String(UnicodeScalar(NSDownArrowFunctionKey)!)

        let play = NSMenu()
        play.addItem(media(L("Play/Pause"), key: " ") { $0.togglePlay() })
        play.addItem(.separator())
        play.addItem(media(L("Forward 5 s"), key: right) { $0.seek(by: 5) })
        play.addItem(media(L("Back 5 s"), key: left) { $0.seek(by: -5) })
        play.addItem(media(L("Forward 1 min"), key: right, mods: .option) { $0.seek(by: 60) })
        play.addItem(media(L("Back 1 min"), key: left, mods: .option) { $0.seek(by: -60) })
        play.addItem(media(L("Next Frame"), key: ".") { $0.step(1) })
        play.addItem(media(L("Previous Frame"), key: ",") { $0.step(-1) })
        play.addItem(.separator())
        play.addItem(media(L("Faster"), key: "]") { $0.stepRate(1) })
        play.addItem(media(L("Slower"), key: "[") { $0.stepRate(-1) })
        play.addItem(media(L("Normal Speed"), key: "\\") { $0.setRate(1) })
        play.addItem(.separator())
        let loop = media(L("Loop"), key: "l", mods: .command) { $0.toggleLoop() }
        loop.isOn = { [unowned self] in model.loops }
        play.addItem(loop)
        add(play, title: L("Playback"), to: main)

        let video = NSMenu()
        video.addItem(ActionItem(L("Full Screen"), key: "f") { [unowned self] in window.toggleFullScreen(nil) })
        let float = ActionItem(L("Float on Top"), key: "t") { [unowned self] in toggleFloat() }
        float.isOn = { [unowned self] in floatOnTop }
        video.addItem(float)
        video.addItem(.separator())
        video.addItem(media(L("Half Size"), key: "0", mods: .command) { [unowned self] _ in scaleWindow(0.5) })
        video.addItem(media(L("Actual Size"), key: "1", mods: .command) { [unowned self] _ in scaleWindow(1) })
        video.addItem(media(L("Double Size"), key: "2", mods: .command) { [unowned self] _ in scaleWindow(2) })
        video.addItem(.separator())
        video.addItem(media(L("Save Screenshot"), key: "s", mods: .command) { $0.saveScreenshot() })
        let stats = media(L("Playback Info"), key: "i") { $0.toggleStats() }
        stats.isOn = { [unowned self] in model.showStats }
        video.addItem(stats)
        add(video, title: L("Video"), to: main)

        audioMenu = NSMenu()
        audioMenu.delegate = self
        add(audioMenu, title: L("Audio"), to: main)
        _ = (up, down)

        subtitleMenu = NSMenu()
        subtitleMenu.delegate = self
        add(subtitleMenu, title: L("Subtitles"), to: main)

        let win = NSMenu()
        win.addItem(withTitle: L("Minimize"), action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        win.addItem(withTitle: L("Zoom"), action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        add(win, title: L("Window"), to: main)
        NSApp.windowsMenu = win

        NSApp.mainMenu = main
        rebuildAudioMenu()
        rebuildSubtitleMenu()
        setDirection(of: main)
    }

    private func languageMenu() -> NSMenu {
        let menu = NSMenu()
        func add(_ title: String, _ language: Language?) {
            let item = ActionItem(title) { [unowned self] in
                model.setLanguage(language)
                buildMenus()
            }
            item.isOn = { L10n.choice == language }
            menu.addItem(item)
        }
        add(L("System Default"), nil)
        menu.addItem(.separator())
        for l in Language.allCases { add(l.name, l) }
        return menu
    }

    private func setDirection(of menu: NSMenu) {
        menu.userInterfaceLayoutDirection = L10n.current.isRightToLeft ? .rightToLeft : .leftToRight
        for item in menu.items { if let sub = item.submenu { setDirection(of: sub) } }
    }

    private func add(_ menu: NSMenu, title: String, to main: NSMenu) {
        menu.title = title
        menu.autoenablesItems = true
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.submenu = menu
        main.addItem(item)
    }

    /// An item that only makes sense with a file open.
    private func media(_ title: String, key: String = "", mods: NSEvent.ModifierFlags = [],
                       _ action: @escaping (PlayerModel) -> Void) -> ActionItem {
        let item = ActionItem(title, key: key, mods: mods) { [unowned self] in action(model) }
        item.isEnabledWhen = { [unowned self] in model.hasMedia }
        return item
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool { true }

    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === audioMenu { rebuildAudioMenu() }
        else if menu === subtitleMenu { rebuildSubtitleMenu() }
        else if menu === recentMenu { rebuildRecentMenu() }
    }

    private func rebuildAudioMenu() {
        let up = String(UnicodeScalar(NSUpArrowFunctionKey)!), down = String(UnicodeScalar(NSDownArrowFunctionKey)!)
        audioMenu.removeAllItems()
        audioMenu.addItem(media(L("Volume Up"), key: up) { $0.setVolume($0.volume + 0.05) })
        audioMenu.addItem(media(L("Volume Down"), key: down) { $0.setVolume($0.volume - 0.05) })
        let mute = media(L("Mute"), key: "m") { $0.toggleMute() }
        mute.state = model.muted ? .on : .off
        audioMenu.addItem(mute)
        audioMenu.addItem(.separator())
        audioMenu.addItem(media(L("Audio Later 0.05 s"), key: "=") { $0.nudgeAudioDelay(0.05) })
        audioMenu.addItem(media(L("Audio Earlier 0.05 s"), key: "-") { $0.nudgeAudioDelay(-0.05) })
        audioMenu.addItem(.separator())
        let surround = ActionItem(L("Dolby and Surround (Spatial Audio)"), key: "d") { [unowned self] in model.toggleSurround() }
        surround.state = model.surround ? .on : .off
        audioMenu.addItem(surround)
        audioMenu.addItem(.separator())
        audioMenu.addItem(media(L("Next Audio Track"), key: "a") { $0.cycleAudio() })
        for t in model.audioTracks {
            let item = ActionItem(model.trackName(t)) { [unowned self] in model.selectAudio(t.trackID) }
            item.state = t.trackID == model.selectedAudio ? .on : .off
            audioMenu.addItem(item)
        }
    }

    private func rebuildSubtitleMenu() {
        subtitleMenu.removeAllItems()
        subtitleMenu.addItem(media(L("Next Subtitle"), key: "s") { $0.cycleSubtitle() })
        subtitleMenu.addItem(media(L("Add Subtitle File…"), key: "o", mods: [.command, .shift]) { [unowned self] _ in openSubtitlePanel() })
        subtitleMenu.addItem(.separator())
        subtitleMenu.addItem(media(L("Subtitles Later 0.1 s"), key: "x") { $0.nudgeSubtitleDelay(0.1) })
        subtitleMenu.addItem(media(L("Subtitles Earlier 0.1 s"), key: "z") { $0.nudgeSubtitleDelay(-0.1) })
        subtitleMenu.addItem(media(L("Larger Subtitles"), key: "=", mods: .command) { $0.nudgeSubtitleScale(1.1) })
        subtitleMenu.addItem(media(L("Smaller Subtitles"), key: "-", mods: .command) { $0.nudgeSubtitleScale(1 / 1.1) })
        subtitleMenu.addItem(.separator())
        let off = media(L("Off")) { $0.selectSubtitle(-1) }
        off.state = model.selectedSubtitle < 0 ? .on : .off
        subtitleMenu.addItem(off)
        for t in model.subtitleTracks {
            let item = ActionItem(model.trackName(t)) { [unowned self] in model.selectSubtitle(t.trackID) }
            item.state = t.trackID == model.selectedSubtitle ? .on : .off
            subtitleMenu.addItem(item)
        }
    }

    private func rebuildRecentMenu() {
        recentMenu.removeAllItems()
        for url in NSDocumentController.shared.recentDocumentURLs.prefix(12) {
            recentMenu.addItem(ActionItem(url.lastPathComponent) { [unowned self] in model.open(url) })
        }
        if recentMenu.items.isEmpty {
            let none = NSMenuItem(title: L("No Recent Files"), action: nil, keyEquivalent: "")
            none.isEnabled = false
            recentMenu.addItem(none)
        } else {
            recentMenu.addItem(.separator())
            recentMenu.addItem(ActionItem(L("Clear Menu")) { NSDocumentController.shared.clearRecentDocuments(nil) })
        }
    }

    func contextMenu() -> NSMenu? {
        guard model.hasMedia else { return nil }
        let menu = NSMenu()
        defer { setDirection(of: menu) }
        menu.addItem(media(model.isPlaying ? L("Pause") : L("Play")) { $0.togglePlay() })
        menu.addItem(.separator())
        let subs = NSMenuItem(title: L("Subtitles"), action: nil, keyEquivalent: "")
        rebuildSubtitleMenu()
        subs.submenu = subtitleMenu.copy() as? NSMenu
        menu.addItem(subs)
        let audio = NSMenuItem(title: L("Audio"), action: nil, keyEquivalent: "")
        rebuildAudioMenu()
        audio.submenu = audioMenu.copy() as? NSMenu
        menu.addItem(audio)
        menu.addItem(.separator())
        menu.addItem(media(L("Save Screenshot")) { $0.saveScreenshot() })
        menu.addItem(media(L("Playback Info")) { $0.toggleStats() })
        return menu
    }
}

extension ActionItem: NSMenuItemValidation {
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if let isOn { state = isOn() ? .on : .off }
        return isEnabledWhen?() ?? true
    }
}

/// Media keys, Control Centre and AirPods buttons.
final class NowPlaying {
    static let shared = NowPlaying()
    private weak var model: PlayerModel?

    func attach(model: PlayerModel) {
        self.model = model
        let c = MPRemoteCommandCenter.shared()
        c.playCommand.addTarget { [weak self] _ in self?.model?.player.play(); return .success }
        c.pauseCommand.addTarget { [weak self] _ in self?.model?.player.pause(); return .success }
        c.togglePlayPauseCommand.addTarget { [weak self] _ in self?.model?.togglePlay(); return .success }
        c.skipForwardCommand.preferredIntervals = [10]
        c.skipForwardCommand.addTarget { [weak self] _ in self?.model?.seek(by: 10); return .success }
        c.skipBackwardCommand.preferredIntervals = [10]
        c.skipBackwardCommand.addTarget { [weak self] _ in self?.model?.seek(by: -10); return .success }
        c.changePlaybackPositionCommand.addTarget { [weak self] e in
            if let e = e as? MPChangePlaybackPositionCommandEvent { self?.model?.seek(to: e.positionTime) }
            return .success
        }
        c.nextTrackCommand.addTarget { [weak self] _ in self?.model?.playNext(); return .success }
        c.previousTrackCommand.addTarget { [weak self] _ in self?.model?.playPrevious(); return .success }
    }

    func update(model: PlayerModel) {
        let center = MPNowPlayingInfoCenter.default()
        guard model.hasMedia else {
            center.nowPlayingInfo = nil
            center.playbackState = .stopped
            return
        }
        center.nowPlayingInfo = [
            MPMediaItemPropertyTitle: model.title,
            MPMediaItemPropertyPlaybackDuration: model.duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: model.player.currentTime,
            MPNowPlayingInfoPropertyPlaybackRate: model.isPlaying ? Double(model.rate) : 0,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.video.rawValue,
        ]
        center.playbackState = model.isPlaying ? .playing : .paused
    }
}
