import Foundation

/// Shared talking-speed bounds, stepping, and formatting for Normal Read and Smart Read.
public enum SpeechSpeed {
    /// Allowed talking speed multiplier, shared by the menu bar panel, Settings, and providers.
    public static let range: ClosedRange<Double> = 0.7...2.0
    public static let defaultSpeed: Double = 1.0
    /// Slider and fine-adjustment increment (Option-click on −/+).
    public static let step: Double = 0.05
    /// Standard button click increment on −/+.
    public static let buttonStep: Double = 0.10

    /// Clamps `value` to `range` and snaps it to the nearest 0.05 increment without float drift.
    public static func clamp(_ value: Double) -> Double {
        let bounded = min(max(value, range.lowerBound), range.upperBound)
        let steps = (bounded * 20.0).rounded()
        return min(max(steps / 20.0, range.lowerBound), range.upperBound)
    }

    /// Moves `value` by `delta` and snaps to `range` / `step`.
    public static func stepped(_ value: Double, by delta: Double) -> Double {
        clamp(value + delta)
    }

    public static func isDefault(_ value: Double) -> Bool {
        abs(clamp(value) - defaultSpeed) < 0.001
    }

    public static func canDecrease(_ value: Double) -> Bool {
        clamp(value) > range.lowerBound + 0.001
    }

    public static func canIncrease(_ value: Double) -> Bool {
        clamp(value) < range.upperBound - 0.001
    }

    /// "1.00×", "1.35×" — fixed two decimals so readouts never jitter while dragging.
    public static func format(_ value: Double) -> String {
        let snapped = clamp(value)
        return snapped.formatted(.number.precision(.fractionLength(2))) + "×"
    }
}
