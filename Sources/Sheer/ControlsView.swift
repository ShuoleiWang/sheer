import SwiftUI
import SheerCore

/// Height of the strip at the bottom of the window that takes pointer input when controls are shown.
let controlStripHeight: CGFloat = 74

struct OverlayView: View {
    @ObservedObject var model: PlayerModel

    var body: some View {
        ZStack {
            if model.state == .idle || model.state == .failed { EmptyState(model: model) }

            VStack(spacing: 0) {
                TopBar(model: model)
                Spacer(minLength: 0)
                BottomBar(model: model)
            }
            .opacity(model.controlsVisible && model.hasMedia ? 1 : 0)
            .allowsHitTesting(model.controlsVisible && model.hasMedia)
            .animation(.easeOut(duration: 0.18), value: model.controlsVisible)

            if model.showStats && model.hasMedia {
                VStack {
                    HStack {
                        Text(model.statsText)
                            .readingDirection()
                            // Columns line up in a fixed-width face, but Arabic letters come apart in one.
                            .font(.system(size: 11.5, design: L10n.current == .arabic ? .default : .monospaced))
                            .foregroundStyle(.white.opacity(0.92))
                            .lineSpacing(3)
                            .padding(12)
                            .glassEffect(.regular, in: .rect(cornerRadius: 12))
                        Spacer()
                    }
                    Spacer()
                }
                .padding(.top, 44)
                .padding(.leading, 16)
                .allowsHitTesting(false)
            }

            VStack {
                if let text = model.osd {
                    Text(text)
                        .readingDirection()
                        .font(.system(size: 13, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .glassEffect(.regular, in: .capsule)
                        .transition(.opacity)
                }
                Spacer()
            }
            .padding(.top, 44)
            .animation(.easeOut(duration: 0.15), value: model.osd)
            .allowsHitTesting(false)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea()
        .environment(\.colorScheme, .dark)
        .environment(\.layoutDirection, .leftToRight)
    }
}

private struct EmptyState: View {
    @ObservedObject var model: PlayerModel

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "play.circle")
                .font(.system(size: 44, weight: .ultraLight))
                .foregroundStyle(.white.opacity(0.55))
            if let error = model.errorMessage {
                Text(L("Cannot play"))
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.white.opacity(0.9))
                Text(error)
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.5))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 380)
            } else {
                Text(L("Drop a video here"))
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.white.opacity(0.85))
                Text(L("or press ⌘O to open a file"))
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.45))
            }
        }
        .readingDirection()
        .allowsHitTesting(false)
    }
}

private struct TopBar: View {
    @ObservedObject var model: PlayerModel

    var body: some View {
        HStack(spacing: 8) {
            Text(model.title)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.white.opacity(0.92))
                .lineLimit(1)
                .truncationMode(.middle)
            ForEach(model.badges, id: \.self) { b in
                Text(b)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.75))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(.white.opacity(0.4), lineWidth: 0.75))
                    .fixedSize()
            }
            Spacer(minLength: 0)
        }
        .padding(.leading, model.isFullScreen ? 20 : 78)
        .padding(.trailing, 20)
        .frame(height: 30)
        .padding(.top, model.isFullScreen ? 10 : 0)
        .background(alignment: .top) {
            LinearGradient(colors: [.black.opacity(0.5), .black.opacity(0)], startPoint: .top, endPoint: .bottom)
                .frame(height: 90)
                .allowsHitTesting(false)
        }
        .allowsHitTesting(false)
    }
}

private struct GlyphButton: View {
    let symbol: String
    var size: CGFloat = 15
    let help: String
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size, weight: .medium))
                .foregroundStyle(.white.opacity(hover ? 1 : 0.86))
                .frame(width: 30, height: 30)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(help)
    }
}

private struct BottomBar: View {
    @ObservedObject var model: PlayerModel
    @State private var volumeHover = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                GlyphButton(symbol: model.isPlaying ? "pause.fill" : "play.fill", size: 19,
                            help: L("Play/Pause (Space)")) { model.togglePlay() }
                if model.hasNext {
                    GlyphButton(symbol: "forward.end.fill", size: 13, help: L("Next (⌘→)")) { model.playNext() }
                }
                Button {
                    model.showsRemaining.toggle()
                } label: {
                    Text(timeLabel)
                        .font(.system(size: 12.5, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(.white.opacity(0.9))
                        .padding(.horizontal, 6)
                        .frame(height: 30)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Spacer(minLength: 8)

                if model.rate != 1 {
                    Text(formatRate(model.rate))
                        .font(.system(size: 12.5, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(.white.opacity(0.9))
                        .padding(.trailing, 2)
                }
                if !model.subtitleTracks.isEmpty {
                    Menu {
                        Button { model.selectSubtitle(-1) } label: { check(L("Off"), model.selectedSubtitle < 0) }
                        Divider()
                        ForEach(model.subtitleTracks, id: \.trackID) { t in
                            Button { model.selectSubtitle(t.trackID) } label: { check(model.trackName(t), model.selectedSubtitle == t.trackID) }
                        }
                    } label: {
                        glyph(model.selectedSubtitle >= 0 ? "captions.bubble.fill" : "captions.bubble")
                    }
                    .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                    .help(L("Subtitles (S)"))
                }
                if model.audioTracks.count > 1 {
                    Menu {
                        ForEach(model.audioTracks, id: \.trackID) { t in
                            Button { model.selectAudio(t.trackID) } label: { check(model.trackName(t), model.selectedAudio == t.trackID) }
                        }
                    } label: {
                        glyph("waveform")
                    }
                    .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                    .help(L("Audio track (A)"))
                }
                HStack(spacing: 0) {
                    if volumeHover {
                        ThinSlider(value: Binding(get: { Double(model.muted ? 0 : model.volume) },
                                                  set: { model.setVolume(Float($0), show: false) }))
                            .frame(width: 70, height: 30)
                            .padding(.trailing, 2)
                            .transition(.opacity)
                    }
                    GlyphButton(symbol: volumeSymbol, help: L("Mute (M)")) { model.toggleMute() }
                }
                .onHover { h in withAnimation(.easeOut(duration: 0.12)) { volumeHover = h } }
                Menu {
                    ForEach(PlayerModel.rates, id: \.self) { r in
                        Button { model.setRate(r) } label: { check(formatRate(r), abs(model.rate - r) < 0.001) }
                    }
                } label: {
                    glyph("gauge.with.needle")
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                .help(L("Speed ([ and ])"))
                GlyphButton(symbol: model.isFullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                            size: 13, help: L("Full screen (F)")) { model.onRequestFullScreen?() }
            }
            .padding(.horizontal, 14)
            .frame(height: 34)

            Timeline(model: model)
                .padding(.horizontal, 20)
                .frame(height: 22)
                .padding(.bottom, 8)
        }
        .background(alignment: .bottom) {
            LinearGradient(colors: [.black.opacity(0), .black.opacity(0.6)], startPoint: .top, endPoint: .bottom)
                .frame(height: 140)
                .allowsHitTesting(false)
        }
    }

    private var timeLabel: String {
        let t = model.shownTime
        if model.duration <= 0 { return formatTime(t) }
        return model.showsRemaining ? "\(formatTime(t)) / −\(formatTime(model.duration - t))"
                                    : "\(formatTime(t)) / \(formatTime(model.duration))"
    }

    private var volumeSymbol: String {
        if model.muted || model.volume == 0 { return "speaker.slash.fill" }
        return model.volume < 0.34 ? "speaker.wave.1.fill" : (model.volume < 0.67 ? "speaker.wave.2.fill" : "speaker.wave.3.fill")
    }

    private func glyph(_ name: String) -> some View {
        Image(systemName: name)
            .font(.system(size: 15, weight: .medium))
            .foregroundStyle(.white.opacity(0.86))
            .frame(width: 30, height: 30)
            .contentShape(Rectangle())
    }

    @ViewBuilder private func check(_ title: String, _ on: Bool) -> some View {
        if on { Label(title, systemImage: "checkmark") } else { Text(title) }
    }
}

private struct ThinSlider: View {
    @Binding var value: Double

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.28)).frame(height: 3)
                Capsule().fill(.white).frame(width: max(3, w * value), height: 3)
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { v in
                value = max(0, min(1, Double(v.location.x / w)))
            })
        }
    }
}

private struct Timeline: View {
    @ObservedObject var model: PlayerModel
    @State private var hovering = false
    @State private var dragging = false
    @State private var hoverX: CGFloat = 0

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let progress = model.duration > 0 ? CGFloat(model.shownTime / model.duration) : 0
            let active = hovering || dragging || model.debugHover != nil
            let h: CGFloat = active ? 5 : 3
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.28)).frame(height: h)
                Capsule().fill(.white).frame(width: max(h, w * progress), height: h)
                Circle().fill(.white)
                    .frame(width: 11, height: 11)
                    .offset(x: max(0, min(w - 11, w * progress - 5.5)))
                    .opacity(active ? 1 : 0)
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .animation(.easeOut(duration: 0.1), value: active)
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { v in
                    if !dragging { dragging = true; model.beginScrub() }
                    hoverX = max(0, min(w, v.location.x))
                    let t = Double(hoverX / w) * model.duration
                    model.scrub(to: t)
                    model.hover(at: t)
                }
                .onEnded { _ in
                    dragging = false
                    model.endScrub()
                    if !hovering { model.hover(at: nil) }
                })
            .onContinuousHover { phase in
                switch phase {
                case .active(let p):
                    hovering = true
                    hoverX = max(0, min(w, p.x))
                    if model.duration > 0 { model.hover(at: Double(hoverX / w) * model.duration) }
                case .ended:
                    hovering = false
                    if !dragging { model.hover(at: nil) }
                }
            }
            .overlay(alignment: .topLeading) {
                if active, let t = model.hoverTime, model.duration > 0 {
                    // A fixed box above the bar, slid along with the pointer and kept inside the window.
                    let boxW: CGFloat = 240, boxH: CGFloat = 150
                    let x = model.debugHover.map { CGFloat($0 / model.duration) * w } ?? hoverX
                    Preview(image: model.hoverImage, time: t)
                        .frame(width: boxW, height: boxH, alignment: .bottom)
                        .offset(x: max(-12, min(w - boxW + 12, x - boxW / 2)), y: -(boxH + 6))
                        .allowsHitTesting(false)
                }
            }
        }
    }
}

private struct Preview: View {
    let image: CGImage?
    let time: Double

    var body: some View {
        VStack(spacing: 5) {
            if let image {
                let aspect = CGFloat(image.width) / CGFloat(max(1, image.height))
                let height: CGFloat = 104
                Image(decorative: image, scale: 1)
                    .resizable()
                    .frame(width: min(240, height * aspect), height: min(240, height * aspect) / aspect)
                    .clipShape(RoundedRectangle(cornerRadius: 7))
                    .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(.white.opacity(0.18), lineWidth: 0.5))
                    .shadow(color: .black.opacity(0.45), radius: 10, y: 3)
            }
            Text(formatTime(time))
                .font(.system(size: 11.5, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(.white)
                .padding(.horizontal, 7)
                .padding(.vertical, 2.5)
                .background(.black.opacity(0.55), in: Capsule())
        }
    }
}
