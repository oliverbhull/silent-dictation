# Silent Dictation

A standalone macOS 14+ app for local spoken dictation and experimental silent recognition of a personal vocabulary learned from ordinary dictation. The workspace and personal learning data live under `~/Library/Application Support/Silent Dictation/`.

## Run

```sh
./scripts/build.sh
open "dist/Silent Dictation.app"
```

The build uses the Mac’s Developer ID Application identity when exactly one is available. Set `SILENT_DICTATION_SIGNING_IDENTITY` to select a specific identity. Ad hoc builds can require new macOS privacy grants after each rebuild.

## Global dictation

Open **Settings** in the app or choose **Dictation Settings** from the menu-bar waveform. Allow **Input Monitoring** for the shortcuts and **Accessibility** for insertion under Privacy & Security. If either list shows Silent Dictation as enabled while the app reports that it needs permission, remove that entry and use **+** to add the app bundle you launched. Quit and reopen the app if macOS asks. The first spoken hold requests microphone access. The app uses the system-selected input from Sound settings.

- **Spoken.** Focus a text field, hold **Fn**, wait for the recording indicator, speak, and release. The app pastes the local Conomo transcript into the field that has keyboard focus when transcription finishes. The transcript stays on the clipboard. If automatic paste is unavailable, the app opens a copyable preview. Use **Test dictation** to try the shortcut in the app. This works without AirPods or Motion & Fitness permission.
- **Silent.** Choose a modifier-only chord in Settings. The default is unassigned. Wear your AirPods, connect them, and grant **Motion & Fitness** access. Hold the chord while mouthing words you normally dictate, then release. Review or edit the suggestion and choose **Insert**, **Copy**, or **Cancel**. An empty editor means the model has yet to learn the words or found no confident match. Escape discards the take. A new Fn hold dismisses the silent review and starts spoken dictation. Silent capture and review use no microphone.
- **Pause.** The menu-bar entry works with the workspace window closed. Pause shortcuts before using Open Memo’s Fn shortcut. If Fn also opens Emoji & Symbols, switches input sources, or starts a macOS action, check the Globe key setting under System Settings → Keyboard.

For reviewed silent dictation, **Insert** requires the original app, window, editable field, and selection. If you switch targets, use the preview’s **Copy** action. A paste whose completion could not be verified keeps the reviewed text in the preview.

## Personal learning

Turn on **Learn from my dictation** in Settings and use Fn with AirPods as usual. Automatic enrollment requires word timestamps and confidence. Conomo’s worker currently returns text only, so new spoken holds do not add word examples. Existing learned examples remain available for silent dictation.

After three separate usable holds contain the same word on the same AirPods sensor side, the background trainer can enroll it. In silent mode the app looks for confident words in overlapping motion windows and reconstructs their order. **Learned words** in Settings shows the current vocabulary. Recognition across real spoken and silently mouthed speech is experimental.

Word labels and motion features stay under the private `Learning/` folder. The app retains up to 600 recent captures for 90 days and deletes the temporary microphone WAV when it has the transcript and timestamps. Turning learning off stops collection and background fitting while preserving the learned model for silent use. **Delete learning data** removes personal captures and models, including files from the older phrase learner. The Workspace’s recordings remain available in **Local recordings**.

## Training

Wear your AirPods and select them as sound output if samples do not arrive. The workspace shows the observed sample rate and enables its recording controls after it receives live motion. Grant Motion & Fitness access for the workspace and microphone access for the spoken reference takes.

Turn on **Show live motion in Training** in Settings to see the last three seconds of rotation rate and user acceleration on the X, Y, and Z axes. The plots update whenever motion is streaming, including between takes. Settings also lets you choose **System**, **Light**, or **Dark** appearance.

## Collect, train, and evaluate

- Press **Space** to start and **Space** again to stop. **Esc** cancels the current take. Say the phrase once, then mouth the same phrase silently on the next take. The app advances after completing the pair.
- The six phrases are editable. Each starts with five pair slots. Changing a phrase gives that phrase a fresh set of slots and retains the earlier recordings in the archive. Review a completed pair from the sidebar or **Review last pair** and choose **Redo spoken** or **Redo silent**.
- Review the Conomo transcript after each spoken take. The displayed phrase is the label. Silent takes and controls never open the microphone. The four training controls include two idle and two ordinary head-movement takes.
- **Train** fits two motion-only template classifiers. One uses the spoken examples and the other adds their paired silent examples, giving silent examples more weight. Both compare time-normalized motion shapes with banded dynamic time warping and use the recorded controls to filter idle and head motion. The app automatically retrains a current model from existing takes when upgrading from the original classifier.
- **Try it** runs a fresh silent take through the combined model. Weak matches appear as **Best guess**, with a second phrase if it scored closely. **Evaluate** saves a shuffled round with two fresh silent takes per phrase and four controls. Both models score the same trials. Results include phrase accuracy, controls rejected, and confusions. Evaluation and practice recordings stay outside training.

Recordings include the original Core Motion timestamps and rotation rate (rad/s) and user acceleration (g) on all three axes. Spoken captures also store mono 16-bit, 16 kHz WAV files and the host uptime when audio recording started. Phase labels, pair slots, superseded takes, transcripts, sample rates, and evaluation results are in `dataset.json`. Use **Local recordings** to find them. The app resumes incomplete pairs and evaluation rounds after relaunch.

## Local Conomo

Silent Dictation uses the local speech worker bundled in `/Applications/Memo.app` and the corresponding model from Memo’s downloaded assets or full installer. To use another installation, set `SILENT_DICTATION_CONOMO_WORKER` and `SILENT_DICTATION_CONOMO_MODEL_DIR` when launching.

```sh
swift test -c release
```

Use the packaged binary for local transcription:

```sh
"dist/Silent Dictation.app/Contents/MacOS/SilentDictation" --transcribe /path/to/16k-mono.wav
```

Run the motion probe through LaunchServices so macOS attributes Motion & Fitness access to the app bundle:

```sh
probe_output="$(mktemp)"
open -n -W --stdout "$probe_output" "dist/Silent Dictation.app" --args --probe-motion
cat "$probe_output"
rm "$probe_output"
```

See [Verification and pilot notes](VERIFICATION.md) for what was exercised and how to compare future models.
