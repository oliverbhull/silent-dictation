import AppKit
import SwiftUI

@MainActor
final class DictationPanels {
    private var indicator: NSPanel?
    private var preview: NSPanel?

    func showWaveform(level: @escaping () -> Double) {
        let panel = indicator ?? makePanel(interactive: false)
        let size = NSSize(width: 80, height: 27)
        let host = NSHostingView(rootView: RecordingWaveform(level: level))
        host.sizingOptions = []
        panel.contentView = host
        position(panel, contentSize: size, waveform: true)
        panel.orderFrontRegardless()
        indicator = panel
    }

    func showIndicator(_ title: String, icon: String) {
        let panel = indicator ?? makePanel(interactive: false)
        let font = NSFont.systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        let textWidth = min(420, ceil((title as NSString).size(withAttributes: [.font: font]).width))
        let textSize = (title as NSString).boundingRect(
            with: NSSize(width: textWidth + 1, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin], attributes: [.font: font])
        let size = NSSize(width: textWidth + 61, height: max(43, ceil(textSize.height) + 24))

        let content = NSView(frame: NSRect(origin: .zero, size: size))
        let image = NSImageView(frame: NSRect(x: 16, y: (size.height - 17) / 2, width: 17, height: 17))
        image.image = NSImage(systemSymbolName: icon, accessibilityDescription: nil)
        image.contentTintColor = .labelColor
        image.setAccessibilityElement(false)
        content.addSubview(image)

        let label = NSTextField(wrappingLabelWithString: title)
        label.font = font
        label.frame = NSRect(x: 42, y: 12, width: textWidth + 1, height: size.height - 24)
        content.addSubview(label)

        applyAppearance(to: panel)
        content.wantsLayer = true
        content.layer?.backgroundColor = panel.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor.black.cgColor : NSColor.white.cgColor
        content.layer?.cornerRadius = 8
        content.layer?.borderWidth = 1
        content.layer?.borderColor = NSColor.gray.withAlphaComponent(0.45).cgColor
        panel.contentView = content
        position(panel, contentSize: size)
        panel.orderFrontRegardless()
        indicator = panel
    }

    func hideIndicator() {
        indicator?.orderOut(nil)
        indicator?.contentView = nil
    }

    func showPreview(_ draft: DictationDraft, coordinator: GlobalDictation) {
        let panel = preview ?? makePanel(interactive: true)
        panel.title = draft.title
        let size = NSSize(width: 400, height: 198)
        let content = NSView(frame: NSRect(origin: .zero, size: size))
        let host = NSHostingView(rootView: DictationPreview(draft: draft, coordinator: coordinator))
        // The panel owns the frame. Avoid feeding SwiftUI's layout back into
        // AppKit as window content size constraints during an update pass.
        host.sizingOptions = []
        host.frame = content.bounds
        host.autoresizingMask = [.width, .height]
        content.addSubview(host)
        panel.contentView = content
        applyAppearance(to: panel)
        position(panel, contentSize: size)
        panel.makeKeyAndOrderFront(nil)
        preview = panel
    }

    func hidePreview() { preview?.orderOut(nil) }
    var previewHasKey: Bool { preview?.isKeyWindow == true }

    private func applyAppearance(to panel: NSPanel) {
        let stored = UserDefaults.standard.string(forKey: DictationAppearance.key)
        panel.appearance = stored.flatMap(DictationAppearance.init(rawValue:))?.appKitAppearance
    }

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

    private func position(_ panel: NSPanel, contentSize size: NSSize, waveform: Bool = false) {
        panel.setContentSize(size)
        let pointer = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(pointer) }) ?? NSScreen.main else { return }
        let center = waveform ? screen.frame.midX : screen.visibleFrame.midX
        let bottom = waveform ? max(screen.frame.minY, screen.visibleFrame.minY) + 7.5
            : screen.visibleFrame.minY + 85
        panel.setFrameOrigin(NSPoint(x: center - size.width / 2, y: bottom))
    }
}

private struct RecordingWaveform: View {
    let level: () -> Double
    @State private var heights = Array(repeating: 0.0, count: 7)

    var body: some View {
        HStack(spacing: 2) {
            ForEach(heights.indices, id: \.self) { index in
                Capsule().fill(.black).frame(width: 3, height: 3 + 22 * heights[index])
            }
        }
        .frame(width: 80, height: 27)
        .background(.white, in: Capsule())
        .overlay { Capsule().strokeBorder(.black.opacity(0.15)) }
        .accessibilityLabel("Recording")
        .task {
            let start = hostSeconds()
            var previous = 0.0
            var gateOpen = false
            var history: [(time: Double, level: Double)] = [(0, 0)]

            func envelope(at time: Double) -> Double {
                guard time >= history[0].time else { return 0 }
                for index in 1..<history.count where history[index].time >= time {
                    let left = history[index - 1]
                    let right = history[index]
                    let fraction = (time - left.time) / (right.time - left.time)
                    return left.level + (right.level - left.level) * fraction
                }
                return history.last?.level ?? 0
            }

            while !Task.isCancelled {
                let now = (hostSeconds() - start) * 1_000
                let elapsed = min(64, now - previous)
                previous = now
                let peak = level()
                gateOpen = peak >= (gateOpen ? 0.04 : 0.07)
                let speech = max(0, (peak - 0.04) / 0.96)
                history.append((now, gateOpen ? min(1, pow(speech, 0.65) * 1.1) : 0))
                while history.count > 2 && history[1].time < now - 324 { history.removeFirst() }

                heights = heights.enumerated().map { index, current in
                    let bar = Double(index)
                    let speechTime = now - bar * 260 / 6
                    let variation = 0.5 + 0.35 * sin(speechTime * 0.012 - bar * 0.85)
                        + 0.15 * sin(speechTime * 0.019 - bar * 1.7)
                    let offset = (bar - 3) / 3
                    let contour = 0.42 + 0.58 * sqrt(1 - offset * offset)
                    let target = envelope(at: speechTime) * (0.08 + 0.92 * pow(max(0, variation), 1.7)) * contour
                    let timeConstant = target > current ? 25.0 : 80.0
                    let next = current + (target - current) * (1 - exp(-elapsed / timeConstant))
                    return target == 0 && next < 0.01 ? 0 : next
                }
                try? await Task.sleep(for: .milliseconds(16))
            }
        }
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
    let target: EditorTarget?
    let activation: UUID
    @Published var text: String
    @Published var detail: String
    @Published var inserting = false
    @Published var allowInsert: Bool
    var hasComposition: () -> Bool = { false }

    init(id: UUID, title: String, text: String, detail: String,
         target: EditorTarget? = nil, activation: UUID = UUID()) {
        self.id = id
        self.title = title
        self.text = text
        self.detail = detail
        self.target = target
        self.activation = activation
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
            HStack {
                Button("Cancel") { coordinator.cancelDraft() }
                    .disabled(draft.inserting)
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("Copy") { coordinator.confirmDraft(.copy) }.disabled(disabled)
                if draft.allowInsert {
                    Button("Insert") { coordinator.confirmDraft(.insert) }.disabled(disabled)
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .modifier(AppSurface())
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
