import SwiftUI

extension ModernTheme {
    /// Warm white of ticks, rings and bars: `rgb(237,233,225)` (design §4).
    static let ink = Color(red: 237 / 255, green: 233 / 255, blue: 225 / 255)
    /// Unlit ticks use the same ink as the bar.
    static let inkOff = ink.opacity(0.13)

}

/// Actual and expected fill in the user's selected display mode.
struct ModernGaugeValue: Equatable {
    let fraction: Double
    let expected: Double?

    init?(_ meter: QuotaPanelMeter?, mode: QuotaDisplayMode) {
        guard let meter, let percent = meter.percent(in: mode) else { return nil }
        fraction = percent / 100
        expected = meter.expectedRemaining.map { (mode == .remaining ? $0 : 100 - $0) / 100 }
    }
}

struct ModernQuotaBar: View {
    let value: ModernGaugeValue?
    var body: some View {
        Canvas { context, size in
            let width = size.width
            // Ticks 4 pt apart whatever the bar's length.
            let count = max(2, Int(((width - 1.5) / 4).rounded()) + 1)
            let step = (width - 1.5) / CGFloat(count - 1)
            for index in 0..<count {
                let p = (Double(index) + 0.5) / Double(count)
                var color: Color
                if let value, value.fraction > 0, p <= value.fraction {
                    color = ModernTheme.ink.opacity(0.45 + 0.45 * p / value.fraction)
                } else {
                    color = ModernTheme.inkOff
                }
                let rect = CGRect(x: CGFloat(index) * step, y: 5, width: 1.5, height: 5)
                context.fill(Path(rect), with: .color(color))
            }
            if let expected = value?.expected {
                let x = CGFloat(expected) * width
                var triangle = Path()
                triangle.move(to: CGPoint(x: x - 2.5, y: 0))
                triangle.addLine(to: CGPoint(x: x + 2.5, y: 0))
                triangle.addLine(to: CGPoint(x: x, y: 4))
                triangle.closeSubpath()
                context.fill(triangle, with: .color(ModernTheme.text.opacity(0.7)))
            }
        }
        .frame(height: 10)
        .accessibilityHidden(true)
    }
}
