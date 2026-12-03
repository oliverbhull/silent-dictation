import SwiftUI

struct DictationWalkthrough: View {
    @ObservedObject var coordinator: GlobalDictation
    @ObservedObject var learning: PersonalLearning
    @Binding var sample: String
    let openSettings: () -> Void

    @FocusState private var sampleFocused: Bool

    private var practiceWord: String? {
        coordinator.learnedPracticeWord
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Try silent dictation")
                        .font(.largeTitle.weight(.semibold))
                        .accessibilityAddTraits(.isHeader)
                    Text("Your AirPods pick up motion as you speak. The app pairs that motion with the words you say, then uses those examples when you mouth words silently.")
                        .foregroundStyle(.secondary)
                }
                setup
                spokenPractice
                silentPractice
                Text("The same shortcuts work in other apps. Click where you want the text before you start.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: 610, alignment: .leading)
            .padding(28)
            .frame(maxWidth: .infinity)
        }
    }

    private var setup: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Set up").font(.headline)
            Toggle("Learn from my dictation", isOn: Binding(
                get: { learning.enabled }, set: coordinator.setLearning
            ))
            Text("Word examples and AirPods motion are saved on this Mac.")
                .foregroundStyle(.secondary)
            if coordinator.motion.rate != nil {
                Label("AirPods motion connected", systemImage: "checkmark.circle")
            } else {
                Label(coordinator.motion.title, systemImage: "earbuds")
                    .help(coordinator.motion.detail)
                Text(coordinator.motion.detail)
                    .foregroundStyle(.secondary)
                if learning.enabled || coordinator.chord != .unassigned {
                    Button("Reconnect AirPods", action: coordinator.reconnectAirPods)
                }
            }
            Picker("Silent shortcut", selection: Binding(
                get: { coordinator.chord }, set: coordinator.setChord
            )) {
                ForEach(SilentChord.allCases) { Text($0.rawValue).tag($0) }
            }
            if coordinator.paused {
                Button("Resume shortcuts") { coordinator.setPaused(false) }
            } else if coordinator.readiness == .permission {
                Button("Allow Input Monitoring", action: coordinator.requestInputMonitoring)
            } else if coordinator.readiness != .ready {
                Text(coordinator.readiness.rawValue)
            }
            if !coordinator.accessibility {
                Button("Allow pasting into text fields", action: coordinator.requestAccessibility)
            }
            if coordinator.microphone == "Microphone permission required" {
                Text("Allow microphone access in System Settings to dictate aloud.")
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
                    Link("Open microphone settings", destination: url)
                }
            }
            if coordinator.conomo == "Local Conomo unavailable" {
                Text("The local speech engine (Conomo) is unavailable.")
                Button("Open dictation settings", action: openSettings)
            }
        }
        .font(.callout)
    }

    private var spokenPractice: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Speak aloud").font(.headline)
            Text("Click the field below. Hold Fn, say “hello,” then release to paste. Try three separate holds so the app can learn how you say it.")
            TextEditor(text: $sample)
                .focused($sampleFocused)
                .font(.body)
                .scrollContentBackground(.hidden)
                .padding(5)
                .frame(minHeight: 80)
                .overlay(Rectangle().strokeBorder(Color.primary.opacity(0.22)))
                .accessibilityLabel("Practice text")
            if !coordinator.trainingActivity.isEmpty {
                Text(coordinator.trainingActivity)
                    .accessibilityIdentifier("latestSpokenPractice")
            }
            LearningProgress(learning: learning)
        }
    }

    private var silentPractice: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Mouth a word silently").font(.headline)
            if let practiceWord {
                if coordinator.chord == .unassigned {
                    Text("Choose a silent shortcut above to try “\(practiceWord)”.")
                } else {
                    Text("Hold \(coordinator.chord.rawValue), mouth “\(practiceWord)” without speaking, then release. Review the result before inserting it.")
                    Button("Focus practice field") { sampleFocused = true }
                }
            } else if !learning.enabled {
                Text("Turn on Learn from my dictation above to start collecting examples.")
            } else if coordinator.motion.rate == nil {
                Text("Connect and wear your AirPods to try a word silently.")
            } else {
                Text("A practice word will appear when the app has enough matching examples. Keep your head still and repeat the same word in separate spoken holds.")
            }
            if let suggestion = coordinator.latestSilentSuggestion {
                Text(suggestion.isEmpty ? "Last silent try found no words. Try mouthing the word again."
                     : "Last silent try recognized “\(suggestion)”.")
                    .accessibilityIdentifier("latestSilentPractice")
            }
        }
    }
}

struct LearningProgress: View {
    @ObservedObject var learning: PersonalLearning

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            let learned = learning.model?.wordCount ?? 0
            Text("\(learning.count) saved word examples · \(learned) words available for silent dictation")
                .monospacedDigit()
            if !learning.status.isEmpty {
                Text(learning.status)
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
    }
}
