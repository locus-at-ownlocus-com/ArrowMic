import SwiftUI

@main
struct ArrowMicApp: App {
    @StateObject private var model = AppModel()
    @Environment(\.scenePhase) private var phase

    /// The app also hosts the unit tests; it must not open the microphone then.
    /// Debug builds only: `-ArrowMicUnlocked YES|NO` fixes the unlock state without StoreKit (screenshots, device checks).
    static var debugUnlock: Bool? {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        if let i = args.firstIndex(of: "-ArrowMicUnlocked"), i + 1 < args.count { return args[i + 1] == "YES" }
        #endif
        return nil
    }

    static let isUnitTestHost = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil

    var body: some Scene {
        WindowGroup {
            ZStack(alignment: .bottom) {
                RecorderView()
                if let w = model.warning {
                    Color.black.opacity(0.25).ignoresSafeArea()
                    WarningView(group: w) { model.dismissWarning() }
                        .transition(.move(edge: .bottom))
                }
            }
            .environmentObject(model)
            .environmentObject(model.purchases)
            .task { if !Self.isUnitTestHost { await model.start() } }
            .onChange(of: phase) { _, p in
                switch p {
                case .active: if !Self.isUnitTestHost { Task { await model.becameActive() } }
                // Keep the microphone running in the background only while recording.
                case .background: model.enteredBackground()
                default: break
                }
            }
        }
    }
}
