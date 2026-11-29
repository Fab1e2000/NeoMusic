// Adapted from MeloX (GPL-3.0). See AutoMixNotices.txt.
import Foundation

nonisolated enum AutoMixTempoEnvelope {
    static func playbackRate(at rawProgress: Double, startRate: Double, endRate: Double) -> Float {
        let progress = smoothstep(rawProgress)
        return Float(max(startRate + (endRate - startRate) * progress, 0.01))
    }

    static func contentDuration(
        wallClockDuration: TimeInterval, startRate: Double, endRate: Double, through rawProgress: Double = 1
    ) -> TimeInterval {
        let duration = max(wallClockDuration, 0)
        let progress = clamped(rawProgress)
        let smoothstepIntegral = pow(progress, 3) - pow(progress, 4) / 2
        return duration
            * (max(startRate, 0.01) * progress + (max(endRate, 0.01) - max(startRate, 0.01)) * smoothstepIntegral)
    }

    private static func smoothstep(_ rawValue: Double) -> Double {
        let value = clamped(rawValue)
        return value * value * (3 - 2 * value)
    }

    private static func clamped(_ value: Double) -> Double { min(max(value, 0), 1) }
}
