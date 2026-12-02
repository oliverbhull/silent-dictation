# Silent Dictation verification

## Automated checks

All 18 release tests passed on December 2, 2026. The suite covers physical-key edge replay, held keys across startup and wake, overlap, Escape, quick release, a late permission grant, duplicate and stale callbacks, and exclusive ownership with workspace Space recording. Fixture tests exercise the old dataset and frozen workspace models, timestamped 48 kHz to 16 kHz PCM conversion, AirPods overlap and source-change gates, and delivery after learning failures.

The review tests exercise empty suggestions, exact edited text, composition gating, mic-denied and Whistle-unavailable silent holds, copy fallback, cancellation, practice without insertion, and retention and deletion. These tests use injected input and destination services. Native IME behavior, application-specific Accessibility support, and clipboard behavior during real paste are part of physical acceptance.

## Release build and local ASR

The local ad hoc bundle passed strict signature verification and launched via LaunchServices. The packaged CLI recognized the synthetic test phrase, and the existing workspace manifest had the same SHA-256 before and after launch.

The standalone Whistle runtime processed a short synthetic 16 kHz clip in 132, 138, and 186 ms on this Mac, including Python process startup. A cold runtime check took 123 ms. The build uses the existing per-file runtime with cancellation and a process deadline. These measurements exclude microphone startup and do not represent either microphone’s key-down or release timing.

The app measures Fn down to the first admitted PCM frame and release to readable text in Settings → Diagnostics. Learning windows use the tap’s host frame times. Motion diagnostics measure Core Motion timestamp to callback on the host clock, which includes delivery latency. They do not measure sensor or earbud latency in isolation. [Apple AVAudioTime documentation](https://developer.apple.com/documentation/avfaudio/avaudiotime)

## Physical acceptance

LaunchServices ran the packaged motion probe with AirPods Pro connected. It reported 25 callbacks with valid samples, a 50.0 Hz observed rate, and 29.4 ms of timestamp-to-callback delivery time with AirPods selected as the system input and output. Starting the probe directly as a shell subprocess hit macOS privacy attribution, so the README uses LaunchServices for the probe.

Physical shortcut holds, insertion into real editors, and measurements through both microphone routes are pending. Use the packaged app with Open Memo closed or its Fn shortcut paused. Check both the built-in and AirPods microphones in TextEdit and a browser draft, including first words, single insertion, source changes, and the timing values in Settings. With learning enabled, check one example’s raw label, overlapping motion, and matching capture ID. With learning off or AirPods disconnected, repeat ordinary spoken dictation.

Run the silent chord with microphone permission denied and Whistle unavailable. Check the macOS microphone indicator through capture and review, then edit and return to Fn. Change app, window, field, and selection to exercise the retained copy fallback. Include secure fields, IME composition, a concurrent clipboard change, a short release, Escape, disconnect, and first-word recovery on the next hold. Close the workspace, then pause and resume shortcuts from the menu bar.

## Recognition baseline and pilot

The archived workspace round has 2 correct accepted silent phrases out of 12 and 4 rejected controls out of 4 for both saved models. The handoff reports 4 correct first choices out of 12 for the combined model with rejection disabled. These figures describe the archived workspace experiment.

The three-day pilot is pending. Collect five randomized holds per phrase across six phrases on three days. Reseat the buds between sessions. Include idle, head motion, chewing, and out-of-set phrases. Reserve whole sessions for evaluation and keep their takes out of enrollment. Compare a nearest-duration baseline, spoken-only templates, silent-only templates, and combined templates on the same held-out takes. Hold confirmed silent examples fixed while increasing spoken examples. Record correct first guesses, abstentions, incorrect suggestions, false accepts on controls, and reviewed corrections.

The personal trainer supports a frozen evaluation file at `Learning/frozen-evaluation.json` under Application Support. Its format is a JSON object with `schema` set to `1` and a `takes` array. Each take contains the raw `samples` array in the workspace motion format and a `phrase` string for a held-out phrase, or `null` for a control or out-of-set phrase. Keep at least one phrase and one control in the file. A candidate needs more correct accepted phrases and no increase in false accepts to replace the current model. Frozen samples never enter training.
