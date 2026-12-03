import SwiftUI

struct TrainingExamplesView: View {
    @ObservedObject var coordinator: GlobalDictation
    @ObservedObject var learning: PersonalLearning
    let openPractice: () -> Void

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Your dictation training")
                        .font(.largeTitle.weight(.semibold))
                        .accessibilityAddTraits(.isHeader)
                    Text("Open a dictation to see which words were paired with AirPods motion.")
                        .foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 9) {
                    LearningProgress(learning: learning)
                    Button("Try silent dictation", action: openPractice)
                    Toggle("Learn from my dictation", isOn: Binding(
                        get: { learning.enabled }, set: coordinator.setLearning
                    ))
                    .toggleStyle(.switch)
                    .font(.headline)
                    if learning.enabled {
                        Label(coordinator.motion.title, systemImage: "earbuds")
                            .help(coordinator.motion.detail)
                        if coordinator.readiness != .ready {
                            Text(coordinator.readiness.rawValue)
                        }
                        Text(coordinator.trainingActivity.isEmpty
                             ? "Wear your AirPods. Hold Fn to speak for up to 12 seconds, then release to save a matching example."
                             : coordinator.trainingActivity)
                    }
                }
                .font(.callout)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
                .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 12))
                HStack {
                    Text("Captured dictations").font(.headline)
                    Spacer()
                    Text("\(learning.captures.count) dictations · \(learning.count) word examples")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                if learning.captures.isEmpty {
                    ContentUnavailableView(
                        "No captured examples", systemImage: "waveform",
                        description: Text(learning.enabled
                            ? "Dictate aloud with AirPods connected to collect your first example."
                            : "Turn on Learn from my dictation above, then dictate aloud with AirPods connected.")
                    )
                }
                ForEach(learning.captures.reversed(), id: \.id) { capture in
                    CapturedDictation(capture: capture)
                }
            }
            .padding(26)
        }
    }
}

private struct CapturedDictation: View {
    let capture: WordCapture
    @State private var expanded = false
    @State private var selectedWord = 0
    @State private var showBackground = false

    var body: some View {
        VStack(spacing: 0) {
            Button {
                expanded.toggle()
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "waveform")
                        .font(.body.weight(.medium))
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 32, height: 32)
                        .background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(capture.words.isEmpty ? "Background motion" : capture.words.map(\.word).joined(separator: " "))
                            .font(.headline)
                            .lineLimit(expanded ? nil : 2)
                        Text(capture.date.formatted(date: .abbreviated, time: .shortened))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text("\(capture.words.count) words")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                .padding(14)
                .contentShape(Rectangle())
            }
            .buttonStyle(TrainingRowButtonStyle())
            .accessibilityValue(expanded ? "Expanded" : "Collapsed")

            if expanded {
                Divider().padding(.horizontal, 14)
                VStack(alignment: .leading, spacing: 12) {
                    if !capture.words.isEmpty {
                        wordPicker
                        let example = capture.words[selectedWord]
                        if let duration = capture.duration, let start = example.motionStart {
                            timeline(duration: duration, start: start, length: example.feature.duration)
                        } else {
                            Text("This capture predates saved word timing.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        motionPreview(example.feature)
                    }
                    if !capture.background.isEmpty {
                        Button {
                            showBackground.toggle()
                        } label: {
                            HStack {
                                Text("Background motion · \(capture.background.count) windows")
                                Spacer()
                                Image(systemName: showBackground ? "chevron.down" : "chevron.right")
                                    .accessibilityHidden(true)
                            }
                            .padding(8)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(TrainingRowButtonStyle())
                        .accessibilityValue(showBackground ? "Expanded" : "Collapsed")
                        if showBackground {
                            ForEach(capture.background.indices, id: \.self) { index in
                                Text("Window \(index + 1)").font(.caption.weight(.medium))
                                motionPreview(capture.background[index])
                            }
                        }
                    }
                }
                .padding(14)
            }
        }
        .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 12))
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    private var wordPicker: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 6) {
                ForEach(capture.words.indices, id: \.self) { index in
                    Button {
                        selectedWord = index
                    } label: {
                        Text(capture.words[index].word)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(selectedWord == index ? Color.accentColor.opacity(0.22) : .primary.opacity(0.06),
                                        in: Capsule())
                    }
                    .buttonStyle(TrainingRowButtonStyle())
                    .accessibilityAddTraits(selectedWord == index ? .isSelected : [])
                }
            }
        }
        .scrollIndicators(.hidden)
    }

    private func timeline(duration: Double, start: Double, length: Double) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("Matched motion window · \(start.formatted(.number.precision(.fractionLength(2))))–\((start + length).formatted(.number.precision(.fractionLength(2)))) s")
                .font(.caption.monospacedDigit())
            GeometryReader { geometry in
                Capsule().fill(.primary.opacity(0.1))
                    .overlay(alignment: .leading) {
                        ZStack(alignment: .leading) {
                            ForEach(capture.words.indices, id: \.self) { index in
                                let example = capture.words[index]
                                if let offset = example.motionStart {
                                    Capsule().fill(Color.accentColor.opacity(index == selectedWord ? 1 : 0.30))
                                        .frame(width: geometry.size.width * example.feature.duration / duration)
                                        .offset(x: geometry.size.width * offset / duration)
                                        .zIndex(index == selectedWord ? 1 : 0)
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
            }
            .frame(height: 6)
            .accessibilityHidden(true)
            HStack {
                Text("0 s")
                Spacer()
                Text("\(duration.formatted(.number.precision(.fractionLength(2)))) s")
            }
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.secondary)
        }
    }

    private func motionPreview(_ feature: WordMotionFeature) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Normalized AirPods motion").font(.caption.weight(.medium))
            HStack {
                Label("Rotation", systemImage: "circle.fill").foregroundStyle(.indigo)
                Label("Acceleration", systemImage: "circle.fill").foregroundStyle(.teal)
                Spacer()
                Text(feature.duration.formatted(.number.precision(.fractionLength(2))) + " s")
            }
            .font(.caption.monospacedDigit())
            MotionFeaturePlot(feature: feature)
                .frame(height: 76)
                .background(.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
                .accessibilityLabel("Normalized rotation and acceleration across the saved motion window")
        }
    }
}

private struct MotionFeaturePlot: View {
    let feature: WordMotionFeature

    var body: some View {
        Canvas { context, size in
            let steps = WordMotionFeature.steps
            guard feature.values.count == steps * 6 else { return }
            let peak = max(1, feature.values.map { abs($0) }.max() ?? 1)
            for group in 0..<2 {
                let center = size.height * (CGFloat(group) + 0.5) / 2
                var baseline = Path()
                baseline.move(to: CGPoint(x: 0, y: center))
                baseline.addLine(to: CGPoint(x: size.width, y: center))
                context.stroke(baseline, with: .color(.secondary.opacity(0.25)))
                for axis in 0..<3 {
                    var line = Path()
                    for step in 0..<steps {
                        let value = feature.values[step * 6 + group * 3 + axis]
                        let point = CGPoint(x: size.width * (CGFloat(step) + 0.5) / CGFloat(steps),
                                            y: center - value / peak * size.height * 0.21)
                        if step == 0 { line.move(to: point) }
                        else { line.addLine(to: point) }
                    }
                    let color: Color = group == 0 ? .indigo : .teal
                    context.stroke(line, with: .color(color.opacity(1 - Double(axis) * 0.22)), lineWidth: 1.5)
                }
            }
        }
    }
}

private struct TrainingRowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        HoverSurface(label: configuration.label, pressed: configuration.isPressed)
    }

    private struct HoverSurface<Label: View>: View {
        let label: Label
        let pressed: Bool
        @State private var hovered = false

        var body: some View {
            label.background(.primary.opacity(pressed ? 0.14 : hovered ? 0.07 : 0),
                             in: RoundedRectangle(cornerRadius: 8))
                .onHover { hovered = $0 }
        }
    }
}
