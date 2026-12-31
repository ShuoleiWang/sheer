import AppKit
import Combine
import SheerCore

let videoExtensions: Set<String> = [
    "mp4", "m4v", "mov", "mkv", "webm", "avi", "wmv", "flv", "ts", "m2ts", "mts", "mpg", "mpeg", "vob",
    "ogv", "3gp", "rm", "rmvb", "asf", "f4v", "divx", "mxf", "y4m",
]
let audioExtensions: Set<String> = ["mp3", "m4a", "flac", "wav", "aac", "ogg", "opus", "wma", "aiff", "ape", "alac"]
let subtitleExtensions: Set<String> = ["srt", "ass", "ssa", "vtt", "sub", "smi"]

/// Everything the interface shows and does, on top of the playback engine. Main thread only.
final class PlayerModel: NSObject, ObservableObject, SheerPlayerDelegate {
    let player = SheerPlayer()

    @Published var state: SheerPlayerState = .idle
    @Published var time: Double = 0
    @Published var duration: Double = 0
    @Published var volume: Float = 1
    @Published var muted = false
    @Published var rate: Float = 1
    @Published var tracks: [SheerTrack] = []
    @Published var selectedAudio = -1
    @Published var selectedSubtitle = -1
    @Published var info: SheerMediaInfo?
    @Published var title = ""
    @Published var badges: [String] = []
    @Published var controlsVisible = true
    @Published var osd: String?
    @Published var scrubTime: Double?
    @Published var hoverTime: Double?
    /// Set by the debug script to show the timeline preview without a pointer.
    @Published var debugHover: Double?
    @Published var hoverImage: CGImage?
    @Published var hoverImageTime: Double = 0
    @Published var showStats = false
    @Published var statsText = ""
    @Published var errorMessage: String?
    @Published var loops = false
    @Published var subtitleScale: Double = 1
    @Published var subtitleDelay: Double = 0
    @Published var audioDelay: Double = 0
    @Published var isFullScreen = false
    @Published var showsRemaining = false
    @Published var playlist: [URL] = []
    @Published var playlistIndex = 0

    /// Called when the picture's shape is known, so the window can take it.
    var onVideoSize: ((CGSize) -> Void)?
    var onRequestFullScreen: (() -> Void)?
    weak var window: NSWindow?

    private var thumbnailer: SheerThumbnailer?
    private var osdTimer: Timer?
    private var saveTimer: Timer?
    private var statsTimer: Timer?
    private var resumeStore = ResumeStore()
    private var wasPlayingBeforeScrub = false
    private var lastScrubSeek = 0.0
    private let defaults = UserDefaults.standard

    var isPlaying: Bool { state == .playing }
    var hasMedia: Bool { state == .playing || state == .paused || state == .ended }
    var shownTime: Double { scrubTime ?? time }

    /// Scripted test runs (SHEER_SCRIPT) never make a sound and never change saved preferences.
    private let testRun = ProcessInfo.processInfo.environment["SHEER_SCRIPT"] != nil

    override init() {
        super.init()
        L10n.use(defaults.string(forKey: "language").flatMap(Language.init))
        player.delegate = self
        if defaults.object(forKey: "volume") != nil { volume = defaults.float(forKey: "volume") }
        muted = defaults.bool(forKey: "muted")
        if defaults.object(forKey: "subtitleScale") != nil { subtitleScale = defaults.double(forKey: "subtitleScale") }
        if defaults.object(forKey: "surround") != nil { surround = defaults.bool(forKey: "surround") }
        player.surroundEnabled = surround
        player.volume = volume
        player.muted = muted || testRun
    }

    /// Switches the interface to `language`, or back to the system's when nil.
    func setLanguage(_ language: Language?) {
        L10n.use(language)
        remember(language?.rawValue ?? "", "language")
        osd = nil
        objectWillChange.send()
        if showStats { refreshStats() }
    }

    private func remember(_ value: Any, _ key: String) {
        if !testRun { defaults.set(value, forKey: key) }
    }

    // MARK: opening

    func open(_ url: URL) {
        saveResume()
        errorMessage = nil
        if url.isFileURL { buildPlaylist(around: url) } else { playlist = [url]; playlistIndex = 0 }
        start(url)
    }

    func open(urls: [URL]) {
        let media = urls.filter { !subtitleExtensions.contains($0.pathExtension.lowercased()) }
        let subs = urls.filter { subtitleExtensions.contains($0.pathExtension.lowercased()) }
        if let first = media.first {
            saveResume()
            errorMessage = nil
            if media.count > 1 {
                playlist = media
                playlistIndex = 0
            } else if first.isFileURL {
                buildPlaylist(around: first)
            } else {
                playlist = [first]
                playlistIndex = 0
            }
            start(first)
        }
        if hasMedia || media.isEmpty {
            for s in subs { addSubtitle(s) }
        } else {
            pendingSubtitles = subs
        }
    }

    private var pendingSubtitles: [URL] = []

    private func start(_ url: URL) {
        thumbnailer?.invalidate()
        thumbnailer = nil
        hoverImage = nil
        title = url.isFileURL ? url.deletingPathExtension().lastPathComponent : (url.host ?? url.absoluteString)
        badges = []
        rate = 1
        player.rate = 1
        subtitleDelay = 0
        audioDelay = 0
        player.subtitleDelay = 0
        player.audioDelay = 0
        let resume = url.isFileURL ? resumeStore.position(for: url) : 0
        resumedFrom = resume
        player.open(url, startTime: resume, paused: false)
        if url.isFileURL { NSDocumentController.shared.noteNewRecentDocumentURL(url) }
        saveTimer?.invalidate()
        saveTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in self?.saveResume() }
    }

    private var resumedFrom = 0.0

    private func buildPlaylist(around url: URL) {
        let dir = url.deletingLastPathComponent()
        let isAudio = audioExtensions.contains(url.pathExtension.lowercased())
        let wanted = isAudio ? audioExtensions : videoExtensions
        var files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil,
                                                                  options: [.skipsHiddenFiles])) ?? []
        files = files.filter { wanted.contains($0.pathExtension.lowercased()) }
        files.sort { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        if let i = files.firstIndex(where: { $0.standardizedFileURL == url.standardizedFileURL }) {
            playlist = files
            playlistIndex = i
        } else {
            playlist = [url]
            playlistIndex = 0
        }
    }

    var hasNext: Bool { playlistIndex + 1 < playlist.count }
    var hasPrevious: Bool { playlistIndex > 0 }

    func playNext() {
        guard hasNext else { return }
        saveResume()
        playlistIndex += 1
        start(playlist[playlistIndex])
    }

    func playPrevious() {
        guard hasPrevious else { return }
        saveResume()
        playlistIndex -= 1
        start(playlist[playlistIndex])
    }

    func closeMedia() {
        saveResume()
        saveTimer?.invalidate()
        thumbnailer?.invalidate()
        thumbnailer = nil
        player.close()
        title = ""
        badges = []
        tracks = []
        info = nil
        time = 0
        duration = 0
    }

    private func saveResume() {
        guard let url = player.url, url.isFileURL, hasMedia, duration > 60 else { return }
        let t = player.currentTime
        // Near either end there is nothing to come back to.
        if state == .ended || t < 15 || t > duration - max(20, duration * 0.03) {
            resumeStore.clear(url)
        } else {
            resumeStore.set(t, for: url)
        }
    }

    // MARK: delegate

    func playerDidOpen(_ player: SheerPlayer) {
        info = player.info
        duration = player.duration
        tracks = player.tracks
        selectedAudio = player.selectedAudioTrackID
        selectedSubtitle = player.selectedSubtitleTrackID
        badges = makeBadges()
        if let i = player.info, i.displaySize.width > 0, player.hasVideo { onVideoSize?(i.displaySize) }
        if let url = player.url {
            // A second reader is free for a local file; for a network stream it would double the traffic.
            if player.hasVideo && url.isFileURL { thumbnailer = SheerThumbnailer(url: url) }
            if url.isFileURL { for s in sidecarSubtitles(for: url) { _ = player.addExternalSubtitle(s) } }
        }
        for s in pendingSubtitles { _ = player.addExternalSubtitle(s) }
        pendingSubtitles = []
        tracks = player.tracks
        autoSelectSubtitle()
        if resumedFrom > 0 { flash(L("Resumed from %@", formatTime(resumedFrom))) }
        updateNowPlaying()
    }

    func player(_ player: SheerPlayer, didFailWithError error: Error) {
        errorMessage = error.localizedDescription
    }

    func playerStateDidChange(_ player: SheerPlayer) {
        state = player.state
        if let i = player.info, info !== i { info = i }
        badges = makeBadges()
        if state == .paused || state == .ended { controlsVisible = true }
        updateNowPlaying()
    }

    func playerDidFinishSeek(_ player: SheerPlayer) {
        time = player.currentTime
    }

    func playerDidReachEnd(_ player: SheerPlayer) {
        if let url = player.url, url.isFileURL { resumeStore.clear(url) }
        if hasNext && defaults.object(forKey: "autoNext") as? Bool ?? true { playNext() }
    }

    func playerTracksDidChange(_ player: SheerPlayer) {
        tracks = player.tracks
        selectedAudio = player.selectedAudioTrackID
        selectedSubtitle = player.selectedSubtitleTrackID
        // The sound path is chosen a moment after the track is; the badge follows it.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self, self.hasMedia else { return }
            self.badges = self.makeBadges()
        }
    }

    @Published var surround = true

    func toggleSurround() {
        surround.toggle()
        player.surroundEnabled = surround
        remember(surround, "surround")
        flash(surround ? L("Dolby and surround: on (spatial audio)")
                       : L("Dolby and surround: off (stereo mix)"))
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self, self.hasMedia else { return }
            self.badges = self.makeBadges()
        }
    }

    private func makeBadges() -> [String] {
        guard let i = info, player.hasVideo else { return [] }
        var out: [String] = []
        let h = min(i.width, i.height) > 0 ? i.height : 0
        let w = i.width
        if w >= 7600 || h >= 4300 { out.append("8K") }
        else if w >= 3800 || h >= 2100 { out.append("4K") }
        else if w >= 2500 || h >= 1400 { out.append("1440p") }
        else if w >= 1900 || h >= 1060 { out.append("1080p") }
        else if w >= 1260 || h >= 700 { out.append("720p") }
        else if h > 0 { out.append("\(h)p") }
        switch i.hdr {
        case .HDR10: out.append("HDR")
        case .HLG: out.append("HLG")
        case .dolbyVision:
            // Only claim Dolby Vision when the picture really goes through it; otherwise name the base layer shown.
            if i.dolbyVisionRendered { out.append("Dolby Vision") }
            else if i.colorDescription.contains("smpte2084") { out.append("HDR") }
            else if i.colorDescription.contains("arib-std-b67") { out.append("HLG") }
        default: break
        }
        if i.frameRate >= 47 { out.append("\(Int(i.frameRate.rounded()))") }
        if let a = tracks.first(where: { $0.trackID == selectedAudio }), player.usesSystemAudio {
            if a.isAtmos { out.append("Dolby Atmos") }
            else if a.channels == 6 { out.append("5.1") }
            else if a.channels == 8 { out.append("7.1") }
        }
        return out
    }

    // MARK: transport

    func togglePlay() {
        guard hasMedia else { return }
        player.togglePlay()
    }

    func seek(to t: Double, exact: Bool = true) {
        guard hasMedia else { return }
        player.seek(to: t, exact: exact)
        time = max(0, min(duration, t))
    }

    func seek(by delta: Double) {
        guard hasMedia else { return }
        let target = max(0, min(duration, player.currentTime + delta))
        player.seek(to: target, exact: true)
        time = target
        flash((delta > 0 ? "+" : "−") + formatSpan(abs(delta)) + "  " + formatTime(target))
    }

    func step(_ direction: Int) {
        guard hasMedia else { return }
        player.stepFrame(direction)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { self.time = self.player.currentTime }
    }

    func beginScrub() {
        wasPlayingBeforeScrub = isPlaying
        if isPlaying { player.pause() }
    }

    func scrub(to t: Double) {
        let clamped = max(0, min(duration, t))
        scrubTime = clamped
        // Keyframe seeks while the pointer moves; the engine drops all but the newest request.
        player.seek(to: clamped, exact: false)
    }

    func endScrub() {
        if let t = scrubTime {
            player.seek(to: t, exact: true)
            time = t
        }
        scrubTime = nil
        if wasPlayingBeforeScrub { player.play() }
    }

    func setVolume(_ v: Float, show: Bool = true) {
        volume = max(0, min(1, v))
        player.volume = volume
        if muted && volume > 0 { muted = false; player.muted = testRun }
        remember(volume, "volume")
        remember(muted, "muted")
        if show { flash(L("Volume %d%%", Int((volume * 100).rounded()))) }
    }

    func toggleMute() {
        muted.toggle()
        player.muted = muted || testRun
        remember(muted, "muted")
        flash(muted ? L("Muted") : L("Volume %d%%", Int((volume * 100).rounded())))
    }

    static let rates: [Float] = [0.25, 0.5, 0.75, 1, 1.25, 1.5, 1.75, 2, 3, 4]

    func setRate(_ r: Float) {
        rate = r
        player.rate = r
        flash(formatRate(r))
    }

    func stepRate(_ direction: Int) {
        let i = Self.rates.firstIndex(where: { $0 >= rate - 0.001 }) ?? 3
        let j = max(0, min(Self.rates.count - 1, i + direction))
        setRate(Self.rates[j])
    }

    func toggleLoop() {
        loops.toggle()
        player.loops = loops
        flash(loops ? L("Loop on") : L("Loop off"))
    }

    // MARK: tracks

    var audioTracks: [SheerTrack] { tracks.filter { $0.kind == .audio } }
    var subtitleTracks: [SheerTrack] { tracks.filter { $0.kind == .subtitle } }

    func selectAudio(_ id: Int) {
        player.selectAudioTrack(id)
        if let t = tracks.first(where: { $0.trackID == id }) { flash(L("Audio: %@", trackName(t))) }
    }

    func selectSubtitle(_ id: Int) {
        player.selectSubtitleTrack(id)
        selectedSubtitle = id
        if id < 0 { flash(L("Subtitles off")) }
        else if let t = tracks.first(where: { $0.trackID == id }) { flash(L("Subtitles: %@", trackName(t))) }
    }

    func cycleSubtitle() {
        let ids = [-1] + subtitleTracks.map(\.trackID)
        let i = ids.firstIndex(of: selectedSubtitle) ?? 0
        selectSubtitle(ids[(i + 1) % ids.count])
    }

    func cycleAudio() {
        let ids = audioTracks.map(\.trackID)
        guard ids.count > 1 else { return }
        let i = ids.firstIndex(of: selectedAudio) ?? 0
        selectAudio(ids[(i + 1) % ids.count])
    }

    func addSubtitle(_ url: URL) {
        let id = player.addExternalSubtitle(url)
        if id >= 0 {
            tracks = player.tracks
            selectSubtitle(id)
        } else {
            flash(L("Cannot read subtitle file"))
        }
    }

    func nudgeSubtitleDelay(_ d: Double) {
        subtitleDelay = (subtitleDelay + d).rounded(toPlaces: 2)
        player.subtitleDelay = subtitleDelay
        flash(L("Subtitle delay %@ s", String(format: "%+.1f", subtitleDelay)))
    }

    func nudgeAudioDelay(_ d: Double) {
        audioDelay = (audioDelay + d).rounded(toPlaces: 2)
        player.audioDelay = audioDelay
        flash(L("Audio delay %@ s", String(format: "%+.2f", audioDelay)))
    }

    func nudgeSubtitleScale(_ factor: Double) {
        subtitleScale = max(0.5, min(2.5, subtitleScale * factor))
        remember(subtitleScale, "subtitleScale")
        flash(L("Subtitle size %d%%", Int((subtitleScale * 100).rounded())))
    }

    func trackName(_ t: SheerTrack) -> String {
        var parts: [String] = []
        if let lang = t.language, lang != "und", !lang.isEmpty {
            parts.append(L10n.locale.localizedString(forLanguageCode: normalizedLanguage(lang)) ?? lang)
        }
        if let title = t.title, !title.isEmpty, !t.isExternal { parts.append(title) }
        if t.isExternal, let title = t.title { parts.append(title) }
        if t.kind == .audio {
            let ch = t.channels
            let layout = ch == 1 ? "Mono" : ch == 2 ? "Stereo" : ch == 6 ? "5.1" : ch == 8 ? "7.1" : "\(ch)ch"
            parts.append("\(t.codec.uppercased()) \(layout)" + (t.isAtmos ? " Atmos" : ""))
        }
        if t.isForced { parts.append(L("Forced")) }
        if parts.isEmpty { parts.append(L("Track %d", t.trackID)) }
        return parts.joined(separator: " · ")
    }

    private func sidecarSubtitles(for url: URL) -> [URL] {
        let dir = url.deletingLastPathComponent()
        let stem = url.deletingPathExtension().lastPathComponent.lowercased()
        var found: [URL] = []
        let fm = FileManager.default
        var dirs = [dir]
        for sub in ["Subs", "subs", "Subtitles", "subtitles", "字幕"] {
            let d = dir.appendingPathComponent(sub)
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: d.path, isDirectory: &isDir), isDir.boolValue { dirs.append(d) }
        }
        for d in dirs {
            let files = (try? fm.contentsOfDirectory(at: d, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
            for f in files where subtitleExtensions.contains(f.pathExtension.lowercased()) {
                if f.deletingPathExtension().lastPathComponent.lowercased().hasPrefix(stem) { found.append(f) }
            }
        }
        return found.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    /// Picks the subtitle a viewer with this Mac's languages most likely wants; none if nothing fits.
    private func autoSelectSubtitle() {
        guard defaults.object(forKey: "autoSubtitles") as? Bool ?? true else { return }
        let prefs = Locale.preferredLanguages.map { $0.lowercased() }
        var best: (score: Int, id: Int)?
        for t in subtitleTracks {
            var score = 0
            let lang = normalizedLanguage(t.language ?? "")
            let text = ((t.language ?? "") + " " + (t.title ?? "")).lowercased()
            for (rank, pref) in prefs.enumerated() {
                let code = String(pref.prefix(2))
                var hit = !lang.isEmpty && lang == code
                if !hit, code == "zh" { hit = ["chs", "cht", "简", "繁", "中文", "chinese", ".sc", ".tc", "zh-"].contains { text.contains($0) } }
                if hit {
                    score = max(score, 100 - rank * 10)
                    if code == "zh" {
                        let wantsSimplified = !pref.contains("hant") && !pref.contains("tw") && !pref.contains("hk")
                        let simplified = ["chs", "简", "sc", "hans", "zh-cn"].contains { text.contains($0) }
                        let traditional = ["cht", "繁", "tc", "hant", "zh-tw", "zh-hk"].contains { text.contains($0) }
                        if simplified { score += wantsSimplified ? 4 : -4 }
                        if traditional { score += wantsSimplified ? -4 : 4 }
                    }
                    break
                }
            }
            if score == 0 { continue }
            if t.isExternal { score += 5 }
            if t.isForced { score -= 40 }
            if t.isDefault { score += 1 }
            // Styled text beats a bitmap of the same language: it stays sharp at any size.
            if ["hdmv_pgs_subtitle", "dvd_subtitle", "dvb_subtitle"].contains(t.codec) { score -= 2 }
            if best == nil || score > best!.score { best = (score, t.trackID) }
        }
        if let b = best, b.score > 0 {
            player.selectSubtitleTrack(b.id)
            selectedSubtitle = b.id
        }
    }

    // MARK: hover preview

    func hover(at t: Double?) {
        hoverTime = t
        guard let t, let th = thumbnailer else { return }
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        th.requestImage(atTime: t, maxWidth: Int(200 * scale)) { [weak self] image, actual in
            guard let self, let image else { return }
            self.hoverImage = image
            self.hoverImageTime = actual
        }
    }

    // MARK: feedback

    func flash(_ text: String) {
        osd = text
        osdTimer?.invalidate()
        osdTimer = Timer.scheduledTimer(withTimeInterval: 1.4, repeats: false) { [weak self] _ in self?.osd = nil }
    }

    func saveScreenshot() {
        guard let image = player.copyCurrentFrameImage() else {
            flash(L("No frame to capture"))
            return
        }
        let dir = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask)[0].appendingPathComponent("Sheer")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let stamp = formatTime(player.currentTime).replacingOccurrences(of: ":", with: ".")
        let safe = title.replacingOccurrences(of: "/", with: "-")
        let url = dir.appendingPathComponent("\(safe) \(stamp).png")
        if let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) {
            CGImageDestinationAddImage(dest, image, nil)
            if CGImageDestinationFinalize(dest) {
                flash(L("Screenshot saved to Pictures/Sheer"))
                return
            }
        }
        flash(L("Could not save screenshot"))
    }

    func toggleStats() {
        showStats.toggle()
        statsTimer?.invalidate()
        if showStats {
            refreshStats()
            statsTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.refreshStats() }
        }
    }

    private func refreshStats() {
        guard let i = info else { statsText = ""; return }
        player.loadStats { [weak self] s in
            guard let self else { return }
            var lines: [String] = []
            if self.player.hasVideo {
                var hdr = ["SDR", "HDR10", "HLG", "Dolby Vision P\(i.dolbyVisionProfile)"][i.hdr.rawValue]
                if i.hdr == .dolbyVision && !i.dolbyVisionRendered { hdr += L(" (base layer shown)") }
                lines.append("\(i.videoCodec.uppercased())  \(i.width)×\(i.height)  \(String(format: "%.3f", i.frameRate)) fps  \(i.bitDepth)-bit  \(hdr)")
                lines.append(L("Decode: %@", i.hardwareDecoding ? L("hardware (VideoToolbox)") : L("software"))
                    + (i.interlaced ? "  " + L("interlaced") : ""))
                if !i.colorDescription.isEmpty { lines.append(L("Color: %@", i.colorDescription)) }
                lines.append(L("Shown %d frames, dropped %d, late-skipped %d",
                               s.rendererTotalFrames, s.rendererDroppedFrames, s.lateFramesSkipped))
                let edr = self.window?.screen?.maximumExtendedDynamicRangeColorComponentValue ?? 1
                if i.hdr != .SDR { lines.append(L("Display HDR headroom: %.1f×", Double(edr))) }
            }
            if let a = self.tracks.first(where: { $0.trackID == self.selectedAudio }) {
                let shape = a.channels == 1 ? "Mono" : a.channels == 2 ? "Stereo" : a.channels == 6 ? "5.1" : a.channels == 8 ? "7.1" : "\(a.channels)ch"
                let name = "\(a.codec.uppercased()) \(shape)\(a.isAtmos ? " Atmos" : "") \(a.sampleRate) Hz"
                if self.player.usesSystemAudio {
                    let dolby = a.codec == "ac3" || a.codec == "eac3"
                    lines.append(L("Audio: %@ → %@", name,
                                   dolby ? L("system Dolby decoder, spatial audio")
                                         : L("system surround renderer, spatial audio")))
                } else {
                    lines.append(L("Audio: %@ → stereo, output latency %.0f ms",
                                   name, self.player.audioOutputLatency * 1000))
                }
            }
            lines.append(L("Open %.0f ms, first frame %.0f ms, last seek %.0f ms",
                           s.openSeconds * 1000, s.firstFrameSeconds * 1000, s.lastSeekSeconds * 1000))
            lines.append("\(i.container.split(separator: ",").first.map(String.init) ?? i.container)  \(String(format: "%.1f", Double(i.bitRate) / 1_000_000)) Mb/s")
            self.statsText = lines.joined(separator: "\n")
        }
    }

    private func updateNowPlaying() {
        NowPlaying.shared.update(model: self)
    }

    /// Per display frame, from the view's display link.
    func frameTick() {
        guard hasMedia else { return }
        let t = player.currentTime
        if (controlsVisible || showStats) && scrubTime == nil && abs(t - time) >= 0.1 { time = t }
    }
}

// MARK: - helpers

func formatTime(_ seconds: Double) -> String {
    let s = Int(max(0, seconds).rounded(.down))
    let h = s / 3600, m = (s % 3600) / 60, sec = s % 60
    return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%d:%02d", m, sec)
}

func formatSpan(_ seconds: Double) -> String {
    seconds >= 60 ? L("%d min", Int(seconds / 60)) : L("%d s", Int(seconds))
}

func formatRate(_ r: Float) -> String {
    let s = String(format: "%.2f", r)
    let trimmed = s.hasSuffix("0") ? String(s.dropLast()) : s
    return (trimmed.hasSuffix(".0") ? String(trimmed.dropLast(2)) : trimmed) + "×"
}

func normalizedLanguage(_ code: String) -> String {
    let c = code.lowercased()
    let map = ["chi": "zh", "zho": "zh", "chs": "zh", "cht": "zh", "cmn": "zh", "eng": "en", "jpn": "ja", "kor": "ko",
               "fre": "fr", "fra": "fr", "ger": "de", "deu": "de", "spa": "es", "ita": "it", "rus": "ru", "por": "pt",
               "ara": "ar", "tha": "th", "vie": "vi", "ind": "id", "tur": "tr", "pol": "pl", "dut": "nl", "nld": "nl",
               "swe": "sv", "dan": "da", "nor": "no", "fin": "fi", "hin": "hi", "heb": "he", "ukr": "uk", "gre": "el",
               "ell": "el", "cze": "cs", "ces": "cs", "hun": "hu", "rum": "ro", "ron": "ro"]
    if let m = map[c] { return m }
    return String(c.prefix(2))
}

extension Double {
    func rounded(toPlaces places: Int) -> Double {
        let p = pow(10.0, Double(places))
        return (self * p).rounded() / p
    }
}

/// Remembers where each file was left, so opening it again continues from there.
struct ResumeStore {
    private let url: URL
    private var entries: [String: [String: Double]] = [:]

    init() {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Sheer")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        url = dir.appendingPathComponent("resume.json")
        if let data = try? Data(contentsOf: url),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: [String: Double]] {
            entries = obj
        }
    }

    func position(for file: URL) -> Double { entries[file.standardizedFileURL.path]?["t"] ?? 0 }

    mutating func set(_ t: Double, for file: URL) {
        entries[file.standardizedFileURL.path] = ["t": t, "at": Date().timeIntervalSince1970]
        if entries.count > 500 {
            // Keep the 400 most recent.
            let keep = entries.sorted { ($0.value["at"] ?? 0) > ($1.value["at"] ?? 0) }.prefix(400)
            entries = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
        }
        save()
    }

    mutating func clear(_ file: URL) {
        if entries.removeValue(forKey: file.standardizedFileURL.path) != nil { save() }
    }

    private func save() {
        if let data = try? JSONSerialization.data(withJSONObject: entries) { try? data.write(to: url, options: .atomic) }
    }
}
