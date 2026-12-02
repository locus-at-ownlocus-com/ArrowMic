import Foundation

/// Per-model calibration of Apple's first-order Ambisonics output with the phone
/// lying flat. `zGain` is the response of the left/right channel (Z) relative to
/// the top/bottom channel (Y) in the reliable band (300–1150 Hz).
///
/// Measured values only. A model not in the table gets a neutral value
/// (`zGain = 1`) and `isCalibrated = false`; direction and pickup still work,
/// with lower accuracy toward the sides.
public struct DeviceCalibration: Sendable, Equatable {
    public let modelIdentifier: String
    public let zGain: Float
    public let isCalibrated: Bool

    public init(modelIdentifier: String, zGain: Float, isCalibrated: Bool) {
        self.modelIdentifier = modelIdentifier
        self.zGain = zGain
        self.isCalibrated = isCalibrated
    }

    /// Measured models. iPhone17,1 = iPhone 16 Pro: rotation runs with gyro truth
    /// on 2026-12-01 gave 0.872 (~1 m) and 0.880 (~0.5 m); each fit held on the
    /// other run.
    public static let table: [String: Float] = [
        "iPhone17,1": 0.875,
    ]

    /// Calibration for a model identifier such as "iPhone17,1".
    public static func forModel(_ id: String) -> DeviceCalibration {
        if let z = table[id] { return DeviceCalibration(modelIdentifier: id, zGain: z, isCalibrated: true) }
        return DeviceCalibration(modelIdentifier: id, zGain: 1, isCalibrated: false)
    }

    /// Calibration for the device this code runs on.
    public static var current: DeviceCalibration { forModel(machineIdentifier()) }

    /// hw.machine, e.g. "iPhone17,1" (on the simulator: the simulated model).
    public static func machineIdentifier() -> String {
        if let sim = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] { return sim }
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { raw in
            String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
    }
}
