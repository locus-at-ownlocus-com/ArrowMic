import Foundation
import simd
import ArrowMicKit

/// First-order SN3D virtual microphone plus a DirAC-style directional gate.
///
/// Linear stage is a hypercardioid (pattern 0.75): highest first-order DI.
/// Gate stage uses the short-time intensity vector so energy off the look
/// direction is driven toward `floor`. Channels are ACN: W, Y, Z, X.
struct Beamformer {
    /// Device calibration (ArrowMicKit).
    var zGain: Float = DeviceCalibration.current.zGain
    /// 0 omni, 0.5 cardioid, 0.75 hypercardioid, 1 figure-8.
    var pattern: Float = 0.75
    /// Gate exponent. 1 is a soft cardioid gate; 5–8 is sharp.
    var sharpness: Float = 4
    /// Residual off-axis gain after the gate.
    var floor: Float = 0.15
    /// One-pole mix for intensity, per sample at 48 kHz ≈ 80 ms when 0.00026.
    var smooth: Float = 0.00026

    private var ix: Float = 0
    private var iy: Float = 0
    private var iz: Float = 0
    private var energy: Float = 0
    private var hpX: Float = 0
    private var hpY: Float = 0

    /// Screen-up table mapping, measured: see `TableFrame` (top = +Y, right = +Z).
    /// Azimuth is clockwise from the top of the phone (SwiftUI `rotationEffect`).
    static func tableLook(_ azimuth: Float) -> SIMD3<Float> {
        TableFrame.look(azimuth)
    }

    /// SN3D encode of a unit plane wave from `src` (FOA frame, x front / y left / z up).
    static func encodePlaneWave(source: SIMD3<Float>, sample: Float) -> SIMD4<Float> {
        let u = simd_normalize(source)
        // ACN: W, Y, Z, X
        return SIMD4(sample, sample * u.y, sample * u.z, sample * u.x)
    }

    /// Linear hypercardioid / cardioid toward `look` (FOA frame).
    static func linearGain(look: SIMD3<Float>, source: SIMD3<Float>, pattern: Float) -> Float {
        let c = simd_dot(simd_normalize(look), simd_normalize(source))
        return (1 - pattern) + pattern * c
    }

    /// Gate from a unit intensity vector. 1 on-axis, 0 opposite.
    static func gate(look: SIMD3<Float>, intensity: SIMD3<Float>, sharpness: Float, floor: Float) -> Float {
        let n = simd_length(intensity)
        guard n > 1e-8 else { return floor }
        let align = simd_dot(simd_normalize(look), intensity / n)
        let lobe = powf(max(Float(0), (1 + align) * 0.5), max(Float(0.5), sharpness))
        return max(floor, lobe)
    }

    mutating func reset() {
        ix = 0
        iy = 0
        iz = 0
        energy = 0
        hpX = 0
        hpY = 0
    }

    /// Smoothed intensity in FOA frame (x, y, z).
    var intensity: SIMD3<Float> { SIMD3(ix, iy, iz) }
    var smoothedEnergy: Float { energy }

    /// Process planar ACN buffers into a mono beam. `look` is FOA (x,y,z).
    mutating func process(
        w: UnsafePointer<Float>,
        y: UnsafePointer<Float>,
        z: UnsafePointer<Float>,
        x: UnsafePointer<Float>,
        frames: Int,
        look: SIMD3<Float>,
        output: UnsafeMutablePointer<Float>
    ) -> (beamRms: Float, omniRms: Float, gate: Float) {
        let u = simd_normalize(look)
        let a = 1 - pattern
        var sumB: Float = 0
        var sumO: Float = 0
        var lastG: Float = 1
        let sm = min(max(smooth, 0.0001), 1)
        for i in 0..<frames {
            let W = w[i]
            let Y = y[i]
            // Same device Z correction as the direction marker (see TableFrame).
            let Z = z[i] / zGain
            let X = x[i]
            ix += sm * (W * X - ix)
            iy += sm * (W * Y - iy)
            iz += sm * (W * Z - iz)
            let instE = 0.5 * (W * W + X * X + Y * Y + Z * Z)
            energy += sm * (instE - energy)
            let linear = a * W + pattern * (u.x * X + u.y * Y + u.z * Z)
            let g = Self.gate(
                look: u,
                intensity: SIMD3(ix, iy, iz),
                sharpness: sharpness,
                floor: floor
            )
            lastG = g
            let ac = linear - hpX + 0.99 * hpY
            hpX = linear
            hpY = ac
            let boosted = max(Float(-1), min(Float(1), ac * 10 * g))
            output[i] = boosted
            sumB += boosted * boosted
            sumO += W * W
        }
        let n = max(Float(frames), 1)
        return (sqrt(sumB / n), sqrt(sumO / n), lastG)
    }
}

/// Previous broadband DOA (09:36 build). Kept only so the Mac harness can
/// compare it with `DOAEstimator`; the app no longer uses it.
struct DOASmoother {
    private var c: Float = 1
    private var s: Float = 0
    private var shown = false
    private var miss = 0

    mutating func tick(ix: Float, iy: Float, iz: Float, energy: Float, omniRms: Float) -> Float? {
        let horiz = sqrt(iy * iy + iz * iz)
        let conf = horiz / max(energy, 1e-9)
        let inPlane = horiz > abs(ix) * 0.5
        let loud = omniRms > 0.006
        let need = shown ? Float(0.20) : Float(0.38)
        let pass = loud && inPlane && conf > need
        if !pass {
            miss += 1
            if miss > 18 {
                shown = false
                return nil
            }
            return shown ? atan2(s, c) : nil
        }
        miss = 0
        let n = max(horiz, 1e-12)
        let nc = iz / n
        let ns = -iy / n
        if !shown {
            c = nc
            s = ns
            shown = true
        } else {
            c += 0.10 * (nc - c)
            s += 0.10 * (ns - s)
            let m = max(sqrt(c * c + s * s), 1e-6)
            c /= m
            s /= m
        }
        return atan2(s, c)
    }
}
