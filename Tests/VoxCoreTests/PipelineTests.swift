import Foundation
import Testing
@testable import VoxCore

/// A scriptable model for exercising the pipeline without whisper.
final class FakeTranscriber: Transcriber, @unchecked Sendable {
    enum Step { case text(String), fail(TranscribeError) }

    private let lock = NSLock()
    private var _loaded = false
    private var _loads = 0
    private var _calls = 0
    private var _inputs: [(count: Int, finite: Bool)] = []
    private var _contexts: [String] = []
    var script: [Step] = []
    var loadFailures = 0
    var delay: TimeInterval = 0

    var isLoaded: Bool { lock.withLock { _loaded } }
    var loads: Int { lock.withLock { _loads } }
    var calls: Int { lock.withLock { _calls } }
    var inputs: [(count: Int, finite: Bool)] { lock.withLock { _inputs } }
    /// The context passed with each dictation (not the warm-up).
    var contexts: [String] { lock.withLock { _contexts } }

    func transcribe(_ samples: UnsafeBufferPointer<Float>, timeout: TimeInterval, context: String) throws -> String {
        lock.withLock { _contexts.append(context) }
        return try transcribe(samples, timeout: timeout)
    }

    func load() throws {
        try lock.withLock {
            _loads += 1
            if loadFailures > 0 {
                loadFailures -= 1
                throw TranscribeError.modelMissing("/nowhere")
            }
            _loaded = true
        }
    }

    func unload() { lock.withLock { _loaded = false } }

    func transcribe(_ samples: UnsafeBufferPointer<Float>, timeout: TimeInterval) throws -> String {
        let finite = samples.allSatisfy { $0.isFinite && abs($0) <= 1 }
        let (n, step): (Int, Step?) = lock.withLock {
            _calls += 1
            _inputs.append((samples.count, finite))
            return (_calls, script.isEmpty ? nil : script.removeFirst())
        }
        if delay > 0 { Thread.sleep(forTimeInterval: delay) }
        switch step {
        case .fail(let e)?: throw e
        case .text(let t)?: return t
        case nil: return "dictation \(n)"
        }
    }
}

/// Tone bursts with gaps: passes the speech detector like a short phrase.
func speechLike(seconds: Double, rate: Double = 16_000) -> WAV {
    let n = Int(seconds * rate)
    var s = [Float](repeating: 0, count: n)
    for i in 0..<n {
        let t = Double(i) / rate
        let inWord = (t.truncatingRemainder(dividingBy: 0.5)) < 0.35 && t > 0.2 && t < seconds - 0.2
        if inWord { s[i] = Float(sin(2 * .pi * 220 * t) * 0.3 + sin(2 * .pi * 660 * t) * 0.1) }
    }
    return WAV(sampleRate: rate, samples: s)
}

/// Phrases of `talk` seconds separated by `pause` seconds of silence.
func phrases(seconds: Double, talk: Double = 1.4, pause: Double = 0.6, rate: Double = 16_000) -> WAV {
    let n = Int(seconds * rate)
    var s = [Float](repeating: 0, count: n)
    for i in 0..<n {
        let t = Double(i) / rate
        if t.truncatingRemainder(dividingBy: talk + pause) < talk {
            s[i] = Float(sin(2 * .pi * 220 * t) * 0.3 + sin(2 * .pi * 660 * t) * 0.1)
        }
    }
    return WAV(sampleRate: rate, samples: s)
}

func makeRunner(_ fake: FakeTranscriber, _ settings: Pipeline.Settings = Pipeline.Settings(),
                faults: FileSource.Faults = FileSource.Faults()) -> OfflineRunner {
    let r = OfflineRunner(transcriber: fake, settings: settings, speed: .infinity, faults: faults)
    pipelineLogQuiet()
    return r
}

func pipelineLogQuiet() {
    log.configure(url: nil, level: .error, echoToStderr: false)
}

@Suite(.serialized) struct PipelineTests {
    @Test func deliversText() {
        let fake = FakeTranscriber()
        fake.script = [.text(""), .text("hello there")] // first call is the warm-up
        let r = makeRunner(fake)
        #expect(r.start(timeout: 5))
        let res = r.run(speechLike(seconds: 2))
        #expect(res.text == "hello there")
        #expect(res.report?.outcome == .delivered(chars: 11))
        #expect(res.report?.latency != nil)
        #expect(r.chimes.played == [.start, .stop])
        r.shutdown()
        #expect(!fake.isLoaded) // shutdown frees the model
    }

    @Test func modelLoadsOnceAcrossManyDictations() {
        let fake = FakeTranscriber()
        let r = makeRunner(fake)
        #expect(r.start(timeout: 5))
        for _ in 0..<20 { _ = r.run(speechLike(seconds: 1)) }
        #expect(fake.loads == 1)
        #expect(r.output.texts.count == 20)
        r.shutdown()
    }

    @Test func strayTapIsIgnored() {
        let fake = FakeTranscriber()
        let r = makeRunner(fake)
        #expect(r.start(timeout: 5))
        let res = r.run(speechLike(seconds: 0.2))
        #expect(res.report?.outcome == .tooShort)
        #expect(fake.calls == 1) // only the warm-up
        r.shutdown()
    }

    @Test func silenceIsNotSentToTheModel() {
        let fake = FakeTranscriber()
        let r = makeRunner(fake)
        #expect(r.start(timeout: 5))
        let res = r.run(WAV(sampleRate: 16_000, samples: [Float](repeating: 0, count: 32_000)))
        #expect(res.report?.outcome == .noSpeech)
        #expect(fake.calls == 1)
        r.shutdown()
    }

    @Test func resultsArriveInDictationOrder() {
        let fake = FakeTranscriber()
        fake.delay = 0.15
        var s = Pipeline.Settings()
        s.queueDepth = 3
        let r = makeRunner(fake, s)
        #expect(r.start(timeout: 5))
        var done = 0
        let sem = DispatchSemaphore(value: 0)
        r.pipeline.onReport = { _ in done += 1; sem.signal() }
        for _ in 0..<4 {
            r.source.load(speechLike(seconds: 1))
            #expect(r.pipeline.runFile(r.source))
        }
        for _ in 0..<4 { _ = sem.wait(timeout: .now() + 10) }
        #expect(r.output.texts == ["dictation 2", "dictation 3", "dictation 4", "dictation 5"])
        r.shutdown()
    }

    /// The pool is the bound: with queue_depth 0 there is one buffer being
    /// transcribed and one being recorded. A third press while both are busy
    /// is refused, with the error chime, instead of queueing without limit.
    @Test func backlogRefusesNewPressInsteadOfGrowing() {
        let fake = FakeTranscriber()
        fake.delay = 1.0
        var s = Pipeline.Settings()
        s.queueDepth = 0
        let r = makeRunner(fake, s)
        #expect(r.start(timeout: 5))
        r.source.load(speechLike(seconds: 1))
        #expect(r.pipeline.runFile(r.source))   // goes to the model (slow)
        #expect(r.pipeline.runFile(r.source))   // waits in the second buffer
        #expect(!r.pipeline.runFile(r.source))  // no buffer left: refused
        #expect(r.chimes.played.last == .error)
        Thread.sleep(forTimeInterval: 2.5)
        // Capacity is back once the backlog drains.
        #expect(r.pipeline.runFile(r.source))
        r.shutdown()
    }

    /// Holding the key past `maxRecordSeconds` rolls into the next buffer:
    /// every chunk is transcribed, nothing dropped, and pasted as one text.
    @Test func longRecordingRollsOverIntoChunks() {
        let fake = FakeTranscriber()
        var s = Pipeline.Settings()
        s.maxRecordSeconds = 1
        // Fed at 10x real time, so the drain keeps up the way it does live.
        let r = OfflineRunner(transcriber: fake, settings: s, speed: 10)
        pipelineLogQuiet()
        #expect(r.start(timeout: 5))
        _ = r.run(speechLike(seconds: 3.5))
        #expect(r.output.texts == ["dictation 2 dictation 3 dictation 4 dictation 5"])
        let audio = fake.inputs.dropFirst().map(\.count).reduce(0, +)
        #expect(audio > Int(2.9 * 16_000))
        r.shutdown()
    }

    /// A long dictation is cut into chunks at pauses once a chunk is past
    /// `chunkSeconds`, no cut lands in a phrase, and the chunks are pasted
    /// together, in order.
    @Test func longDictationIsSplitAtPauses() {
        let fake = FakeTranscriber()
        var s = Pipeline.Settings()
        s.chunkSeconds = 3
        let r = OfflineRunner(transcriber: fake, settings: s, speed: 10)
        pipelineLogQuiet()
        #expect(r.start(timeout: 5))
        _ = r.run(phrases(seconds: 12))
        let chunks = fake.contexts.count
        #expect(r.output.texts == [(0..<chunks).map { "dictation \($0 + 2)" }.joined(separator: " ")])
        #expect((3...5).contains(chunks), "chunks: \(chunks)")
        // Every chunk is at least chunkSeconds long except the last.
        let lengths = fake.inputs.dropFirst().map { Double($0.count) / 16_000 }
        #expect(lengths.dropLast().allSatisfy { $0 >= 2.5 }, "lengths: \(lengths)")
        r.shutdown()
    }

    /// Speech with no pause long enough to cut at never grows a chunk past
    /// `maxChunkSeconds` (Whisper's window, scaled down here): it is cut at
    /// its quietest moment instead, and no audio is lost or doubled.
    @Test func continuousSpeechIsCutBeforeTheWindowFills() {
        let fake = FakeTranscriber()
        var s = Pipeline.Settings()
        s.minChunkSeconds = 2
        s.chunkSeconds = 3
        s.maxChunkSeconds = 4
        s.quietSearchSeconds = 1
        let r = OfflineRunner(transcriber: fake, settings: s, speed: 10)
        pipelineLogQuiet()
        #expect(r.start(timeout: 5))
        // 0.35 s tones with 0.15 s gaps: shorter than any pause setting.
        _ = r.run(speechLike(seconds: 13))
        let lengths = fake.inputs.dropFirst().map { Double($0.count) / 16_000 }
        #expect(lengths.count >= 3, "lengths: \(lengths)")
        #expect(lengths.allSatisfy { $0 <= 4.05 }, "lengths: \(lengths)")
        #expect(lengths.dropLast().allSatisfy { $0 >= 3 }, "lengths: \(lengths)")
        r.shutdown()
    }

    /// Each chunk of a dictation is transcribed with the text so far as
    /// context; a new dictation starts with none.
    @Test func chunksCarryTheDictationSoFarAsContext() {
        let fake = FakeTranscriber()
        fake.script = [.text(""), .text("First part."), .text("second part,"), .text("third part."),
                       .text("fourth part."), .text("fifth part."), .text("sixth part.")]
        var s = Pipeline.Settings()
        s.chunkSeconds = 3
        let r = OfflineRunner(transcriber: fake, settings: s, speed: 10)
        pipelineLogQuiet()
        #expect(r.start(timeout: 5))
        let long = r.run(phrases(seconds: 8))
        let chunks = fake.contexts.count
        #expect(chunks >= 2, "contexts: \(fake.contexts)")
        #expect(fake.contexts.first == "")
        #expect(fake.contexts.dropFirst().first == "First part.")
        if chunks >= 3 { #expect(fake.contexts[2] == "First part. second part,") }
        #expect(long.text?.hasPrefix("First part. second part,") == true, "text: \(long.text ?? "nil")")
        _ = r.run(speechLike(seconds: 2))
        #expect(fake.contexts.count == chunks + 1)
        #expect(fake.contexts.last == "")
        r.shutdown()
    }

    /// Words the model repeats from the end of the previous chunk are not
    /// pasted twice.
    @Test func wordsRepeatedAcrossACutArePastedOnce() {
        let fake = FakeTranscriber()
        fake.script = [.text(""), .text("We will meet on Thursday"), .text("Thursday afternoon in the office.")]
        var s = Pipeline.Settings()
        s.chunkSeconds = 3
        let r = OfflineRunner(transcriber: fake, settings: s, speed: 10)
        pipelineLogQuiet()
        #expect(r.start(timeout: 5))
        _ = r.run(phrases(seconds: 5))
        #expect(r.output.texts == ["We will meet on Thursday afternoon in the office."], "\(r.output.texts)")
        r.shutdown()
    }

    /// Chunks are transcribed while the key is held, but nothing is pasted
    /// until it is released; then everything is, once.
    @Test func nothingIsPastedUntilTheKeyIsReleased() {
        let fake = FakeTranscriber()
        var s = Pipeline.Settings()
        s.chunkSeconds = 3
        let r = OfflineRunner(transcriber: fake, settings: s, speed: 10)
        pipelineLogQuiet()
        #expect(r.start(timeout: 5))
        r.source.load(phrases(seconds: 12))
        r.pipeline.press()
        #expect(r.pipeline.isRecording)
        r.source.waitUntilFed()
        Thread.sleep(forTimeInterval: 0.3)
        #expect(fake.contexts.count >= 2) // chunks already transcribed
        #expect(r.output.texts.isEmpty)
        r.pipeline.release()
        #expect(r.pipeline.waitUntilIdle(timeout: 5))
        #expect(r.output.texts.count == 1)
        r.shutdown()
    }

    /// A chunk that fails every attempt leaves a visible gap; the rest of
    /// the dictation is still pasted.
    @Test func failedChunkLeavesAGapNotALostDictation() {
        let fake = FakeTranscriber()
        let e = TranscribeError.inferenceFailed(-6)
        fake.script = [.text(""), .fail(e), .fail(e), .text(""), .fail(e), .text("the end.")]
        var s = Pipeline.Settings()
        s.chunkSeconds = 3
        let r = OfflineRunner(transcriber: fake, settings: s, speed: 10)
        pipelineLogQuiet()
        #expect(r.start(timeout: 5))
        #expect(r.run(phrases(seconds: 5)).text == "[…] the end.")
        // Nothing of it leaks into the next dictation.
        #expect(r.run(speechLike(seconds: 1)).text?.hasPrefix("dictation") == true)
        r.shutdown()
    }

    @Test func pauseDetectorFindsSilenceNotSpeech() {
        var d = Speech.PauseDetector()
        let talk = phrases(seconds: 1.4, talk: 1.4, pause: 0).samples
        let quiet = [Float](repeating: 0.0005, count: 8_000)
        talk.withUnsafeBufferPointer { d.feed($0) }
        #expect(d.quietSeconds < 0.05)
        quiet.withUnsafeBufferPointer { d.feed($0) }
        #expect(d.quietSeconds > 0.45)
        talk.withUnsafeBufferPointer { d.feed(UnsafeBufferPointer(rebasing: $0[0..<1_600])) }
        #expect(d.quietSeconds < 0.05)
    }

    /// With no free buffer to roll into, the recording ends at the cap and
    /// what was recorded is still delivered.
    @Test func recordingIsCappedWhenNoBufferIsFree() {
        let fake = FakeTranscriber()
        fake.delay = 1.5
        var s = Pipeline.Settings()
        s.maxRecordSeconds = 1
        s.queueDepth = 0
        let r = makeRunner(fake, s)
        #expect(r.start(timeout: 5))
        _ = r.run(speechLike(seconds: 4))
        #expect(r.output.texts == ["dictation 2 dictation 3"])
        r.shutdown()
    }

    // MARK: Faults

    @Test func corruptChunkIsRepairedBeforeTheModel() {
        let fake = FakeTranscriber()
        var faults = FileSource.Faults()
        faults.corruptAt = 0.8
        let r = makeRunner(fake, faults: faults)
        #expect(r.start(timeout: 5))
        let res = r.run(speechLike(seconds: 2))
        #expect(res.text != nil)
        #expect(fake.inputs.last?.finite == true)
        r.shutdown()
    }

    @Test func deviceLossMidRecordingKeepsWhatWasSaidAndRecovers() {
        let fake = FakeTranscriber()
        var faults = FileSource.Faults()
        faults.loseDeviceAt = 1.5
        let r = makeRunner(fake, faults: faults)
        #expect(r.start(timeout: 5))
        let res = r.run(speechLike(seconds: 4))
        #expect(res.text != nil)
        #expect(res.report.map { $0.audioSeconds < 1.7 } == true)
        // The next dictation works normally.
        r.source.faults = FileSource.Faults()
        let next = r.run(speechLike(seconds: 2))
        #expect(next.text != nil)
        #expect(next.report.map { $0.audioSeconds > 1.9 } == true)
        r.shutdown()
    }

    @Test func failedStartIsReportedAndTheNextPressWorks() {
        let fake = FakeTranscriber()
        var faults = FileSource.Faults()
        faults.failStarts = 1
        let r = makeRunner(fake, faults: faults)
        #expect(r.start(timeout: 5))
        let first = r.run(speechLike(seconds: 1))
        #expect(first.report == nil)
        #expect(r.chimes.played.last == .error)
        let second = r.run(speechLike(seconds: 1))
        #expect(second.text != nil)
        r.shutdown()
    }

    /// Two failures in a row reload the model, and the same audio is tried
    /// once more on the fresh one: the dictation is not lost.
    @Test func repeatedModelErrorsReloadAndRetryTheSameAudio() {
        let fake = FakeTranscriber()
        // Warm-up, two failures, the warm-up after the reload, then success.
        fake.script = [.text(""), .fail(.inferenceFailed(-6)), .fail(.inferenceFailed(-6)), .text(""), .text("back")]
        let r = makeRunner(fake)
        #expect(r.start(timeout: 5))
        let a = r.run(speechLike(seconds: 1))
        #expect(a.text == "back")
        #expect(fake.loads == 2) // reloaded after the second failure
        #expect(fake.inputs[1].count == fake.inputs[4].count) // same audio
        r.shutdown()
    }

    /// When every attempt fails the dictation is reported failed, and the
    /// next one works.
    @Test func persistentModelErrorsFailOneDictationOnly() {
        let fake = FakeTranscriber()
        let e = TranscribeError.inferenceFailed(-6)
        fake.script = [.text(""), .fail(e), .fail(e), .text(""), .fail(e)]
        let r = makeRunner(fake)
        #expect(r.start(timeout: 5))
        let a = r.run(speechLike(seconds: 1))
        guard case .failed? = a.report?.outcome else {
            Issue.record("expected failure, got \(String(describing: a.report?.outcome))")
            r.shutdown()
            return
        }
        #expect(r.chimes.played.last == .error)
        #expect(r.run(speechLike(seconds: 1)).text != nil)
        r.shutdown()
    }

    @Test func modelTimeoutIsRetriedNotAHang() {
        let fake = FakeTranscriber()
        fake.script = [.text(""), .fail(.timedOut(20))]
        let r = makeRunner(fake)
        #expect(r.start(timeout: 5))
        let a = r.run(speechLike(seconds: 1))
        #expect(a.text != nil)
        #expect(fake.calls == 3) // warm-up, the timeout, the retry
        r.shutdown()
    }

    @Test func missingModelIsRetriedWithoutCrashing() {
        let fake = FakeTranscriber()
        fake.loadFailures = 2
        var s = Pipeline.Settings()
        s.modelRetryInterval = 0.2
        let r = makeRunner(fake, s)
        r.pipeline.start()
        // Presses before the model is there are refused, not crashes.
        #expect(!r.pipeline.runFile(r.source))
        #expect(r.chimes.played.last == .error)
        #expect(r.pipeline.waitUntilReady(timeout: 5))
        #expect(fake.loads == 3)
        #expect(r.run(speechLike(seconds: 1)).text != nil)
        r.shutdown()
    }

    @Test func failedPasteIsRetried() {
        let fake = FakeTranscriber()
        var s = Pipeline.Settings()
        s.pasteRetryDelay = 0.01
        let r = makeRunner(fake, s)
        #expect(r.start(timeout: 5))
        r.output.failNext = 1
        #expect(r.run(speechLike(seconds: 1)).text != nil)
        r.shutdown()
    }

    @Test func outputFailureDoesNotStopLaterDictations() {
        let fake = FakeTranscriber()
        var s = Pipeline.Settings()
        s.pasteRetryDelay = 0.01
        let r = makeRunner(fake, s)
        #expect(r.start(timeout: 5))
        r.output.failNext = 2
        let a = r.run(speechLike(seconds: 1))
        guard case .failed? = a.report?.outcome else {
            Issue.record("expected failure")
            r.shutdown()
            return
        }
        #expect(r.output.keptTexts.count == 1) // left on the clipboard
        #expect(r.run(speechLike(seconds: 1)).text != nil)
        r.shutdown()
    }

    @Test func resamplesFromDeviceRate() {
        let fake = FakeTranscriber()
        let r = makeRunner(fake)
        #expect(r.start(timeout: 5))
        let res = r.run(speechLike(seconds: 2, rate: 48_000))
        #expect(res.report.map { abs($0.audioSeconds - 2.0) < 0.02 } == true)
        r.shutdown()
    }
}
