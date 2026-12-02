import AppKit
import SwiftUI

@main
enum Entry {
    @MainActor
    static func main() {
        let arguments = CommandLine.arguments
        if arguments.contains("--probe-motion") {
            runMotionProbe()
        } else if let index = arguments.firstIndex(of: "--transcribe"),
                  arguments.indices.contains(index + 1) {
            do {
                let runtime = try WhistleRuntime.installed()
                print(try runtime.transcribe(URL(fileURLWithPath: arguments[index + 1])))
            } catch {
                fputs("\(error.localizedDescription)\n", stderr)
                exit(1)
            }
        } else {
            SilentDictationApp.main()
        }
    }
}

@MainActor
private struct SilentDictationApp: App {
    @NSApplicationDelegateAdaptor(AppLifecycle.self) private var lifecycle
    @StateObject private var session: Session
    @StateObject private var coordinator: GlobalDictation

    init() {
        let feed = MotionFeed()
        let store = DatasetStore()
        let ownership = CaptureOwnership()
        let learning = PersonalLearning(workspace: store)
        _session = StateObject(wrappedValue: Session(store: store, feed: feed, ownership: ownership))
        let coordinator = GlobalDictation(feed: feed, ownership: ownership, learning: learning)
        _coordinator = StateObject(wrappedValue: coordinator)
        coordinator.start()
    }

    var body: some Scene {
        Window("Silent Dictation", id: "workspace") {
            WorkspaceView(session: session, ownership: session.ownership, dictation: coordinator)
        }
        .defaultSize(width: 1060, height: 620)

        Settings {
            DictationSettings(coordinator: coordinator, learning: coordinator.learning)
        }

        MenuBarExtra("Silent Dictation", systemImage: "waveform") {
            DictationMenu(coordinator: coordinator)
        }
    }
}

private final class AppLifecycle: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

private struct DictationMenu: View {
    @ObservedObject var coordinator: GlobalDictation
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Text(coordinator.readinessDescription)
        Text(coordinator.motion.title)
        Divider()
        Button("Open workspace") {
            openWindow(id: "workspace")
            NSApp.activate(ignoringOtherApps: true)
        }
        SettingsLink { Text("Dictation Settings…") }
        Button(coordinator.paused ? "Resume shortcuts" : "Pause shortcuts") {
            coordinator.setPaused(!coordinator.paused)
        }
        Divider()
        Button("Quit Silent Dictation") { NSApp.terminate(nil) }.keyboardShortcut("q")
    }
}

private struct DictationSettings: View {
    @ObservedObject var coordinator: GlobalDictation
    @ObservedObject var learning: PersonalLearning
    @State private var confirmDeletion = false

    var body: some View {
        Form {
            SwiftUI.Section("Shortcuts") {
                LabeledContent("Spoken dictation", value: "Hold Fn")
                Picker("Silent dictation", selection: Binding(get: { coordinator.chord }, set: coordinator.setChord)) {
                    ForEach(SilentChord.allCases) { Text($0.rawValue).tag($0) }
                }
                Toggle("Pause shortcuts", isOn: Binding(get: { coordinator.paused }, set: coordinator.setPaused))
                Text("If Globe opens a system action, check the Globe key setting under System Settings → Keyboard.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            SwiftUI.Section("Permissions and readiness") {
                LabeledContent("Shortcuts", value: coordinator.readiness.rawValue)
                LabeledContent("Microphone", value: coordinator.microphone)
                LabeledContent("Accessibility", value: coordinator.accessibility ? "Allowed" : "Required for insertion")
                LabeledContent("Transcription", value: coordinator.whistle)
                LabeledContent("Motion", value: coordinator.motion.title)
                HStack {
                    if coordinator.readiness == .permission {
                        Button("Request Input Monitoring", action: coordinator.requestInputMonitoring)
                    }
                    if !coordinator.accessibility {
                        Button("Request Accessibility", action: coordinator.requestAccessibility)
                    }
                    Button("Refresh", action: coordinator.refreshPermissions)
                }
            }
            SwiftUI.Section("Personal learning") {
                Toggle("Learn from my dictation", isOn: Binding(get: { learning.enabled }, set: coordinator.setLearning))
                LabeledContent("Stored examples", value: "\(learning.count)")
                LabeledContent("Enrolled phrases", value: "\(learning.model?.labels.count ?? 0)")
                if let phrase = coordinator.practiceText, learning.enabled {
                    if coordinator.practiceArmed {
                        Text("Hold \(coordinator.chord.rawValue) and silently mouth “\(phrase)”.")
                        Button("Cancel practice", action: coordinator.disarmPractice)
                    } else {
                        Button("Mouth it silently", action: coordinator.armPractice)
                            .disabled(coordinator.chord == .unassigned || coordinator.paused)
                        Text(phrase).textSelection(.enabled)
                    }
                }
                Button("Delete learning data…", role: .destructive) { confirmDeletion = true }
            }
            if !coordinator.timings.isEmpty || !coordinator.status.isEmpty || !learning.status.isEmpty {
                SwiftUI.Section("Diagnostics") {
                    ForEach(Array([coordinator.timings, coordinator.status, learning.status].enumerated()),
                            id: \.offset) { _, line in
                        if !line.isEmpty { Text(line).textSelection(.enabled) }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 560, height: 605)
        .onAppear { coordinator.refreshPermissions() }
        .confirmationDialog("Delete local examples and models?", isPresented: $confirmDeletion) {
            Button("Delete learning data", role: .destructive, action: coordinator.deleteLearning)
        }
    }
}
