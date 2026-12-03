import Foundation
import simd

struct WordMotionFeature: Codable {
    static let steps = 12
    let values: [Double]
    let duration: Double

    func distance(to other: Self, cutoff: Double = .infinity) -> Double {
        guard values.count == Self.steps * 6, values.count == other.values.count else { return .infinity }
        let limit = cutoff * cutoff * Double(values.count)
        var squared = 0.0
        for index in values.indices {
            let difference = values[index] - other.values[index]
            squared += difference * difference
            if squared > limit { return .infinity }
        }
        return (squared / Double(values.count)).squareRoot()
    }
}

/// Estimates local head motion on the continuous stream before slicing it into words.
struct WordMotion {
    private struct Frame {
        let time: Double
        let residual: SIMD6
        let headMotion: Bool
        let impact: Bool
    }

    private struct SIMD6 {
        let rotation: SIMD3<Double>
        let acceleration: SIMD3<Double>

        var values: [Double] {
            [rotation.x, rotation.y, rotation.z, acceleration.x, acceleration.y, acceleration.z]
        }
    }

    private let frames: [Frame]
    let side: Int
    let start: Double
    let end: Double

    init(_ window: MotionWindow) {
        side = window.stream.side
        start = window.start
        end = window.end
        let samples = window.samples
        guard !samples.isEmpty, samples.allSatisfy({ $0.timestamp.isFinite && $0.values.allSatisfy(\.isFinite) }),
              zip(samples, samples.dropFirst()).allSatisfy({ $0.timestamp < $1.timestamp }) else {
            frames = []
            return
        }
        var contextStart = 0
        var contextEnd = 0
        var processed = [Frame]()
        for sample in samples {
            while contextStart + 1 < samples.count && samples[contextStart].timestamp < sample.timestamp - 0.14 {
                contextStart += 1
            }
            while contextEnd + 1 < samples.count && samples[contextEnd + 1].timestamp <= sample.timestamp + 0.14 {
                contextEnd += 1
            }
            let neighbors = samples[contextStart...contextEnd]
            let rotation = Self.rotation(sample)
            let acceleration = Self.acceleration(sample)
            let meanRotation = neighbors.reduce(SIMD3<Double>.zero) { $0 + Self.rotation($1) } / Double(neighbors.count)
            let meanAcceleration = neighbors.reduce(SIMD3<Double>.zero) { $0 + Self.acceleration($1) } / Double(neighbors.count)
            let first = samples[contextStart]
            let last = samples[contextEnd]
            let integratedRotation = simd_length(meanRotation) * (last.timestamp - first.timestamp)
            let orientationChange = Self.angle(first.attitude, last.attitude) ?? integratedRotation
            let headMotion = orientationChange > 0.10 || integratedRotation > 0.10
                || simd_length(rotation) > 1.2 || simd_length(acceleration) > 0.16
            let residual = SIMD6(rotation: (rotation - meanRotation) / 0.10,
                                 acceleration: (acceleration - meanAcceleration) / 0.015)
            let impact = simd_length(rotation) > 1.8 || simd_length(acceleration) > 0.24
            processed.append(Frame(time: sample.timestamp, residual: residual, headMotion: headMotion, impact: impact))
        }
        frames = processed
    }

    func feature(from start: Double, to end: Double) -> WordMotionFeature? {
        let duration = end - start
        guard (0.117...1.6).contains(duration),
              let first = frames.lastIndex(where: { $0.time <= start + 0.000_001 }) ?? frames.indices.first,
              let last = frames.firstIndex(where: { $0.time >= end - 0.000_001 }) ?? frames.indices.last,
              last - first >= 4
        else { return nil }
        let observed = frames[first...last]
        let begin = max(start, frames[first].time)
        let finish = min(end, frames[last].time)
        guard finish - begin >= duration * 0.65, !observed.contains(where: \.impact),
              observed.filter(\.headMotion).count * 5 < observed.count,
              zip(observed, observed.dropFirst()).allSatisfy({ $1.time - $0.time <= 0.10 })
        else { return nil }

        var right = first + 1
        var values = [Double]()
        for step in 0..<WordMotionFeature.steps {
            let time = begin + (finish - begin) * (Double(step) + 0.5) / Double(WordMotionFeature.steps)
            while right < last && frames[right].time < time { right += 1 }
            let left = frames[right - 1]
            let next = frames[right]
            let fraction = (time - left.time) / (next.time - left.time)
            values += zip(left.residual.values, next.residual.values).map { $0 + ($1 - $0) * fraction }
        }
        let energy = (values.reduce(0) { $0 + $1 * $1 } / Double(values.count)).squareRoot()
        guard energy.isFinite, energy >= 0.045 else { return nil }
        return WordMotionFeature(values: values.map { $0 / max(energy, 0.08) }, duration: duration)
    }

    private static func rotation(_ sample: MotionSample) -> SIMD3<Double> {
        SIMD3(sample.rotationX, sample.rotationY, sample.rotationZ)
    }

    private static func acceleration(_ sample: MotionSample) -> SIMD3<Double> {
        SIMD3(sample.accelerationX, sample.accelerationY, sample.accelerationZ)
    }

    private static func angle(_ lhs: MotionAttitude?, _ rhs: MotionAttitude?) -> Double? {
        guard let lhs, let rhs else { return nil }
        let left = SIMD4(lhs.x, lhs.y, lhs.z, lhs.w)
        let right = SIMD4(rhs.x, rhs.y, rhs.z, rhs.w)
        let scale = simd_length(left) * simd_length(right)
        guard scale.isFinite, scale > 0 else { return nil }
        return 2 * acos(min(1, abs(simd_dot(left, right)) / scale))
    }
}
