# Testing

All numbers below were measured on 2026-10-25. The machine was a MacBook
with an Apple M1 and 8 GB of RAM, running macOS 26.6.2. vox used
`ggml-large-v3-turbo-q5_0.bin` on Metal with language `auto`. Raw outputs land in `bench/out/` (not committed).

## Test suite

```bash
scripts/swift.sh test
```

**74 tests in 12 suites, all passing** (about 23 s). The integration tests use
`ggml-tiny.bin` and speech generated with macOS `say`, so no microphone is
needed.

| Suite | What it covers |
|---|---|
| RingTests | wraparound, overflow drops newest and counts them, power-of-two sizing, a 2M-sample producer/consumer stress run (order preserved, nothing lost) |
| ResamplerTests | 44.1/48/24/96 kHz → 16 kHz (length and level), 16 kHz passthrough, reuse across sessions |
| SpeechTests | NaN/Inf/out-of-range repair, silence and low noise rejected, speech found and padded, a lone click ignored |
| WAVTests | PCM16 round trip, garbage and truncated headers throw, data chunk overrunning the file tolerated, stereo float downmix |
| ConfigTests | defaults for missing keys, unsafe values clamped, first run writes defaults, malformed JSON, model path resolution |
| LogTests | rotation keeps N files and stays bounded, one JSON object per line, level filtering |
| FnTrackerTests | fn edges, other keys ignored, resync releases a key-up lost while the tap was disabled |
| TextTests | WER, non-speech annotation stripping, decoder-loop detection, chunk-join context and repeated-word removal |
| BufferTests | fixed-capacity buffer and truncation, fixed-size pool, process stats, finding the quietest point between words |
| PasteTests | against a private pasteboard: an app that reads 600 ms late still pastes the dictation (not the old clipboard), the clipboard is restored right after the read, a paste nothing reads stays on the clipboard, the dictation is marked transient and concealed, a copy made during the paste is kept, a failed keystroke restores and errors |
| PipelineTests | the real pipeline with a scriptable fake model (see faults below) |
| IntegrationTests | the real pipeline with whisper.cpp (see below) |

### Integration test: WAV through the full pipeline

`IntegrationTests.wavThroughFullPipelineInRealTime` plays a spoken sentence
into the ring at real-time speed from its own thread, as the microphone
callback would. From there it goes through the real drain, resampler, silence
trim, whisper.cpp and the ordered output. It asserts WER < 0.25 and latency
< 10 s. `deviceRateAudioIsResampled` does the same from 48 kHz.

### Fault tests

| Fault | Test(s) | Result |
|---|---|---|
| Device loss mid-recording | `deviceLossMidRecordingKeepsWhatWasSaidAndRecovers` (fake model), `deviceLossWithRealModel` | The audio up to the loss is transcribed. The next dictation works normally. No crash. |
| Corrupt audio chunk (NaN, ±Inf, 1e9) | `corruptChunkIsRepairedBeforeTheModel`, `corruptChunkWithRealModel` | Samples repaired before the model. The model never sees a non-finite value, and the sentence still comes through (WER < 0.4). |
| Model error | `repeatedModelErrorsReloadTheModel`, `persistentModelErrorsFailOneDictationOnly`, `modelErrorsRecoverWithRealModel` | A failure is logged and retried once. The second in a row fails the dictation (error cue) and reloads the model, and the next dictation works. |
| Inference hang | `modelTimeoutIsRetriedNotAHang`, `inferenceDeadlineAbortsAndEngineSurvives` | A real whisper.cpp call is aborted via its abort callback when the deadline passes. The same engine transcribes correctly afterwards. |
| Missing / corrupt model file | `missingModelIsRetriedWithoutCrashing`, `missingModelFileIsAnErrorNotACrash`, `corruptModelFileIsAnErrorNotACrash` | An error, not a crash. Presses are refused (logged) until the model loads, and loading is retried. |
| Audio start failure | `failedStartIsReportedAndTheNextPressWorks` | Logged as an error. The next press works. |
| Output (paste) failure | `outputFailureDoesNotStopLaterDictations`, `nothingReadsItSoTheDictationStaysOnTheClipboard` | A failed paste is not retried: the text is left on the clipboard and later dictations are unaffected. A paste nothing reads stays on the clipboard. |
| Backlog | `backlogRefusesNewPressInsteadOfGrowing` | With every buffer busy, a press is refused (logged). Capacity returns once the backlog drains. |
| Long dictation | `longDictationIsSplitAtPauses`, `continuousSpeechIsCutBeforeTheWindowFills`, `chunksCarryTheDictationSoFarAsContext`, `wordsRepeatedAcrossACutArePastedOnce`, `bestCutIsTheMiddleOfTheLongestPause`, `pressAfterABreakWakesTheModel`, `longDictationInChunksKeepsEveryWord` (real model), `longRecordingRollsOverIntoChunks`, `nothingIsPastedUntilTheKeyIsReleased`, `failedChunkLeavesAGapNotALostDictation`, `recordingIsCappedWhenNoBufferIsFree` | Split at the longest pause near the end of a full chunk; speech with no usable pause is cut at its quietest moment before `maxChunkSeconds`, so no chunk outgrows Whisper's window. Each chunk gets the dictation so far as context, a new dictation none, and a word repeated at the join is pasted once. Nothing is pasted while the key is held; on release all chunks are pasted once, in order, with `[…]` where one failed every attempt. With the real model the joined text matches the whole script. The recording ends only if no buffer is free. |

## Latency: end of speech → text output

`vox bench --runs 3 bench/audio/*.wav`. Each clip is played
into the pipeline in real time, as a person speaking. The clock starts at
key release (end of the clip) and stops when the text is handed to the
output, which is the moment Cmd+V would be posted.

Corpus: 11 synthetic clips from `bench/make_corpus.sh` (0.5–36 s; English,
German, Lithuanian).

| | n | p50 | p90 | p99 | max |
|---|---|---|---|---|---|
| bench (3 runs per clip) | 33 | **2169 ms** | **2462 ms** | 5280 ms | 5280 ms |
| 1 h soak (corpus looped) | 313 | 2169 ms | 2485 ms | 5154 ms | 5165 ms |

Per clip (median of 3):

| clip | audio | latency |
|---|---|---|
| tiny | 0.5 s | 2021 ms |
| yes | 1.9 s | 2045 ms |
| short | 4.1 s | 2095 ms |
| german | 5.7 s | 2169 ms |
| code | 6.0 s | 2144 ms |
| lithuanian | 6.1 s | 2214 ms |
| note | 7.3 s | 2190 ms |
| email | 7.4 s | 2201 ms |
| numbers | 7.4 s | 2160 ms |
| paragraph | 15.7 s | 2437 ms |
| long | 36.2 s | 5136 ms |

**What this means:**
- **Latency is flat at about 2.1 s for anything under 30 s.** Whisper always
  encodes a full 30 s window, and on an M1 GPU that costs about 1.9 s for
  large-v3-turbo, close to the hardware's limit. Clips over 30 s need a
  second window, hence `long`.
- **It's predictable.** Run-to-run spread is ±20 ms, the worst case is set by
  audio length alone, and nothing depends on a network.

### Speed-ups tried

| change | effect |
|---|---|
| Auto language detection re-encoded the first window (whisper.cpp) | **Patched:** auto-language dictations went from 4.05 s to 2.15 s, with identical text |
| Detection used the previous call's `audio_ctx` (whisper.cpp) | **Patched:** wrong-language garbage after any shortened call |
| `fast_decode` (shortened window, `audio_ctx` = clip + 384 frames) | p50 1093 ms, but p99 18.3 s (decoder loops and full-window fallback), mean WER 0.127 vs 0.097, and one clip gained an invented sentence. **Off by default.** |
| Smaller padding (64–256 frames) | Faster still, but frequent garbage ("It's the", repeated sentences). Rejected. |

Accuracy, mean WER over the corpus with the default settings: **0.097**. Most
of that is formatting rather than mistakes ("March 14th at 3.30" for "March
fourteenth at three thirty", "30-second"). Lithuanian has one real word
boundary error.

## Long dictations: accuracy at the cuts

Measured on 2026-12-08 on the same M1, model and settings, with
`vox transcribe` (the full pipeline, fed at 8× real time). Four clips of
70–77 s generated with `say` (English: Samantha, Daniel, Karen; Lithuanian:
Ona), with long, comma-heavy sentences, so cuts fall mid-sentence. WER
against the spoken text:

| clip | before | after |
|---|---|---|
| plan (en) | 0.113 | 0.004 |
| story (en) | 0.031 | 0.008 |
| science (en) | 0.004 | 0.000 |
| lithuanian | 0.412 | 0.126 |
| **mean** | **0.140** | **0.034** |

Before, a chunk ended at the first 0.35 s pause after 30 s, so every chunk
ran a little past Whisper's 30 s window, which, with timestamps off, cuts at
exactly 30.0 s without regard to words and decodes the remainder alone.
Whole phrases at that point were lost ("and if we cannot fix them by Friday
we ship without the change…"). Now chunks end before 29 s at the best pause
on offer (or the quietest moment between words), and each is transcribed
with the text before it as context. The remaining Lithuanian errors are in
the first chunk, with no cut involved. Short clips are unchanged; the 36 s
`long` clip went from 0.121 to under 0.05.

Tried and dropped: pasting a chunk without its final period and letting the
next chunk decide whether the sentence went on. With a context that ends
unpunctuated, Whisper stops punctuating the whole next chunk, which is worse
than an occasional period at a mid-sentence cut.

Changed on 2026-12-15: chunks are no longer cut at the first good pause after
18 s. They run to 28.5 s and are cut in the middle of the longest pause in
their last 10 s, without overlap, so dictations under 28 s are never cut.
Four clips of about 45-55 s (3 English, 1 Lithuanian): no missing or doubled
words with either version, but two of the old cuts fell in running speech and
none of the new ones do. Remaining differences are numerals and Lithuanian
letter endings.

## Responsiveness (2026-12-15)

- **`fast_decode` re-tested and rejected again.** On 24 short sentences (18
  English, 6 Lithuanian, half with noise) with decoder loops bounded, padding
  of 600-900 frames took 1.0-1.9 s typically but mean WER was 0.08-0.16
  against 0.010 for the full window, mostly dropped phrases ("Commit and push
  it." became "and push it.").
- **Waking the model on key press.** In the service log (377 dictations under
  20 s), inference took a median 2.26 s right after another dictation and
  2.6 s after 5 idle minutes or more. The wake-up takes about 0.1 s when the
  model is already resident and 0.8 s when it is not.
- **Bounded decoding.** An uncertain decode is redone at most once instead of
  up to five times, and a decoder loop is cut off. Output on the 24 sentences
  is unchanged.

## Default model: `large-v3-turbo`, English (2026-12-15)

`small` was the default for a short while because it is about four times
faster, and it came close on the synthetic clips below. In real dictation its
accuracy was clearly worse, so the default is `large-v3-turbo-q5_0` again. Clean
`say` voices do not predict accuracy on real speech. The default language is
now `en`; the numbers above this section were measured with `auto`.

Short clips made with `say`, half of the first two rows with added noise,
language `auto`; time is the median spent in the model.

| clips | large-v3-turbo | small |
|---|---|---|
| English (18) | 2.2 s, WER 0.006 | 0.65 s, WER 0.011 |
| Lithuanian (6) | 2.3 s, WER 0.029 | 0.78 s, WER 0.676 |
| Lithuanian, clean (12) | 2.3 s, WER 0.099 | 0.82 s, WER 0.630 |
| French (8) | 2.1 s, WER 0.000 | 0.49 s, WER 0.015 |
| Spanish (8) | 2.1 s, WER 0.000 | 0.50 s, WER 0.000 |

`small` is not usable for Lithuanian, even with the language set. Use
`large-v3-turbo` for that. With language `en`, the 18 English clips took
0.40-0.62 s.

## Soak test: 1 hour

```bash
vox soak --minutes 60 --speed 1 --corpus bench/audio --csv bench/out/soak.csv
```

The 11-clip corpus was looped through the real pipeline at real-time
playback for 60 minutes. That's 313 dictations, back to back, far heavier
than real use. Resources were sampled every 30 s (88 samples).

| | start | min | max | end |
|---|---|---|---|---|
| memory footprint | 733 MB | 702 MB | 764 MB | **706 MB** |
| resident (RSS) | 712 MB | 630 MB | 712 MB | 662 MB |
| threads | 31 (loading) | 7 | 31 | **8** |

Footprint by quarter of the hour (mean): 760 → 708 → 706 → 706 MB.

**Memory plateaued:** it settled at 706 MB after about 20 minutes and stayed
there, with no upward trend. Threads stayed at 7–8 after model load.
Failures: **0 of 313**. CPU averaged 2.3% of one core; inference itself runs
on the GPU. Latency in the last quarter matched the first (p50 2169 ms
overall).

The ~700 MB is the resident model plus compute buffers, allocated once at
startup and reused for every dictation.

## Not covered by these tests

- **Real microphone, real fn key and real paste.** Not exercised in this
  run: they need vox installed and granted Accessibility and Microphone
  access. The code paths below the hardware (ring, drain, resampler, model,
  output ordering) are the ones tested above. `vox mic-test` checks the
  real microphone path in one command.
- **Physical device unplug, sleep/wake and revoked permissions.** Device
  loss is simulated at the source boundary (the same event the CoreAudio
  listeners raise). The CoreAudio listeners, the IOKit sleep handler and the
  Accessibility-revoked handler are written but were not triggered on
  hardware.
- **Multi-day uptime.** The soak ran 1 hour.
