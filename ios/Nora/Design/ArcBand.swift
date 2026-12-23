import SwiftUI

/// A section of a ring band with gently rounded corners: not square-cut, and not
/// fully round "pill" caps either. Every ring and gauge in Nora is drawn with it so
/// their ends match.
///
/// Angles are fractions of a full turn measured clockwise from `origin`.
nonisolated struct ArcBand: Shape {
    var start: Double
    var end: Double
    var thickness: CGFloat
    /// Corner radius as a fraction of the band thickness (0 = square, 0.5 = pill).
    var cornerFraction: CGFloat = 0.3
    var origin: Angle = .degrees(-90)

    var animatableData: AnimatablePair<Double, Double> {
        get { AnimatablePair(start, end) }
        set { start = newValue.first; end = newValue.second }
    }

    func path(in rect: CGRect) -> Path {
        let c = CGPoint(x: rect.midX, y: rect.midY)
        let R = min(rect.width, rect.height) / 2
        let r = max(R - thickness, 1)
        let span = end - start
        guard span > 0.0005 else { return Path() }
        let a0 = origin.radians + start * 2 * .pi
        let a1 = origin.radians + end * 2 * .pi
        // Corner radius, shrunk for very short segments so corners never overlap.
        let arcLen = span * 2 * .pi * r
        let k = min(thickness * cornerFraction, arcLen / 2.2, thickness / 2)
        let co = Double(k / R), ci = Double(k / r)

        func pt(_ radius: CGFloat, _ a: Double) -> CGPoint {
            CGPoint(x: c.x + radius * cos(a), y: c.y + radius * sin(a))
        }
        var p = Path()
        p.move(to: pt(R, a0 + co))
        p.addArc(center: c, radius: R, startAngle: .radians(a0 + co), endAngle: .radians(a1 - co), clockwise: false)
        p.addQuadCurve(to: pt(R - k, a1), control: pt(R, a1))
        p.addLine(to: pt(r + k, a1))
        p.addQuadCurve(to: pt(r, a1 - ci), control: pt(r, a1))
        p.addArc(center: c, radius: r, startAngle: .radians(a1 - ci), endAngle: .radians(a0 + ci), clockwise: true)
        p.addQuadCurve(to: pt(r + k, a0), control: pt(r, a0))
        p.addLine(to: pt(R - k, a0))
        p.addQuadCurve(to: pt(R, a0 + co), control: pt(R, a0))
        p.closeSubpath()
        return p
    }
}
