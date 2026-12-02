import SwiftUI

/// The one-time unlock offer. Opened when a free recording reaches 10:00, or from the
/// "Free · up to 10 min" line under the timer.
struct UpgradeView: View {
    let reason: UpgradeReason
    @EnvironmentObject var purchases: Purchases
    @Environment(\.dismiss) private var dismiss
    @State private var contentHeight: CGFloat = 300

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Full version")
                .font(Theme.display(26)).foregroundStyle(Theme.ink)
                .padding(.top, 8)
            if purchases.isUnlocked {
                Text("Unlocked. Record as long as you need. Thank you.")
                    .font(.system(size: 15)).foregroundStyle(Theme.ink2)
                primary(Text("Done"), enabled: true) { dismiss() }
            } else {
                if reason == .limitReached {
                    Text("Free recordings stop at 10 minutes. This one is saved.")
                        .font(.system(size: 15, weight: .semibold)).foregroundStyle(Theme.ink)
                }
                Text("Unlock to record as long as you need. One-time purchase. No subscription.")
                    .font(.system(size: 15)).foregroundStyle(Theme.ink2)
                if let note = statusNote {
                    Text(note).font(.system(size: 13)).foregroundStyle(Theme.rec)
                }
                primary(buyTitle, enabled: (purchases.product != nil || Self.debugPreviewPrice != nil) && !busy) {
                    Task { await purchases.buy() }
                }
                HStack {
                    Button("Restore purchase") { Task { await purchases.restore() } }
                        .disabled(busy)
                    Spacer()
                    Button("Not now") { dismiss() }
                }
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Theme.accent)
                .padding(.horizontal, 4)
            }
        }
        .padding(22)
        .fixedSize(horizontal: false, vertical: true)
        // The sheet is as tall as its content: no empty band, and larger text still fits.
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Theme.paper.ignoresSafeArea())
        .presentationDetents([.height(contentHeight)])
        .onAppear { purchases.clearFailure() }
        .task { if purchases.product == nil, Self.debugPreviewPrice == nil { await purchases.loadProduct() } }
    }

    private var busy: Bool { purchases.state == .buying || purchases.state == .restoring }

    private var buyTitle: Text {
        if purchases.state == .buying { return Text("One moment…") }
        if let p = purchases.product { return Text("Unlock for \(p.displayPrice)") }
        if let p = Self.debugPreviewPrice { return Text("Unlock for \(p)") }
        return Text("Unlock")
    }

    private var statusNote: String? {
        switch purchases.state {
        case .pending: return String(localized: "Waiting for approval.")
        case .failed(let m): return m
        default: return purchases.loadFailed && purchases.product == nil && Self.debugPreviewPrice == nil ? String(localized: "Not available right now. Try again later.") : nil
        }
    }

    /// Debug builds only: `-ArrowMicPreviewPrice <text>` shows a price without StoreKit (Simulator screenshots).
    static var debugPreviewPrice: String? {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        if let i = args.firstIndex(of: "-ArrowMicPreviewPrice"), i + 1 < args.count { return args[i + 1] }
        #endif
        return nil
    }

    private func primary(_ title: Text, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            title.font(.system(size: 16, weight: .semibold))
                .frame(maxWidth: .infinity, minHeight: 50)
                .background(RoundedRectangle(cornerRadius: 14).fill(Theme.green))
                .foregroundStyle(Theme.hex(0x0C1A12))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.5)
        .padding(.top, 10)
    }
}
