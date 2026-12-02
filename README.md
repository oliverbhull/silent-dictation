# Silent Dictation

A standalone macOS 14+ app for local spoken dictation and a small, personal vocabulary of silently mouthed phrases. The workspace and personal learning data live under `~/Library/Application Support/Silent Dictation/`.

## Run

```sh
./scripts/build.sh
open "dist/Silent Dictation.app"
```

## Global dictation

Open **Dictation Settings** from the menu-bar waveform. Allow **Input Monitoring** for the shortcuts and **Accessibility** for insertion under Privacy & Security. If Silent Dictation is missing from the Input Monitoring list, click **+** and choose the app bundle you launched. Quit and reopen the app if macOS asks. The first spoken hold requests microphone access. The app uses the system-selected input from Sound settings.

- **Spoken.** Focus a text field, hold **Fn**, wait for the recording indicator, speak, and release. The app inserts the local Whistle result when it can verify the original editor. Otherwise it opens a copyable transcript. This works without AirPods or Motion & Fitness permission.
- **Silent.** Choose a modifier-only chord in Settings. The default is unassigned. Wear your AirPods, connect them, and grant **Motion & Fitness** access. Hold the chord while mouthing one short phrase, then release. Review or edit the suggestion and choose **Insert**, **Copy**, or **Cancel**. An empty editor means the model is still enrolling or abstained. Escape discards the take. A new Fn hold dismisses the silent review and starts spoken dictation. Silent capture and review use no microphone.
- **Pause.** The menu-bar entry works with the workspace window closed. Pause shortcuts before using Open Memo’s Fn shortcut. If Fn also opens Emoji & Symbols, switches input sources, or starts a macOS action, check the Globe key setting under System Settings → Keyboard.

The original app, window, editable field, and selection must be available for automatic insertion. If you switch targets, use the preview’s **Copy** action. A paste whose completion could not be verified keeps the reviewed text in the preview.

## Personal learning

**Learn from my dictation** starts off. When enabled, eligible spoken takes save the original Whistle text and time-aligned AirPods motion as provisional examples. A reviewed silent **Insert**, **Copy**, or **Save example** confirms what you mouthed when **Learn from this take** is checked. Uncheck it if your edits change the words you mouthed.

Start with two different phrases of up to eight words and 100 characters. Each needs two usable examples, including a confirmed silent take. For the most recent eligible spoken phrase, choose **Mouth it silently** in Settings, hold the configured silent chord while following the prompt, then choose **Save example**. Practice saves without inserting.

The app keeps up to 240 examples for 90 days, pruned at launch and as examples are added. The private `Learning/` folder contains text, motion, timing, and models. The microphone WAV is temporary and editor details stay in memory. Turning learning off discards pending learning work and retains the fitted model for silent use. **Delete learning data** removes personal examples and models. The Workspace’s separate recordings remain available in **Local recordings**.

## Workspace

Wear your AirPods and select them as sound output if samples do not arrive. The workspace shows the observed sample rate and enables its recording controls after it receives live motion. Grant Motion & Fitness access for the workspace and microphone access for the spoken reference takes.

The **Live motion** sidebar shows the last three seconds of rotation rate and user acceleration on the X, Y, and Z axes. The sidebar button in the header toggles it. The plots update whenever motion is streaming, including between takes.

## Collect, train, and evaluate

- Press **Space** to start and **Space** again to stop. **Esc** cancels the current take. Say the phrase once, then mouth the same phrase silently on the next take. The app advances after completing the pair.
- The six phrases are editable. Each starts with five pair slots. Changing a phrase gives that phrase a fresh set of slots and retains the earlier recordings in the archive. Review a completed pair from the sidebar or **Review last pair** and choose **Redo spoken** or **Redo silent**.
- Review the Whistle transcript after each spoken take. The displayed phrase is the label. Silent takes and controls never open the microphone. The four training controls include two idle and two ordinary head-movement takes.
- **Train** fits two motion-only template classifiers. One uses the spoken examples and the other adds their paired silent examples, giving silent examples more weight. Both compare time-normalized motion shapes with banded dynamic time warping and use the recorded controls to filter idle and head motion. The app automatically retrains a current model from existing takes when upgrading from the original classifier.
- **Try it** runs a fresh silent take through the combined model. Weak matches appear as **Best guess**, with a second phrase if it scored closely. **Evaluate** saves a shuffled round with two fresh silent takes per phrase and four controls. Both models score the same trials. Results include phrase accuracy, controls rejected, and confusions. Evaluation and practice recordings stay outside training.

Recordings include the original Core Motion timestamps and rotation rate (rad/s) and user acceleration (g) on all three axes. Spoken captures also store mono 16-bit, 16 kHz WAV files and the host uptime when audio recording started. Phase labels, pair slots, superseded takes, transcripts, sample rates, and evaluation results are in `dataset.json`. Use **Local recordings** to find them. The app resumes incomplete pairs and evaluation rounds after relaunch.

## Local Whistle

The app uses the installed Memo Agent Python runtime and local `whistle.cact` weights through the Cactus Whistle file API. It does not launch Memo Agent or write to its files. The defaults look under `~/dev/memo-agent/state/`. For another local installation, set `SILENT_DICTATION_WHISTLE_PYTHON` and `SILENT_DICTATION_WHISTLE_WEIGHTS` when launching.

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
