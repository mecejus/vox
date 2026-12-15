import Foundation

/// The dictation pipeline: key press → capture → key release → transcribe →
/// output.
///
/// Threads and what they own:
///   - CoreAudio IO thread: the C input callback, writing into the ring.
///   - `state` (serial queue): press/release, the recording session, the
///     drain timer that moves samples from the ring through the resampler
///     into the session's buffer.
///   - worker (one dedicated thread): the model. Transcribes finished
///     recordings in order.
///   - `output` (serial queue): pastes results in order.
///
/// Bounds and drop policy:
///   - Recordings live in a fixed pool of `queueDepth + 2` buffers (one being
///     recorded, one being transcribed, `queueDepth` waiting). A key press
///     when none is free is refused (an error cue, logged): the newest
///     dictation is the one dropped, before the user speaks it, and nothing
///     grows without bound.
///   - A long recording is split into chunks while the key is held: it
///     carries on in the next free buffer and the finished chunk is
///     transcribed while the user keeps talking. Its text is held, and the
///     whole dictation is pasted once, after the key is released. A failure
///     then costs one chunk, not the whole dictation (`gapMarker` shows
///     where), and releasing the key only waits for the last chunk. Chunks
///     stay inside Whisper's 30 s window
///     (`maxChunkSeconds`) and are cut at the best pause on offer: a
///     sentence-length one after `minChunkSeconds`, any after
///     `chunkSeconds`, else the quietest moment of the last
///     `quietSearchSeconds`. Each chunk is transcribed with the end of the
///     previous one as context, so a sentence carries on across the cut.
///     When no buffer is free, the chunk keeps growing; only when its
///     buffer (`maxRecordSeconds`) is full is the recording ended.
///   - A failed transcription is retried, the last time on a reloaded
///     model; a failed paste is retried once, and if that fails too the
///     text is left on the clipboard.
///   - Dictated audio and text live only in memory and are never written
///     anywhere but the pasteboard, for the paste itself.
///   - The ring between the audio thread and the drain holds seconds of
///     audio; if the drain ever falls that far behind, samples are dropped
///     on the audio thread and counted in the log.
///   - Every model call has a deadline; a stuck call is aborted.
public final class Pipeline: @unchecked Sendable {
    public struct Settings {
        public var maxRecordSeconds: Int = 1200
        /// Once a chunk is this long, it is ended at a sentence-length
        /// pause (`sentencePauseSeconds`).
        public var minChunkSeconds: Double = 18
        /// Once a chunk is this long, it is ended at any pause
        /// (`pauseSeconds`).
        public var chunkSeconds: Double = 26
        /// A chunk never grows past this while a buffer is free. Whisper
        /// hears 30 s at a time and, with timestamps off, cuts longer audio
        /// at exactly 30 s, often mid-word, and decodes the rest without
        /// context; words at that cut were lost. Here the chunk is cut at
        /// the quietest moment of its last `quietSearchSeconds` instead.
        public var maxChunkSeconds: Double = 29
        public var quietSearchSeconds: Double = 2.5
        /// Quiet that counts as the end of a sentence.
        public var sentencePauseSeconds: Double = 0.6
        /// Quiet that counts as a pause between words.
        public var pauseSeconds: Double = 0.25
        /// How much of the pause is repeated at the start of the next chunk,
        /// so the model never starts mid-sound.
        public var overlapSeconds: Double = 0.2
        /// At most this much of the previous chunk's text is given to the
        /// model as context for the next one, within one dictation.
        public var contextChars: Int = 220
        /// Stands in for a chunk that could not be transcribed, so a gap in
        /// a long dictation is visible rather than silent.
        public var gapMarker: String = "[…]"
        /// Delay before the one retry of a failed paste.
        public var pasteRetryDelay: TimeInterval = 0.4
        public var queueDepth: Int = 2
        /// Shorter recordings (or recordings with less speech than this) are
        /// ignored as stray taps.
        public var minSpeechSeconds: Double = 1.0 / 3.0
        /// Consecutive failed transcriptions before the model is reloaded.
        public var reloadAfterFailures: Int = 2
        public var drainInterval: TimeInterval = 0.02
        /// How often a model that failed to load is tried again.
        public var modelRetryInterval: TimeInterval = 30

        public init() {}
    }

    public enum Outcome: Equatable, Sendable {
        case delivered(chars: Int)
        case tooShort
        case noSpeech
        case failed(String)
    }

    /// One finished dictation, reported after its output (or failure).
    public struct Report: Sendable {
        public var id: Int
        public var outcome: Outcome
        public var audioSeconds: Double
        /// Key release (end of speech) to text handed to the system.
        public var latency: Double?
        /// Time spent in the model alone.
        public var inference: Double?
    }

    public let settings: Settings
    private let source: AudioSource
    private let transcriber: Transcriber
    private let output: TextOutput
    private let chimes: ChimePlayer

    private let state = DispatchQueue(label: "vox.state", qos: .userInteractive)
    private let outputQueue = DispatchQueue(label: "vox.output", qos: .userInitiated)
    private let pool: BufferPool

    /// Called on an arbitrary thread after each dictation completes.
    public var onReport: ((Report) -> Void)?
    /// Called when the audio source cannot recover in-process.
    public var onUnrecoverable: ((String) -> Void)?

    // MARK: state-queue-only

    private final class Session {
        let id: Int
        let buffer: SampleBuffer
        let resampler: Resampler
        var drainTimer: DispatchSourceTimer?
        var capped = false
        /// Resampled samples that arrived after the buffer filled; they open
        /// the next chunk when the recording rolls over.
        var spill: [Float] = []
        var pause = Speech.PauseDetector()
        /// The chunk before this one in the same dictation.
        var follows: Int?
        init(id: Int, buffer: SampleBuffer, resampler: Resampler) {
            self.id = id
            self.buffer = buffer
            self.resampler = resampler
        }
    }

    private var session: Session?
    private var resampler: Resampler?
    private var nextID = 1
    private var scratch = [Float](repeating: 0, count: 8192)

    // MARK: worker

    private struct Job {
        let id: Int
        let buffer: SampleBuffer
        let released: DispatchTime
        /// The chunk before this one in the same dictation, if any.
        var follows: Int? = nil
        /// The key was released: this chunk completes its dictation.
        let last: Bool
    }

    /// What one chunk came to.
    private struct Chunk {
        var outcome: Outcome
        var text = ""
        var inference: Double?
    }

    /// The chunks of the dictation being transcribed, held until its last
    /// one is done. Every recording ends in exactly one `last` job.
    private struct Dictation {
        var parts: [String] = []
        var heardAny = false
        var audioSeconds = 0.0
        var inference: Double?
        var failure: Outcome?
    }

    private let jobsLock = NSCondition()
    private var jobs: [Job] = []          // never longer than the pool
    private var stopping = false
    private var worker: Thread?
    private var modelReady = false        // guarded by jobsLock
    private var inFlightSamples = 0       // guarded by jobsLock
    private var unreported = 0            // guarded by jobsLock: enqueued, not yet reported
    private var consecutiveFailures = 0   // worker only
    /// The last chunk's id and text, for the chunk that follows it.
    private var carry: (id: Int, text: String)?  // worker only
    private var dictation = Dictation()  // worker only
    private let workerDone = DispatchSemaphore(value: 0)

    public init(source: AudioSource, transcriber: Transcriber, output: TextOutput, chimes: ChimePlayer, settings: Settings = Settings()) {
        self.source = source
        self.transcriber = transcriber
        self.output = output
        self.chimes = chimes
        self.settings = settings
        pool = BufferPool(count: settings.queueDepth + 2, capacity: settings.maxRecordSeconds * Speech.rate)
        source.onEvent = { [weak self] e in self?.handle(e) }
    }

    // MARK: - Lifecycle

    /// Starts the worker, which loads the model (once) and warms it up.
    /// Returns immediately; `waitUntilReady` blocks for tests and tools.
    public func start() {
        let t = Thread { [weak self] in self?.workerLoop() }
        t.name = "vox.worker"
        t.qualityOfService = .userInteractive
        t.stackSize = 8 << 20
        worker = t
        t.start()
    }

    public var isModelReady: Bool {
        jobsLock.lock()
        defer { jobsLock.unlock() }
        return modelReady
    }

    @discardableResult
    public func waitUntilReady(timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if isModelReady { return true }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return isModelReady
    }

    /// Ends any recording, finishes queued dictations, stops the worker and
    /// frees the model. Waits at least `timeout`, and longer while queued
    /// audio remains (about 1 s per 2 s of audio), so a restart does not
    /// throw away a long dictation that is still being transcribed.
    public func shutdown(timeout: TimeInterval = 10) {
        state.sync {
            if let s = session { finish(s, released: .now(), reason: "shutdown") }
        }
        jobsLock.lock()
        let queued = jobs.reduce(0) { $0 + $1.buffer.count } + inFlightSamples
        stopping = true
        jobsLock.broadcast()
        jobsLock.unlock()
        let wait = max(timeout, Double(queued) / Double(Speech.rate) / 2 + 10)
        if worker != nil, workerDone.wait(timeout: .now() + wait) == .timedOut {
            log.warn("shutdown_worker_timeout", ["waited_s": wait])
        }
        outputQueue.sync {}
    }

    private var stoppingNow: Bool {
        jobsLock.lock()
        defer { jobsLock.unlock() }
        return stopping
    }

    // MARK: - Key events (any thread)

    public func press() {
        state.async { self.beginRecording() }
    }

    public func release() {
        state.async {
            guard let s = self.session else { return }
            self.finish(s, released: .now(), reason: "release")
        }
    }

    /// Ends a recording without a key event (sleep, device loss).
    public func cancelRecording(reason: String) {
        state.async {
            guard let s = self.session else { return }
            self.finish(s, released: .now(), reason: reason)
        }
    }

    public var isRecording: Bool { state.sync { session != nil } }

    // MARK: - Recording (state queue)

    private func beginRecording() {
        guard session == nil else { return }
        guard isModelReady else {
            log.warn("press_ignored", ["reason": "model not ready"])
            chimes.play(.error)
            return
        }
        guard let buffer = pool.take() else {
            // Backpressure: every buffer is waiting for or in the model.
            log.warn("press_refused", ["reason": "transcription backlog full", "pool": pool.size])
            chimes.play(.error)
            return
        }
        chimes.play(.start)
        do {
            try source.start()
        } catch {
            pool.give(buffer)
            log.error("recording_start_failed", ["error": error])
            chimes.play(.error)
            source.invalidate()
            return
        }
        let rate = source.sampleRate
        if resampler?.inputRate != rate { resampler = Resampler(inputRate: rate) }
        guard let rs = resampler else {
            source.stop()
            pool.give(buffer)
            log.error("recording_start_failed", ["error": "no resampler for \(rate) Hz"])
            chimes.play(.error)
            return
        }
        rs.reset()
        let s = Session(id: nextID, buffer: buffer, resampler: rs)
        nextID += 1
        session = s

        let timer = DispatchSource.makeTimerSource(queue: state)
        timer.schedule(deadline: .now() + settings.drainInterval, repeating: settings.drainInterval, leeway: .milliseconds(5))
        // The timer follows the recording across rollovers, so it acts on
        // whichever session is current.
        timer.setEventHandler { [weak self] in
            guard let self, let s = self.session else { return }
            self.drain(s)
            if s.buffer.isFull {
                if !s.capped, !self.rollOver(s, overlap: 0, reason: "full") {
                    s.capped = true
                    log.warn("recording_capped", ["seconds": self.settings.maxRecordSeconds, "reason": "no free buffer"])
                    self.finish(s, released: .now(), reason: "max duration")
                }
                return
            }
            // When no buffer is free, rollOver fails and the chunk keeps
            // growing; the next tick tries again.
            let set = self.settings
            let seconds = Double(s.buffer.count) / Double(Speech.rate)
            let start = min(set.minChunkSeconds, set.chunkSeconds)
            guard seconds >= start else { return }
            if seconds >= max(set.maxChunkSeconds, set.chunkSeconds) {
                let cut = Speech.quietestPoint(s.buffer.samples, within: Int(set.quietSearchSeconds * Double(Speech.rate)))
                _ = self.rollOver(s, cut: cut, overlap: 0, reason: "longest")
                return
            }
            let needed = seconds >= set.chunkSeconds ? set.pauseSeconds : set.sentencePauseSeconds
            if s.pause.quietSeconds >= needed {
                _ = self.rollOver(s, overlap: Int(set.overlapSeconds * Double(Speech.rate)),
                                  reason: needed == set.pauseSeconds ? "pause" : "sentence")
            }
        }
        s.drainTimer = timer
        timer.resume()
        log.debug("recording_started", ["id": s.id, "rate": rate])
    }

    /// Moves everything in the ring through the resampler into the buffer.
    private func drain(_ s: Session, final: Bool = false) {
        scratch.withUnsafeMutableBufferPointer { tmp in
            while true {
                let n = source.ring.read(into: tmp)
                if n == 0 { break }
                s.resampler.process(UnsafeBufferPointer(rebasing: tmp[0..<n])) { out in
                    let kept = s.buffer.append(out)
                    if kept < out.count { s.spill.append(contentsOf: out[kept...]) }
                    s.pause.feed(out)
                }
                if s.buffer.isFull { break }
            }
            if final {
                s.resampler.process(UnsafeBufferPointer(start: tmp.baseAddress, count: 0), end: true) { out in
                    s.buffer.append(out)
                }
            }
        }
    }

    /// The key is still held: hand the current buffer, up to `cut` (default:
    /// all of it), to the worker as one chunk and keep recording into a
    /// fresh one, without stopping the microphone or resetting the
    /// resampler. The new chunk opens with the `overlap` samples before the
    /// cut and everything after it. Returns false when no buffer is free.
    private func rollOver(_ s: Session, cut: Int? = nil, overlap: Int, reason: String) -> Bool {
        guard session === s, let buffer = pool.take() else { return false }
        let next = Session(id: nextID, buffer: buffer, resampler: s.resampler)
        nextID += 1
        next.follows = s.id
        let end = min(cut ?? s.buffer.count, s.buffer.count)
        let from = end - min(overlap, end)
        if from < s.buffer.count {
            _ = buffer.append(UnsafeBufferPointer(rebasing: s.buffer.samples[from...]))
        }
        s.buffer.truncate(to: end)
        s.spill.withUnsafeBufferPointer { _ = buffer.append($0) }
        s.spill.removeAll()
        next.pause = s.pause
        next.pause.resetRun()
        next.drainTimer = s.drainTimer
        s.drainTimer = nil
        session = next
        log.info("recording_continued", ["id": s.id, "next": next.id, "reason": reason,
                                         "seconds": Double(s.buffer.count) / Double(Speech.rate)])
        enqueue(Job(id: s.id, buffer: s.buffer, released: .now(), follows: s.follows, last: false))
        return true
    }

    private func finish(_ s: Session, released: DispatchTime, reason: String) {
        guard session === s else { return }
        s.drainTimer?.cancel()
        s.drainTimer = nil
        source.stop()
        chimes.play(.stop)
        drain(s, final: true)
        session = nil

        let health = source.takeHealth()
        if health.droppedSamples > 0 || health.renderErrors > 0 || health.oversizedCallbacks > 0 {
            log.warn("audio_health", ["dropped_samples": health.droppedSamples, "render_errors": health.renderErrors,
                                      "oversized_callbacks": health.oversizedCallbacks])
        }
        log.debug("recording_finished", ["id": s.id, "reason": reason,
                                         "seconds": Double(s.buffer.count) / Double(Speech.rate)])
        enqueue(Job(id: s.id, buffer: s.buffer, released: released, follows: s.follows, last: true))
    }

    private func enqueue(_ job: Job) {
        jobsLock.lock()
        // Cannot exceed the pool: every job owns one of its buffers.
        jobs.append(job)
        unreported += 1
        jobsLock.signal()
        jobsLock.unlock()
    }

    private func handle(_ e: AudioSourceEvent) {
        switch e {
        case .deviceLost(let why):
            log.warn("audio_device_lost", ["reason": why])
            state.async {
                if let s = self.session { self.finish(s, released: .now(), reason: "device lost") }
                self.source.invalidate()
            }
        case .deviceChanged:
            break
        case .unrecoverable(let why):
            log.error("audio_unrecoverable", ["reason": why])
            onUnrecoverable?(why)
        }
    }

    // MARK: - Worker thread

    private func workerLoop() {
        defer {
            transcriber.unload()
            workerDone.signal()
        }
        loadModel()
        while true {
            jobsLock.lock()
            while jobs.isEmpty && !stopping { jobsLock.wait() }
            if jobs.isEmpty && stopping {
                jobsLock.unlock()
                return
            }
            let job = jobs.removeFirst()
            inFlightSamples = job.buffer.count
            jobsLock.unlock()
            process(job)
            jobsLock.lock()
            inFlightSamples = 0
            jobsLock.unlock()
        }
    }

    /// Loads the model, retrying periodically if the file is missing or bad,
    /// until it works or shutdown begins. Never exits the process.
    private func loadModel() {
        while true {
            do {
                try transcriber.load()
                warmUp()
                jobsLock.lock()
                modelReady = true
                jobsLock.unlock()
                return
            } catch {
                log.error("model_load_failed", ["error": error, "retry_in_s": settings.modelRetryInterval])
                jobsLock.lock()
                modelReady = false
                let deadline = Date().addingTimeInterval(settings.modelRetryInterval)
                while !stopping, jobsLock.wait(until: deadline) {}
                let stop = stopping
                jobsLock.unlock()
                if stop { return }
            }
        }
    }

    /// One throwaway inference so Metal compiles its pipelines and the
    /// weights are paged in before the first real dictation.
    private func warmUp() {
        let started = DispatchTime.now()
        var silence = [Float](repeating: 0, count: Speech.rate)
        for i in silence.indices { silence[i] = Float(i % 7) * 1e-5 }
        _ = try? silence.withUnsafeBufferPointer { try transcriber.transcribe($0, timeout: 120) }
        log.info("model_warm", ["ms": Self.ms(since: started)])
    }

    /// Transcribes one chunk and adds it to its dictation; the last chunk
    /// sends the whole dictation to the output.
    private func process(_ job: Job) {
        let audioSeconds = Double(job.buffer.count) / Double(Speech.rate)
        let chunk = transcribe(job)
        pool.give(job.buffer)

        dictation.audioSeconds += audioSeconds
        if let i = chunk.inference { dictation.inference = (dictation.inference ?? 0) + i }
        if case .failed = chunk.outcome {
            dictation.failure = chunk.outcome
            dictation.parts.append(settings.gapMarker)
        } else if !chunk.text.isEmpty {
            dictation.heardAny = true
            dictation.parts.append(chunk.text)
        }
        guard job.last else {
            log.info("chunk_held", ["id": job.id, "audio_s": audioSeconds, "chars": chunk.text.count])
            jobDone()
            return
        }

        let whole = dictation
        dictation = Dictation()
        var report = Report(id: job.id, outcome: whole.failure ?? chunk.outcome, audioSeconds: whole.audioSeconds)
        report.inference = whole.inference
        if whole.failure != nil { chimes.play(.error) }
        guard whole.heardAny else {
            finishReport(report)
            return
        }
        if whole.failure != nil { log.warn("dictation_has_gap", ["id": job.id]) }
        deliver(whole.parts.joined(separator: " "), report, released: job.released)
    }

    private func transcribe(_ job: Job) -> Chunk {
        // Context only flows from the chunk right before, and only if it was
        // heard; a chunk that is skipped or fails breaks the chain.
        let previous = job.follows != nil && carry?.id == job.follows ? carry?.text ?? "" : ""
        carry = nil
        let all = UnsafeMutableBufferPointer(mutating: job.buffer.samples)

        let fixed = Speech.sanitize(all)
        if fixed > 0 { log.warn("audio_samples_repaired", ["id": job.id, "count": fixed]) }

        let analysis = Speech.analyze(UnsafeBufferPointer(all))
        if analysis.peak == 0 && all.count > 0 {
            // All-zero input is what a revoked microphone permission (or a
            // muted device) delivers.
            log.warn("audio_all_silent", ["id": job.id, "hint": "microphone muted or access revoked?"])
        }
        if Double(all.count) / Double(Speech.rate) < settings.minSpeechSeconds {
            return Chunk(outcome: .tooShort)
        }
        if analysis.speech.isEmpty {
            return Chunk(outcome: .noSpeech)
        }
        let speech = UnsafeBufferPointer(rebasing: UnsafeBufferPointer(all)[analysis.speech])
        if Double(speech.count) / Double(Speech.rate) < settings.minSpeechSeconds {
            return Chunk(outcome: .tooShort)
        }

        if !isModelReady { loadModel() }
        let timeout = max(20, Double(speech.count) / Double(Speech.rate) * 3 + 10)
        let t0 = DispatchTime.now()
        var result: String?
        var failure = Outcome.noSpeech
        // What was said exists only in this buffer, so a model error is not
        // the end of it: retry, and the second failure in a row reloads the
        // model so the last attempt runs on a fresh one.
        let speechSeconds = Double(speech.count) / Double(Speech.rate)
        var context = Seam.context(previous, maxChars: settings.contextChars)
        for attempt in 1...3 {
            do {
                var t = try transcriber.transcribe(speech, timeout: timeout, context: context)
                if !context.isEmpty, WhisperEngine.looksDegenerate(t, seconds: speechSeconds) {
                    // Context can tip the decoder into a loop; this chunk
                    // then stands alone.
                    log.info("context_dropped", ["id": job.id])
                    context = ""
                    t = try transcriber.transcribe(speech, timeout: timeout, context: "")
                }
                result = t
                consecutiveFailures = 0
                break
            } catch {
                consecutiveFailures += 1
                failure = .failed(String(describing: error))
                log.error("transcription_failed", ["id": job.id, "error": error, "attempt": attempt,
                                                   "consecutive": consecutiveFailures])
                if consecutiveFailures >= settings.reloadAfterFailures {
                    log.warn("model_reload", ["after_failures": consecutiveFailures])
                    jobsLock.lock()
                    modelReady = false
                    jobsLock.unlock()
                    loadModel()
                    consecutiveFailures = 0
                }
                if stoppingNow { break }
            }
        }
        guard let heard = result else {
            return Chunk(outcome: failure, inference: Self.seconds(since: t0))
        }
        let inference = Self.seconds(since: t0)
        let text = Seam.dropRepeat(previous: previous, next: heard)
        guard !text.isEmpty else { return Chunk(outcome: .noSpeech, inference: inference) }
        // Context for the next chunk. It keeps Whisper's punctuation: a
        // context without a final period makes Whisper drop punctuation
        // from the whole next chunk.
        carry = (job.id, previous.isEmpty ? text : previous + " " + text)
        return Chunk(outcome: .delivered(chars: text.count), text: text, inference: inference)
    }

    private func deliver(_ text: String, _ pending: Report, released: DispatchTime) {
        outputQueue.async {
            var report = pending
            for attempt in 1...2 {
                do {
                    let at = try self.output.deliver(text)
                    report.outcome = .delivered(chars: text.count)
                    report.latency = Double(at.uptimeNanoseconds &- released.uptimeNanoseconds) / 1e9
                    break
                } catch {
                    report.outcome = .failed(String(describing: error))
                    log.error("output_failed", ["id": report.id, "error": error, "attempt": attempt])
                    if attempt == 1 { Thread.sleep(forTimeInterval: self.settings.pasteRetryDelay) }
                }
            }
            if case .failed = report.outcome {
                self.output.keep(text)
                self.chimes.play(.error)
            }
            self.finishReport(report)
        }
    }

    private func finishReport(_ r: Report) {
        var f: [String: Any] = ["id": r.id, "audio_s": r.audioSeconds]
        switch r.outcome {
        case .delivered(let chars): f["outcome"] = "delivered"; f["chars"] = chars
        case .tooShort: f["outcome"] = "too_short"
        case .noSpeech: f["outcome"] = "no_speech"
        case .failed(let why): f["outcome"] = "failed"; f["error"] = why
        }
        if let l = r.latency { f["latency_ms"] = Int(l * 1000) }
        if let i = r.inference { f["inference_ms"] = Int(i * 1000) }
        log.info("dictation", f)
        onReport?(r)
        jobDone()
    }

    private func jobDone() {
        jobsLock.lock()
        unreported -= 1
        jobsLock.unlock()
    }

    /// Waits until no recording is in progress and every chunk handed to the
    /// worker has been reported. For tools and tests.
    @discardableResult
    public func waitUntilIdle(timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let recording = state.sync { session != nil }
            jobsLock.lock()
            let busy = unreported
            jobsLock.unlock()
            if !recording && busy == 0 { return true }
            Thread.sleep(forTimeInterval: 0.01)
        }
        return false
    }

    static func seconds(since t: DispatchTime) -> Double {
        Double(DispatchTime.now().uptimeNanoseconds - t.uptimeNanoseconds) / 1e9
    }

    static func ms(since t: DispatchTime) -> Int { Int(seconds(since: t) * 1000) }

    // MARK: - Offline use

    /// Feeds a whole recording through the pipeline as if the key were held
    /// for its duration: press, play the file into the ring, release at the
    /// end. Used by the integration test, `vox transcribe` and the
    /// benchmarks. The source must be the FileSource this pipeline was built
    /// with.
    /// Returns false if the press was refused (no recording happened).
    @discardableResult
    public func runFile(_ file: FileSource) -> Bool {
        press()
        guard state.sync(execute: { session != nil }) else { return false }
        file.waitUntilFed()
        // Let the drain pick up the tail before "releasing the key".
        Thread.sleep(forTimeInterval: settings.drainInterval * 2)
        release()
        state.sync {}
        return true
    }
}
