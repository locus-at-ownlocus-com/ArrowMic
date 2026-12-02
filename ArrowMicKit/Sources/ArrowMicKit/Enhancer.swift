import Accelerate
import Foundation

/// Pickup modes, like the pattern switch on a USB podcast microphone.
public enum PickupMode: Int, CaseIterable, Sendable {
    /// One talker: narrow beam toward the arrow.
    case solo
    /// Two talkers facing each other: figure-8 along the arrow axis.
    case duo
    /// Group around the phone: all directions.
    case group
}

/// Directional voice enhancer on ACN/SN3D FOA (W, Y, Z), phone flat.
///
/// STFT 1024 / hop 512 at 48 kHz, square-root periodic Hann analysis and
/// synthesis windows (sums to 1 at 50 % overlap, so unity gain = perfect
/// reconstruction, delayed by n samples).
///
/// Per bin:
/// - Virtual microphone B (linear, first order):
///   solo  = hypercardioid (0.25 W + 0.75 D), group = W, duo = D,
///   where D = Y cos θ + Z' sin θ is the in-plane dipole toward the arrow θ and
///   Z' = Z / zGain (device calibration, see TableFrame).
/// - Gain G = max(Gmin, S · (d · M + (1 − d) · ρ)):
///   S = Wiener-like noise term from the W noise floor (same MCRA floor and
///       chi-square delta as the direction estimator);
///   d = DirAC directness |<I>| / <E> of the bin (80 ms);
///   M = pattern on the bin's own arrival angle φ: solo ((1+cos(φ−θ))/2)^p,
///       duo |cos(φ−θ)|^p, group 1;
///   ρ = how much diffuse sound (reverb, room noise) is kept.
/// - "Voice only": when the speech gate says no speech, G is scaled down.
/// p, Gmin and ρ come from one user control, Focus (0…1). These are product
/// settings (how strong the effect is), not values fitted to recordings.
public final class Enhancer {
    public let sampleRate: Double
    let n: Int
    let hop: Int
    let zGain: Float

    public var mode: PickupMode = .solo
    /// Arrow direction, screen angle (clockwise from the top edge), radians.
    public var azimuth: Float = 0
    /// 0 = natural, 1 = strongest.
    public var focus: Float = 0.75
    /// Turn non-speech down (needs `speech` from a SpeechGate).
    public var voiceOnly = true
    public var speech = true
    /// Test hook: unity gain, W only (checks perfect reconstruction).
    var testBypass = false
    /// Test hook: plain linear beam (G = 1), the reference for colouring metrics.
    var linearOnly = false

    private let fwd: vDSP_DFT_Setup
    private let inv: vDSP_DFT_Setup
    private let win: [Float]
    private var inBuf: [[Float]]
    private var inPos = 0
    private var inFill = 0
    private var sinceHop = 0
    private var ola: [Float]
    private var outQueue: [Float] = []
    private var frame: [Float]
    private var er: [Float]
    private var oi: [Float]
    private var spR: [[Float]]
    private var spI: [[Float]]
    private var yR: [Float]
    private var yI: [Float]
    private var td: [Float]

    // Per-bin state.
    private var sW: [Float]
    private var nW: [Float]
    private var aIy: [Float]
    private var aIz: [Float]
    private var aE: [Float]
    private var gPrev: [Float]
    // v13 adaptive null (GSC) state, per bin below the alias limit:
    // two complex weights (solo) or one (duo), and the blocking-signal power.
    private var w1r: [Float] = [], w1i: [Float] = [], w2r: [Float] = [], w2i: [Float] = []
    private var uPow: [Float] = []
    /// GSC on/off (test hook; on in solo and duo).
    var useNull = true
    /// NLMS step per hop (~0.2 s to converge on a steady talker).
    private let nlmsMu: Float = 0.05
    private var vadGain: Float = 1
    /// Directional voice gate (v14): extra broadband cut while a voice is heard
    /// but none inside the beam. Hops since the last in-beam voice.
    private var sinceInBeam = 1_000_000
    private var dirGate: Float = 1
    /// Speech hops without an in-beam voice (silence does not count).
    private var outSpeechHops = 0
    private var inBeamRun = 0
    private var clearOutHops = 0
    private var gateClosed = false
    private var silentHops = 0
    /// Smoothed low-band consensus during speech (~200 ms), for a soft gate.
    private var mSpeech: Float = 1
    // GSC reset bookkeeping.
    private var lastNullAz: Float = .nan
    private var lastNullMode: PickupMode = .group
    /// Directional gate on/off (test hook).
    var useDirGate = true
    private var speechHold = 0
    private var holdHops: Int { Int((0.2 * sampleRate / Double(hop)).rounded()) }
    /// Raw per-bin gains of this hop, before frequency smoothing.
    private var gRaw: [Float] = []
    private var gCum: [Float] = []
    /// Look-direction makeup (distortionless rule): 1 / mean gain that the
    /// target's direct bins received, smoothed over ~1 s, 0…+12 dB.
    private var makeup: Float = 1
    /// Makeup per region: [0] below 200 Hz, [1] 200–1146 Hz, [2] above 1146 Hz,
    /// so the look direction stays flat across the band (review 3: tilt).
    private var makeupR: [Float] = [1, 1, 1]
    /// Bins above this use the low band's direction decision. Alias limit of the
    /// longest mic pair, top–bottom 149.6 mm (Apple drawing): c / 2d = 1146 Hz.
    private let aliasBin: Int
    /// Lower edge of the consensus band, same as DOAEstimator (200 Hz).
    private let lowBin: Int
    /// Scene-level speech energy inside / outside the beam (low band, ~2 s).
    private var sceneIn: Float = 0
    private var sceneOut: Float = 0
    private var hops = 0
    private let alpha: Float
    private let delta: Float
    private let noiseAlpha: Float
    private let rise: Float
    private let primeHops: Int
    /// Gain release per hop, ~120 ms time constant.
    private let releaseA: Float
    /// Mean gain of the last hop (for the UI meter).
    private(set) var lastMeanGain: Float = 1
    /// Scene split 0 (one direction) … 1 (equal energy inside and outside), for tests.
    var sceneSplit: Float { let t = sceneIn + sceneOut; return t > 0 ? 2 * min(sceneIn, sceneOut) / t : 0 }

    public init(sampleRate: Double, calibration: DeviceCalibration = .current) {
        self.sampleRate = sampleRate
        self.zGain = calibration.zGain
        let nn = sampleRate > 30_000 ? 1024 : 512
        n = nn
        hop = nn / 2
        fwd = vDSP_DFT_zrop_CreateSetup(nil, vDSP_Length(nn), .FORWARD)!
        inv = vDSP_DFT_zrop_CreateSetup(nil, vDSP_Length(nn), .INVERSE)!
        win = (0..<nn).map { Float(sqrt(0.5 - 0.5 * cos(2 * Double.pi * Double($0) / Double(nn)))) }
        inBuf = Array(repeating: [Float](repeating: 0, count: nn), count: 3)
        ola = [Float](repeating: 0, count: nn)
        frame = [Float](repeating: 0, count: nn)
        er = [Float](repeating: 0, count: nn / 2)
        oi = er
        spR = Array(repeating: er, count: 3)
        spI = spR
        yR = er; yI = er
        td = [Float](repeating: 0, count: nn)
        // Fixed latency of one frame: output sample t is input sample t - n.
        outQueue = [Float](repeating: 0, count: nn)
        let bins = nn / 2
        sW = [Float](repeating: 0, count: bins)
        nW = sW; aIy = sW; aIz = sW; aE = sW
        gPrev = [Float](repeating: 1, count: bins)
        let hopT = Double(nn / 2) / sampleRate
        alpha = Float(1 - exp(-hopT / 0.08))
        // Same noise-test constants as DOAEstimator (chi-square 99.9 % point).
        var num: Double = 0, den: Double = 0
        let hw = (0..<nn).map { 0.5 - 0.5 * cos(2 * Double.pi * Double($0) / Double(nn)) }
        for i in 0..<nn { den += hw[i] * hw[i]; if i + nn / 2 < nn { num += hw[i] * hw[i + nn / 2] } }
        let rho = num * num / (den * den)
        let a = Double(alpha)
        let nu = 2 * (2 - a) / (a * (1 + 2 * rho * (1 - a)))
        let h = 2 / (9 * nu)
        delta = Float(pow(1 - h + 3.09 * sqrt(h), 3))
        noiseAlpha = Float(1 - exp(-hopT / 1.0))
        rise = Float(pow(10, 3 * hopT / 10))
        primeHops = Int((0.5 / hopT).rounded())
        releaseA = Float(1 - exp(-hopT / 0.12))
        aliasBin = Int((343.0 / (2 * 0.1496)) / (sampleRate / Double(nn)))
        lowBin = Int((200.0 / (sampleRate / Double(nn))).rounded())
    }

    deinit {
        vDSP_DFT_DestroySetup(fwd)
        vDSP_DFT_DestroySetup(inv)
    }

    /// Process planar W, Y, Z. Returns the same number of output samples
    /// (the first n are the start-up delay).
    public func process(w: [Float], y: [Float], z: [Float]) -> [Float] {
        let count = min(w.count, y.count, z.count)
        var i = 0
        while i < count {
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
                if inFill == n { sinceHop = 0; processHop() }
            } else {
                sinceHop += m
                if sinceHop >= hop { sinceHop = 0; processHop() }
            }
        }
        let out = Array(outQueue.prefix(count))
        outQueue.removeFirst(min(count, outQueue.count))
        if out.count < count { return out + [Float](repeating: 0, count: count - out.count) }
        return out
    }

    private func analyze(_ c: Int) {
        let tail = n - inPos, start = inPos
        inBuf[c].withUnsafeBufferPointer { src in
            win.withUnsafeBufferPointer { wp in
                frame.withUnsafeMutableBufferPointer { dst in
                    vDSP_vmul(src.baseAddress! + start, 1, wp.baseAddress!, 1, dst.baseAddress!, 1, vDSP_Length(tail))
                    if start > 0 {
                        vDSP_vmul(src.baseAddress!, 1, wp.baseAddress! + tail, 1, dst.baseAddress! + tail, 1, vDSP_Length(start))
                    }
                }
            }
        }
        let half = n / 2
        frame.withUnsafeBufferPointer { fp in
            er.withUnsafeMutableBufferPointer { e in
                oi.withUnsafeMutableBufferPointer { o in
                    var sp = DSPSplitComplex(realp: e.baseAddress!, imagp: o.baseAddress!)
                    fp.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: half) { vDSP_ctoz($0, 2, &sp, 1, vDSP_Length(half)) }
                }
            }
        }
        vDSP_DFT_Execute(fwd, er, oi, &spR[c], &spI[c])
    }

    private func processHop() {
        hops += 1
        analyze(0); analyze(1); analyze(2)
        let zg = 1 / zGain
        let ct = cos(azimuth), st = sin(azimuth)
        let f = max(0, min(1, focus))
        // Focus -> strength (product setting).
        let p: Float = mode == .solo ? 1 + 7 * f : 1 + 5 * f
        // Floor -6 ... -24 dB. The mask is blended in with Focus (wet), so the
        // natural end is the plain beam.
        let gMin = powf(10, (-6 - 18 * f) / 20)
        let wet = min(1, 1.25 * f)
        let smoothW = 1 - f
        let keepDiffuse: Float = mode == .group ? 1 - 0.6 * f : 1 - 0.9 * f
        let priming = hops <= primeHops
        // Voice-only gate (v10): at most -10 dB between words, 200 ms hold, then
        // a ~300 ms release, so pauses sound lowered, not switched off.
        if speech { speechHold = holdHops } else if speechHold > 0 { speechHold -= 1 }
        let pauseFloor: Float = powf(10, -10.0 / 20)   // voice-only: pauses -10 dB
        let vadTarget: Float = (voiceOnly && speechHold == 0) ? pauseFloor : 1
        vadGain += (vadTarget > vadGain ? 0.6 : 0.035) * (vadTarget - vadGain)
        var gSum: Float = 0
        let half = n / 2
        // Pass 1: per-bin state and pattern value m; low-band consensus for the
        // bins above the alias limit (weights: energy x directness x noise term).
        var mArr = [Float](repeating: 1, count: half)
        var dArr = [Float](repeating: 0, count: half)
        var sArr = [Float](repeating: 1, count: half)
        var eArr = [Float](repeating: 0, count: half)
        var bR = [Float](repeating: 0, count: half), bI = bR
        // Blocking signals (zero for a plane wave from the arrow; for duo, also
        // from the opposite side). Below the alias limit only.
        var u1R = [Float](repeating: 0, count: half), u1I = u1R, u2R = u1R, u2I = u1R
        if w1r.count != half {
            w1r = [Float](repeating: 0, count: half); w1i = w1r; w2r = w1r; w2i = w1r
            uPow = [Float](repeating: 1e-20, count: half)
        }
        var lowNum: Float = 0, lowDen: Float = 0, lowD: Float = 0, lowE: Float = 0
        var dpIn: Float = 0, dpOut: Float = 0   // direct-path dominant bin counts
        for k in 0..<half {
            let wr = spR[0][k], wi = k == 0 ? 0 : spI[0][k]
            let y_r = spR[1][k], y_i = k == 0 ? 0 : spI[1][k]
            let z_r = zg * spR[2][k], z_i = k == 0 ? 0 : zg * spI[2][k]
            let dr = y_r * ct + z_r * st, di = y_i * ct + z_i * st
            if useNull && k > 0 && k < aliasBin && mode != .group {
                if mode == .solo {
                    u1R[k] = y_r - ct * wr; u1I[k] = y_i - ct * wi
                    u2R[k] = z_r - st * wr; u2I[k] = z_i - st * wi
                } else {
                    // Duo: dipole across the axis, zero for both talkers.
                    u1R[k] = -y_r * st + z_r * ct; u1I[k] = -y_i * st + z_i * ct
                }
            }
            switch mode {
            case .solo: bR[k] = 0.25 * wr + 0.75 * dr; bI[k] = 0.25 * wi + 0.75 * di
            case .duo: bR[k] = dr; bI[k] = di   // figure-8; the null works on top of it
            case .group: bR[k] = wr; bI[k] = wi
            }
            let pw = wr * wr + wi * wi
            if priming {
                sW[k] += (pw - sW[k]) / Float(hops)
                nW[k] = sW[k]
                continue
            }
            sW[k] += alpha * (pw - sW[k])
            if sW[k] < delta * nW[k] { nW[k] += noiseAlpha * (sW[k] - nW[k]) } else { nW[k] *= rise }
            let iy = wr * y_r + wi * y_i
            let iz = wr * z_r + wi * z_i
            let e = 0.5 * (pw + y_r * y_r + y_i * y_i + z_r * z_r + z_i * z_i)
            aIy[k] += alpha * (iy - aIy[k])
            aIz[k] += alpha * (iz - aIz[k])
            aE[k] += alpha * (e - aE[k])
            let il = sqrt(aIy[k] * aIy[k] + aIz[k] * aIz[k])
            let d = min(1, il / max(aE[k], 1e-30))
            let cosD = il > 0 ? (aIy[k] * ct + aIz[k] * st) / il : 0
            var m: Float
            switch mode {
            case .solo: m = powf(max(0, (1 + cosD) * 0.5), p)
            case .duo: m = powf(abs(cosD), p)
            case .group: m = 1
            }
            let sN = sqrt(max(0, 1 - delta * nW[k] / max(sW[k], 1e-30)))
            mArr[k] = m; dArr[k] = d; sArr[k] = sN; eArr[k] = e
            if k >= lowBin && k < aliasBin {
                lowNum += e * d * sN * m; lowDen += e * d * sN; lowD += e * sN * d; lowE += e * sN
                // Count direct-path-dominant bins (d > 0.5, noise term > 0.5), not
                // their energy: energy weighting hides a quieter talker in the beam.
                if d > 0.5 && sN > 0.5 { if m > 0.5 { dpIn += 1 } else { dpOut += 1 } }
            }
        }
        let mHigh: Float = lowDen > 0 ? lowNum / lowDen : 1
        // GSC: y = beam - w . u. Adapt (NLMS) only while the low band says the
        // sound comes mostly from outside the beam, so the target cannot teach
        // the canceller to remove itself. The constraint keeps a plane wave from
        // the arrow at unity whatever w is.
        // Adapt only when the sound is clearly outside (consensus m < 0.2; review 4:
        // m < 0.5 let a lone talker 30–40° off the arrow cancel itself).
        let adapt = useNull && !linearOnly && !priming && speech && lowDen > 0 && mHigh < 0.2
        // Reset the weights when the mode changes or the arrow moves > 10°.
        let azMoved = lastNullAz.isNaN || abs(remainderf(azimuth - lastNullAz, 2 * .pi)) > .pi / 18
        if mode != lastNullMode || azMoved {
            for k in 0..<w1r.count { w1r[k] = 0; w1i[k] = 0; w2r[k] = 0; w2i[k] = 0 }
            lastNullAz = azimuth; lastNullMode = mode
        }
        if useNull && !linearOnly && mode != .group {
            for k in 1..<min(aliasBin, half) {
                var yr = bR[k] - (w1r[k] * u1R[k] - w1i[k] * u1I[k]) - (w2r[k] * u2R[k] - w2i[k] * u2I[k])
                var yi = bI[k] - (w1r[k] * u1I[k] + w1i[k] * u1R[k]) - (w2r[k] * u2I[k] + w2i[k] * u2R[k])
                let pu = u1R[k] * u1R[k] + u1I[k] * u1I[k] + u2R[k] * u2R[k] + u2I[k] * u2I[k]
                uPow[k] += 0.1 * (pu - uPow[k])
                if adapt {
                    let m = nlmsMu / (uPow[k] + 1e-3 * nW[k] + 1e-20)
                    // w += mu * y * conj(u) / P
                    w1r[k] += m * (yr * u1R[k] + yi * u1I[k]); w1i[k] += m * (yi * u1R[k] - yr * u1I[k])
                    w2r[k] += m * (yr * u2R[k] + yi * u2I[k]); w2i[k] += m * (yi * u2R[k] - yr * u2I[k])
                    // Keep |w| bounded (robustness to model mismatch).
                    let n1 = sqrt(w1r[k] * w1r[k] + w1i[k] * w1i[k] + w2r[k] * w2r[k] + w2i[k] * w2i[k])
                    if n1 > 2 { let sc = 2 / n1; w1r[k] *= sc; w1i[k] *= sc; w2r[k] *= sc; w2i[k] *= sc }
                    yr = bR[k] - (w1r[k] * u1R[k] - w1i[k] * u1I[k]) - (w2r[k] * u2R[k] - w2i[k] * u2I[k])
                    yi = bI[k] - (w1r[k] * u1I[k] + w1i[k] * u1R[k]) - (w2r[k] * u2I[k] + w2i[k] * u2R[k])
                }
                bR[k] = yr; bI[k] = yi
            }
        }
        // The aliased band has no per-bin direction. It reuses the low band's
        // decision, relaxed toward the plain beam (m = 1) when the scene holds
        // talkers both inside and outside the beam. LIMIT (review 2, measured):
        // with two simultaneous talkers the 4–8 kHz band can still favour the
        // off-beam talker compared with the static beam, most when it is louder.
        // Above 1146 Hz this array gives no per-bin direction to fix that.
        // Per frame this split is not enough: fricatives carry the high band while
        // the other talker's voiced sound holds the low band, so a frame decision
        // favours the off-beam talker. Use the scene instead: speech energy inside
        // vs outside the beam over ~2 s (turn-taking time scale). One talker ->
        // mask on; talkers both inside and outside -> mask relaxed to the beam.
        if speech && lowDen > 0 && !priming {
            let a2: Float = 0.005   // ~2 s at 10.7 ms hops
            sceneIn += a2 * (dpIn - sceneIn)
            sceneOut += a2 * (dpOut - sceneOut)
        }
        let sceneTot = sceneIn + sceneOut
        let split = sceneTot > 0 ? 2 * min(sceneIn, sceneOut) / sceneTot : 0
        let mHighEff = mHigh + (1 - mHigh) * split
        // Directional voice gate (v15, review 5):
        // - in-beam voice = speech with low-band consensus m > 0.5;
        // - close after 300 ms of *speech* (not silence) with no in-beam voice;
        // - stay closed through short pauses; open on an in-beam voice, or after
        //   1.5 s of silence;
        // - depth grows with how far outside the sound is (soft near the edge),
        //   up to -30·max(0,(f-0.5)/0.5) dB; off while priming.
        let hops300 = Int(0.3 * sampleRate / Double(hop)), hops1500 = Int(1.5 * sampleRate / Double(hop))
        // In-beam needs 3 hops in a row (~32 ms): single-hop spikes on loud onsets
        // of an off-beam talker must not reopen the gate.
        if speech && lowDen > 0 && mHigh > 0.5 { inBeamRun += 1 } else { inBeamRun = 0 }
        let inBeam = inBeamRun >= 3
        if speech && lowDen > 0 { mSpeech += 0.05 * (mHigh - mSpeech) }
        if inBeam { sinceInBeam = 0; outSpeechHops = 0; gateClosed = false } else { sinceInBeam += 1 }
        if speech && !inBeam { outSpeechHops += 1; silentHops = 0 } else if !speech { silentHops += 1 }
        // Clearly outside (consensus < 0.2, the same test the null uses): close
        // after 100 ms of such speech; borderline speech needs 300 ms.
        if speech && lowDen > 0 && mHigh < 0.2 { clearOutHops += 1 } else if inBeam { clearOutHops = 0 }
        if outSpeechHops > hops300 || clearOutHops > hops300 / 3 { gateClosed = true }
        if inBeam { clearOutHops = 0 }
        if silentHops > hops1500 { gateClosed = false; outSpeechHops = 0 }
        let fullDepthDb = -30 * max(0, (f - 0.5) / 0.5)
        let outside = max(0, min(1, (0.5 - mSpeech) / 0.15))  // 0 at the edge, 1 from m < 0.35
        let gateDepth = powf(10, fullDepthDb * outside / 20)
        let closeIt = useDirGate && !priming && mode != .group && gateClosed
        let gTarget: Float = closeIt ? gateDepth : 1
        dirGate += (gTarget > dirGate ? 0.8 : 0.1) * (gTarget - dirGate)
        // Directness is aliased above the limit too: reuse the low band's value.
        let dHigh: Float = lowE > 0 ? lowD / lowE : 0
        // Pass 2a: raw gains.
        if gRaw.count != half { gRaw = [Float](repeating: 1, count: half); gCum = [Float](repeating: 0, count: half + 1) }
        for k in 0..<half {
            if priming { gRaw[k] = 1; continue }
            let m = k >= aliasBin ? mHighEff : mArr[k]
            let d = k >= aliasBin ? dHigh : dArr[k]
            let g = max(gMin, sArr[k] * (d * m + (1 - d) * keepDiffuse))
            gRaw[k] = 1 - wet * (1 - g)
        }
        // Pass 2b: 1/3-octave smoothing across frequency (constant-Q, like the
        // ear's critical bands), so neighbouring bins cannot flicker apart.
        // (v10c: in dB.)
        gCum[0] = 0
        // Average in dB (geometric mean): smooths flicker without lifting bands
        // that are truly rejected, as a linear mean would.
        for k in 0..<half { gCum[k + 1] = gCum[k] + logf(max(gRaw[k], 1e-6)) }
        var tNum: Float = 0, tDen: Float = 0
        var rNum: [Float] = [0, 0, 0], rDen: [Float] = [0, 0, 0]
        let r6 = Float(pow(2.0, 1.0 / 6.0))
        for k in 0..<half {
            var g: Float = 1
            if !priming {
                let a = max(0, Int(Float(k) / r6)), b = min(half - 1, max(a, Int((Float(k) * r6).rounded())))
                // Smoothing strength falls with Focus: full at the natural end, none
                // at the strongest end, where two talkers must stay separated
                // (smoothing averages their interleaved bins; review 3).
                let gs = expf(smoothW * (gCum[b + 1] - gCum[a]) / Float(b - a + 1) + (1 - smoothW) * logf(max(gRaw[k], 1e-6)))
                // Time: fast attack, ~120 ms release.
                g = gs > gPrev[k] ? gs : gPrev[k] + releaseA * (gs - gPrev[k])
                gPrev[k] = g
                // Target-direct weight per region (above the alias limit the
                // direction is the frame consensus).
                let reg = k < lowBin ? 0 : (k < aliasBin ? 1 : 2)
                let mk = k < aliasBin ? mArr[k] : mHighEff
                let dk = k < aliasBin ? dArr[k] : dHigh
                let wT = eArr[k] * dk * mk * sArr[k]
                rNum[reg] += wT * g
                rDen[reg] += wT
                if reg == 1 { tNum += wT * g; tDen += wT }
            }
            let reg = k < lowBin ? 0 : (k < aliasBin ? 1 : 2)
            if testBypass { g = 1; bR[k] = spR[0][k]; bI[k] = k == 0 ? 0 : spI[0][k] } else if linearOnly { g = 1 } else { g *= vadGain * dirGate * makeupR[reg] }
            gSum += g
            yR[k] = g * bR[k]
            yI[k] = g * bI[k]
        }
        // Distortionless look direction: update only while speech is present and
        // the reliable band holds target-direct energy.
        // Learn only while the reliable band says the sound comes from the look
        // direction (consensus m > 0.5); otherwise hold, so a talker outside the
        // beam is not made louder.
        if !priming && !testBypass && speech && tDen > 0 && mHigh > 0.5 {
            let meanG = tNum / tDen
            let target = min(4, max(1, 1 / max(meanG, 1e-3)))
            makeup += 0.01 * (target - makeup)   // ~1 s at 10.7 ms hops
            for r in 0..<3 where rDen[r] > 0 {
                let tr = min(4, max(1, 1 / max(rNum[r] / rDen[r], 1e-3)))
                makeupR[r] += 0.01 * (tr - makeupR[r])
            }
        }
        // Nyquist (packed in imag[0], real-valued): same beam, gain of the top bin.
        let nyB: Float
        switch mode {
        case .solo: nyB = 0.25 * spI[0][0] + 0.75 * (spI[1][0] * ct + zg * spI[2][0] * st)
        case .duo: nyB = spI[1][0] * ct + zg * spI[2][0] * st
        case .group: nyB = spI[0][0]
        }
        yI[0] = testBypass ? spI[0][0] : (linearOnly ? nyB : gPrev[half - 1] * vadGain * dirGate * makeupR[2] * nyB)
        lastMeanGain = gSum / Float(half)
        // Inverse real DFT, then synthesis window and overlap-add.
        vDSP_DFT_Execute(inv, yR, yI, &er, &oi)
        td.withUnsafeMutableBufferPointer { tp in
            er.withUnsafeBufferPointer { e in
                oi.withUnsafeBufferPointer { o in
                    var sp = DSPSplitComplex(realp: UnsafeMutablePointer(mutating: e.baseAddress!), imagp: UnsafeMutablePointer(mutating: o.baseAddress!))
                    tp.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: half) { vDSP_ztoc(&sp, 1, $0, 2, vDSP_Length(half)) }
                }
            }
        }
        // zrop forward x2 and inverse x n: undo with 1 / (2n).
        let scale = 1 / Float(2 * n)
        for j in 0..<n { ola[j] += td[j] * scale * win[j] }
        outQueue += Array(ola.prefix(hop))
        ola.removeFirst(hop)
        ola += [Float](repeating: 0, count: hop)
    }
}
