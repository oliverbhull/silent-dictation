import AppKit
import SwiftUI

enum DictationAppearance: String, CaseIterable, Identifiable {
    case system = "System", light = "Light", dark = "Dark"

    static let key = "dictationAppearance"
    var id: Self { self }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }

    var appKitAppearance: NSAppearance? {
        switch self {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }
}

struct AppSurface: ViewModifier {
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        content.background(scheme == .dark ? Color.black : Color.white)
            .tint(.primary)
    }
}

@main
enum Entry {
    @MainActor
    static func main() {
        let arguments = CommandLine.arguments
        if arguments.contains("--probe-motion") {
            runMotionProbe()
        } else if let index = arguments.firstIndex(where: { $0 == "--transcribe" || $0 == "--transcribe-timed" }),
                  arguments.indices.contains(index + 1) {
            do {
                let runtime = try ConomoRuntime.installed()
                let audio = URL(fileURLWithPath: arguments[index + 1])
                if arguments[index] == "--transcribe-timed" {
                    let transcript = try runtime.dictation(audio, timed: true, job: ConomoJob())
                    guard !transcript.words.isEmpty else {
                        throw PrototypeError.message("Conomo returned no word timing.")
                    }
                    for word in transcript.words {
                        print(String(format: "%.3f–%.3f %@", word.start, word.end, word.word))
                    }
                } else {
                    print(try runtime.transcribe(audio))
                }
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
    @AppStorage(DictationAppearance.key) private var appearance = DictationAppearance.system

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
            MainView(session: session, coordinator: coordinator)
                .modifier(AppSurface())
                .preferredColorScheme(appearance.colorScheme)
        }
        .defaultSize(width: 860, height: 620)

        Settings {
            DictationSettings(coordinator: coordinator, learning: coordinator.learning)
                .frame(width: 560, height: 605)
                .modifier(AppSurface())
                .preferredColorScheme(appearance.colorScheme)
        }

        MenuBarExtra("Silent Dictation", systemImage: "waveform") {
            DictationMenu(coordinator: coordinator)
        }
    }
}

private struct MainView: View {
    private enum Page: String, CaseIterable {
        case dictation = "Dictation", training = "Training", settings = "Settings"
    }

    let session: Session
    @ObservedObject var coordinator: GlobalDictation
    @ObservedObject private var ownership: CaptureOwnership
    @State private var page = Page.dictation
    @State private var showGuidedTraining = false
    @State private var sample = ""

    init(session: Session, coordinator: GlobalDictation) {
        self.session = session
        self.coordinator = coordinator
        ownership = session.ownership
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                ForEach(Page.allCases, id: \.self) { item in
                    Button {
                        page = item
                    } label: {
                        Text(item.rawValue)
                            .font(.body.weight(page == item ? .semibold : .regular))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(page == item ? Color.primary.opacity(0.1) : .clear,
                                        in: RoundedRectangle(cornerRadius: 5))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(page == item ? .isSelected : [])
                    .disabled(item != page && ownership.owner == .workspace)
                }
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            Divider()
            switch page {
            case .dictation: dictation
            case .training:
                HStack(spacing: 8) {
                    Button("Captured examples") { showGuidedTraining = false }
                        .disabled(!showGuidedTraining || ownership.owner == .workspace)
                    Button("Guided practice") { showGuidedTraining = true }
                        .disabled(showGuidedTraining)
                    Spacer()
                }
                .padding(.horizontal, 22)
                .padding(.vertical, 10)
                Divider()
                if showGuidedTraining {
                    WorkspaceView(session: session, ownership: ownership)
                } else {
                    TrainingExamplesView(coordinator: coordinator, learning: coordinator.learning)
                }
            case .settings:
                DictationSettings(coordinator: coordinator, learning: coordinator.learning)
            }
        }
        .frame(minWidth: 620, minHeight: 520)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            coordinator.refreshPermissions()
        }
    }

    private var dictation: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                Text("Dictation").font(.largeTitle.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                VStack(alignment: .leading, spacing: 6) {
                    Text("Spoken dictation").font(.headline)
                    Text("Focus a text field in any app. Hold Fn while you speak, then release to paste the transcript.")
                        .foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text("Silent dictation").font(.headline)
                    if coordinator.chord == .unassigned {
                        Text("Choose a silent shortcut in Settings. Wear your AirPods, hold the shortcut, and silently mouth words you normally dictate.")
                    } else {
                        Text("Wear your AirPods and hold \(coordinator.chord.rawValue) while you silently mouth words you normally dictate. Release to review it.")
                    }
                }
                .foregroundStyle(.primary)
                Divider()
                VStack(alignment: .leading, spacing: 8) {
                    Text("Test dictation").font(.headline)
                    TextEditor(text: $sample)
                        .font(.body)
                        .scrollContentBackground(.hidden)
                        .padding(5)
                        .frame(minHeight: 95)
                        .overlay(Rectangle().strokeBorder(Color.primary.opacity(0.22)))
                        .accessibilityLabel("Test dictation")
                }
                if coordinator.readiness != .ready || !coordinator.accessibility || coordinator.conomo == "Local Conomo unavailable" {
                    HStack {
                        Text(coordinator.readinessDescription).foregroundStyle(.secondary)
                        Button("Open Settings") { page = .settings }
                    }
                }
            }
            .frame(maxWidth: 610, alignment: .leading)
            .padding(28)
            .frame(maxWidth: .infinity)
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
    @AppStorage(DictationAppearance.key) private var appearance = DictationAppearance.system
    @AppStorage("showLiveMotionSidebar") private var showLiveMotionSidebar = false

    var body: some View {
        Form {
            SwiftUI.Section("Appearance") {
                Picker("Appearance", selection: $appearance) {
                    ForEach(DictationAppearance.allCases) { Text($0.rawValue).tag($0) }
                }
                Toggle("Show live motion in Training", isOn: $showLiveMotionSidebar)
            }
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
                LabeledContent("Transcription", value: coordinator.conomo)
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
                Text("Automatic enrollment is paused because Conomo does not provide word timing.")
                    .foregroundStyle(.secondary)
                LabeledContent("Stored word examples", value: "\(learning.count)")
                LabeledContent("Learned words", value: "\(learning.model?.wordCount ?? 0)")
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
        .scrollContentBackground(.hidden)
        .onAppear { coordinator.refreshPermissions() }
        .confirmationDialog("Delete local examples and models?", isPresented: $confirmDeletion) {
            Button("Delete learning data", role: .destructive, action: coordinator.deleteLearning)
        }
    }
}
