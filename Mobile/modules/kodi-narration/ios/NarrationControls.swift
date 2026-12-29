import AVFoundation
import MediaPlayer
#if os(iOS)
import UIKit
#endif

/// The command handlers and notifications live only for a single chapter.
@MainActor
final class NarrationControls {
    enum Action: Sendable {
        case pause, resume, toggle, interrupted, reset
        #if os(iOS)
        case skip(seconds: Double), seek(seconds: Double)
        #else
        case previous, next
        #endif
    }

    private let title: String
    private let chapter: String
    private var commands: [(MPRemoteCommand, Any)] = []
    private var restoreCommands: [() -> Void] = []
    #if os(iOS)
    private var artwork: MPMediaItemArtwork?
    #endif
    private var observations: [NSObjectProtocol] = []
    private var onAction: ((Action) -> Void)?
    private var active = false

    init(title: String, chapter: String, onAction: @escaping (Action) -> Void) {
        self.title = title
        self.chapter = chapter
        self.onAction = onAction

        #if os(iOS)
        observe(AVAudioSession.interruptionNotification) { note in
            let value = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            return value == AVAudioSession.InterruptionType.began.rawValue ? .interrupted : nil
        }
        observe(AVAudioSession.routeChangeNotification) { note in
            let reason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            return reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue ? .pause : nil
        }
        observe(AVAudioSession.mediaServicesWereResetNotification) { _ in .reset }
        #endif
    }

    private func observe(_ name: Notification.Name, action: @escaping @Sendable (Notification) -> Action?) {
        observations.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) {
            [weak self] note in
            guard let action = action(note) else { return }
            MainActor.assumeIsolated { self?.onAction?(action) }
        })
    }

    func activate() throws {
        #if os(iOS)
        if !active {
            let audio = AVAudioSession.sharedInstance()
            try audio.setCategory(.playback, mode: .spokenAudio)
            try audio.setActive(true)
            active = true
        }
        #endif
        guard commands.isEmpty else { return }
        let center = MPRemoteCommandCenter.shared()
        register(center.playCommand) { _ in .resume }
        register(center.pauseCommand) { _ in .pause }
        register(center.togglePlayPauseCommand) { _ in .toggle }
        #if os(iOS)
        // Track arrows take precedence over interval skips on the Lock Screen.
        enable(center.previousTrackCommand, false)
        enable(center.nextTrackCommand, false)
        registerSkip(center.skipBackwardCommand, seconds: -15)
        registerSkip(center.skipForwardCommand, seconds: 30)
        register(center.changePlaybackPositionCommand) { event in
            guard let time = (event as? MPChangePlaybackPositionCommandEvent)?.positionTime,
                  time.isFinite else { return nil }
            return .seek(seconds: time)
        }
        #else
        register(center.previousTrackCommand) { _ in .previous }
        register(center.nextTrackCommand) { _ in .next }
        #endif
    }

    private func enable(_ command: MPRemoteCommand, _ enabled: Bool) {
        let previous = command.isEnabled
        restoreCommands.append { command.isEnabled = previous }
        command.isEnabled = enabled
    }

    #if os(iOS)
    private func registerSkip(_ command: MPSkipIntervalCommand, seconds: Double) {
        let intervals = command.preferredIntervals
        restoreCommands.append { command.preferredIntervals = intervals }
        command.preferredIntervals = [NSNumber(value: abs(seconds))]
        register(command) { event in
            let interval = (event as? MPSkipIntervalCommandEvent)?.interval ?? abs(seconds)
            guard interval.isFinite, interval > 0 else { return nil }
            return .skip(seconds: seconds < 0 ? -interval : interval)
        }
    }

    func setArtwork(_ image: UIImage) {
        artwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
    }
    #endif

    private func register(_ command: MPRemoteCommand, action: @escaping @Sendable (MPRemoteCommandEvent) -> Action?) {
        enable(command, true)
        let token = command.addTarget { [weak self] event in
            guard let action = action(event) else { return .commandFailed }
            DispatchQueue.main.async { self?.onAction?(action) }
            return .success
        }
        commands.append((command, token))
    }

    func update(rate: Float, elapsed: Double = 0, duration: Double = 0, defaultRate: Float = 1) {
        guard !commands.isEmpty else { return }
        // Publish a chapter clock only on transport changes. iOS advances it
        // from the elapsed time and playback rate between updates.
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title,
            MPMediaItemPropertyArtist: chapter,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
            MPNowPlayingInfoPropertyPlaybackRate: rate
        ]
        #if os(iOS)
        if duration > 0, duration.isFinite, elapsed.isFinite {
            info[MPMediaItemPropertyPlaybackDuration] = duration
            info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = min(duration, max(0, elapsed))
            info[MPNowPlayingInfoPropertyDefaultPlaybackRate] = defaultRate
            info[MPNowPlayingInfoPropertyIsLiveStream] = false
        }
        if let artwork { info[MPMediaItemPropertyArtwork] = artwork }
        #endif
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        #if os(macOS)
        MPNowPlayingInfoCenter.default().playbackState = rate > 0 ? .playing : .paused
        #endif
    }

    func interrupted() { active = false }

    func clear() {
        onAction = nil
        for observation in observations { NotificationCenter.default.removeObserver(observation) }
        observations.removeAll()
        if !commands.isEmpty {
            for (command, token) in commands { command.removeTarget(token) }
            commands.removeAll()
            for restore in restoreCommands { restore() }
            restoreCommands.removeAll()
            #if os(macOS)
            MPNowPlayingInfoCenter.default().playbackState = .stopped
            #endif
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        }
        #if os(iOS)
        artwork = nil
        if active {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            active = false
        }
        #endif
    }
}
