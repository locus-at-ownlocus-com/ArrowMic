import Accelerate
import CoreML
import Foundation
import simd

/// Screen-angle convention shared by the beam and the direction marker.
/// Angle is clockwise from the top edge of the phone, phone flat, screen up.
///
/// Measured on a test iPhone 16 Pro (iOS 27.0) on 2026-12-01, run
/// foa-1796105315: with the phone flat, the FOA frame is the camera's landscape
/// frame. Top edge = +Y, right edge = +Z. X (out of the back) stays near +0.7 I/E
/// at every turn of the phone, so it carries no table-plane direction.
/// (The 09:36 build assumed top = +Z, right = -Y; that is the ~90° error.)
/// Screen-angle helpers. Angle: radians, clockwise from the phone's top edge,
/// phone flat and screen up (top = +Y, right = +Z in Apple's FOA output).
public enum TableFrame {
    public static func azimuth(of v: SIMD3<Float>) -> Float {
        atan2(v.z, v.y)
    }

    public static func look(_ azimuth: Float) -> SIMD3<Float> {
        SIMD3(0, cos(azimuth), sin(azimuth))
    }


    public static func wrap(_ a: Float) -> Float {
        var r = fmodf(a + .pi, 2 * .pi)
        if r < 0 { r += 2 * .pi }
        return r - .pi
    }
}

/// One direction estimate per STFT hop.
public struct DOAFrame {
    public var time: Double
    /// Raw estimate of this hop's window, nil when it carries no reliable direction.
    public var raw: Float?
    /// In-plane coherence of the weighted intensity, 0...1.
    public var confidence: Float
    /// Coherence that incoherent noise reaches at the 99.9 % point for this window.
    public var threshold: Float
    /// Value shown on screen after smoothing and hold, nil = hidden.
    public var shown: Float?
    /// Window angle before the coherence test (diagnostics).
    public var angle: Float = 0
    /// Effective number of weighted bin-hops in the window.
    public var kEff: Float = 0
    /// Window (Iy/E, Iz/E) before the Z gain is applied (calibration input).
    public var measured = SIMD2<Float>(0, 0)
    /// Bins that passed the noise test this hop.
    public var passes: Float = 0
}

/// Table-plane direction of arrival from ACN/SN3D first-order Ambisonics.
///
/// Per STFT bin (200–5000 Hz) and hop:
/// 1. In-plane intensity I = Re(W* [Y, Z/zGain]) and energy E = (|W|^2+|Y|^2+|Z|^2)/2.
/// 2. Noise test on W power. The smoothed power must exceed delta x noise floor.
///    delta is the 99.9 % chi-square point for the smoothed periodogram's
///    effective degrees of freedom (window overlap included, Wilson-Hilferty).
///    The floor learns only from bins that look like noise (MCRA style) and is
///    seeded from the mean of the first 0.5 s.
/// 3. Weight = Wiener-like SNR term x DirAC directness |<I>|/<E> (80 ms).
/// 4. Window = last 0.3 s. It is accepted when its coherence beats
///    2.5 / sqrt(kEff), the 99.9 % point of incoherent noise (simulated,
///    `doa_eval null`).
/// 5. The marker is a circular average of accepted windows (0.25 s), held for
///    0.6 s across speech gaps, then hidden.
///
/// Measured on 2026-12-01 on a test iPhone 16 Pro. Not measured: real talkers,
/// two talkers, other iPhone models, phone not flat.
public final class DOAEstimator {
    public let sampleRate: Double
    let n: Int
    public let hop: Int
    /// Z/Y response ratio of this device (see DeviceCalibration).
    let zGain: Float

    // Time constants. These set display speed, not which direction wins.
    private let smoothTau: Double = 0.08
    private let windowSeconds: Double = 0.3
    private let displayTau: Double = 0.25
    private let holdSeconds: Double = 0.6
    /// Rise rate of the floor while a bin looks like signal, so a new steady
    /// source is absorbed (minimum-statistics convention).
    private let noiseRiseDbPerSecond: Double = 3
    /// 99.9th percentile of conf * sqrt(kEff) with no source present.
    /// Simulated with `doa_eval null`: 2.34 diffuse, 1.97 independent, 1.77 device model.
    static let nullQuantile: Float = 2.5

    private let setup: vDSP_DFT_Setup
    private let window: [Float]
    private let kLo: Int
    private let kHi: Int
    private let alpha: Float
    private let beta: Float
    private let rise: Float
    private let delta: Float
    private let noiseAlpha: Float
    private let winHops: Int
    private let primeHops: Int

    // Per-bin state.
    private var sW: [Float]
    private var nW: [Float]
    private var aIy: [Float]
    private var aIz: [Float]
    private var aE: [Float]

    // Input ring: 3 channels (W, Y, Z) of length n, written circularly.
    private var inBuf: [[Float]]
    private var inPos = 0
    private var inFill = 0
    private var sinceHop = 0

    // Window ring of per-hop sums.
    private var ring: [SIMD8<Float>]
    private var ringPos = 0
    private var ringCount = 0
    private var total = SIMD8<Float>(repeating: 0)

    // FFT scratch.
    private var frame: [Float]
    private var evenR: [Float]
    private var oddI: [Float]
    private var outR: [[Float]]
    private var outI: [[Float]]

    private var dispC: Float = 0
    private var dispS: Float = 0
    private var shownNow = false
    private var lastAccept = -Double.infinity
    private var hops = 0
    public private(set) var last = DOAFrame(time: 0, raw: nil, confidence: 0, threshold: 1, shown: nil)
    /// Optional speech gate. When set, bins only count while the VAD says speech.
    public var gate: SpeechGate?
    private var lastSpeechHop = -1_000_000

    /// Band of speech energy where the iPhone FOA dipoles carry direction.
    public init(sampleRate: Double, calibration: DeviceCalibration = .current, lowHz: Double = 200, highHz: Double = 5000) {
        self.sampleRate = sampleRate
        self.zGain = calibration.zGain
        let nn = sampleRate > 30_000 ? 1024 : 512
        n = nn
        hop = nn / 2
        // Real-input DFT: n real samples as n/2 complex (even, odd) pairs.
        setup = vDSP_DFT_zrop_CreateSetup(nil, vDSP_Length(nn), .FORWARD)!
        var win = [Float](repeating: 0, count: nn)
        vDSP_hann_window(&win, vDSP_Length(nn), Int32(vDSP_HANN_NORM))
        window = win
        let binHz = sampleRate / Double(nn)
        kLo = max(1, Int((lowHz / binHz).rounded()))
        kHi = min(nn / 2 - 1, Int((highHz / binHz).rounded()))
        let bins = nn / 2 + 1
        sW = [Float](repeating: 0, count: bins)
        nW = sW; aIy = sW; aIz = sW; aE = sW
        let hopT = Double(nn / 2) / sampleRate
        alpha = Float(1 - exp(-hopT / smoothTau))
        beta = Float(1 - exp(-hopT / displayTau))
        rise = Float(pow(10, noiseRiseDbPerSecond * hopT / 10))
        // Effective chi-square DOF of the smoothed periodogram: EMA of
        // chi-square(2) draws whose neighbours overlap by 50 %. rho is the lag-1
        // correlation of periodogram values for this window,
        // (sum w[i] w[i+hop])^2 / (sum w^2)^2.
        var num: Double = 0, den: Double = 0
        for i in 0..<nn {
            den += Double(win[i] * win[i])
            if i + nn / 2 < nn { num += Double(win[i] * win[i + nn / 2]) }
        }
        let rho = (num * num) / (den * den)
        let a = Double(alpha)
        let nu = 2 * (2 - a) / (a * (1 + 2 * rho * (1 - a)))
        // 99.9 % point of chi-square(nu)/nu, Wilson-Hilferty (z = 3.09).
        let h = 2 / (9 * nu)
        delta = Float(pow(1 - h + 3.09 * sqrt(h), 3))
        noiseAlpha = Float(1 - exp(-hopT / 1.0))
        winHops = max(1, Int((windowSeconds / hopT).rounded()))
        primeHops = Int((0.5 / hopT).rounded())
        inBuf = Array(repeating: [Float](repeating: 0, count: nn), count: 3)
        ring = [SIMD8<Float>](repeating: SIMD8(repeating: 0), count: winHops)
        frame = [Float](repeating: 0, count: nn)
        evenR = [Float](repeating: 0, count: nn / 2)
        oddI = evenR
        outR = Array(repeating: [Float](repeating: 0, count: nn / 2), count: 3)
        outI = outR
    }

    deinit { vDSP_DFT_DestroySetup(setup) }

    /// Feed planar ACN samples (W, Y, Z, X). X is not used. Returns every hop computed.
    @discardableResult
    public func push(w: [Float], y: [Float], z: [Float], x: [Float]) -> [DOAFrame] {
        var out: [DOAFrame] = []
        gate?.push(w)
        let count = min(w.count, y.count, z.count)
        var i = 0
        while i < count {
            // Copy up to the next hop boundary (or ring end) as a block.
            let need = inFill < n ? n - inFill : hop - sinceHop
            let m = min(need, count - i, n - inPos)
            for (c, src) in [w, y, z].enumerated() {
                src.withUnsafeBufferPointer { sp in
                    inBuf[c].withUnsafeMutableBufferPointer { dp in
                        (dp.baseAddress! + inPos).update(from: sp.baseAddress! + i, count: m)
                    }
                }
            }
            inPos = (inPos + m) % n
            i += m
            if inFill < n {
                inFill += m
                if inFill == n { sinceHop = 0; out.append(processHop()) }
            } else {
                sinceHop += m
                if sinceHop >= hop { sinceHop = 0; out.append(processHop()) }
            }
        }
        return out
    }

    /// Windowed real FFT of channel c (oldest sample at inPos). Output scaled by 2
    /// (vDSP packing); only ratios are used, so the scale cancels.
    private func fft(_ c: Int) {
        let tail = n - inPos
        let start = inPos
        inBuf[c].withUnsafeBufferPointer { src in
            window.withUnsafeBufferPointer { wp in
                frame.withUnsafeMutableBufferPointer { dst in
                    vDSP_vmul(src.baseAddress! + start, 1, wp.baseAddress!, 1, dst.baseAddress!, 1, vDSP_Length(tail))
                    if start > 0 {
                        vDSP_vmul(src.baseAddress!, 1, wp.baseAddress! + tail, 1, dst.baseAddress! + tail, 1, vDSP_Length(start))
                    }
                }
            }
        }
        // Split even/odd samples into the real/imag inputs of the zrop DFT.
        let half = n / 2
        frame.withUnsafeBufferPointer { fp in
            evenR.withUnsafeMutableBufferPointer { er in
                oddI.withUnsafeMutableBufferPointer { oi in
                    var sp = DSPSplitComplex(realp: er.baseAddress!, imagp: oi.baseAddress!)
                    fp.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: half) {
                        vDSP_ctoz($0, 2, &sp, 1, vDSP_Length(half))
                    }
                }
            }
        }
        vDSP_DFT_Execute(setup, evenR, oddI, &outR[c], &outI[c])
    }

    private func processHop() -> DOAFrame {
        hops += 1
        let t = Double(hops) * Double(hop) / sampleRate
        fft(0); fft(1); fft(2)
        let zg = 1 / zGain
        let priming = hops <= primeHops
        // VAD gates acceptance, not accumulation: the window may move the marker
        // only if speech was detected at some point inside it.
        if gate?.isSpeech ?? true { lastSpeechHop = hops }
        let speech = hops - lastSpeechHop < winHops
        let hopsF = Float(hops)
        var hs = SIMD8<Float>(repeating: 0)   // vC, vS, sE, sE2, passes
        let wR = outR[0], wI = outI[0], yR = outR[1], yI = outI[1], zR = outR[2], zI = outI[2]
        for k in kLo...kHi {
            let wr = wR[k], wi = wI[k]
            let yr = yR[k], yi = yI[k]
            let zr = zg * zR[k], zi = zg * zI[k]
            let pw = wr * wr + wi * wi
            if priming {
                // Start-up: plain mean of the first hops, not one periodogram.
                sW[k] += (pw - sW[k]) / hopsF
                nW[k] = sW[k]
                continue
            }
            sW[k] += alpha * (pw - sW[k])
            if sW[k] < delta * nW[k] {
                nW[k] += noiseAlpha * (sW[k] - nW[k])
            } else {
                nW[k] *= rise
            }
            let iy = wr * yr + wi * yi
            let iz = wr * zr + wi * zi
            let e = 0.5 * (pw + yr * yr + yi * yi + zr * zr + zi * zi)
            aIy[k] += alpha * (iy - aIy[k])
            aIz[k] += alpha * (iz - aIz[k])
            aE[k] += alpha * (e - aE[k])
            let snrW = 1 - delta * nW[k] / max(sW[k], 1e-30)
            if snrW <= 0 { continue }
            // DirAC directness 1 - diffuseness: plane wave 1, diffuse ~0.
            let direct = min(1, sqrt(aIy[k] * aIy[k] + aIz[k] * aIz[k]) / max(aE[k], 1e-30))
            let g = snrW * direct
            let ge = g * e
            hs += SIMD8(g * iy, g * iz, ge, ge * ge, 1, 0, 0, 0)
        }
        // Window sums. Re-added every hop: a Float running total drifts badly once
        // a loud stretch leaves the window (sE2 spans many decades).
        if ringCount < winHops { ringCount += 1 }
        ring[ringPos] = hs
        ringPos = (ringPos + 1) % winHops
        total = SIMD8(repeating: 0)
        for i in 0..<ringCount { total += ring[i] }

        var raw: Float?
        var conf: Float = 0
        var thr: Float = 1
        var ang: Float = 0
        var kE: Float = 0
        var meas = SIMD2<Float>(0, 0)
        if total[2] > 0 && !priming {
            kE = total[2] * total[2] / max(total[3], 1e-30)
            let v = SIMD2(total[0], total[1]) / total[2]
            conf = simd_length(v)
            meas = SIMD2(v.x, v.y * zGain)
            thr = min(1, Self.nullQuantile / sqrt(kE))
            ang = atan2(v.y, v.x)
            if conf > thr && speech { raw = ang }
        }
        if let r = raw {
            if !shownNow {
                dispC = cos(r)
                dispS = sin(r)
                shownNow = true
            } else {
                dispC += beta * (cos(r) - dispC)
                dispS += beta * (sin(r) - dispS)
            }
            lastAccept = t
        } else if shownNow && t - lastAccept > holdSeconds {
            shownNow = false
        }
        let shown: Float? = shownNow ? atan2(dispS, dispC) : nil
        last = DOAFrame(time: t, raw: raw, confidence: conf, threshold: thr, shown: shown,
                        angle: ang, kEff: kE, measured: meas, passes: hs[4])
        return last
    }
}

/// Speech gate: Silero VAD v6.2.1 (MIT; CoreML export by aufklarer, 32 ms
/// streaming model) on the omni W channel, so the direction marker follows
/// human voice and not fans, typing or music.
/// - 48 kHz -> 16 kHz: windowed-sinc low-pass (63 taps, cutoff 7 kHz, Blackman),
///   keep every 3rd sample.
/// - 512 new samples + 64 context per call; LSTM state carried between calls.
/// - Hysteresis = Silero's own defaults: speech starts at p >= 0.5; it ends when
///   p < 0.35 (threshold − 0.15) for 100 ms (min_silence_duration_ms = 100).
public final class SpeechGate {
    private let model: MLModel
    private var h: MLMultiArray
    private var c: MLMultiArray
    private let audio: MLMultiArray
    private let taps: [Float]
    private var hist: [Float]          // last 62 input samples at 48 kHz
    private var phase = 0
    private var buf16: [Float] = []    // 16 kHz samples not yet fed
    private var context = [Float](repeating: 0, count: 64)
    private var below = 0              // consecutive 32 ms frames under the off threshold
    public private(set) var isSpeech = false
    public private(set) var probability: Float = 0
    static let onThreshold: Float = 0.5
    static let offThreshold: Float = 0.35
    static let offFrames = 3           // 3 x 32 ms ~ 100 ms

    /// Loads the bundled Silero VAD v6.2.1 (MIT) model.
    public convenience init() throws {
        guard let url = Bundle.module.url(forResource: "silero_vad", withExtension: "mlmodelc") else {
            throw NSError(domain: "ArrowMicKit", code: 10, userInfo: [NSLocalizedDescriptionKey: "silero_vad.mlmodelc missing from bundle"])
        }
        try self.init(modelURL: url)
    }

    public init(modelURL: URL) throws {
        let cfg = MLModelConfiguration()
        cfg.computeUnits = .all
        model = try MLModel(contentsOf: modelURL, configuration: cfg)
        h = try MLMultiArray(shape: [1, 1, 128], dataType: .float16)
        c = try MLMultiArray(shape: [1, 1, 128], dataType: .float16)
        audio = try MLMultiArray(shape: [1, 1, 576], dataType: .float16)
        for i in 0..<128 { h[i] = 0; c[i] = 0 }
        let nt = 63, fc = 7000.0 / 48000.0
        var t = [Float](repeating: 0, count: nt)
        var sum: Float = 0
        for i in 0..<nt {
            let m = Double(i - nt / 2)
            let sinc = m == 0 ? 2 * fc : sin(2 * .pi * fc * m) / (.pi * m)
            let w = 0.42 - 0.5 * cos(2 * .pi * Double(i) / Double(nt - 1)) + 0.08 * cos(4 * .pi * Double(i) / Double(nt - 1))
            t[i] = Float(sinc * w); sum += t[i]
        }
        taps = t.map { $0 / sum }
        hist = [Float](repeating: 0, count: nt - 1)
    }

    /// Feed 48 kHz omni samples.
    public func push(_ x48: [Float]) {
        let all = hist + x48
        let nt = taps.count
        var i = phase
        while i + nt <= all.count {
            var acc: Float = 0
            all.withUnsafeBufferPointer { p in
                taps.withUnsafeBufferPointer { tp in
                    vDSP_dotpr(p.baseAddress! + i, 1, tp.baseAddress!, 1, &acc, vDSP_Length(nt))
                }
            }
            buf16.append(acc)
            i += 3
        }
        phase = i - (all.count - (nt - 1))
        hist = Array(all.suffix(nt - 1))
        while buf16.count >= 512 {
            infer(Array(buf16.prefix(512)))
            buf16.removeFirst(512)
        }
    }

    private func infer(_ chunk: [Float]) {
        let p = audio.dataPointer.bindMemory(to: Float16.self, capacity: 576)
        for i in 0..<64 { p[i] = Float16(context[i]) }
        for i in 0..<512 { p[64 + i] = Float16(chunk[i]) }
        context = Array(chunk.suffix(64))
        guard let input = try? MLDictionaryFeatureProvider(dictionary: ["audio": audio, "h": h, "c": c]),
              let out = try? model.prediction(from: input),
              let pr = out.featureValue(for: "probability")?.multiArrayValue,
              let ho = out.featureValue(for: "h_out")?.multiArrayValue,
              let co = out.featureValue(for: "c_out")?.multiArrayValue
        else { return }
        h = ho
        c = co
        probability = pr[0].floatValue
        if probability >= Self.onThreshold {
            isSpeech = true
            below = 0
        } else if probability < Self.offThreshold {
            below += 1
            if below >= Self.offFrames { isSpeech = false }
        }
    }
}
