import Foundation

/// Which iPhones can aim, and which get a first-launch warning.
enum SupportGroup: String, Equatable {
    case tested, likely, notVerified, cannotAim

    /// A first-launch warning is shown only for these two groups.
    var warns: Bool { self == .notVerified || self == .cannotAim }
}

enum DeviceSupport {
    /// Measured with gyro truth on a test phone. Identifier: iPhone 16 Pro.
    static let tested: Set<String> = ["iPhone17,1"]
    /// Apple lists four mics; positions not measured; not tested.
    /// iPhone 16 Pro Max, 17 Pro, 17 Pro Max, 18 Pro, 18 Pro Max. Identifiers from Xcode 27's
    /// simulator device profiles (modelIdentifier): 17,2 / 18,1 / 18,2 / 19,2 / 19,3.
    static let likely: Set<String> = ["iPhone17,2", "iPhone18,1", "iPhone18,2", "iPhone19,2", "iPhone19,3"]

    static func group(foaSupported: Bool, model: String) -> SupportGroup {
        guard foaSupported else { return .cannotAim }
        if tested.contains(model) { return .tested }
        if likely.contains(model) { return .likely }
        return .notVerified
    }

    /// The hardware identifier, e.g. "iPhone17,1". On the Simulator, the simulated model.
    static func modelIdentifier() -> String {
        if let sim = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] { return sim }
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { raw in
            String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
    }
}
