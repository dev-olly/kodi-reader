import FluidAudio
import Foundation

/// Core ML, pronunciation and PCM conversion all run off the player’s main actor.
/// Only model assets are cached on disk. The passage and its audio stay in memory.
actor ParadeeRenderer {
    private static let directory = URL.cachesDirectory.appendingPathComponent("KodiReader/Paradee", isDirectory: true)
    private let model = ParadeeManager(
        version: .v12, variant: .int8,
        directory: directory,
        computeUnits: .cpuOnly
    )
    private var preparation: Task<Void, Error>?
    private var britishLexicon: Task<Void, Never>?

    enum Failure: Error { case preparation, emptyAudio }

    func prepare(for voice: ParadeeVoice) async throws {
        try await prepareModel()
        // All four voices share one model. Only the British pair needs
        // another dictionary. FluidAudio falls back if it is unavailable.
        guard voice.isBritish else { return }
        if britishLexicon == nil {
            britishLexicon = Task {
                _ = await KokoroAneResourceDownloader.ensureEnglishLexicon(directory: Self.directory, british: true)
            }
        }
        await britishLexicon?.value
    }

    private func prepareModel() async throws {
        if let preparation { return try await preparation.value }
        // A new session can reuse a download in progress, even if the previous
        // passage was cancelled. A failed download must be retryable.
        let task = Task { [model] in
            do { try await model.initialize() }
            catch { throw Failure.preparation }
        }
        preparation = task
        do { try await task.value }
        catch {
            preparation = nil
            throw error
        }
    }

    nonisolated var sampleRate: Int { model.sampleRate }

    func render(_ text: String, voice: ParadeeVoice) async throws -> Data {
        try Self.wav(await samples(text, voice: voice), sampleRate: sampleRate)
    }

    func samples(_ text: String, voice: ParadeeVoice) async throws -> [Float] {
        try Task.checkCancellation()
        try await prepare(for: voice)
        try Task.checkCancellation()
        let phonemes = try await model.phonemes(for: ParadeeSpeech.spokenText(text), voice: voice)
        var samples: [Float] = []
        for group in ParadeeSpeech.groups(phonemes) {
            try Task.checkCancellation()
            let audio = try await model.synthesize(phonemes: group, voice: voice)
            ParadeeSpeech.append(audio, to: &samples, sampleRate: model.sampleRate,
                                 sentenceEnd: group.last.map { ".!?…".contains($0) } == true)
        }
        try Task.checkCancellation()
        return samples
    }

    /// AVAudioPlayer needs a container around the 24 kHz mono float samples.
    static func wav(_ samples: [Float], sampleRate: Int) throws -> Data {
        guard !samples.isEmpty, samples.count <= (Int(UInt32.max) - 36) / 2 else {
            throw Failure.emptyAudio
        }
        let byteCount = UInt32(samples.count * 2)
        var data = Data(capacity: 44 + Int(byteCount))
        func append<T: FixedWidthInteger>(_ value: T) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: "RIFF".utf8)
        append(36 + byteCount)
        data.append(contentsOf: "WAVEfmt ".utf8)
        append(UInt32(16))
        append(UInt16(1)) // PCM
        append(UInt16(1)) // mono
        append(UInt32(sampleRate))
        append(UInt32(sampleRate * 2))
        append(UInt16(2))
        append(UInt16(16))
        data.append(contentsOf: "data".utf8)
        append(byteCount)
        let pcm = samples.map { sample -> Int16 in
            guard sample.isFinite else { return 0 }
            return Int16(min(1, max(-1, sample)) * Float(Int16.max)).littleEndian
        }
        pcm.withUnsafeBytes { data.append(contentsOf: $0) }
        return data
    }
}
