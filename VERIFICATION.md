# Silent Dictation verification

## Automated checks

All 18 release tests passed on December 2, 2026. The suite covers physical-key edge replay, held keys across startup and wake, overlap, Escape, quick release, a late permission grant, duplicate and stale callbacks, and exclusive ownership with workspace Space recording. Fixture tests exercise the old dataset and frozen workspace models, timestamped 48 kHz to 16 kHz PCM conversion, AirPods overlap and source-change gates, and delivery after learning failures.

The word learner tests cover automatic enrollment across spoken holds, model reload, recognition in a new word order, and rejection of both sustained head rotation and a turn that overlaps one word. These tests use synthetic 50 Hz motion. The packaged Whistle runner returned six timestamped words from a synthetic clip and produced the same transcript with timestamping on or off.

The review tests exercise empty suggestions, exact edited text, composition gating, mic-denied and Whistle-unavailable silent holds, copy fallback, cancellation, and retention and deletion. These tests use injected input and destination services. Native IME behavior, application-specific Accessibility support, and clipboard behavior during real paste are part of physical acceptance.

## Release build and local ASR

The local ad hoc bundle passed strict signature verification and launched via LaunchServices. The packaged CLI recognized the synthetic test phrase, and the existing workspace manifest had the same SHA-256 before and after launch.

The standalone Whistle runtime processed a short synthetic 16 kHz clip in 132, 138, and 186 ms on this Mac, including Python process startup. A cold runtime check took 123 ms. The build uses the existing per-file runtime with cancellation and a process deadline. These measurements exclude microphone startup and do not represent either microphone’s key-down or release timing.

The app measures Fn down to the first admitted PCM frame and release to readable text in Settings → Diagnostics. Learning windows use the tap’s host frame times. Motion diagnostics measure Core Motion timestamp to callback on the host clock, which includes delivery latency. They do not measure sensor or earbud latency in isolation. [Apple AVAudioTime documentation](https://developer.apple.com/documentation/avfaudio/avaudiotime)

## Physical acceptance

LaunchServices ran the packaged motion probe with AirPods Pro connected. It reported 25 callbacks with valid samples, a 50.0 Hz observed rate, and 29.4 ms of timestamp-to-callback delivery time with AirPods selected as the system input and output. Starting the probe directly as a shell subprocess hit macOS privacy attribution, so the README uses LaunchServices for the probe.

A desktop fixture using the production spoken paste implementation replaced a selection in a native AppKit field and a WebKit contenteditable field. The transcript included Unicode, and the WebKit fixture's neighboring field kept its value. The implementation declined to paste into a secure AppKit field. The packaged app displayed the Settings tab in light and dark appearance.

Physical Fn holds and measurements through both microphone routes are pending. The rebuilt bundle reported that it needed Input Monitoring and Accessibility for this check. Use the packaged app with Open Memo closed or its Fn shortcut paused. Check both the built-in and AirPods microphones in TextEdit and a browser draft, including first words, single insertion, source changes, and the timing values in Settings. With learning enabled, dictate several different sentences with a shared word. Check that the stored examples are individual word labels and motion features, and that the word can be enrolled automatically. With learning off or AirPods disconnected, repeat ordinary spoken dictation.

Run the silent chord with microphone permission denied and Whistle unavailable. Check the macOS microphone indicator through capture and review, then edit and return to Fn. Change app, window, field, and selection to exercise the retained copy fallback. Include secure fields, IME composition, a concurrent clipboard change, a short release, Escape, disconnect, and first-word recovery on the next hold. Close the workspace, then pause and resume shortcuts from the menu bar.

## Recognition baseline and pilot

The archived workspace round has 2 correct accepted silent phrases out of 12 and 4 rejected controls out of 4 for both saved models. The handoff reports 4 correct first choices out of 12 for the combined model with rejection disabled. These figures describe the archived workspace experiment.

The word-level pilot is pending. Train on ordinary Fn dictation and test silently mouthed words in new sentences from later sessions. Reseat the AirPods between sessions. Include idle, nodding, turning, walking, chewing and unfamiliar words, both alone and during articulation. Compare word error rate, recognized-word coverage, and false words on controls with and without head-motion filtering. Repeat with increasing amounts of spoken training data.

The automatic word trainer supports an optional frozen validation file at `Learning/frozen-word-evaluation.json` under Application Support. Use schema `1` with a `takes` array containing `words` (an ordered array of expected word labels, empty for a control) and `motion` (a serialized `MotionWindow` with stream, timestamps and samples). Include silent word sequences and motion-only controls. The first candidate must improve on an empty result, and later candidates must preserve or improve word error without increasing false words on controls. Validation takes never enter training. Without the file, the app uses repeatability across independent spoken holds to enroll words.
