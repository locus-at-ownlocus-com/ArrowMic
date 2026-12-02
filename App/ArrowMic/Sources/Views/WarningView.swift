import SwiftUI

/// First-launch warning for iPhones that cannot aim or are not verified (shown once).
struct WarningView: View {
    let group: SupportGroup
    var onContinue: () -> Void
    @State private var showSupport = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(group == .cannotAim ? "×" : "!")
                .font(.system(size: 22, weight: .bold)).foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .background(Circle().fill(group == .cannotAim ? Theme.rec : Theme.amber))
                .accessibilityHidden(true)
            Text(group == .cannotAim ? "This iPhone can't aim" : "Aiming not verified on this iPhone")
                .font(Theme.display(22)).foregroundStyle(Theme.ink)
            Text(group == .cannotAim
                 ? "Aiming uses the 4-channel spatial audio that Apple offers from iPhone 16. This iPhone does not record it."
                 : "This model records spatial audio, but Apple has not published where its microphones sit, and we have not tested it yet. Aiming may be weaker, or may not work.")
                .font(.system(size: 14)).foregroundStyle(Theme.ink2)
            Text(group == .cannotAim ? "You can still record and share, as a normal microphone." : "Recording and sharing work normally.")
                .font(.system(size: 14)).foregroundStyle(Theme.ink2)
            Button(action: onContinue) {
                Text(group == .cannotAim ? "Use as a normal recorder" : "Continue")
                    .font(.system(size: 15, weight: .semibold)).frame(maxWidth: .infinity, minHeight: 48)
                    .background(RoundedRectangle(cornerRadius: 14).fill(Theme.green)).foregroundStyle(Theme.hex(0x0C1A12))
            }
            .buttonStyle(.plain)
            Button { showSupport = true } label: {
                Text("Which iPhones work").font(.system(size: 15, weight: .semibold)).frame(maxWidth: .infinity, minHeight: 48)
                    .overlay(RoundedRectangle(cornerRadius: 14).stroke(Theme.edge)).foregroundStyle(Theme.accent)
            }
            .buttonStyle(.plain)
        }
        .padding(20)
        .background(RoundedRectangle(cornerRadius: 26).fill(Theme.panel).shadow(color: Theme.hex(0x19231D).opacity(0.3), radius: 25, y: 10))
        .padding(14)
        .sheet(isPresented: $showSupport) { SupportView() }
    }
}

struct SupportView: View {
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("Lying flat, the phone needs microphones spread across its face, top to bottom and left to right. ArrowMic uses Apple's 4-channel spatial audio, which Apple lists from iPhone 16.")
                        .font(.system(size: 14)).foregroundStyle(Theme.ink2)
                }
                row(Theme.green, "Works", "iPhone 16 Pro", "Tested on one phone, in one room.")
                row(Theme.hex(0x8FC79F), "Likely", "16 Pro Max · 17 Pro · 17 Pro Max · 18 Pro · 18 Pro Max", "Apple lists four mics. Positions not measured; not tested.")
                row(Theme.amber, "Not verified", "16 · 16 Plus · 16e · 17 · 17e · Air · Duo", "Spatial audio, but mic positions not published. Aim may be weaker or missing.")
                row(Theme.rec, "Cannot aim", "iPhone 15 and older", "No 4-channel spatial audio. Works as a normal recorder.")
            }
            .navigationTitle(Text("Which iPhone can aim"))
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } } }
        }
    }

    private func row(_ c: Color, _ title: LocalizedStringKey, _ models: String, _ note: LocalizedStringKey) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Circle().fill(c).frame(width: 14, height: 14).padding(.top, 3)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 15, weight: .semibold))
                Text(verbatim: models).font(.system(size: 14))
                Text(note).font(.system(size: 13)).foregroundStyle(Theme.ink2)
            }
        }
    }
}
