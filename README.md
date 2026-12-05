# Silent Dictation

![Silent Dictation. Speak now. Mouth it later. Everyday dictation trains a personal silent vocabulary.](docs/images/silent-dictation-preview.png)

Silent Dictation is an experimental Mac app that **learns the words you say out loud so you can try mouthing them silently later**. Dictate into an email or note while wearing your AirPods. With learning enabled, the app pairs the words you say with motion from your AirPods and saves examples on your Mac. After it learns a word, you can try it silently and review the text before inserting it.

| Dictate aloud | Learn as you go | Try it silently |
| --- | --- | --- |
| Hold **Fn**, speak, and release to paste into the active text field. | Repeat a word across separate holds and watch your vocabulary grow. | Hold your silent shortcut and mouth a learned word. The app listens to AirPods motion with the microphone off. |

## Try your first word

The preview uses **AirPods that provide motion data** and the local speech engine from [Open Memo 0.9.1](https://github.com/oliverbhull/open-memo/releases/tag/v0.9.1). For that setup, use an Apple silicon Mac with macOS 15 or later. Install Open Memo in **Applications** and finish downloading its speech model. Building also requires the Swift toolchain from Xcode or the Command Line Tools.

From the Silent Dictation source directory, run:

```sh
./scripts/build.sh
open "dist/Silent Dictation.app"
```

1. Open the **Dictation** tab to see **Try silent dictation**. Wear and connect your AirPods, turn on **Learn from my dictation**, and choose a silent shortcut.
2. Click the practice field. Hold **Fn**, say **hello**, then release. Repeat in at least three separate holds with the same AirPods. The walkthrough shows when examples are saved and when a word is available to try.
3. Hold your silent shortcut, mouth the learned word, then release. Review the suggestion and choose **Insert** or **Copy**.

Allow **Input Monitoring** for global shortcuts, **Accessibility** for pasting, **Microphone** for spoken dictation, and **Motion & Fitness** for AirPods motion. If motion samples stop, select your AirPods as the Mac’s sound output or use **Reconnect AirPods**.

Silent recognition is an experiment with a personal vocabulary. Progress depends on usable word timings and consistent AirPods motion across recordings. Try short spoken holds and keep your head still. The review window can be empty when the app has no confident match.

## Using the shortcuts in other apps

- **Spoken dictation** works without AirPods. Click where you want the text, hold **Fn**, wait for the recording indicator, speak, and release. The transcript pastes into the focused field when transcription finishes. If paste is unavailable, the app shows a copyable preview.
- **Silent dictation** shows an editable suggestion. Inserting it requires the original app, window, field, and selection. Use **Copy** after changing targets. **Escape** cancels the silent take or review.
- The menu-bar waveform keeps shortcuts accessible when the workspace is closed. Pause Open Memo’s Fn shortcut if it conflicts. For macOS actions triggered by Fn, check **System Settings → Keyboard**.

If a permission appears enabled but the app still asks for it, remove the old entry from **Privacy & Security**, add the app bundle you launched, and reopen it. The build uses a Developer ID Application identity when exactly one is available. Set `SILENT_DICTATION_SIGNING_IDENTITY` to choose an identity. Ad hoc builds can need fresh permission grants after rebuilding.

## Your training data

Learning is opt-in. Transcription, training, and silent recognition run locally. Word labels and motion features live in the private `Learning/` folder under `~/Library/Application Support/Silent Dictation/`. A word can be enrolled after at least three separate usable holds on the same AirPods sensor side. The app retains up to 600 recent captures for 90 days and deletes temporary spoken-dictation audio after processing.

Turning learning off stops collection and background training. Previously learned words stay available for silent use. **Delete learning data** in Settings removes personal learning examples and models. The advanced Training workspace stores its own recordings under **Local recordings**.

## Advanced motion training

Wear your AirPods and select them as sound output if samples do not arrive. The workspace shows the observed sample rate and enables its recording controls after it receives live motion. Grant Motion & Fitness access for the workspace and microphone access for the spoken reference takes.

Turn on **Show live motion in Training** in Settings to see the last three seconds of rotation rate and user acceleration on the X, Y, and Z axes. The plots update whenever motion is streaming, including between takes. Settings also lets you choose **System**, **Light**, or **Dark** appearance.

### Collect, train, and evaluate

- Press **Space** to start and **Space** again to stop. **Esc** cancels the current take. Say the phrase once, then mouth the same phrase silently on the next take. The app advances after completing the pair.
- The six phrases are editable. Each starts with five pair slots. Changing a phrase gives that phrase a fresh set of slots and retains the earlier recordings in the archive. Review a completed pair from the sidebar or **Review last pair** and choose **Redo spoken** or **Redo silent**.
- Review the Conomo transcript after each spoken take. The displayed phrase is the label. Silent takes and controls never open the microphone. The four training controls include two idle and two ordinary head-movement takes.
- **Train** fits two motion-only template classifiers. One uses the spoken examples and the other adds their paired silent examples, giving silent examples more weight. Both compare time-normalized motion shapes with banded dynamic time warping and use the recorded controls to filter idle and head motion. The app automatically retrains a current model from existing takes when upgrading from the original classifier.
- **Try it** runs a fresh silent take through the combined model. Weak matches appear as **Best guess**, with a second phrase if it scored closely. **Evaluate** saves a shuffled round with two fresh silent takes per phrase and four controls. Both models score the same trials. Results include phrase accuracy, controls rejected, and confusions. Evaluation and practice recordings stay outside training.

Recordings include the original Core Motion timestamps and rotation rate (rad/s) and user acceleration (g) on all three axes. Spoken captures also store mono 16-bit, 16 kHz WAV files and the host uptime when audio recording started. Phase labels, pair slots, superseded takes, transcripts, sample rates, and evaluation results are in `dataset.json`. Use **Local recordings** to find them. The app resumes incomplete pairs and evaluation rounds after relaunch.

## Local Conomo

Silent Dictation uses the local Conomo worker in `/Applications/Memo.app` and the matching model from Open Memo’s downloaded assets. To use another compatible installation, set `SILENT_DICTATION_CONOMO_WORKER` and `SILENT_DICTATION_CONOMO_MODEL_DIR` when launching. Learning needs timed word transcripts from the local runtime.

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
