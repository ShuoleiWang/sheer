// Test harness for the playback engine. Opens a small muted window, runs one scenario, prints what it measured.
//
//   sheercli check <files...>
//   sheercli play  <file> [seconds] [rate]
//   sheercli seek  <file>
//   sheercli step  <file>
//   sheercli shot  <file> <time> <out.png>
//   sheercli subs  <file> <time> [trackID | path-to-subtitle]
//   sheercli thumb <file> <time> <out.png>
//   sheercli info  <file>

import AppKit
import AVFoundation
import SheerCore

final class Harness: NSObject, SheerPlayerDelegate {
    let player = SheerPlayer()
    var onOpen: ((Error?) -> Void)?
    var onSeek: (() -> Void)?
    var onEnd: (() -> Void)?
    var ended = false

    func playerDidOpen(_ player: SheerPlayer) { onOpen?(nil); onOpen = nil }
    func player(_ player: SheerPlayer, didFailWithError error: Error) { onOpen?(error); onOpen = nil }
    func playerDidFinishSeek(_ player: SheerPlayer) { let f = onSeek; onSeek = nil; f?() }
    func playerDidReachEnd(_ player: SheerPlayer) { ended = true; onEnd?() }

    @MainActor func open(_ url: URL, paused: Bool, start: Double = 0) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            onOpen = { err in if let err { c.resume(throwing: err) } else { c.resume() } }
            player.open(url, startTime: start, paused: paused)
        }
    }

    @MainActor func seek(_ t: Double, exact: Bool) async -> Double {
        let t0 = CACurrentMediaTime()
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            onSeek = { c.resume() }
            player.seek(to: t, exact: exact)
        }
        return CACurrentMediaTime() - t0
    }

    @MainActor func stats() async -> SheerPlaybackStats {
        await withCheckedContinuation { c in player.loadStats { c.resume(returning: $0) } }
    }
}

@MainActor func sleep(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }

func savePNG(_ image: CGImage, to path: String) {
    let url = URL(fileURLWithPath: path)
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else { return }
    CGImageDestinationAddImage(dest, image, nil)
    CGImageDestinationFinalize(dest)
}

func fmt(_ v: Double, _ digits: Int = 3) -> String { String(format: "%.\(digits)f", v) }

@MainActor func describe(_ p: SheerPlayer) {
    guard let i = p.info else { return }
    let hdr = ["SDR", "HDR10", "HLG", "DolbyVision"][i.hdr.rawValue]
    print("container=\(i.container) duration=\(fmt(i.duration)) bitrate=\(i.bitRate)")
    print("video=\(i.videoCodec) \(i.width)x\(i.height) display=\(Int(i.displaySize.width))x\(Int(i.displaySize.height)) fps=\(fmt(i.frameRate)) depth=\(i.bitDepth) pix=\(i.pixelFormat) color=[\(i.colorDescription)] hdr=\(hdr) dv=\(i.dolbyVisionProfile) rot=\(i.rotation) interlaced=\(i.interlaced) hw=\(i.hardwareDecoding)")
    for t in p.tracks {
        let kind = ["video", "audio", "sub"][t.kind.rawValue]
        print("  track \(t.trackID) \(kind) \(t.codec) lang=\(t.language ?? "-") title=\(t.title ?? "-") ch=\(t.channels) default=\(t.isDefault) forced=\(t.isForced) ext=\(t.isExternal)")
    }
    print("selected audio=\(p.selectedAudioTrackID) sub=\(p.selectedSubtitleTrackID) seekable=\(p.isSeekable)")
}

func pad(_ s: String, _ n: Int) -> String { s.count >= n ? s : s + String(repeating: " ", count: n - s.count) }

/// Opens every file, plays it, seeks and steps, and holds the results against what they should be.
@MainActor func check(_ h: Harness, _ files: [String]) async -> Int32 {
    let p = h.player
    var bad = 0
    print(pad("file", 24) + pad("video", 28) + pad("decode", 8) + pad("first frame", 13) + pad("exact seek", 12)
          + pad("landing", 10) + pad("step", 7) + pad("dropped", 9) + "result")
    await sleep(0.8)    // let the audio device wake, as it has in an app that is already open
    for path in files {
        let file = URL(fileURLWithPath: path)
        var problems: [String] = []
        let before = await h.stats()        // the renderer counts drops over the life of the process
        do { try await h.open(file, paused: false) } catch {
            print(pad(file.lastPathComponent, 24) + "cannot open: \(error.localizedDescription)")
            bad += 1
            continue
        }
        await sleep(1.2)
        let t0 = p.currentTime, w0 = CACurrentMediaTime()
        await sleep(0.8)
        let speed = (p.currentTime - t0) / (CACurrentMediaTime() - w0)
        if abs(speed - 1) > 0.03 { problems.append("clock runs at \(fmt(speed, 2))x") }
        let s = await h.stats()
        let dropped = s.rendererDroppedFrames - before.rendererDroppedFrames + s.lateFramesSkipped
        if dropped > 1 { problems.append("frames lost") }
        p.pause()

        var times: [Double] = [], worst = 0.0
        for f in [0.5, 0.15, 0.8, 0.35, 0.65] {
            let t = p.duration * f
            times.append(await h.seek(t, exact: true))
            await sleep(0.04)
            worst = max(worst, abs(p.currentTime - t))
        }
        times.sort()
        let fps = p.info?.frameRate ?? 0
        let frame = fps > 0 ? 1 / fps : 0.04
        if worst > (p.hasVideo ? 0.002 : 0.03) { problems.append("seek misses by \(fmt(worst * 1000, 1)) ms") }

        var step = "-"
        if p.hasVideo {
            let a = p.currentTime
            p.stepFrame(1)
            await sleep(0.15)
            let b = p.currentTime
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in h.onSeek = { c.resume() }; p.stepFrame(-1) }
            await sleep(0.05)
            let c = p.currentTime
            // Interlaced video steps by field; everything else must move by exactly one frame.
            let interlaced = p.info?.interlaced ?? false
            let ok = interlaced ? (b > a && c < b) : (b - a > 0 && b - a < frame * 1.05 && abs(b - c - frame) < 0.0025)
            step = ok ? "±1" : "off"
            if !ok { problems.append("step moved \(fmt((b - a) * 1000, 1)) / \(fmt((c - b) * 1000, 1)) ms") }
        }
        let i = p.info
        let video = p.hasVideo ? "\(i?.videoCodec ?? "?") \(i?.width ?? 0)x\(i?.height ?? 0) \(fmt(fps, fps == fps.rounded() ? 0 : 2))" : "-"
        // Dolby Vision is decoded by the system after we hand it over, so our own times would flatter it.
        let handedOver = i?.dolbyVisionRendered ?? false
        let decode = handedOver ? "system" : !p.hasVideo ? "-" : (i?.hardwareDecoding ?? false) ? "GPU" : "CPU"
        print(pad(file.lastPathComponent, 24) + pad(video, 28) + pad(decode, 8)
              + pad(p.hasVideo && !handedOver ? "\(fmt(s.firstFrameSeconds * 1000, 0)) ms" : "-", 13) + pad(handedOver ? "-" : "\(fmt(times[2] * 1000, 0)) ms", 12)
              + pad("\(fmt(worst * 1000, 1)) ms", 10) + pad(step, 7) + pad("\(dropped)", 9)
              + (problems.isEmpty ? "ok" : "FAILED: " + problems.joined(separator: ", ")))
        if !problems.isEmpty { bad += 1 }
    }
    p.close()
    print(bad == 0 ? "\nAll \(files.count) files passed." : "\n\(bad) of \(files.count) files failed.")
    return bad == 0 ? 0 : 1
}

@MainActor func run(_ args: [String]) async -> Int32 {
    guard args.count >= 2 else { print("usage: sheercli <check|play|seek|step|shot|subs|thumb|info> <file> ..."); return 2 }
    let cmd = args[0]
    let url = args[1].contains("://") ? URL(string: args[1])! : URL(fileURLWithPath: args[1])

    let h = Harness()
    h.player.delegate = h
    h.player.muted = true
    if ProcessInfo.processInfo.environment["SHEER_NO_DV"] != nil { h.player.dolbyVisionEnabled = false }
    if ProcessInfo.processInfo.environment["SHEER_NO_SURROUND"] != nil { h.player.surroundEnabled = false }

    let window = NSWindow(contentRect: NSRect(x: 40, y: 40, width: 640, height: 360),
                          styleMask: [.titled], backing: .buffered, defer: false)
    window.title = "sheercli"
    let view = NSView(frame: window.contentLayoutRect)
    view.wantsLayer = true
    view.layer?.backgroundColor = NSColor.black.cgColor
    h.player.videoLayer.frame = view.bounds
    h.player.videoLayer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
    view.layer?.addSublayer(h.player.videoLayer)
    window.contentView = view
    window.orderFrontRegardless()

    if cmd == "thumb" {
        guard args.count >= 4, let t = Double(args[2]) else { return 2 }
        let th = SheerThumbnailer(url: url)
        let t0 = CACurrentMediaTime()
        let ok: Bool = await withCheckedContinuation { c in
            th.requestImage(atTime: t, maxWidth: 320) { img, actual in
                if let img {
                    savePNG(img, to: args[3])
                    print("thumb \(img.width)x\(img.height) at=\(fmt(actual)) took=\(fmt(CACurrentMediaTime() - t0))")
                }
                c.resume(returning: img != nil)
            }
        }
        let t1 = CACurrentMediaTime()
        let ok2: Bool = await withCheckedContinuation { c in
            th.requestImage(atTime: t + 30, maxWidth: 320) { img, actual in
                print("thumb2 at=\(fmt(actual)) took=\(fmt(CACurrentMediaTime() - t1))")
                c.resume(returning: img != nil)
            }
        }
        th.invalidate()
        return ok && ok2 ? 0 : 1
    }

    if cmd == "check" { return await check(h, Array(args.dropFirst())) }

    do {
        try await h.open(url, paused: cmd != "play")
    } catch {
        print("OPEN FAILED: \(error.localizedDescription)")
        return 1
    }
    let p = h.player

    switch cmd {
    case "info":
        await sleep(0.3)
        describe(p)
        let s = await h.stats()
        print("open=\(fmt(s.openSeconds)) firstFrame=\(fmt(s.firstFrameSeconds))")

    case "play":
        let seconds = args.count > 2 ? Double(args[2]) ?? 5 : 5
        let rate = args.count > 3 ? Float(args[3]) ?? 1 : 1
        if rate != 1 { p.rate = rate }
        describe(p)
        let wall0 = CACurrentMediaTime()
        var samples: [(Double, Double)] = []
        // When does the clock actually start moving?
        var movedAt = -1.0
        while CACurrentMediaTime() - wall0 < 2 {
            await sleep(0.005)
            if p.currentTime > 0.02 { movedAt = CACurrentMediaTime() - wall0 - p.currentTime; break }
        }
        print("clock started \(fmt(movedAt * 1000, 0)) ms after open returned")
        var maxEDR: CGFloat = 1
        while CACurrentMediaTime() - wall0 < seconds && !h.ended {
            await sleep(0.25)
            samples.append((CACurrentMediaTime() - wall0, p.currentTime))
            maxEDR = max(maxEDR, window.screen?.maximumExtendedDynamicRangeColorComponentValue ?? 1)
        }
        if args.count > 4, args[4] == "resume" {
            for _ in 0..<3 {
                p.pause()
                await sleep(args.count > 5 ? Double(args[5]) ?? 0.6 : 0.6)
                let before = p.currentTime
                let w = CACurrentMediaTime()
                p.play()
                var lat = -1.0
                while CACurrentMediaTime() - w < 2 {
                    await sleep(0.004)
                    if p.currentTime - before > 0.02 { lat = CACurrentMediaTime() - w - (p.currentTime - before); break }
                }
                print("resume latency \(fmt(lat * 1000, 0)) ms")
                await sleep(0.7)
            }
        }
        let s = await h.stats()
        // Clock rate over the second half, when startup no longer matters.
        if samples.count >= 6 {
            let a = samples[samples.count / 2], b = samples[samples.count - 1]
            print("clockRate=\(fmt((b.1 - a.1) / (b.0 - a.0)))")
        }
        print("played wall=\(fmt(CACurrentMediaTime() - wall0)) media=\(fmt(p.currentTime)) ended=\(h.ended)")
        print("open=\(fmt(s.openSeconds)) firstFrame=\(fmt(s.firstFrameSeconds)) decoded=\(s.decodedFrames) late=\(s.lateFramesSkipped) rTotal=\(s.rendererTotalFrames) rDropped=\(s.rendererDroppedFrames) rOptimized=\(s.rendererOptimizedFrames) rDelay=\(fmt(s.rendererFrameDelay)) hw=\(p.info?.hardwareDecoding ?? false)")
        print("audioRoute=[\(p.audioRoute)] systemAudio=\(p.usesSystemAudio) dolbyVision=\(p.info?.dolbyVisionRendered ?? false)")
        print("screenEDRmax=\(fmt(Double(maxEDR), 2)) potential=\(fmt(Double(window.screen?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 1), 2)) audioStatus=\(p.hasAudio)")

    case "reopen":
        // Steady state: how fast does the next file start once the process is warm?
        await sleep(1.0)
        for path in args.dropFirst(1) {
            let u = URL(fileURLWithPath: path)
            let w = CACurrentMediaTime()
            do { try await h.open(u, paused: false) } catch { print("OPEN FAILED \(path)"); continue }
            var moved = -1.0
            while CACurrentMediaTime() - w < 3 {
                await sleep(0.004)
                if p.currentTime > 0.02 { moved = CACurrentMediaTime() - w - p.currentTime; break }
            }
            await sleep(0.6)
            let s = await h.stats()
            print("\(u.lastPathComponent): open=\(fmt(s.openSeconds * 1000, 0)) ms firstFrame=\(fmt(s.firstFrameSeconds * 1000, 0)) ms playing after \(fmt(moved * 1000, 0)) ms hw=\(p.info?.hardwareDecoding ?? false) late=\(s.lateFramesSkipped)")
        }

    case "seek":
        describe(p)
        let d = p.duration
        var exactTimes: [Double] = [], fastTimes: [Double] = []
        for f in [0.5, 0.1, 0.9, 0.3, 0.7, 0.05, 0.6, 0.95, 0.2, 0.8] {
            let t = d * f
            let dt = await h.seek(t, exact: true)
            exactTimes.append(dt)
            await sleep(0.05)
            let err = p.currentTime - t
            print("exact seek to \(fmt(t)) took \(fmt(dt * 1000, 1)) ms, landed \(fmt(p.currentTime)) (err \(fmt(err * 1000, 1)) ms)")
        }
        for f in [0.45, 0.15, 0.85, 0.35, 0.65] {
            let t = d * f
            let dt = await h.seek(t, exact: false)
            fastTimes.append(dt)
            await sleep(0.05)
            print("keyframe seek to \(fmt(t)) took \(fmt(dt * 1000, 1)) ms, landed \(fmt(p.currentTime))")
        }
        // Scrubbing: a burst of seeks; only the last has to land.
        let t0 = CACurrentMediaTime()
        for i in 0..<30 { p.seek(to: d * (0.2 + 0.02 * Double(i)), exact: false); await sleep(0.008) }
        _ = await h.seek(d * 0.5, exact: true)
        await sleep(0.05)
        print("scrub burst settled in \(fmt((CACurrentMediaTime() - t0) * 1000, 1)) ms at \(fmt(p.currentTime)) (want \(fmt(d * 0.5)))")
        exactTimes.sort(); fastTimes.sort()
        print("exact median=\(fmt(exactTimes[exactTimes.count / 2] * 1000, 1)) ms max=\(fmt(exactTimes.last! * 1000, 1)) ms; keyframe median=\(fmt(fastTimes[fastTimes.count / 2] * 1000, 1)) ms")
        // Resume after seek: the clock must run again.
        p.play()
        await sleep(1.0)
        print("after play 1s: time=\(fmt(p.currentTime)) (want ~\(fmt(d * 0.5 + 1.0)))")

    case "step":
        let fps = p.info?.frameRate ?? 30
        _ = await h.seek(min(2.0, p.duration / 2), exact: true)
        await sleep(0.1)
        var last = p.currentTime
        print("start \(fmt(last, 4)) fps=\(fmt(fps))")
        var fwd: [Double] = []
        for _ in 0..<10 {
            p.stepFrame(1)
            await sleep(0.08)
            fwd.append(p.currentTime - last)
            last = p.currentTime
        }
        print("forward deltas(ms): " + fwd.map { fmt($0 * 1000, 1) }.joined(separator: " "))
        var back: [Double] = []
        for _ in 0..<6 {
            let t0 = CACurrentMediaTime()
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                h.onSeek = { c.resume() }
                p.stepFrame(-1)
            }
            await sleep(0.03)
            back.append(p.currentTime - last)
            last = p.currentTime
            print("back step took \(fmt((CACurrentMediaTime() - t0) * 1000, 1)) ms -> \(fmt(last, 4))")
        }
        print("backward deltas(ms): " + back.map { fmt($0 * 1000, 1) }.joined(separator: " "))

    case "shot":
        guard args.count >= 4, let t = Double(args[2]) else { return 2 }
        let dt = await h.seek(t, exact: true)
        await sleep(0.3)
        if let img = p.copyCurrentFrameImage() {
            savePNG(img, to: args[3])
            print("shot \(img.width)x\(img.height) at \(fmt(p.currentTime)) seek=\(fmt(dt * 1000, 1)) ms")
        } else {
            print("no frame")
            return 1
        }

    case "subs":
        guard args.count >= 3, let t = Double(args[2]) else { return 2 }
        describe(p)
        if args.count > 3 {
            if let id = Int(args[3]) { p.selectSubtitleTrack(id) }
            else {
                let id = p.addExternalSubtitle(URL(fileURLWithPath: args[3]))
                print("external track id=\(id)")
                p.selectSubtitleTrack(id)
            }
            await sleep(0.3)
        }
        _ = await h.seek(t, exact: true)
        await sleep(0.5)
        let cues = p.subtitleCues(atTime: t)
        print("cues at \(fmt(t)): \(cues.count) (selected=\(p.selectedSubtitleTrackID))")
        for c in cues {
            let text = c.runs.map { r in
                var s = r.text
                if r.italic { s = "<i>\(s)</i>" }
                if r.bold { s = "<b>\(s)</b>" }
                return s
            }.joined()
            let img = c.image.map { "image \($0.width)x\($0.height) rect=\(c.imageRect)" } ?? ""
            print("  [\(fmt(c.start))–\(fmt(c.end))] an=\(c.alignment) pos=\(c.hasPosition ? "\(c.position)" : "-") styled=\(c.styled) script=\(c.scriptSize) \(text.debugDescription) \(img)")
        }

    default:
        print("unknown command")
        return 2
    }
    p.close()
    return 0
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let cliArgs = Array(CommandLine.arguments.dropFirst())
Task { @MainActor in
    let code = await run(cliArgs)
    exit(code)
}
app.run()
