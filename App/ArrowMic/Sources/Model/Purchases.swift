import StoreKit
import SwiftUI

/// The one-time "Full version" unlock (StoreKit 2 non-consumable).
/// Free recordings stop at `freeLimitSeconds`; the unlock removes that limit.
@MainActor
final class Purchases: ObservableObject {
    static let productID = "com.ownlocus.arrowmic.unlock"
    static let freeLimitSeconds = 600

    enum State: Equatable { case idle, buying, restoring, pending, failed(String) }

    @Published private(set) var isUnlocked: Bool
    @Published private(set) var product: Product?
    @Published private(set) var loadFailed = false
    @Published private(set) var state: State = .idle

    private var updates: Task<Void, Never>?
    /// Only the latest entitlement read may set `isUnlocked` (an older, slower read must not
    /// overwrite a purchase that completed meanwhile).
    private var readGeneration = 0

    /// `fixedUnlock` (tests and debug screenshots) skips StoreKit.
    init(fixedUnlock: Bool? = nil) {
        isUnlocked = fixedUnlock ?? false
        guard fixedUnlock == nil else { return }
        updates = Task { [weak self] in
            for await result in StoreKit.Transaction.updates { await self?.handle(result) }
        }
        Task { await refresh(); await loadProduct() }
    }

    deinit { updates?.cancel() }

    /// Reads the current entitlement (works offline from StoreKit's cache).
    func refresh() async {
        readGeneration += 1
        let gen = readGeneration
        var unlocked = false
        for await result in StoreKit.Transaction.currentEntitlements {
            if case .verified(let t) = result, t.productID == Self.productID, t.revocationDate == nil { unlocked = true }
        }
        guard gen == readGeneration else { return }
        isUnlocked = unlocked
        if unlocked, case .failed = state { state = .idle }   // e.g. restore's own read was superseded
    }

    func loadProduct() async {
        do {
            product = try await Product.products(for: [Self.productID]).first
            loadFailed = product == nil
        } catch {
            loadFailed = true
        }
    }

    func buy() async {
        if product == nil { await loadProduct() }
        guard let product else { state = .failed(String(localized: "Not available right now. Try again later.")); return }
        state = .buying
        do {
            switch try await product.purchase() {
            case .success(let result):
                await handle(result)
                state = .idle
            case .pending:
                state = .pending
            case .userCancelled:
                state = .idle
            @unknown default:
                state = .idle
            }
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    func restore() async {
        state = .restoring
        do {
            try await AppStore.sync()
        } catch StoreKitError.userCancelled {
            state = .idle; return                       // the user closed the sign-in: say nothing
        } catch {
            await refresh()
            state = isUnlocked ? .idle : .failed(error.localizedDescription)
            return
        }
        await refresh()
        state = isUnlocked ? .idle : .failed(String(localized: "No purchase to restore for this Apple Account."))
    }

    #if DEBUG
    /// Tests only: change the unlock as a StoreKit update would.
    func setUnlockedForTesting(_ u: Bool) { isUnlocked = u }
    #endif

    func clearFailure() { if case .failed = state { state = .idle } }

    private func handle(_ result: VerificationResult<StoreKit.Transaction>) async {
        guard case .verified(let t) = result else { return }
        if t.productID == Self.productID { await refresh() }
        await t.finish()
    }
}
