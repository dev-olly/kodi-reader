import AppKit
import AVFoundation
import Foundation

/// Exercises real controller transitions with fake model/output boundaries.
/// No narration model is downloaded, and no microphone or speaker is opened.
@main struct ReadAloudAnalyticsTests {
    @MainActor static func main() async throws {
        _ = NSApplication.shared
        var preparation: CheckedContinuation<Void, Never>?
        var players: [SilentPlaybackDevice] = []
        let narration = ReadAloudController(prepare: {
            await withCheckedContinuation { preparation = $0 }
        }, synthesize: { _, _ in [0, 0.2, -0.2] }, playerFactory: { _ in
            let player = SilentPlaybackDevice()
            players.append(player)
            return player
        }, sampleRate: { 24_000 })
        let spy = ListeningAnalyticsSpy(narration)
        narration.start { "First paragraph.\nSecond paragraph." }
        await waitUntil { preparation != nil }
        assert(narration.phase == .preparing && spy.events.isEmpty && spy.activity.isEmpty)
        preparation!.resume(); preparation = nil
        await waitUntil { narration.phase == .playing }
        assert(spy.events == [.ttsListeningStarted] && spy.activity == [true])
        narration.pause()
        narration.pause()
        assert(narration.phase == .paused)
        assert(spy.events == [.ttsListeningStarted, .ttsListeningPaused] && spy.activity == [true, false])
        narration.resume()
        narration.resume()
        assert(spy.events == [.ttsListeningStarted, .ttsListeningPaused, .ttsListeningResumed])
        assert(spy.activity == [true, false, true])

        let firstPlayer = players[0]
        narration.playbackFinished(identity: ObjectIdentifier(firstPlayer), successfully: true)
        await waitUntil { preparation != nil }
        assert(narration.phase == .preparing && spy.activity.last == false)
        assert(spy.events.filter { $0 == .ttsListeningStarted }.count == 1)
        preparation!.resume(); preparation = nil
        await waitUntil { players.count == 2 && narration.phase == .playing }
        assert(spy.events.filter { $0 == .ttsListeningStarted }.count == 1)
        assert(spy.events.filter { $0 == .ttsListeningResumed }.count == 1, "A paragraph boundary is not a user resume")
        narration.playbackFinished(identity: ObjectIdentifier(firstPlayer), successfully: false)
        assert(narration.phase == .playing, "A stale output callback must not end a newer passage")
        narration.playbackFinished(identity: ObjectIdentifier(players[1]), successfully: true)
        assert(narration.phase == .idle)
        assert(spy.events.last == .ttsListeningCompleted && !spy.events.contains(.ttsListeningStopped))
        assert(spy.activity == [true, false, true, false, true, false], "Preparation and inter-passage gaps must not count as listening")
        narration.stop()
        assert(spy.events.last == .ttsListeningCompleted)

        // Stopping during the first preparation produces no fabricated start.
        narration.start { "Cancelled before sound." }
        await waitUntil { preparation != nil }
        let beforeCancellation = spy.events
        narration.stop()
        preparation!.resume(); preparation = nil
        await Task.yield()
        assert(narration.phase == .idle && spy.events == beforeCancellation)

        // A sleep notification ends actual listening before the machine sleeps.
        var sleepPlayer: SilentPlaybackDevice?
        let sleeping = ReadAloudController(prepare: {}, synthesize: { _, _ in [0] }, playerFactory: { _ in
            let player = SilentPlaybackDevice(); sleepPlayer = player; return player
        }, sampleRate: { 24_000 })
        let sleepSpy = ListeningAnalyticsSpy(sleeping)
        sleeping.start { "Sleep test." }
        await waitUntil { sleeping.phase == .playing }
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.willSleepNotification, object: nil)
        await waitUntil { sleeping.phase == .idle }
        assert(sleepSpy.events == [.ttsListeningStarted, .ttsListeningStopped] && sleepSpy.activity == [true, false])
        sleeping.playbackFinished(identity: ObjectIdentifier(sleepPlayer!), successfully: true)
        assert(sleepSpy.events == [.ttsListeningStarted, .ttsListeningStopped])

        // A requested synthesis failure counts as failure even before output.
        let unavailable = ReadAloudController(prepare: { throw TestFailure.unavailable }, synthesize: { _, _ in
            assertionFailure("Synthesis must not run when model preparation fails"); return []
        }, playerFactory: { _ in
            assertionFailure("No output should be prepared after a model failure"); return SilentPlaybackDevice()
        }, sampleRate: { 24_000 })
        let unavailableSpy = ListeningAnalyticsSpy(unavailable)
        unavailable.start { "Unavailable model." }
        await waitUntil { if case .failed = unavailable.phase { return true }; return false }
        assert(unavailableSpy.events == [.ttsListeningFailed] && unavailableSpy.activity.isEmpty)

        // Playback failure ends time without adding an explicit-stop outcome.
        var failedPlayer: SilentPlaybackDevice?
        let failing = ReadAloudController(prepare: {}, synthesize: { _, _ in [0] }, playerFactory: { _ in
            let player = SilentPlaybackDevice(); failedPlayer = player; return player
        }, sampleRate: { 24_000 })
        let failedSpy = ListeningAnalyticsSpy(failing)
        failing.start { "Runtime interruption." }
        await waitUntil { failing.phase == .playing }
        failing.playbackFinished(identity: ObjectIdentifier(failedPlayer!), successfully: false)
        assert(failedSpy.events == [.ttsListeningStarted, .ttsListeningFailed] && failedSpy.activity == [true, false])

        // Failed output resume remains inactive and reports failure once.
        var resumePlayer: SilentPlaybackDevice?
        let resuming = ReadAloudController(prepare: {}, synthesize: { _, _ in [0] }, playerFactory: { _ in
            let player = SilentPlaybackDevice(); resumePlayer = player; return player
        }, sampleRate: { 24_000 })
        let resumeSpy = ListeningAnalyticsSpy(resuming)
        resuming.start { "Resume failure." }
        await waitUntil { resuming.phase == .playing }
        resuming.pause()
        resumePlayer!.canPlay = false
        resuming.resume()
        assert(resumeSpy.events == [.ttsListeningStarted, .ttsListeningPaused, .ttsListeningFailed] && resumeSpy.activity == [true, false])
        resuming.start { "Explicit stop." }
        await waitUntil { resuming.phase == .playing }
        resuming.stop()
        assert(resumeSpy.events.suffix(2) == [.ttsListeningStarted, .ttsListeningStopped] && resumeSpy.activity == [true, false, true, false])

        // Seeking across synthesized passages keeps a paused session silent,
        // reuses recent audio, and applies speed changes without regeneration.
        var seekPlayers: [SilentPlaybackDevice] = []
        var synthesized = 0
        let seeking = ReadAloudController(prepare: {}, synthesize: { _, _ in
            synthesized += 1
            return Array(repeating: 0, count: 20)
        }, playerFactory: { _ in
            let player = SilentPlaybackDevice()
            player.duration = 20
            seekPlayers.append(player)
            return player
        }, sampleRate: { 1 })
        seeking.start { "First passage.\nSecond passage." }
        await waitUntil { seeking.phase == .playing && synthesized == 2 }
        seeking.pause()
        seeking.seek(to: seeking.durations[0] + 0.5)
        await waitUntil { seeking.phase == .paused && seekPlayers.count == 2 }
        assert(seeking.passageIndex == 1 && seekPlayers[1].currentTime == 0.5 && !seekPlayers[1].isPlaying)
        let synthesisCount = synthesized
        seeking.seek(to: 5)
        await waitUntil { seeking.phase == .paused && seekPlayers.count == 3 }
        assert(synthesized == synthesisCount, "Recent audio should be reused when scrubbing backward")
        seeking.rate = 2
        seeking.skip(by: 3)
        assert(seekPlayers[2].currentTime == 11 && seekPlayers[2].rate == 2)
        assert(seeking.phase == .paused && !seekPlayers[2].isPlaying)
        seeking.stop()

        // A mid-chapter start leaves earlier passages accessible. Changing the
        // narrator keeps the same fraction even when the new voice is slower.
        var progress = 0.0
        seeking.onProgress = { progress = $0 }
        seeking.start(chapter: { .init(passages: ["First.", "Second.", "Third."], index: 1) })
        await waitUntil { seeking.phase == .playing }
        assert(seeking.passageIndex == 1 && seeking.elapsed == seeking.durations[0])
        seeking.pause()
        seeking.seek(to: seeking.elapsed + 5)
        assert(progress == 0.25)
        let oldCount = seekPlayers.count
        seeking.voice = .amPuck
        await waitUntil { seekPlayers.count > oldCount }
        assert(progress == 0.25 && seeking.phase == .paused && !seekPlayers.last!.isPlaying)
        seeking.movePassage(-1)
        await waitUntil { seekPlayers.count > oldCount + 1 }
        assert(seeking.passageIndex == 0 && seeking.phase == .paused)
        seeking.setSleepMinutes(5)
        assert(seeking.sleepUntil != nil)
        seeking.stop()
        assert(seeking.sleepUntil == nil)


        // Continuing chapters is one listening session with one completion.
        var chapterPlayers: [SilentPlaybackDevice] = []
        var chaptersLoaded = 0
        let continuing = ReadAloudController(prepare: {}, synthesize: { _, _ in [0] }, playerFactory: { _ in
            let player = SilentPlaybackDevice()
            chapterPlayers.append(player)
            return player
        }, sampleRate: { 24_000 })
        let chapterSpy = ListeningAnalyticsSpy(continuing)
        continuing.loadNextChapter = {
            chaptersLoaded += 1
            return chaptersLoaded == 1 ? ReadAloudController.Chapter(passages: ["Next chapter."]) : nil
        }
        continuing.start { "First chapter." }
        await waitUntil { continuing.phase == .playing }
        continuing.playbackFinished(identity: ObjectIdentifier(chapterPlayers[0]), successfully: true)
        await waitUntil { chapterPlayers.count == 2 && continuing.phase == .playing }
        assert(chapterSpy.events.filter { $0 == .ttsListeningStarted }.count == 1)
        continuing.playbackFinished(identity: ObjectIdentifier(chapterPlayers[1]), successfully: true)
        await waitUntil { continuing.phase == .idle }
        assert(continuing.isFinished && continuing.elapsed == continuing.duration)
        assert(chapterSpy.events == [.ttsListeningStarted, .ttsListeningCompleted])

        // The timer can expire between chapters. Late audio must stay silent.
        var pending: CheckedContinuation<ReadAloudController.Chapter?, Never>?
        continuing.loadNextChapter = { await withCheckedContinuation { pending = $0 } }
        continuing.start { "First chapter." }
        await waitUntil { continuing.phase == .playing }
        continuing.setSleepMinutes(5)
        continuing.playbackFinished(identity: ObjectIdentifier(chapterPlayers.last!), successfully: true)
        await waitUntil { pending != nil }
        assert(continuing.sleepUntil != nil)
        continuing.scheduleSleep(after: 0.01)
        await waitUntil { continuing.phase == .paused && continuing.sleepUntil == nil }
        let playerCount = chapterPlayers.count
        pending!.resume(returning: .init(passages: ["Next chapter."]))
        await waitUntil { chapterPlayers.count > playerCount }
        assert(!chapterPlayers.last!.isPlaying && continuing.phase == .paused)
        continuing.resume()
        assert(chapterPlayers.last!.isPlaying)
        continuing.stop()

        // A late chapter load cannot change the source after the user seeks back.
        var lateChapter: CheckedContinuation<ReadAloudController.Chapter?, Never>?
        var sourceChanged = false
        continuing.loadNextChapter = { await withCheckedContinuation { lateChapter = $0 } }
        continuing.start { "Current chapter." }
        await waitUntil { continuing.phase == .playing }
        continuing.playbackFinished(identity: ObjectIdentifier(chapterPlayers.last!), successfully: true)
        await waitUntil { lateChapter != nil }
        continuing.seek(to: 0)
        await waitUntil { continuing.phase == .playing }
        lateChapter!.resume(returning: ReadAloudController.Chapter(passages: ["Canceled chapter."], onLoad: { sourceChanged = true }))
        await Task.yield()
        assert(!sourceChanged && continuing.phase == .playing)
        continuing.stop()

        // A reference detour pauses even while model preparation is suspended.
        var bufferedPreparation: CheckedContinuation<Void, Never>?
        var bufferedPlayer: SilentPlaybackDevice?
        var cueAllowedFollowing = false
        let buffered = ReadAloudController(prepare: {
            await withCheckedContinuation { bufferedPreparation = $0 }
        }, synthesize: { _, _ in [0] }, playerFactory: { _ in
            let player = SilentPlaybackDevice(); bufferedPlayer = player; return player
        })
        buffered.onPassageChanged = { index in
            if index != nil { cueAllowedFollowing = buffered.phase == .playing }
        }
        buffered.start { "Do not speak until Play is explicitly pressed." }
        await waitUntil { bufferedPreparation != nil }
        buffered.pause()
        assert(buffered.phase == .paused)
        bufferedPreparation!.resume(); bufferedPreparation = nil
        await waitUntil { bufferedPlayer != nil }
        assert(buffered.phase == .paused && bufferedPlayer?.isPlaying == false && !cueAllowedFollowing)
        buffered.resume()
        assert(buffered.phase == .playing && bufferedPlayer?.isPlaying == true && cueAllowedFollowing)
        buffered.stop()

        // Pressing Play before buffering finishes must resume this passage,
        // without skipping forward or starting a second model request.
        bufferedPlayer = nil
        buffered.start { "Resume the current passage.\nThen the next one." }
        await waitUntil { bufferedPreparation != nil }
        buffered.pause()
        buffered.resume()
        assert(buffered.phase == .preparing && buffered.passageIndex == 0)
        bufferedPreparation!.resume(); bufferedPreparation = nil
        await waitUntil { buffered.phase == .playing }
        assert(buffered.passageIndex == 0 && bufferedPlayer?.isPlaying == true)
        buffered.stop()
        buffered.onPassageChanged = nil
        await testChapterExtractionRetry()
        await testListeningCheckpoints()
        print("Read aloud analytics: actual output start, pause/resume, preparation/gap exclusion, passage completion, stale callbacks, cancellation, sleep, failure and explicit stop passed; no model or speakers were opened")
    }

    @MainActor private static func testChapterExtractionRetry() async {
        var devices: [SilentPlaybackDevice] = []
        var spoken: [String] = []
        let player = ReadAloudController(prepare: {}, synthesize: { text, _ in
            spoken.append(text)
            return [0]
        }, playerFactory: { _ in
            let device = SilentPlaybackDevice()
            devices.append(device)
            return device
        }, sampleRate: { 1 })
        let spy = ListeningAnalyticsSpy(player)
        var attempts = 0
        let requestedSource: @MainActor () async throws -> ReadAloudController.Chapter? = {
            attempts += 1
            if attempts == 1 { throw URLError(.cannotDecodeContentData) }
            return .init(passages: ["Earlier.", "Saved place."], index: 1, fraction: 0.375)
        }

        // ReaderScreen reopens the requested source if extraction failed before
        // installation, even when it replaced a previously playing chapter.
        player.start { "Previous chapter." }
        await waitUntil { player.phase == .playing }
        player.start(chapter: requestedSource)
        await waitUntil { if case .failed = player.phase { return true }; return false }
        assert(!player.hasSession && !player.isActive && !player.isFinished)
        assert(spy.events.last == .ttsListeningFailed && !devices[0].isPlaying)
        player.start(chapter: requestedSource)
        await waitUntil { player.phase == .playing }
        assert(attempts == 2 && spoken == ["Previous chapter.", "Saved place."])
        assert(player.passageIndex == 1 && devices.last?.timeAtStart == 0.375)

        // On automatic advance ReaderScreen instead calls retry() because the
        // last chapter remains seekable. Retry must load the following chapter.
        var advances = 0
        player.loadNextChapter = {
            advances += 1
            if advances == 1 { throw URLError(.timedOut) }
            return .init(passages: ["Following chapter."])
        }
        player.playbackFinished(identity: ObjectIdentifier(devices.last!), successfully: true)
        await waitUntil { if case .failed = player.phase { return true }; return false }
        assert(player.hasSession && !player.isFinished && !player.isActive)
        assert(!spy.events.contains(.ttsListeningCompleted))
        player.retry()
        await waitUntil { player.phase == .playing }
        assert(advances == 2 && spoken == ["Previous chapter.", "Saved place.", "Following chapter."])
        assert(player.passageIndex == 0 && devices.count == 3)
        player.stop()
    }

    @MainActor private static func testListeningCheckpoints() async {
        var now: TimeInterval = 100
        var saves: [(index: Int, fraction: Double, immediate: Bool)] = []
        var devices: [SilentPlaybackDevice] = []
        let player = ReadAloudController(prepare: {}, synthesize: { _, _ in Array(repeating: 0, count: 40) },
                                         playerFactory: { _ in
            let device = SilentPlaybackDevice()
            device.duration = 40
            devices.append(device)
            return device
        }, sampleRate: { 1 }, uptime: { now })
        player.onCheckpoint = { saves.append(($0, $1, $2)) }
        player.start(chapter: { .init(passages: ["First.", "Second."], index: 1, fraction: 0.25) })
        await waitUntil { player.phase == .playing }
        let device = devices[0]
        assert(device.timeAtStart == 10, "Never play the beginning before restoring the saved fraction")
        assert(saves.count == 1 && saves[0].index == 1 && saves[0].fraction == 0.25)
        now += 7
        device.currentTime = 17
        await waitUntil { player.elapsed == player.durations[0] + 17 }
        assert(saves.count == 1, "UI progress ticks must not continuously rewrite the library")
        now += 5
        device.currentTime = 22
        await waitUntil { saves.count == 2 }
        assert(saves[1].fraction == 0.55 && !saves[1].immediate)
        device.currentTime = 25
        player.pause()
        assert(saves.count == 3 && saves[2].fraction == 0.625 && saves[2].immediate)
        player.checkpoint()
        player.stop()
        assert(saves.count == 3, "Closing a paused player must not replace a newer remote resume")

        player.start(chapter: { .init(passages: ["One.", "Two."]) })
        await waitUntil { player.phase == .playing }
        player.pause()
        player.seek(to: 10)
        assert(saves.last?.fraction == 0.25 && saves.last?.immediate == true)
        player.movePassage(1)
        assert(saves.last?.index == 1 && saves.last?.fraction == 0 && saves.last?.immediate == true)
        let count = saves.count
        await waitUntil { devices.count == 3 }
        assert(saves.count == count && !devices[2].isPlaying)
        player.resume()
        devices[2].currentTime = 12
        player.stop()
        assert(saves.last?.fraction == 0.3 && saves.last?.immediate == true)
    }

    @MainActor private static func waitUntil(_ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(2)
        while !condition(), Date() < deadline { await Task.yield() }
        assert(condition(), "Timed out waiting for a controller transition")
    }

    enum TestFailure: Error { case unavailable }
}

private final class SilentPlaybackDevice: AudioPlaybackDevice {
    var delegate: AVAudioPlayerDelegate?
    var currentTime: TimeInterval = 0
    var duration: TimeInterval = 1
    var isPlaying = false
    var enableRate = false
    var rate: Float = 1
    var canPlay = true
    var timeAtStart: TimeInterval?
    func prepareToPlay() -> Bool { true }
    func play() -> Bool { timeAtStart = currentTime; isPlaying = canPlay; return canPlay }
    func pause() { isPlaying = false }
    func stop() { isPlaying = false }
}

@MainActor private final class ListeningAnalyticsSpy {
    var events: [AnalyticsEventName] = []
    var activity: [Bool] = []

    init(_ controller: ReadAloudController) {
        controller.onAnalyticsEvent = { [weak self] in self?.events.append($0) }
        controller.onAnalyticsActivityChanged = { [weak self] feature, active in
            assert(feature == .ttsListening)
            self?.activity.append(active)
        }
    }
}
