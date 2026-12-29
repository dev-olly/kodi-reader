import AppKit
import AVFoundation
import FluidAudio
import Foundation
import NaturalLanguage
import Observation

/// Owns one listening session, a bounded replay cache, and one passage of lookahead.
@MainActor
@Observable
final class ReadAloudController: NSObject, AVAudioPlayerDelegate {
    enum SourceError: Error { case unsupportedLanguage }

    enum Phase: Equatable {
        case idle, preparing, playing, paused
        case failed(String)
    }

    struct Chapter {
        let passages: [String]
        var index = 0
        var fraction = 0.0
        var title: String?
        var chapter: String?
        var onLoad: @MainActor () -> Void = {}
    }

    private static let renderer = ParadeeRenderer()

    private(set) var phase: Phase = .idle
    private(set) var passageIndex = 0
    private(set) var elapsed: TimeInterval = 0
    private(set) var durations: [TimeInterval] = []
    private(set) var isFinished = false
    private(set) var hasEstimatedDuration = true
    private(set) var sleepUntil: Date?
    var rate: Float = 1 {
        didSet {
            player?.rate = rate
            if phase == .playing { controls?.update(rate: rate) }
        }
    }
    var voice: ParadeeVoice = .afHeart {
        didSet {
            guard voice != oldValue, !texts.isEmpty else { return }
            let fraction = passageProgress
            prefetchTask?.cancel()
            prefetchTask = nil
            prefetchIndex = nil
            cache = [:]
            knownDurations = []
            durations = texts.map(Self.estimatedDuration)
            duration = durations.reduce(0, +)
            if isFinished { elapsed = duration }
            hasEstimatedDuration = true
            guard isActive, !awaitingChapter else { return }
            playPassage(at: passageIndex, fraction: fraction)
        }
    }
    var beforePlayback: (() -> Bool)?
    @ObservationIgnored var onAnalyticsEvent: ((AnalyticsEventName) -> Void)?
    @ObservationIgnored var onAnalyticsActivityChanged: ((AnalyticsFeatureActivity, Bool) -> Void)?
    @ObservationIgnored var onPassageChanged: ((Int?) -> Void)?
    @ObservationIgnored var onProgress: ((Double) -> Void)?
    @ObservationIgnored var onCheckpoint: ((_ index: Int, _ fraction: Double, _ immediate: Bool) -> Void)?
    @ObservationIgnored var onFinished: (() -> Void)?
    @ObservationIgnored var loadNextChapter: (@MainActor () async throws -> Chapter?)?

    var isActive: Bool { phase == .preparing || phase == .playing || phase == .paused }
    var hasSession: Bool { !durations.isEmpty }
    private(set) var duration: TimeInterval = 0
    var progress: Double { duration > 0 ? min(1, elapsed / duration) : 0 }
    var remaining: TimeInterval { max(0, duration - elapsed) / Double(rate) }

    private struct AudioSegment {
        let data: Data
        let duration: TimeInterval
    }

    @ObservationIgnored private var nowPlaying: (title: String, chapter: String)?
    @ObservationIgnored private var controls: NarrationControls?
    @ObservationIgnored private var sleepTask: Task<Void, Never>?
    @ObservationIgnored private var passageStart: TimeInterval = 0
    @ObservationIgnored private var pendingFraction = 0.0
    @ObservationIgnored private var nextCheckpoint: TimeInterval = 0
    @ObservationIgnored private let uptime: () -> TimeInterval
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var progressTask: Task<Void, Never>?
    @ObservationIgnored private var prefetchTask: Task<AudioSegment, Error>?
    @ObservationIgnored private var prefetchIndex: Int?
    @ObservationIgnored private var cache: [Int: AudioSegment] = [:]
    @ObservationIgnored private var knownDurations: Set<Int> = []
    @ObservationIgnored private var texts: [String] = []
    @ObservationIgnored private var awaitingChapter = false
    @ObservationIgnored private var pauseRequested = false
    @ObservationIgnored private var player: AudioPlaybackDevice?
    @ObservationIgnored private let prepare: @MainActor () async throws -> Void
    @ObservationIgnored private let synthesize: @MainActor (String, ParadeeVoice) async throws -> [Float]
    @ObservationIgnored private let makePlayer: @MainActor (Data) throws -> AudioPlaybackDevice
    @ObservationIgnored private let sampleRate: @MainActor () -> Int
    @ObservationIgnored private var analyticsSessionStarted = false
    @ObservationIgnored private var analyticsListeningActive = false
    @ObservationIgnored private var analyticsResumePending = false
    @ObservationIgnored private var sleepObserver: (NotificationCenter, NSObjectProtocol)?

    init(
        prepare: @escaping @MainActor () async throws -> Void = { try await ReadAloudController.renderer.prepare(for: .afHeart) },
        synthesize: @escaping @MainActor (String, ParadeeVoice) async throws -> [Float] = { try await ReadAloudController.renderer.samples($0, voice: $1) },
        playerFactory: @escaping @MainActor (Data) throws -> AudioPlaybackDevice = { try AVAudioPlayer(data: $0) },
        sampleRate: @escaping @MainActor () -> Int = { ReadAloudController.renderer.sampleRate },
        uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.prepare = prepare
        self.synthesize = synthesize
        self.makePlayer = playerFactory
        self.sampleRate = sampleRate
        self.uptime = uptime
        super.init()
        let center = NSWorkspace.shared.notificationCenter
        let observer = center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.stop() }
        }
        sleepObserver = (center, observer)
    }

    deinit {
        sleepTask?.cancel()
        if let (center, observer) = sleepObserver { center.removeObserver(observer) }
    }

    func start(text: @escaping @MainActor () async -> String?) {
        start(chapter: { Chapter(passages: Self.passages(in: await text() ?? "")) })
    }

    func start(chapter: @escaping @MainActor () async throws -> Chapter?) {
        guard beforePlayback?() != false else { return }
        stop()
        phase = .preparing
        task = Task { [weak self] in
            do {
                try Task.checkCancellation()
                let result = try await chapter()
                guard let self, !Task.isCancelled else { return }
                guard let result, result.passages.indices.contains(result.index) else {
                    fail("There’s no readable text here.")
                    return
                }
                install(result)
            } catch {
                if !Task.isCancelled { self?.sourceFailed(error) }
            }
        }
    }

    func setSleepMinutes(_ minutes: Int) {
        guard [0, 5, 10, 15, 30, 60].contains(minutes) else { return }
        scheduleSleep(after: TimeInterval(minutes * 60))
    }

    func scheduleSleep(after interval: TimeInterval) {
        sleepTask?.cancel()
        sleepTask = nil
        sleepUntil = nil
        guard interval > 0, isActive else { return }
        sleepUntil = Date().addingTimeInterval(interval)
        sleepTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(interval)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            sleepUntil = nil
            sleepTask = nil
            pause()
        }
    }

    func movePassage(_ delta: Int) {
        let index = passageIndex + delta
        guard texts.indices.contains(index), beforePlayback?() != false else { return }
        playPassage(at: index, paused: phase == .paused)
        saveCursor(immediate: true)
    }

    var passageProgress: Double {
        guard let player, player.duration > 0 else { return pendingFraction }
        return min(1, max(0, player.currentTime / player.duration))
    }

    /// Closing an already paused player must not replace a newer position
    /// received from another device. Explicit seeks are saved even on pause.
    func checkpoint() {
        guard phase == .playing || (phase == .preparing && analyticsSessionStarted) else { return }
        saveCursor(immediate: true)
    }

    private func saveCursor(immediate: Bool) {
        guard texts.indices.contains(passageIndex) else { return }
        nextCheckpoint = uptime() + 12
        onCheckpoint?(passageIndex, passageProgress, immediate)
    }

    func pause() {
        guard phase == .playing || phase == .preparing else { return }
        pauseRequested = true
        player?.pause()
        if player != nil { updateElapsed() }
        checkpoint()
        progressTask?.cancel()
        setListeningAnalyticsActive(false)
        if analyticsSessionStarted { onAnalyticsEvent?(.ttsListeningPaused) }
        phase = .paused
        controls?.update(rate: 0)
    }

    func resume() {
        guard phase == .paused, beforePlayback?() != false else { return }
        pauseRequested = false
        nextCheckpoint = 0
        analyticsResumePending = analyticsSessionStarted
        if player != nil {
            beginPlayback()
            if phase == .playing { onPassageChanged?(passageIndex) }
        } else if task != nil {
            phase = .preparing
        } else {
            playNext()
        }
    }

    func retry() {
        guard !texts.isEmpty else { return }
        if awaitingChapter { playNext() }
        else { playPassage(at: passageIndex, fraction: pendingFraction) }
    }

    func skip(by seconds: TimeInterval) {
        seek(to: elapsed + seconds * Double(rate))
    }

    func seek(to time: TimeInterval) {
        guard time.isFinite, hasSession, beforePlayback?() != false else { return }
        let target = min(max(0, time), max(0, duration - 0.01))
        var index = 0
        var start: TimeInterval = 0
        while index < durations.count - 1, start + durations[index] <= target {
            start += durations[index]
            index += 1
        }
        if index == passageIndex, let player {
            player.currentTime = min(target - start, max(0, player.duration - 0.01))
            updateElapsed()
        } else {
            let paused = phase == .paused
            playPassage(at: index, fraction: (target - start) / durations[index], paused: paused)
        }
        saveCursor(immediate: true)
    }

    func stop() {
        checkpoint()
        if analyticsSessionStarted { onAnalyticsEvent?(.ttsListeningStopped) }
        resetPlayback()
    }

    private func install(_ chapter: Chapter) {
        chapter.onLoad()
        texts = chapter.passages
        durations = texts.map(Self.estimatedDuration)
        duration = durations.reduce(0, +)
        hasEstimatedDuration = true
        knownDurations = []
        cache = [:]
        isFinished = false
        controls?.clear()
        controls = nil
        nowPlaying = nil
        if let title = chapter.title, let section = chapter.chapter { nowPlaying = (title, section) }
        task = nil
        playPassage(at: chapter.index, fraction: chapter.fraction)
    }

    private func activateControls() {
        guard let nowPlaying, controls == nil else { return }
        let controls = NarrationControls(title: nowPlaying.title, chapter: nowPlaying.chapter) { [weak self] action in
            guard let self else { return }
            switch action {
            case .pause, .interrupted: pause()
            case .resume: resume()
            case .toggle: phase == .paused ? resume() : pause()
            case .previous: movePassage(-1)
            case .next: movePassage(1)
            case .reset: stop()
            }
        }
        try? controls.activate()
        self.controls = controls
    }

    private func resetPlayback(clearSession: Bool = true) {
        setSleepMinutes(0)
        controls?.clear()
        controls = nil
        setListeningAnalyticsActive(false)
        analyticsSessionStarted = false
        analyticsResumePending = false
        pauseRequested = false
        task?.cancel()
        task = nil
        progressTask?.cancel()
        progressTask = nil
        prefetchTask?.cancel()
        prefetchTask = nil
        prefetchIndex = nil
        player?.delegate = nil
        player?.stop()
        player = nil
        cache = [:]
        if clearSession {
            pendingFraction = 0
            nextCheckpoint = 0
            awaitingChapter = false
            texts = []
            durations = []
            duration = 0
            nowPlaying = nil
            knownDurations = []
            elapsed = 0
            passageIndex = 0
            isFinished = false
        }
        onPassageChanged?(nil)
        phase = .idle
    }

    private func playNext() {
        if passageIndex + 1 < texts.count {
            playPassage(at: passageIndex + 1)
            return
        }
        setListeningAnalyticsActive(false)
        guard loadNextChapter != nil else { finishSession(); return }
        awaitingChapter = true
        phase = pauseRequested ? .paused : .preparing
        task = Task { [weak self] in
            do {
                let chapter = try await self?.loadNextChapter?()
                guard let self, !Task.isCancelled else { return }
                if let chapter, !chapter.passages.isEmpty {
                    install(chapter)
                } else {
                    finishSession()
                }
            } catch {
                if !Task.isCancelled { self?.sourceFailed(error) }
            }
        }
    }

    private func finishSession() {
        awaitingChapter = false
        if analyticsSessionStarted { onAnalyticsEvent?(.ttsListeningCompleted) }
        resetPlayback(clearSession: false)
        elapsed = duration
        isFinished = true
        onFinished?()
    }

    private func playPassage(at index: Int, fraction: Double = 0, paused: Bool? = nil) {
        guard texts.indices.contains(index) else { return }
        if let paused { pauseRequested = paused }
        awaitingChapter = false
        task?.cancel()
        progressTask?.cancel()
        player?.delegate = nil
        player?.stop()
        player = nil
        setListeningAnalyticsActive(false)
        passageIndex = index
        pendingFraction = fraction
        passageStart = durations.prefix(index).reduce(0, +)
        elapsed = passageStart + fraction * durations[index]
        isFinished = false
        phase = pauseRequested ? .paused : .preparing
        let upcoming = prefetchIndex == index ? prefetchTask : nil
        if upcoming == nil { prefetchTask?.cancel() }
        prefetchTask = nil
        prefetchIndex = nil
        let cached = cache[index]
        let text = texts[index]
        let voice = voice
        let prepare = prepare
        let synthesize = synthesize
        let sampleRate = sampleRate()
        task = Task { [weak self] in
            do {
                try await prepare()
                try Task.checkCancellation()
            } catch {
                if !Task.isCancelled { self?.fail("Couldn’t prepare your voice. Check your connection and try again.") }
                return
            }
            do {
                let audio: AudioSegment
                if let cached {
                    audio = cached
                } else if let upcoming {
                    audio = try await upcoming.value
                } else {
                    let samples = try await synthesize(text, voice)
                    audio = AudioSegment(data: try ParadeeRenderer.wav(samples, sampleRate: sampleRate),
                                         duration: Double(samples.count) / Double(sampleRate))
                }
                try Task.checkCancellation()
                try self?.play(audio, at: index, fraction: fraction)
            } catch {
                if !Task.isCancelled { self?.fail("Couldn’t play this passage. Try again.") }
            }
        }
    }

    private func play(_ audio: AudioSegment, at index: Int, fraction: Double) throws {
        guard pauseRequested || beforePlayback?() != false else { stop(); return }
        task = nil
        let player = try makePlayer(audio.data)
        player.enableRate = true
        player.rate = rate
        player.currentTime = min(max(0, fraction * player.duration), max(0, player.duration - 0.01))
        player.delegate = self
        self.player = player
        duration += player.duration - durations[index]
        durations[index] = player.duration
        knownDurations.insert(index)
        hasEstimatedDuration = knownDurations.count < texts.count
        cache[index] = audio
        cache = cache.filter { abs($0.key - index) <= 2 }
        if pauseRequested {
            phase = .paused
        } else {
            beginPlayback()
        }
        guard self.player != nil else { return }
        onPassageChanged?(index)
        updateElapsed()
        if phase == .playing, uptime() >= nextCheckpoint { saveCursor(immediate: false) }
        prefetch(after: index)
    }

    private func beginPlayback() {
        guard player?.play() == true else { fail("Couldn’t start audio playback."); return }
        phase = .playing
        activateControls()
        controls?.update(rate: rate)
        if !analyticsSessionStarted {
            analyticsSessionStarted = true
            onAnalyticsEvent?(.ttsListeningStarted)
        } else if analyticsResumePending {
            onAnalyticsEvent?(.ttsListeningResumed)
        }
        analyticsResumePending = false
        setListeningAnalyticsActive(true)
        progressTask?.cancel()
        progressTask = Task { [weak self] in
            while !Task.isCancelled, self != nil {
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
                guard let self, phase == .playing else { return }
                updateElapsed()
                if uptime() >= nextCheckpoint { saveCursor(immediate: false) }
            }
        }
    }

    private func prefetch(after index: Int) {
        let next = index + 1
        guard texts.indices.contains(next), cache[next] == nil else { return }
        let text = texts[next]
        let voice = voice
        let synthesize = synthesize
        let sampleRate = sampleRate()
        prefetchIndex = next
        prefetchTask = Task { [weak self] in
            let samples = try await synthesize(text, voice)
            try Task.checkCancellation()
            let audio = AudioSegment(data: try ParadeeRenderer.wav(samples, sampleRate: sampleRate),
                                     duration: Double(samples.count) / Double(sampleRate))
            if let self, durations.indices.contains(next) {
                cache[next] = audio
                duration += audio.duration - durations[next]
                durations[next] = audio.duration
                knownDurations.insert(next)
                hasEstimatedDuration = knownDurations.count < texts.count
            }
            return audio
        }
    }

    private func updateElapsed() {
        elapsed = passageStart + (player?.currentTime ?? 0)
        onProgress?(passageProgress)
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let finished = ObjectIdentifier(player)
        Task { @MainActor [weak self] in self?.playbackFinished(identity: finished, successfully: flag) }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        let identity = ObjectIdentifier(player)
        Task { @MainActor [weak self] in self?.playbackFinished(identity: identity, successfully: false) }
    }

    func playbackFinished(identity: ObjectIdentifier, successfully: Bool) {
        guard let player, ObjectIdentifier(player) == identity else { return }
        setListeningAnalyticsActive(false)
        progressTask?.cancel()
        pendingFraction = successfully ? 1 : passageProgress
        self.player = nil
        if !successfully {
            fail("Audio playback was interrupted.")
        } else if phase == .playing {
            playNext()
        }
    }

    private func sourceFailed(_ error: Error) {
        if case SourceError.unsupportedLanguage = error {
            fail("Listening supports English text only.")
        } else {
            fail("Couldn’t open this chapter. Try again.")
        }
    }

    private func fail(_ message: String) {
        onAnalyticsEvent?(.ttsListeningFailed)
        resetPlayback(clearSession: false)
        phase = .failed(message)
    }

    private func setListeningAnalyticsActive(_ active: Bool) {
        guard analyticsListeningActive != active else { return }
        analyticsListeningActive = active
        onAnalyticsActivityChanged?(.ttsListening, active)
    }

    private static func estimatedDuration(_ text: String) -> TimeInterval {
        max(1, Double(text.split(whereSeparator: \.isWhitespace).count) / 2.6)
    }

    /// Keep inference and playback bounded even for chapters with long paragraphs.
    static func passages(in text: String) -> [String] {
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.setLanguage(.english)
        let limit = 400
        var passages: [String] = []
        for paragraph in text.replacingOccurrences(of: "\u{00ad}", with: "").split(whereSeparator: \.isNewline) {
            let text = String(paragraph)
            let paragraphStart = passages.count
            tokenizer.string = text
            tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
                var remaining = text[range]
                while let bound = remaining.index(remaining.startIndex, offsetBy: limit, limitedBy: remaining.endIndex),
                      bound < remaining.endIndex {
                    let split = remaining[..<bound].lastIndex(where: \.isWhitespace) ?? bound
                    let end = split == remaining.startIndex ? bound : split
                    append(remaining[..<end], paragraphStart: paragraphStart)
                    remaining = remaining[end...]
                }
                append(remaining, paragraphStart: paragraphStart)
                return true
            }
        }
        return passages

        func append(_ slice: Substring, paragraphStart: Int) {
            let text = slice.trimmingCharacters(in: .whitespacesAndNewlines)
            guard text.contains(where: { $0.isLetter || $0.isNumber }) else { return }
            if passages.count > paragraphStart, let previous = passages.last,
               previous.count + 1 + text.count <= limit {
                passages[passages.count - 1] += " " + text
            } else {
                passages.append(text)
            }
        }
    }
}
