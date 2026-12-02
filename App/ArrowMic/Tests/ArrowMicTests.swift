import XCTest
import StoreKitTest
import StoreKit
import UIKit
import AVFoundation
import Accelerate
import ArrowMicKit
@testable import ArrowMic

final class WavTests: XCTestCase {
    private func tmp(_ name: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + name)
    }

    func testHeaderIs44kMono24Bit() throws {
        let u = tmp("a.wav")
        let w = try Wav24Writer(url: u)
        try w.append([Float](repeating: 0.5, count: 44_100 + 10))
        try w.close()
        let info = try XCTUnwrap(Wav24Writer.info(url: u))
        XCTAssertEqual(info, Wav24Writer.Info(sampleRate: 44_100, channels: 1, bits: 24, dataBytes: (44_100 + 10) * 3))
        let size = try FileManager.default.attributesOfItem(atPath: u.path)[.size] as! NSNumber
        XCTAssertEqual(size.intValue, 44 + (44_100 + 10) * 3)
    }

    func testSampleValuesAndClipping() throws {
        let u = tmp("b.wav")
        let w = try Wav24Writer(url: u)
        try w.append([1, -1, 2, 0.5, .nan])
        try w.close()
        let d = try Data(contentsOf: u).dropFirst(44)
        func s24(_ i: Int) -> Int32 {
            let b = Array(d)
            var v = Int32(b[i * 3]) | Int32(b[i * 3 + 1]) << 8 | Int32(b[i * 3 + 2]) << 16
            if v & 0x800000 != 0 { v |= ~0xFFFFFF }
            return v
        }
        XCTAssertEqual(s24(0), 8_388_607)
        XCTAssertEqual(s24(1), -8_388_607)
        XCTAssertEqual(s24(2), 8_388_607)      // clipped
        XCTAssertEqual(s24(3), 4_194_304)
        XCTAssertEqual(s24(4), 0)              // NaN → 0
    }

    func testHeaderUpdatedDuringRecordingAndRepair() throws {
        let u = tmp("c.wav")
        let w = try Wav24Writer(url: u)
        try w.append([Float](repeating: 0.1, count: 44_100))     // triggers a header rewrite
        try w.append([Float](repeating: 0.1, count: 1_000))      // not yet in the header
        // Simulate a crash: no close(). Header still says 44_100 frames.
        XCTAssertEqual(Wav24Writer.info(url: u)?.dataBytes, 44_100 * 3)
        XCTAssertTrue(Wav24Writer.repair(url: u))
        XCTAssertEqual(Wav24Writer.info(url: u)?.dataBytes, 45_100 * 3)
        XCTAssertFalse(Wav24Writer.repair(url: u))               // second repair: nothing to do
    }

    func testRepairDropsPartialFrame() throws {
        let u = tmp("d.wav")
        var d = Wav24Writer.header(sampleRate: 44_100, dataBytes: 0)
        d.append(Data(repeating: 1, count: 3 * 10 + 2))
        try d.write(to: u)
        XCTAssertTrue(Wav24Writer.repair(url: u))
        XCTAssertEqual(Wav24Writer.info(url: u)?.dataBytes, 30)
        let size = try FileManager.default.attributesOfItem(atPath: u.path)[.size] as! NSNumber
        XCTAssertEqual(size.intValue, 74)
    }
}

final class ResamplerTests: XCTestCase {
    /// Frequency of the strongest FFT bin, refined by parabolic interpolation.
    private func peakHz(_ x: [Float], rate: Double) -> Double {
        let n = 1 << Int(log2(Double(x.count)))
        let log2n = vDSP_Length(log2(Double(n)))
        let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2))!
        defer { vDSP_destroy_fftsetup(setup) }
        var win = [Float](repeating: 0, count: n)
        vDSP_hann_window(&win, vDSP_Length(n), Int32(vDSP_HANN_NORM))
        var xs = Array(x.prefix(n))
        vDSP_vmul(xs, 1, win, 1, &xs, 1, vDSP_Length(n))
        var re = [Float](repeating: 0, count: n / 2), im = [Float](repeating: 0, count: n / 2)
        var mag = [Float](repeating: 0, count: n / 2)
        re.withUnsafeMutableBufferPointer { rp in
            im.withUnsafeMutableBufferPointer { ip in
                var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                xs.withUnsafeBufferPointer { $0.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: n / 2) { vDSP_ctoz($0, 2, &split, 1, vDSP_Length(n / 2)) } }
                vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                vDSP_zvmags(&split, 1, &mag, 1, vDSP_Length(n / 2))
            }
        }
        var k = 1
        for i in 1..<(n / 2 - 1) where mag[i] > mag[k] { k = i }
        let a = Double(mag[k - 1]), b = Double(mag[k]), c = Double(mag[k + 1])
        let p = 0.5 * (a - c) / (a - 2 * b + c)
        return (Double(k) + p) * rate / Double(n)
    }

    func testSineKeepsPitchAndLength() {
        let inRate = 48_000.0
        let r = Resampler44(inputRate: inRate)
        var out: [Float] = []
        var t = 0
        for _ in 0..<100 {                    // 100 blocks of 1024 = 2.13 s
            let blk = (0..<1024).map { i -> Float in Float(0.5 * sin(2 * .pi * 1000 * Double(t + i) / inRate)) }
            t += 1024
            out += r.process(blk)
        }
        out += r.flush()
        let expected = Double(t) * 44_100 / inRate
        XCTAssertEqual(Double(out.count), expected, accuracy: expected * 0.001)
        XCTAssertEqual(peakHz(Array(out.dropFirst(4096)), rate: 44_100), 1000, accuracy: 1)
    }

    func testPassThroughAt44k() {
        let r = Resampler44(inputRate: 44_100)
        XCTAssertEqual(r.process([0.1, 0.2]), [0.1, 0.2])
        XCTAssertEqual(r.flush(), [])
    }
}

final class StoreTests: XCTestCase {
    func testListRenameDeleteAndCrashRecovery() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let store = RecordingStore(folder: dir)
        let id = store.newID()
        let w = try Wav24Writer(url: dir.appendingPathComponent(id + ".wav"))
        try w.append([Float](repeating: 0, count: 44_100))
        try w.close()
        try store.save(Recording(id: id, name: "A", created: Date(), duration: 1, mode: "solo"))
        // A crashed recording: WAV without JSON and with a stale header.
        let crashed = "ArrowMic-20260101-120000"
        let w2 = try Wav24Writer(url: dir.appendingPathComponent(crashed + ".wav"))
        try w2.append([Float](repeating: 0, count: 50_000))
        // (left open on purpose: simulates a crash before stop)
        let list = store.list(excluding: nil)
        XCTAssertEqual(list.count, 2)
        let c = try XCTUnwrap(list.first { $0.id == crashed })
        XCTAssertEqual(c.duration, 50_000 / 44_100, accuracy: 0.01)
        // The active recording is always skipped, even when it has a JSON file.
        XCTAssertEqual(store.list(excluding: crashed).count, 1)
        let a = try XCTUnwrap(list.first { $0.id == id })
        try store.rename(a, to: "  Interview  ")
        XCTAssertEqual(store.list().first { $0.id == id }?.name, "Interview")
        try store.delete(a)
        XCTAssertNil(store.list().first { $0.id == id })
    }

    func testActiveRecordingIsNotTouched() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let store = RecordingStore(folder: dir)
        let active = "ArrowMic-20260101-130000"
        let w = try Wav24Writer(url: dir.appendingPathComponent(active + ".wav"))
        try w.append([Float](repeating: 0, count: 1_000))
        XCTAssertTrue(store.list(excluding: active).isEmpty)
        store.repairAll(excluding: active)
        XCTAssertEqual(Wav24Writer.info(url: dir.appendingPathComponent(active + ".wav"))?.dataBytes, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent(active + ".json").path))
    }
}

final class ModelTests: XCTestCase {
    func testDeviceGroups() {
        XCTAssertEqual(DeviceSupport.group(foaSupported: true, model: "iPhone17,1"), .tested)
        XCTAssertEqual(DeviceSupport.group(foaSupported: true, model: "iPhone18,2"), .likely)
        XCTAssertEqual(DeviceSupport.group(foaSupported: true, model: "iPhone19,3"), .likely)
        XCTAssertEqual(DeviceSupport.group(foaSupported: true, model: "iPhone17,3"), .notVerified)
        XCTAssertEqual(DeviceSupport.group(foaSupported: true, model: "iPhone99,9"), .notVerified)
        XCTAssertEqual(DeviceSupport.group(foaSupported: false, model: "iPhone17,1"), .cannotAim)
        XCTAssertTrue(SupportGroup.notVerified.warns && SupportGroup.cannotAim.warns)
        XCTAssertFalse(SupportGroup.tested.warns || SupportGroup.likely.warns)
    }

    /// Values from the app design (polar drawing).
    func testPolarMatchesSpec() {
        func side(_ f: Double) -> Double { PolarModel.gainDB(theta: .pi / 2, mode: .solo, focus: f) }
        func back(_ f: Double) -> Double { PolarModel.gainDB(theta: .pi, mode: .solo, focus: f) }
        XCTAssertEqual(side(0), -12.04, accuracy: 0.01); XCTAssertEqual(back(0), -6.02, accuracy: 0.01)
        XCTAssertEqual(side(0.5), -18.31, accuracy: 0.01); XCTAssertEqual(back(0.5), -12.29, accuracy: 0.01)
        XCTAssertEqual(side(0.75), -27.86, accuracy: 0.01); XCTAssertEqual(back(0.75), -21.84, accuracy: 0.01)
        XCTAssertEqual(side(1), -30); XCTAssertEqual(back(1), -30)
        for f in [0, 0.5, 1.0] { XCTAssertEqual(PolarModel.gainDB(theta: .pi / 2, mode: .duo, focus: f), -30) }
        XCTAssertEqual(PolarModel.gainDB(theta: 0, mode: .solo, focus: 0.75), 0, accuracy: 0.001)
        XCTAssertEqual(PolarModel.dbText(-27.86), "−28")
        XCTAssertEqual(PolarModel.dbText(-30), "≤ −30")
    }

    func testPickedPeopleFollowAimNotSeats() {
        XCTAssertTrue(PolarModel.picked(seatDeg: 0, aimDeg: 0, mode: .solo, focus: 0.75))
        XCTAssertFalse(PolarModel.picked(seatDeg: 140, aimDeg: 0, mode: .solo, focus: 0.75))
        XCTAssertTrue(PolarModel.picked(seatDeg: 140, aimDeg: 140, mode: .solo, focus: 0.75))
        XCTAssertTrue(PolarModel.picked(seatDeg: 180, aimDeg: 0, mode: .duo, focus: 0.75))
        XCTAssertTrue(PolarModel.seats(.group).allSatisfy { PolarModel.picked(seatDeg: $0, aimDeg: 30, mode: .group, focus: 1) })
    }
}

// MARK: Robustness (recording files, repair, rate changes)

final class RobustnessTests: XCTestCase {
    private func tmpDir() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true) }

    /// A WAV the app did not write (16-bit stereo) must never be changed by repair.
    func testForeignWavIsNotTouched() throws {
        let u = tmpDir().appendingPathExtension("wav")
        var d = Data()
        func u32(_ v: Int) { var x = UInt32(v).littleEndian; d.append(Data(bytes: &x, count: 4)) }
        func u16(_ v: Int) { var x = UInt16(v).littleEndian; d.append(Data(bytes: &x, count: 2)) }
        d.append(contentsOf: Array("RIFF".utf8)); u32(36 + 4001); d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(1); u16(2); u32(48_000); u32(192_000); u16(4); u16(16)
        d.append(contentsOf: Array("data".utf8)); u32(4001); d.append(Data(repeating: 7, count: 4001))
        try d.write(to: u)
        XCTAssertNil(Wav24Writer.info(url: u))
        XCTAssertFalse(Wav24Writer.repair(url: u))
        XCTAssertEqual(try Data(contentsOf: u), d)
    }

    /// Odd frame count → one pad byte after the data; data size excludes it; repair leaves it alone.
    func testPadByteOnOddDataSize() throws {
        let u = tmpDir().appendingPathExtension("wav")
        let w = try Wav24Writer(url: u)
        try w.append([Float](repeating: 0.1, count: 3))          // 9 data bytes (odd)
        try w.close()
        let bytes = try Data(contentsOf: u)
        XCTAssertEqual(bytes.count, 44 + 9 + 1)
        XCTAssertEqual(Wav24Writer.info(url: u)?.dataBytes, 9)
        let riff = Int(bytes[4]) | Int(bytes[5]) << 8 | Int(bytes[6]) << 16 | Int(bytes[7]) << 24
        XCTAssertEqual(riff, 36 + 9 + 1)
        XCTAssertFalse(Wav24Writer.repair(url: u))
    }

    /// Streaming in odd block sizes gives the same samples as one block, at unity gain.
    func testStreamingEqualsOneShot() {
        let w = 2.0 * Double.pi * 440.0 / 48_000.0
        let x: [Float] = (0..<48_000).map { (i: Int) -> Float in Float(0.5 * Foundation.sin(w * Double(i))) }
        let one = Resampler44(inputRate: 48_000)
        let a = one.process(x) + one.flush()
        let many = Resampler44(inputRate: 48_000)
        var b: [Float] = []
        var i = 0
        for n in [7, 333, 480, 1023, 2048, 4096].cycled() {
            if i >= x.count { break }
            let j = min(x.count, i + n); b += many.process(Array(x[i..<j])); i = j
        }
        b += many.flush()
        XCTAssertEqual(a.count, b.count)
        let maxDiff = zip(a, b).map { abs($0 - $1) }.max() ?? 1
        XCTAssertLessThan(maxDiff, 1e-5)
        func rms(_ v: [Float]) -> Float {
            let mid = v.dropFirst(2000).dropLast(2000)
            let sq: Float = mid.reduce(0) { $0 + $1 * $1 }
            return (sq / Float(mid.count)).squareRoot()
        }
        XCTAssertEqual(rms(b) / rms(x), 1, accuracy: 0.01)
    }

    /// A sample-rate change in the middle of a recording keeps the old converter's tail.
    func testRateChangeKeepsLength() throws {
        let u = tmpDir().appendingPathExtension("wav")
        let sink = RecordingSink()
        try sink.begin(url: u)
        sink.write(AudioBlock(samples: [Float](repeating: 0.1, count: 48_000), sampleRate: 48_000, aim: nil))
        sink.write(AudioBlock(samples: [Float](repeating: 0.1, count: 44_100), sampleRate: 44_100, aim: nil))
        let r = sink.end()
        XCTAssertNil(r.error)
        XCTAssertEqual(r.duration, 2.0, accuracy: 0.002)
    }

    func testNewIDAddsSuffixOnCollision() throws {
        let dir = tmpDir()
        let store = RecordingStore(folder: dir)
        let now = Date()
        let a = store.newID(now: now)
        FileManager.default.createFile(atPath: dir.appendingPathComponent(a + ".wav").path, contents: Data())
        let b = store.newID(now: now)
        XCTAssertEqual(b, a + "-2")
    }
}

/// Fake audio source for AppModel start rules.
final class FakeSource: AudioSource {
    var onBlock: ((AudioBlock) -> Void)?
    let canAim: Bool
    let error: Error?
    private(set) var stopped = false
    init(canAim: Bool, error: Error? = nil) { self.canAim = canAim; self.error = error }
    func start() async throws { if let error { throw error } }
    func stop() { stopped = true }
    func apply(_ settings: PickupSettings) {}
}

@MainActor
final class StartRuleTests: XCTestCase {
    private func tempStore() -> RecordingStore {
        RecordingStore(folder: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true))
    }
    override func setUp() {
        for g in ["tested", "likely", "notVerified", "cannotAim"] { UserDefaults.standard.removeObject(forKey: "warningShown." + g) }
    }

    func testNoFOAMeansCannotAimAndWarns() async {
        let m = AppModel(store: tempStore(), makeKit: { FakeSource(canAim: true, error: DirectionalMicError.notSupported) },
                         makePlain: { FakeSource(canAim: false) })
        await m.start()
        XCTAssertEqual(m.supportGroup, .cannotAim)
        XCTAssertEqual(m.warning, .cannotAim)
        XCTAssertFalse(m.canAim)
        XCTAssertTrue(m.isRunning)
    }

    func testOtherKitErrorDoesNotMarkCannotAim() async {
        let m = AppModel(store: tempStore(), makeKit: { FakeSource(canAim: true, error: DirectionalMicError.cannotAddInput) },
                         makePlain: { FakeSource(canAim: false) })
        await m.start()
        XCTAssertNotEqual(m.supportGroup, .cannotAim)
        XCTAssertNil(m.warning)
        XCTAssertNotNil(m.errorText)
        XCTAssertTrue(m.isRunning)          // plain mic keeps recording possible
    }

    func testPermissionDeniedAsksForSettings() async {
        let m = AppModel(store: tempStore(), makeKit: { FakeSource(canAim: true, error: DirectionalMicError.permissionDenied) },
                         makePlain: { FakeSource(canAim: false) })
        await m.start()
        XCTAssertTrue(m.errorNeedsSettings)
        XCTAssertFalse(m.isRunning)
        XCTAssertNil(m.warning)
    }

    func testKitSuccessCanAim() async {
        let m = AppModel(store: tempStore(), makeKit: { FakeSource(canAim: true) }, makePlain: { FakeSource(canAim: false) })
        await m.start()
        XCTAssertTrue(m.canAim)
        XCTAssertNotEqual(m.supportGroup, .cannotAim)
    }
}

private extension Array {
    func cycled() -> AnySequence<Element> {
        AnySequence { () -> AnyIterator<Element> in var i = 0; return AnyIterator { defer { i += 1 }; return self[i % self.count] } }
    }
}


final class RepairScopeTests: XCTestCase {
    /// An editor's mono 24-bit WAV with a LIST chunk after the data must not change.
    func testTrailingChunkIsNotTouched() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let u = dir.appendingPathComponent("ArrowMic-20260101-000000.wav")       // even our name pattern
        var d = Wav24Writer.header(sampleRate: 44_100, dataBytes: 300)
        d.append(Data(repeating: 1, count: 300))
        d.append(contentsOf: Array("LIST".utf8)); var n = UInt32(25).littleEndian; d.append(Data(bytes: &n, count: 4))
        d.append(Data(repeating: 65, count: 25)); d.append(Data([0]))            // + pad
        try d.write(to: u)
        XCTAssertFalse(Wav24Writer.repair(url: u))
        XCTAssertEqual(try Data(contentsOf: u), d)
    }

    func testForeignNamesAreIgnoredByStore() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let store = RecordingStore(folder: dir)
        let foreign = dir.appendingPathComponent("my song.wav")
        let w = try Wav24Writer(url: foreign)
        try w.append([Float](repeating: 0.1, count: 1000))                      // header left stale on purpose
        let before = try Data(contentsOf: foreign)
        store.repairAll()
        XCTAssertTrue(store.list().isEmpty)
        XCTAssertEqual(try Data(contentsOf: foreign), before)
    }

    func testTwoTrailingChunksWithoutPadAreNotTouched() throws {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("ArrowMic-20260101-000001.wav")
        var d = Wav24Writer.header(sampleRate: 44_100, dataBytes: 300)
        d.append(Data(repeating: 1, count: 300))
        for (id, n) in [("LIST", 25), ("id3 ", 7)] {
            d.append(contentsOf: Array(id.utf8)); var len = UInt32(n).littleEndian; d.append(Data(bytes: &len, count: 4))
            d.append(Data(repeating: 66, count: n))                               // no pad bytes
        }
        try d.write(to: u)
        XCTAssertFalse(Wav24Writer.repair(url: u))
        XCTAssertEqual(try Data(contentsOf: u), d)
        try? FileManager.default.removeItem(at: u)
    }

    /// Loud audio after a stale header (bytes that can look like text) is still repaired.
    func testCrashedLoudFileIsRepaired() throws {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("ArrowMic-20260101-000002.wav")
        let w = try Wav24Writer(url: u)
        try w.append((0..<10_000).map { $0 % 2 == 0 ? 0.6 : -0.6 })           // header still says 0
        XCTAssertTrue(Wav24Writer.repair(url: u))
        XCTAssertEqual(Wav24Writer.info(url: u)?.dataBytes, 30_000)
        try? FileManager.default.removeItem(at: u)
    }

    func testCrashedOddSizeRepairIsWordAligned() throws {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        let w = try Wav24Writer(url: u)
        try w.append([Float](repeating: 0.1, count: 3))                         // 9 bytes, header says 0
        XCTAssertTrue(Wav24Writer.repair(url: u))
        let b = try Data(contentsOf: u)
        XCTAssertEqual(b.count, 44 + 9 + 1)
        XCTAssertEqual(Wav24Writer.info(url: u)?.dataBytes, 9)
    }
}

@MainActor
final class InterruptionTests: XCTestCase {
    private func model() -> AppModel {
        let store = RecordingStore(folder: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true))
        return AppModel(store: store, makeKit: { FakeSource(canAim: true) }, makePlain: { FakeSource(canAim: false) })
    }
    private func post(_ t: AVAudioSession.InterruptionType) async {
        NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: nil,
                                        userInfo: [AVAudioSessionInterruptionTypeKey: t.rawValue])
        for _ in 0..<20 { await Task.yield() }
        try? await Task.sleep(for: .milliseconds(50))
    }

    func testInterruptionInForegroundSavesAndRestarts() async {
        let m = model()
        await m.start()
        m.startRecording()
        XCTAssertTrue(m.isRecording)
        await post(.began)
        XCTAssertFalse(m.isRecording)
        XCTAssertFalse(m.isRunning)
        XCTAssertNotNil(m.errorText)
        XCTAssertEqual(m.recordings.count, 1)
        await post(.ended)
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(m.isRunning)
    }

    func testReturnToForegroundDoesNotCutARecording() async {
        let store = RecordingStore(folder: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true))
        var plains: [FakeSource] = []
        let m = AppModel(store: store,
                         makeKit: { FakeSource(canAim: true, error: DirectionalMicError.cannotAddInput) },
                         makePlain: { let p = FakeSource(canAim: false); plains.append(p); return p })
        await m.start()
        m.startRecording()
        m.enteredBackground()
        await m.becameActive()
        XCTAssertTrue(m.isRecording)
        XCTAssertEqual(plains.count, 1)
        XCTAssertFalse(plains[0].stopped)
    }

    func testCallMessageSurvivesFailedRestart() async {
        let store = RecordingStore(folder: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true))
        var fail = false
        let m = AppModel(store: store,
                         makeKit: { FakeSource(canAim: true, error: fail ? DirectionalMicError.cannotAddInput : nil) },
                         makePlain: { FakeSource(canAim: false, error: fail ? DirectionalMicError.noMicrophone : nil) })
        await m.start()
        m.startRecording()
        await post(.began)
        fail = true
        await post(.ended)
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(m.errorText?.contains("What was recorded is saved") ?? false, m.errorText ?? "nil")
        XCTAssertTrue(m.errorText?.contains(DirectionalMicError.cannotAddInput.localizedDescription) ?? false, m.errorText ?? "nil")
        XCTAssertTrue(m.errorText?.contains(DirectionalMicError.noMicrophone.localizedDescription) ?? false, m.errorText ?? "nil")
    }

    func testNoRestartWhilePermissionIsOff() async {
        let store = RecordingStore(folder: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true))
        let m = AppModel(store: store, makeKit: { FakeSource(canAim: true, error: DirectionalMicError.permissionDenied) },
                         makePlain: { FakeSource(canAim: false) })
        await m.start()
        XCTAssertTrue(m.errorNeedsSettings)
        await post(.ended)
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(m.isRunning)
    }

    func testInterruptionInBackgroundReleasesMicrophone() async {
        let m = model()
        await m.start()
        m.startRecording()
        m.enteredBackground()
        XCTAssertTrue(m.isRunning)            // still recording in the background
        await post(.began)
        XCTAssertFalse(m.isRecording)
        await post(.ended)
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(m.isRunning)           // not reopened in the background
        await m.becameActive()
        XCTAssertTrue(m.isRunning)
    }
}

/// The app's Info.plist must register the design font and expose recordings in Files.
final class BundleSetupTests: XCTestCase {
    func testJostIsRegistered() {
        XCTAssertNotNil(UIFont(name: "Jost-Medium", size: 12))
        XCTAssertNotNil(UIFont(name: "Jost-Regular", size: 12))
    }
    func testFilesSharingIsOn() {
        XCTAssertEqual(Bundle.main.object(forInfoDictionaryKey: "UIFileSharingEnabled") as? Bool, true)
        XCTAssertEqual(Bundle.main.object(forInfoDictionaryKey: "LSSupportsOpeningDocumentsInPlace") as? Bool, true)
    }
    func testEnglishPurposeStringMatchesBuildSetting() {
        let strings = Bundle.main.path(forResource: "InfoPlist", ofType: "strings", inDirectory: nil, forLocalization: "en")
            .flatMap { NSDictionary(contentsOfFile: $0) }
        XCTAssertEqual(strings?["NSMicrophoneUsageDescription"] as? String,
                       Bundle.main.infoDictionary?["NSMicrophoneUsageDescription"] as? String)   // raw, not localized
    }
}

/// v1.1: free recordings stop at exactly 10:00; the unlock removes the limit.
@MainActor
final class FreeLimitTests: XCTestCase {
    private var fake: FakeSource!
    private func model(unlocked: Bool = false) async -> AppModel {
        let store = RecordingStore(folder: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true))
        let m = AppModel(store: store, makeKit: { [unowned self] in self.fake = FakeSource(canAim: true); return self.fake },
                         makePlain: { FakeSource(canAim: false) })
        m.unlocked = unlocked
        await m.start()
        return m
    }
    /// Feeds whole seconds of 48 kHz audio, as the kit does.
    private func feed(seconds: Int) {
        let block = [Float](repeating: 0.1, count: 48_000)
        for _ in 0..<seconds { fake.onBlock?(AudioBlock(samples: block, sampleRate: 48_000, aim: nil)) }
    }
    private func tick() async { try? await Task.sleep(for: .milliseconds(450)) }
    private let limitFrames = Purchases.freeLimitSeconds * 44_100

    func testFreeRecordingStopsAtExactlyTenMinutes() async throws {
        let m = await model()
        m.startRecording()
        feed(seconds: Purchases.freeLimitSeconds + 5)
        await tick()
        XCTAssertFalse(m.isRecording)
        XCTAssertEqual(m.upgrade, .limitReached)
        XCTAssertNil(m.errorText)
        XCTAssertEqual(m.recordings.count, 1)
        let r = try XCTUnwrap(m.recordings.first)
        XCTAssertEqual(r.duration, Double(Purchases.freeLimitSeconds), accuracy: 1e-9)
        let info = try XCTUnwrap(Wav24Writer.info(url: m.url(for: r)))
        XCTAssertEqual(info.dataBytes, limitFrames * 3)
        XCTAssertFalse(Wav24Writer.repair(url: m.url(for: r)))        // a complete, consistent file
        XCTAssertTrue(m.isRunning)                                    // foreground: the mic stays on
    }

    func testUnlockedRecordingPassesTenMinutes() async {
        let m = await model(unlocked: true)
        m.startRecording()
        feed(seconds: Purchases.freeLimitSeconds + 5)
        await tick()
        XCTAssertTrue(m.isRecording)
        XCTAssertNil(m.upgrade)
        m.stopRecording()
        XCTAssertGreaterThan(m.recordings.first?.duration ?? 0, Double(Purchases.freeLimitSeconds) + 4)
    }

    func testUnlockDuringRecordingLiftsTheLimit() async {
        let m = await model()
        m.startRecording()
        feed(seconds: 300)
        m.unlocked = true
        feed(seconds: 400)
        await tick()
        XCTAssertTrue(m.isRecording)
        m.stopRecording()
        XCTAssertEqual(m.recordings.first?.duration ?? 0, 700, accuracy: 0.1)
    }

    func testLimitInBackgroundSavesAndReleasesMicrophone() async {
        let m = await model()
        m.startRecording()
        m.enteredBackground()
        feed(seconds: Purchases.freeLimitSeconds + 1)
        await tick()
        XCTAssertFalse(m.isRecording)
        XCTAssertFalse(m.isRunning)
        XCTAssertTrue(fake.stopped)
        XCTAssertEqual(m.upgrade, .limitReached)
        XCTAssertEqual(m.recordings.count, 1)
    }

    func testNextFreeRecordingIsLimitedAgainAfterARefund() async {
        let m = await model(unlocked: true)
        m.unlocked = false
        XCTAssertEqual(m.freeFrameLimit, limitFrames)
        m.startRecording()
        feed(seconds: Purchases.freeLimitSeconds + 1)
        await tick()
        XCTAssertFalse(m.isRecording)
    }

    func testSinkCutsInsideABlock() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        let sink = RecordingSink()
        try sink.begin(url: url, frameLimit: 1_000)
        sink.write(AudioBlock(samples: [Float](repeating: 0.1, count: 44_100), sampleRate: 44_100, aim: nil))
        XCTAssertTrue(sink.isFull)
        XCTAssertTrue(sink.reachedFrameLimit)
        XCTAssertEqual(sink.frames, 1_000)
        // Lifting the limit after the cut does not reopen the file: no gap in the audio.
        sink.frameLimit = nil
        XCTAssertTrue(sink.reachedFrameLimit)
        sink.write(AudioBlock(samples: [Float](repeating: 0.1, count: 441), sampleRate: 44_100, aim: nil))
        XCTAssertEqual(sink.frames, 1_000)
        let end = sink.end()
        XCTAssertNil(end.error)
        XCTAssertEqual(Wav24Writer.info(url: url)?.dataBytes, 1_000 * 3)
    }

    func testSinkLimitLiftedBeforeTheCutContinues() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        let sink = RecordingSink()
        try sink.begin(url: url, frameLimit: 1_000)
        sink.write(AudioBlock(samples: [Float](repeating: 0.1, count: 900), sampleRate: 44_100, aim: nil))
        sink.frameLimit = nil
        sink.write(AudioBlock(samples: [Float](repeating: 0.1, count: 900), sampleRate: 44_100, aim: nil))
        XCTAssertEqual(sink.frames, 1_800)
        XCTAssertFalse(sink.isFull)
        _ = sink.end()
    }

    func testUnlockFromStoreReachesModelWithoutViews() async {
        let p = Purchases(fixedUnlock: false)
        let store = RecordingStore(folder: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true))
        let m = AppModel(store: store, purchases: p,
                         makeKit: { [unowned self] in self.fake = FakeSource(canAim: true); return self.fake },
                         makePlain: { FakeSource(canAim: false) })
        await m.start()
        m.startRecording()
        m.enteredBackground()                       // screen off: no view runs
        feed(seconds: 300)
        p.setUnlockedForTesting(true)               // e.g. Ask to Buy approved now
        XCTAssertTrue(m.unlocked)
        feed(seconds: 400)
        await tick()
        XCTAssertTrue(m.isRecording)
        m.stopRecording()
        XCTAssertEqual(m.recordings.first?.duration ?? 0, 700, accuracy: 0.1)
    }

    func testUnlockAtTheCutEndsTheFileAtTenMinutesWithoutOffer() async throws {
        let m = await model()
        m.startRecording()
        feed(seconds: Purchases.freeLimitSeconds + 1)   // the cut happens inside this feed
        m.unlocked = true                                // before the next timer tick
        feed(seconds: 10)
        await tick()
        XCTAssertFalse(m.isRecording)
        XCTAssertNil(m.upgrade)                          // already unlocked: no offer
        let r = try XCTUnwrap(m.recordings.first)
        XCTAssertEqual(r.duration, Double(Purchases.freeLimitSeconds), accuracy: 1e-9)
        XCTAssertFalse(Wav24Writer.repair(url: m.url(for: r)))
    }
}

/// StoreKit flow against the local ArrowMic.storekit configuration.
@MainActor
final class PurchaseTests: XCTestCase {
    private var session: SKTestSession!

    override func setUp() async throws {
        session = try SKTestSession(configurationFileNamed: "ArrowMic")
        session.resetToDefaultState()
        session.disableDialogs = true
        session.clearTransactions()
    }

    func testProductLoadsWithPrice() async {
        let p = Purchases()
        await p.loadProduct()
        XCTAssertEqual(p.product?.id, Purchases.productID)
        XCTAssertEqual(p.product?.price, Decimal(string: "19.99"))
        XCTAssertEqual(p.product?.type, .nonConsumable)
    }

    func testBuyUnlocksAndSurvivesRelaunch() async {
        let p = Purchases()
        await p.refresh()
        XCTAssertFalse(p.isUnlocked)
        await p.buy()
        XCTAssertTrue(p.isUnlocked)
        XCTAssertEqual(p.state, .idle)
        let relaunched = Purchases()
        await relaunched.refresh()
        XCTAssertTrue(relaunched.isUnlocked)
    }

    func testRestoreWithNothingBoughtStaysLocked() async {
        let p = Purchases()
        await p.restore()
        XCTAssertFalse(p.isUnlocked)
        if case .failed = p.state {} else { XCTFail("expected a failure note, got \(p.state)") }
    }

    /// The refund arrives through Transaction.updates; no manual refresh.
    func testRefundLocksAgainThroughUpdates() async throws {
        let p = Purchases()
        await p.buy()
        XCTAssertTrue(p.isUnlocked)
        let t = try XCTUnwrap(session.allTransactions().first)
        try session.refundTransaction(identifier: UInt(t.identifier))
        for _ in 0..<40 where p.isUnlocked { try? await Task.sleep(for: .milliseconds(100)) }
        XCTAssertFalse(p.isUnlocked)
    }

    /// Ask to Buy: pending first, then the approval arrives through Transaction.updates.
    func testAskToBuyApprovalUnlocksThroughUpdates() async throws {
        session.askToBuyEnabled = true
        let p = Purchases()
        await p.buy()
        XCTAssertEqual(p.state, .pending)
        XCTAssertFalse(p.isUnlocked)
        let t = try XCTUnwrap(session.allTransactions().first)
        try session.approveAskToBuyTransaction(identifier: UInt(t.identifier))
        for _ in 0..<40 where !p.isUnlocked { try? await Task.sleep(for: .milliseconds(100)) }
        XCTAssertTrue(p.isUnlocked)
    }

    func testFailedPurchaseStaysLocked() async throws {
        try await session.setSimulatedError(.generic(.unknown), forAPI: .purchase)
        let p = Purchases()
        await p.buy()
        XCTAssertFalse(p.isUnlocked)
        if case .failed = p.state {} else { XCTFail("expected a failure note, got \(p.state)") }
    }
}
