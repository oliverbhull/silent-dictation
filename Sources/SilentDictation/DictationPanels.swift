import AppKit
import SwiftUI

@MainActor
final class DictationPanels {
    private var indicator: NSPanel?
    private var preview: NSPanel?

    func showIndicator(_ title: String, icon: String) {
        let panel = indicator ?? makePanel(interactive: false)
        panel.contentView = NSHostingView(rootView:
            Label(title, systemImage: icon)
                .font(.callout.weight(.semibold))
                .padding(.horizontal, 18).padding(.vertical, 12)
                .background(.regularMaterial, in: Capsule())
                .padding(3)
        )
        position(panel, nearBottom: true)
        panel.orderFrontRegardless()
        indicator = panel
    }

    func hideIndicator() { indicator?.orderOut(nil) }

    func showPreview(_ draft: DictationDraft, coordinator: GlobalDictation) {
        let panel = preview ?? makePanel(interactive: true)
        panel.title = draft.title
        panel.contentView = NSHostingView(rootView: DictationPreview(draft: draft, coordinator: coordinator))
        position(panel, nearBottom: true)
        panel.makeKeyAndOrderFront(nil)
        preview = panel
    }

    func hidePreview() { preview?.orderOut(nil) }
    var previewHasKey: Bool { preview?.isKeyWindow == true }

    private func makePanel(interactive: Bool) -> NSPanel {
        let panel = DictationPanel(contentRect: .zero,
                                   styleMask: interactive ? [.titled, .nonactivatingPanel] : [.borderless, .nonactivatingPanel],
                                   backing: .buffered, defer: false)
        panel.interactive = interactive
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = false
        panel.animationBehavior = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        if !interactive {
            panel.backgroundColor = .clear
            panel.isOpaque = false
            panel.ignoresMouseEvents = true
        }
        return panel
    }

    private func position(_ panel: NSPanel, nearBottom: Bool) {
        let pointer = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(pointer) }) ?? NSScreen.main,
              let size = panel.contentView?.fittingSize else { return }
        panel.setContentSize(size)
        panel.setFrameOrigin(NSPoint(x: screen.visibleFrame.midX - size.width / 2,
                                     y: screen.visibleFrame.minY + (nearBottom ? 85 : 150)))
    }
}

private final class DictationPanel: NSPanel {
    var interactive = false
    override var canBecomeKey: Bool { interactive }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class DictationDraft: ObservableObject {
    let id: UUID
    let title: String
    let practice: Bool
    let motion: MotionWindow?
    let ticket: UUID?
    let recordedAt: Date
    let target: EditorTarget?
    let activation: UUID
    @Published var text: String
    @Published var canTeach: Bool
    @Published var teach: Bool
    @Published var detail: String
    @Published var inserting = false
    @Published var allowInsert: Bool
    var hasComposition: () -> Bool = { false }

    init(id: UUID, title: String, text: String, detail: String, practice: Bool = false,
         motion: MotionWindow? = nil, ticket: UUID? = nil, recordedAt: Date = Date(),
         target: EditorTarget? = nil, activation: UUID = UUID()) {
        self.id = id
        self.title = title
        self.text = text
        self.detail = detail
        self.practice = practice
        self.motion = motion
        self.ticket = ticket
        self.recordedAt = recordedAt
        self.target = target
        self.activation = activation
        canTeach = ticket != nil
        teach = ticket != nil
        allowInsert = target != nil
    }
}

private struct DictationPreview: View {
    @ObservedObject var draft: DictationDraft
    let coordinator: GlobalDictation

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(draft.detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            PreviewEditor(draft: draft)
                .frame(height: 89)
                .accessibilityLabel("Dictation text")
            if draft.canTeach {
                Toggle("Learn from this take", isOn: $draft.teach)
            }
            HStack {
                Button("Cancel") { coordinator.cancelDraft() }
                    .disabled(draft.inserting)
                    .keyboardShortcut(.cancelAction)
                Spacer()
                if !draft.practice {
                    Button("Copy") { coordinator.confirmDraft(.copy) }.disabled(disabled)
                    if draft.allowInsert {
                        Button("Insert") { coordinator.confirmDraft(.insert) }.disabled(disabled)
                    }
                } else {
                    Button("Save example") { coordinator.confirmDraft(.save) }
                        .disabled(disabled || !draft.teach)
                }
            }
        }
        .padding(16)
        .frame(width: 400)
    }

    private var disabled: Bool { draft.inserting || draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
}

// NSTextView commits composition before publishing edited text. Review actions never submit marked text.
private struct PreviewEditor: NSViewRepresentable {
    let draft: DictationDraft

    func makeCoordinator() -> Coordinator { Coordinator(draft) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.borderType = .bezelBorder
        if let editor = scroll.documentView as? NSTextView {
            editor.string = draft.text
            editor.isRichText = false
            editor.isAutomaticTextReplacementEnabled = false
            editor.isAutomaticQuoteSubstitutionEnabled = false
            editor.isAutomaticDashSubstitutionEnabled = false
            draft.hasComposition = { [weak editor] in editor?.hasMarkedText() == true }
            editor.textContainerInset = NSSize(width: 5, height: 5)
            editor.delegate = context.coordinator
            DispatchQueue.main.async { editor.window?.makeFirstResponder(editor) }
        }
        return scroll
    }

    func updateNSView(_ view: NSScrollView, context: Context) {
        (view.documentView as? NSTextView)?.isEditable = !draft.inserting
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        let draft: DictationDraft
        init(_ draft: DictationDraft) { self.draft = draft }

        func textDidChange(_ notification: Notification) {
            guard let editor = notification.object as? NSTextView else { return }
            if !editor.hasMarkedText() { draft.text = editor.string }
        }

        func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.cancelOperation(_:)), textView.hasMarkedText() {
                textView.inputContext?.discardMarkedText()
                return true
            }
            return false
        }
    }
}
