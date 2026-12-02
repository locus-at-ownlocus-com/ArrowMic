import XCTest
@testable import ArrowMicKit

final class ArrowMicKitTests: XCTestCase {
    private func noise(_ n: Int, seed: UInt64 = 7) -> [Float] {
        var s = seed
        return (0..<n).map { _ in
            s = s &* 6364136223846793005 &+ 1442695040888963407
            return Float(Int64(bitPattern: s) >> 40) / 8e6
        }
    }

    /// STFT analysis + synthesis with unity gain reconstructs the input exactly,
    /// delayed by 1024 samples.
    func testEnhancerIdentityReconstruction() {
        let n = 48_000 * 2
        let w = noise(n), zero = [Float](repeating: 0, count: n)
        let e = Enhancer(sampleRate: 48_000, calibration: .forModel("iPhone17,1"))
        e.testBypass = true
        var out: [Float] = []
        var i = 0
        while i + 1104 <= n { out += e.process(w: Array(w[i..<i + 1104]), y: Array(zero[i..<i + 1104]), z: Array(zero[i..<i + 1104])); i += 1104 }
        var err: Float = 0, ref: Float = 0
        for j in 4096..<out.count { let d = out[j] - w[j - 1024]; err += d * d; ref += w[j - 1024] * w[j - 1024] }
        XCTAssertLessThan(10 * log10(err / ref), -100)
    }

    /// A plane wave from a known table-plane direction is located within 3°.
    func testDirectionOfSyntheticTalker() {
        let cal = DeviceCalibration.forModel("iPhone17,1")
        for deg: Float in [0, 60, 135, -90] {
            let az = deg * .pi / 180
            let n = 48_000 * 3
            var s = noise(n, seed: 11)
            for i in 0..<n where (i / 12_000) % 2 == 1 { s[i] *= 0.05 }   // bursts
            let y = s.map { $0 * cos(az) }, z = s.map { $0 * sin(az) * cal.zGain }
            let est = DOAEstimator(sampleRate: 48_000, calibration: cal)
            var i = 0
            while i + 1104 <= n { _ = est.push(w: Array(s[i..<i + 1104]), y: Array(y[i..<i + 1104]), z: Array(z[i..<i + 1104]), x: [Float](repeating: 0, count: 1104)); i += 1104 }
            let shown = try! XCTUnwrap(est.last.shown)
            XCTAssertLessThan(abs(TableFrame.wrap(shown - az)) * 180 / .pi, 3, "direction \(deg)°")
        }
    }

    func testCalibrationTable() {
        XCTAssertEqual(DeviceCalibration.forModel("iPhone17,1").zGain, 0.875)
        XCTAssertTrue(DeviceCalibration.forModel("iPhone17,1").isCalibrated)
        let other = DeviceCalibration.forModel("iPhone99,9")
        XCTAssertFalse(other.isCalibrated)
        XCTAssertEqual(other.zGain, 1)
    }

    func testBundledVADLoadsAndDetectsSilence() throws {
        let vad = try SpeechGate()
        vad.push([Float](repeating: 0, count: 48_000))
        XCTAssertFalse(vad.isSpeech)
    }

    /// The public processor runs end to end and keeps the block length.
    func testProcessorBlockLength() {
        let p = FOAProcessor(sampleRate: 48_000, calibration: .forModel("iPhone17,1"))
        let b = noise(1104)
        let r = p.process(w: b, y: b, z: b, x: b)
        XCTAssertEqual(r.enhanced.count, 1104)
    }
}
