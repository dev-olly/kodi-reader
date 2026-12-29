import AppKit
import FluidAudio
import ReaderUI
import SwiftUI

/// A persistent listening surface that shares the reader's palette and type scale.
struct ReadAloudPlayerBar: View {
    @Bindable var narration: ReadAloudController
    let title: String
    let subtitle: String
    let cover: NSImage?
    let theme: ReaderTheme
    @Binding var followText: Bool
    let bookmarked: Bool
    let bookmarks: [ListeningHistory.Place]
    let chapters: [String]
    let chapterIndex: Int
    let onBookmark: () -> Void
    let onJump: (ListeningHistory.Place) -> Void
    let onChapter: (Int) -> Void
    let onPlay: () -> Void
    let onClose: () -> Void

    @State private var showingVoices = false
    @State private var showingSpeed = false

    var body: some View {
        VStack(spacing: 0) {
            ReadAloudTimeline(narration: narration, theme: theme)
                .id(chapterIndex)
                .padding(.top, 7)

            ViewThatFits(in: .horizontal) {
                wideBar(compact: false)
                wideBar(compact: true)
                stackedBar
            }
            .padding(.top, 5)
            .padding(.bottom, 14)
        }
        .padding(.horizontal, 20)
        .foregroundStyle(theme.uiForeground)
        .background(theme.uiBackground)
        .overlay(alignment: .top) { theme.border.opacity(0.8).frame(height: 1) }
        .tint(theme.accent)
        .accessibilityIdentifier("read-aloud-player")
    }

    private func wideBar(compact: Bool) -> some View {
        HStack(spacing: compact ? 12 : 20) {
            chapterButton
                .frame(minWidth: 150, idealWidth: compact ? 198 : 284, maxWidth: .infinity, alignment: .leading)
            transport
            HStack(spacing: compact ? 6 : 11) {
                speedButton
                sleepButton
                followButton
                bookmarkButtons
                if !compact {
                    Rectangle().fill(theme.border).frame(width: 1, height: 20)
                }
                voiceButton(compact: compact)
                closeButton
            }
            .fixedSize()
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    private var stackedBar: some View {
        VStack(spacing: 9) {
            HStack(spacing: 8) {
                chapterButton.frame(maxWidth: .infinity, alignment: .leading)
                sleepButton
                bookmarkButtons
                closeButton
            }
            HStack(spacing: 8) {
                speedButton.frame(maxWidth: .infinity, alignment: .leading)
                transport
                HStack(spacing: 6) {
                    followButton
                    voiceButton(compact: true)
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
    }

    private var chapterButton: some View {
        Menu {
            ForEach(chapters.indices, id: \.self) { index in
                Button { onChapter(index) } label: {
                    if index == chapterIndex {
                        Label(chapters[index], systemImage: "checkmark")
                    } else {
                        Text(chapters[index])
                    }
                }
            }
        } label: {
            bookIdentity
                .contentShape(.rect)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .disabled(chapters.isEmpty)
        .help("\(title)\n\(status)\nChoose a chapter")
        .accessibilityLabel("Choose a chapter")
        .accessibilityValue("\(title), \(status)")
    }

    private var bookIdentity: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 4).fill(theme.surface)
                if let cover {
                    Image(nsImage: cover).resizable().scaledToFill()
                } else {
                    Image(systemName: "book.closed")
                        .font(.system(size: 18, weight: .light))
                        .foregroundStyle(theme.accent.opacity(0.8))
                }
            }
            .frame(width: 35, height: 46)
            .clipShape(.rect(cornerRadius: 4))
            .overlay { RoundedRectangle(cornerRadius: 4).strokeBorder(theme.border.opacity(0.7), lineWidth: 0.5) }
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text(title)
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(theme.muted)
                }
                HStack(spacing: 6) {
                    if narration.phase == .playing {
                        Circle().fill(theme.accent).frame(width: 4, height: 4)
                    } else if case .failed = narration.phase {
                        Image(systemName: "exclamationmark.circle").foregroundStyle(.orange)
                    }
                    Text(status)
                        .font(.system(size: 11))
                        .foregroundStyle(theme.muted)
                        .lineLimit(1)
                        .help(status)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var status: String {
        switch narration.phase {
        case .preparing: return narration.hasSession ? subtitle : "Preparing your audio…"
        case .failed(let message): return message
        case .idle: return narration.isFinished ? "Listening complete" : subtitle
        case .playing, .paused: return subtitle
        }
    }

    private var playLabel: String {
        switch narration.phase {
        case .preparing: return "Preparing narration"
        case .playing: return "Pause narration"
        case .paused: return "Resume narration"
        case .failed: return "Retry narration"
        case .idle: return narration.isFinished ? "Replay chapter" : "Play narration"
        }
    }

    private var transport: some View {
        HStack(spacing: 10) {
            iconButton("backward.end.fill", label: "Previous passage", size: 14) { narration.movePassage(-1) }
                .disabled(!narration.hasSession || narration.passageIndex == 0)

            iconButton("gobackward.15", label: "Back 15 seconds") { narration.skip(by: -15) }
                .disabled(!narration.hasSession)

            Button(action: onPlay) {
                ZStack {
                    Circle().fill(theme.accent)
                    if narration.phase == .preparing {
                        ProgressView().controlSize(.small).tint(theme.uiBackground)
                    } else if case .failed = narration.phase {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(theme.uiBackground)
                    } else {
                        Image(systemName: narration.phase == .playing ? "pause.fill" : "play.fill")
                            .font(.system(size: 17, weight: .semibold))
                            .offset(x: narration.phase == .playing ? 0 : 1)
                            .foregroundStyle(theme.uiBackground)
                    }
                }
                .frame(width: 44, height: 44)
                .contentShape(.circle)
            }
            .buttonStyle(.plain)
            .disabled(narration.phase == .preparing)
            .help(playLabel + " · Space")
            .accessibilityLabel(playLabel)

            iconButton("goforward.30", label: "Forward 30 seconds") { narration.skip(by: 30) }
                .disabled(!narration.hasSession)
            iconButton("forward.end.fill", label: "Next passage", size: 14) { narration.movePassage(1) }
                .disabled(narration.passageIndex + 1 >= narration.durations.count)
        }
    }

    private var speedButton: some View {
        Button { showingSpeed.toggle() } label: {
            Text(narration.rate.formatted(.number.precision(.fractionLength(0...2))) + "×")
                .font(.system(size: 12, weight: .medium, design: .rounded))
                .monospacedDigit()
                .frame(width: 38, height: 30)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help("Playback speed")
        .accessibilityLabel("Playback speed")
        .accessibilityValue(narration.rate.formatted(.number.precision(.fractionLength(0...2))) + "×")
        .popover(isPresented: $showingSpeed, arrowEdge: .top) { speedPicker }
    }

    private var followButton: some View {
        Button { followText.toggle() } label: {
            Image(systemName: "text.line.first.and.arrowtriangle.forward")
                .font(.system(size: 15, weight: .regular))
                .foregroundStyle(followText ? theme.accent : theme.muted)
                .frame(width: 30, height: 30)
                .background(followText ? theme.accent.opacity(0.09) : .clear, in: .rect(cornerRadius: 7))
        }
        .buttonStyle(.plain)
        .help(followText ? "Following the spoken text" : "Return to audio and follow text")
        .accessibilityLabel("Follow spoken text")
        .accessibilityAddTraits(followText ? .isSelected : [])
    }

    private var sleepButton: some View {
        Menu {
            if let until = narration.sleepUntil {
                Text("Pauses at \(until.formatted(date: .omitted, time: .shortened))")
                Button("Turn Off Timer") { narration.setSleepMinutes(0) }
                Divider()
            }
            ForEach([5, 10, 15, 30, 60], id: \.self) { minutes in
                Button("\(minutes) minutes") { narration.setSleepMinutes(minutes) }
            }
        } label: {
            Group {
                if let until = narration.sleepUntil {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        VStack(spacing: 2) {
                            Image(systemName: "moon.zzz.fill").font(.system(size: 13))
                            Text(listeningTime(ceil(until.timeIntervalSince(context.date))))
                                .font(.system(size: 9, weight: .medium)).monospacedDigit()
                        }
                        .foregroundStyle(theme.accent)
                    }
                } else {
                    Image(systemName: "moon.zzz").font(.system(size: 16))
                }
            }
            .frame(width: 36, height: 32)
            .contentShape(.rect)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .disabled(!narration.isActive)
        .help("Sleep timer")
        .accessibilityLabel("Sleep timer")
        .accessibilityValue(narration.sleepUntil.map { "Pauses at " + $0.formatted(date: .omitted, time: .shortened) } ?? "Off")
    }

    private var bookmarkButtons: some View {
        HStack(spacing: 0) {
            iconButton(bookmarked ? "bookmark.fill" : "bookmark",
                       label: bookmarked ? "Remove listening bookmark" : "Bookmark passage",
                       size: 15, action: onBookmark)
                .foregroundStyle(bookmarked ? theme.accent : theme.uiForeground)
                .disabled(!narration.hasSession || (narration.phase != .playing && narration.phase != .paused))

            Menu {
                if bookmarks.isEmpty {
                    Text("No listening bookmarks")
                }
                ForEach(bookmarks) { place in
                    Button(place.label) { onJump(place) }
                }
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(theme.muted)
                    .frame(width: 18, height: 32)
                    .contentShape(.rect)
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .help("Listening bookmarks")
            .accessibilityLabel("Listening bookmarks")
        }
    }

    private func voiceButton(compact: Bool) -> some View {
        Button { showingVoices.toggle() } label: {
            HStack(spacing: 8) {
                voiceAvatar(narration.voice, size: 28)
                if !compact {
                    Text(voiceName(narration.voice)).font(.system(size: 12, weight: .medium))
                    Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold)).foregroundStyle(theme.muted)
                }
            }
            .padding(.vertical, 5)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help("Choose narrator")
        .accessibilityLabel("Narrator, " + voiceName(narration.voice))
        .popover(isPresented: $showingVoices, arrowEdge: .top) { voicePicker }
    }

    private var closeButton: some View {
        iconButton("xmark", label: "Close audio player", size: 12, action: onClose)
            .foregroundStyle(theme.muted)
    }

    private func iconButton(_ symbol: String, label: String, size: CGFloat = 19, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size, weight: .regular))
                .frame(width: 30, height: 32)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
    }

    private var speedPicker: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Text("Playback speed").font(.system(size: 13, weight: .semibold))
                Spacer()
                Text(narration.rate.formatted(.number.precision(.fractionLength(0...2))) + "×")
                    .font(.system(size: 13, weight: .medium, design: .rounded)).foregroundStyle(theme.accent)
            }
            Slider(value: $narration.rate, in: 0.5...2, step: 0.05)
                .tint(theme.accent)
                .accessibilityLabel("Playback speed")
            HStack(spacing: 6) {
                ForEach([Float(0.75), 1, 1.25, 1.5, 1.75, 2], id: \.self) { rate in
                    Button {
                        narration.rate = rate
                    } label: {
                        Text(rate.formatted() + "×")
                            .font(.system(size: 11, weight: .medium))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 7)
                            .background(narration.rate == rate ? theme.accent.opacity(0.12) : theme.surface,
                                        in: .rect(cornerRadius: 6))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(18)
        .frame(width: 300)
        .foregroundStyle(theme.uiForeground)
        .background(theme.uiBackground)
    }

    private var voicePicker: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("Choose your narrator").font(.system(size: 13, weight: .semibold)).padding(.bottom, 9)
            ForEach([ParadeeVoice.afHeart, .amPuck, .bfIsabella, .bmFable], id: \.self) { voice in
                Button {
                    narration.voice = voice
                    showingVoices = false
                } label: {
                    HStack(spacing: 12) {
                        voiceAvatar(voice, size: 34)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(voiceName(voice)).font(.system(size: 12, weight: .medium))
                            Text(voiceDescription(voice)).font(.system(size: 10)).foregroundStyle(theme.muted)
                        }
                        Spacer()
                        if narration.voice == voice {
                            Image(systemName: "checkmark").font(.system(size: 12, weight: .semibold)).foregroundStyle(theme.accent)
                        }
                    }
                    .padding(9)
                    .background(narration.voice == voice ? theme.surface : .clear, in: .rect(cornerRadius: 9))
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(15)
        .frame(width: 250)
        .foregroundStyle(theme.uiForeground)
        .background(theme.uiBackground)
    }

    private func voiceAvatar(_ voice: ParadeeVoice, size: CGFloat) -> some View {
        Text(String(voiceName(voice).prefix(1)))
            .font(.system(size: size * 0.4, weight: .medium, design: .serif))
            .foregroundStyle(theme.accent)
            .frame(width: size, height: size)
            .background(theme.accent.opacity(0.10), in: .circle)
            .overlay { Circle().strokeBorder(theme.accent.opacity(0.12), lineWidth: 0.5) }
            .accessibilityHidden(true)
    }

    private func voiceName(_ voice: ParadeeVoice) -> String {
        switch voice {
        case .afHeart: return "Heart"
        case .amPuck: return "Puck"
        case .bfIsabella: return "Isabella"
        case .bmFable: return "Fable"
        }
    }

    private func voiceDescription(_ voice: ParadeeVoice) -> String {
        switch voice {
        case .afHeart: return "Warm & clear · American"
        case .amPuck: return "Bright & easygoing · American"
        case .bfIsabella: return "Soft & measured · British"
        case .bmFable: return "Rich & expressive · British"
        }
    }
}

private func listeningTime(_ seconds: TimeInterval) -> String {
    let value = Int(max(0, seconds))
    if value >= 3600 {
        return String(format: "%d:%02d:%02d", value / 3600, value / 60 % 60, value % 60)
    }
    return String(format: "%d:%02d", value / 60, value % 60)
}

/// Keep clock ticks local to the timeline. Hover previews the destination
/// and a drag makes a single seek when the listener releases the pointer.
private struct ReadAloudTimeline: View {
    let narration: ReadAloudController
    let theme: ReaderTheme
    @GestureState private var scrubbed: Double?
    @State private var hovered: Double?

    var body: some View {
        let duration = narration.duration
        let rate = Double(narration.rate)
        let progress = duration > 0 ? min(1, max(0, narration.elapsed / duration)) : 0
        let position = (scrubbed ?? progress) * duration
        let remaining = max(0, duration - position) / rate
        HStack(spacing: 12) {
            Text(listeningTime(position / rate))
                .frame(minWidth: 34, alignment: .leading)
            track(progress: progress, duration: duration)
                .frame(height: 20)
                .accessibilityElement()
                .accessibilityLabel("Listening progress")
                .accessibilityValue("\(listeningTime(position / rate)) of \(listeningTime(duration / rate))")
                .accessibilityAdjustableAction { direction in
                    narration.skip(by: direction == .increment ? 15 : -15)
                }
                .disabled(duration <= 0)
            Text((narration.hasEstimatedDuration ? "≈ " : "−") + listeningTime(remaining))
                .frame(minWidth: 38, alignment: .trailing)
                .help(narration.hasEstimatedDuration ? "Estimated time remaining in this chapter" : "Time remaining in this chapter")
        }
        .font(.system(size: 10, weight: .medium, design: .monospaced))
        .foregroundStyle(theme.muted)
    }

    private func track(progress: Double, duration: TimeInterval) -> some View {
        GeometryReader { geometry in
            let width = max(1, geometry.size.width)
            let position = width * (scrubbed ?? progress)
            let preview = scrubbed ?? hovered
            ZStack(alignment: .leading) {
                Capsule().fill(theme.border).frame(height: 4)
                Capsule().fill(theme.accent).frame(width: position, height: 4)
                if let preview, duration > 0 {
                    Circle().fill(theme.accent).frame(width: 10, height: 10)
                        .offset(x: position - 5)
                    Text(listeningTime(preview * duration / Double(narration.rate)))
                        .foregroundStyle(theme.uiBackground)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(theme.uiForeground, in: .rect(cornerRadius: 6))
                        .fixedSize()
                        .frame(width: 66)
                        .offset(x: min(max(0, width * preview - 33), max(0, width - 66)), y: -22)
                        .allowsHitTesting(false)
                }
            }
            .frame(width: width, height: geometry.size.height, alignment: .leading)
            .contentShape(.rect)
            .onContinuousHover { phase in
                switch phase {
                case .active(let location): hovered = min(1, max(0, location.x / width))
                case .ended: hovered = nil
                }
            }
            .gesture(DragGesture(minimumDistance: 0)
                .updating($scrubbed) { value, state, _ in
                    state = min(1, max(0, value.location.x / width))
                }
                .onEnded { value in
                    narration.seek(to: min(1, max(0, value.location.x / width)) * duration)
                })
        }
    }
}
