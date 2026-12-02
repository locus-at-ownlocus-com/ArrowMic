import Foundation
import ArrowMicKit

/// The polar drawing: pickup gain by direction for each pattern and Focus.
/// One ideal source, beam + Focus mask only; real rooms differ.
enum PolarModel {
    /// Gain in dB (clamped to −30) at angle `theta` (radians) from the aim.
    static func gainDB(theta: Double, mode: PickupMode, focus: Double) -> Double {
        if mode == .group { return 0 }
        let c = cos(theta)
        let solo = mode == .solo
        let beam = solo ? abs(0.25 + 0.75 * c) : abs(c)
        let m0 = solo ? (1 + c) / 2 : abs(c)
        let p = solo ? 1 + 7 * focus : 1 + 5 * focus
        let m = pow(m0, p)
        let gMin = pow(10, (-6 - 18 * focus) / 20)
        let wet = min(1, 1.25 * focus)
        let g = beam * ((1 - wet) + wet * max(gMin, m))
        return max(-30, 20 * log10(max(g, 1e-4)))
    }

    /// Radius 0…1 for drawing (edge = 0 dB, centre = −30 dB).
    static func radius(theta: Double, mode: PickupMode, focus: Double) -> Double {
        (gainDB(theta: theta, mode: mode, focus: focus) + 30) / 30
    }

    /// Seats around the table, degrees clockwise from the phone top. People do not move with the aim.
    static func seats(_ mode: PickupMode) -> [Double] {
        switch mode {
        case .solo: return [0, 140, 220]
        case .duo: return [0, 90, 180]
        case .group: return [0, 72, 144, 216, 288]
        }
    }

    /// A person is "picked up" when the gain toward them is within 6 dB of the aim.
    static func picked(seatDeg: Double, aimDeg: Double, mode: PickupMode, focus: Double) -> Bool {
        gainDB(theta: (seatDeg - aimDeg) * .pi / 180, mode: mode, focus: focus) > -6
    }

    /// "−12" or "≤ −30" with a Unicode minus.
    static func dbText(_ v: Double) -> String {
        if v <= -30 { return "≤ −30" }
        return String(Int(v.rounded())).replacingOccurrences(of: "-", with: "−")
    }
}
