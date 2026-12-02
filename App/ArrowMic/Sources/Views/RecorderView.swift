import SwiftUI
import ArrowMicKit

struct RecorderView: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var purchases: Purchases
    @State private var showLibrary = false
    @State private var knobStart: Double?

    var body: some View {
        VStack(spacing: 0) {
            header
            // The stage takes the free height, so tall iPhones get a bigger stage, not an empty band.
            StageView()
                .frame(maxWidth: 400, maxHeight: .infinity)
                .padding(.horizontal, 22)
                .padding(.top, 4)
            aimRow.padding(.top, -6)
            panel.padding(.horizontal, 16).padding(.top, 6)
            recordBar.padding(.top, 14)
        }
        .background(Theme.paper.ignoresSafeArea())
        .onAppear {
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("-ArrowMicShowLibrary") { showLibrary = true }
            if ProcessInfo.processInfo.arguments.contains("-ArrowMicShowUpgradeLimit") { model.upgrade = .limitReached }
            if ProcessInfo.processInfo.arguments.contains("-ArrowMicShowUpgrade") { model.upgrade = .info }
            #endif
        }
        .sheet(isPresented: $showLibrary) { RecordingsView().environmentObject(model).environmentObject(purchases) }
        // While the list is open, the list presents the upgrade sheet (a sheet can't open over another).
        .sheet(item: Binding(get: { showLibrary ? nil : model.upgrade }, set: { model.upgrade = $0 })) { r in
            UpgradeView(reason: r).environmentObject(purchases)
        }
        .alert(Text("ArrowMic"), isPresented: Binding(get: { model.errorText != nil }, set: { if !$0 { model.clearError() } })) {
            if model.errorNeedsSettings {
                Button("Open Settings") { if let u = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(u) } }
            }
            Button("OK", role: .cancel) {}
        } message: { Text(model.errorText ?? "") }
    }

    private var header: some View {
        HStack {
            HStack(spacing: 0) {
                Text(verbatim: "Arrow").foregroundStyle(Theme.ink)
                Text(verbatim: "Mic").foregroundStyle(Theme.green)
            }
            .font(Theme.display(24))
                .accessibilityLabel(Text(verbatim: "ArrowMic"))
            Spacer()
            Text(statusText)
                .font(.system(size: 12))
                .foregroundStyle(model.isRecording ? Theme.rec : Theme.ink2)
                .padding(.horizontal, 10).padding(.vertical, 4)
                .background(Capsule().fill(Theme.panel))
                .overlay(Capsule().stroke(Theme.rule))
        }
        .padding(.horizontal, 22).padding(.top, 6)
    }

    private var statusText: String {
        if model.isRecording { return "● " + String(localized: "Recording") }
        if model.justSaved { return String(localized: "Saved · WAV 44.1 kHz") }
        return String(localized: "Ready · 44.1 kHz")
    }

    private var aimRow: some View {
        let aims = model.canAim && model.mode != .group
        return HStack(spacing: 8) {
            MiniPhone(aimDeg: model.aimDeg, showsArrow: aims).frame(width: 36, height: 36)
            Group {
                if !model.canAim { Text("Plain recorder · all around") }
                else if model.mode == .group { Text("All around") }
                else { Text("Aim \(Int(model.aimDeg))° · drag to turn") }
            }
            .font(Theme.display(13, medium: true))
            .foregroundStyle(Theme.ink2)
            .monospacedDigit()
        }
    }

    // MARK: Panel

    private var panel: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                ForEach(PickupMode.allCases, id: \.self) { m in patternButton(m) }
            }
            .disabled(!model.canAim)
            .opacity(model.canAim ? 1 : 0.5)
            HStack(alignment: .center, spacing: 14) {
                knob
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 0) {
                        Text("Focus").font(Theme.display(13))
                        Text(verbatim: " · ")
                        Text(verbatim: "\(Int(model.focus * 100))").font(.system(size: 15, weight: .semibold))
                    }
                    .foregroundStyle(Theme.ink2)
                    Slider(value: $model.focus, in: 0...1).tint(Theme.green)
                        .accessibilityLabel(Text("Focus"))
                    HStack { Text("More natural"); Spacer(); Text("More focused") }
                        .font(.system(size: 11)).foregroundStyle(Theme.muted)
                    Text(readout).font(.system(size: 11)).foregroundStyle(Theme.ink2).monospacedDigit().lineLimit(1)
                    meter.padding(.top, 4)
                }
            }
            HStack(spacing: 8) {
                toggle("Voice only", isOn: $model.voiceOnly)
                toggle("Auto aim", isOn: $model.autoAim).disabled(!model.canAim || model.mode != .solo)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 22).fill(LinearGradient(colors: [Theme.body1, Theme.body2], startPoint: .top, endPoint: .bottom)))
        .shadow(color: Theme.hex(0x19231D).opacity(0.15), radius: 10, y: 8)
    }

    private func patternButton(_ m: PickupMode) -> some View {
        let on = model.mode == m
        let title: LocalizedStringKey = ["One person", "Two people", "Group"][m.rawValue]
        return Button { model.mode = m } label: {
            VStack(spacing: 2) {
                PatternGlyph(mode: m, focus: model.focus).frame(width: 36, height: 36)
                Text(title).font(.system(size: 12, weight: .semibold))
                Circle().fill(on ? Theme.green : Theme.off).frame(width: 6, height: 6)
                    .shadow(color: on ? Theme.green : .clear, radius: 4)
            }
            .frame(maxWidth: .infinity, minHeight: 58)
            .foregroundStyle(on ? Theme.ink : Theme.ink2)
            .background(RoundedRectangle(cornerRadius: 14).fill(on ? Theme.tint : Theme.paper))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(on ? Theme.accent : .clear, lineWidth: 1.5))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private var knob: some View {
        ZStack {
            Circle().fill(AngularGradient(colors: [Theme.hex(0xF1F3EE), Theme.hex(0xAEB5A7), Theme.hex(0xF1F3EE), Theme.hex(0xAEB5A7), Theme.hex(0xF1F3EE)], center: .center))
            Circle().inset(by: 14).fill(RadialGradient(colors: [Theme.hex(0xFBFCFA), Theme.hex(0xC7CFC0)], center: UnitPoint(x: 0.4, y: 0.35), startRadius: 0, endRadius: 20))
            Capsule().fill(Theme.green).frame(width: 3, height: 13).offset(y: -18)
        }
        .frame(width: 54, height: 54)
        .rotationEffect(.degrees((model.focus - 0.5) * 270))
        .shadow(color: Theme.hex(0x14201A).opacity(0.35), radius: 6, y: 6)
        .gesture(DragGesture().onChanged { g in
            if knobStart == nil { knobStart = model.focus }
            model.focus = min(1, max(0, (knobStart ?? 0) - g.translation.height / 200))
        }.onEnded { _ in knobStart = nil })
        .accessibilityHidden(true)
    }

    private var readout: String {
        guard model.canAim else { return String(localized: "All around: no cut") }
        let sd = PolarModel.dbText(PolarModel.gainDB(theta: .pi / 2, mode: model.mode, focus: model.focus))
        let bk = PolarModel.dbText(PolarModel.gainDB(theta: .pi, mode: model.mode, focus: model.focus))
        switch model.mode {
        case .group: return String(localized: "All around: no cut")
        case .duo: return String(localized: "Side \(sd) dB · Opposite 0 dB")
        case .solo: return String(localized: "Side \(sd) dB · Behind \(bk) dB")
        }
    }

    private var meter: some View {
        HStack(spacing: 3) {
            ForEach(0..<24, id: \.self) { i in
                RoundedRectangle(cornerRadius: 2)
                    .fill(Double(i) / 24 < model.level ? (i >= 21 ? Theme.rec : i >= 16 ? Theme.amber : Theme.green) : Theme.off)
            }
        }
        .frame(height: 10)
        .accessibilityHidden(true)
    }

    private func toggle(_ title: LocalizedStringKey, isOn: Binding<Bool>) -> some View {
        Button { isOn.wrappedValue.toggle() } label: {
            Text(title).font(.system(size: 13, weight: .semibold))
                .frame(maxWidth: .infinity, minHeight: 38)
                .foregroundStyle(isOn.wrappedValue ? Theme.accent : Theme.ink2)
                .background(RoundedRectangle(cornerRadius: 12).fill(isOn.wrappedValue ? Theme.tint : Theme.paper))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(isOn.wrappedValue ? Theme.accent : Theme.edge))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isOn.wrappedValue ? .isSelected : [])
    }

    // MARK: Record bar

    private var recordBar: some View {
        HStack {
            VStack(alignment: .leading, spacing: 0) {
                Text(timeText).font(.system(size: 20, weight: .semibold)).monospacedDigit()
                    .foregroundStyle(nearFreeLimit ? Theme.amber : Theme.ink)
                if model.unlocked {
                    Text("WAV · 44.1 kHz").font(.system(size: 11)).foregroundStyle(Theme.muted)
                } else {
                    Button { model.upgrade = .info } label: {
                        Text("Free · up to 10 min").font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.accent)
                    }
                    .buttonStyle(.plain)
                }
            }
            .foregroundStyle(Theme.ink)
            .frame(maxWidth: .infinity, alignment: .leading)
            RecordButton(isOn: model.isRecording) { model.toggleRecord() }
                .disabled(!model.isRunning)
            Button { showLibrary = true } label: {
                Label("\(model.recordings.count)", systemImage: "list.bullet")
                    .font(.system(size: 13, weight: .semibold))
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(RoundedRectangle(cornerRadius: 14).fill(Theme.panel))
                    .overlay(RoundedRectangle(cornerRadius: 14).stroke(Theme.rule))
            }
            .foregroundStyle(Theme.ink)
            .frame(maxWidth: .infinity, alignment: .trailing)
            .accessibilityLabel(Text("Recordings"))
        }
        .padding(.horizontal, 26).padding(.bottom, 16)
    }

    /// The last minute of a free recording.
    private var nearFreeLimit: Bool {
        !model.unlocked && model.isRecording && model.elapsed >= Double(Purchases.freeLimitSeconds - 60)
    }

    private var timeText: String {
        let s = Int(model.elapsed)
        return String(format: "%02d:%02d", s / 60, s % 60)
    }
}

struct RecordButton: View {
    var isOn: Bool
    var action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulse = false

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle().fill(RadialGradient(colors: [.white, Theme.hex(0xC4CBBD)], center: UnitPoint(x: 0.4, y: 0.35), startRadius: 0, endRadius: 50))
                    .frame(width: 84, height: 84)
                    .shadow(color: Theme.hex(0x14201A).opacity(0.35), radius: 9, y: 8)
                RoundedRectangle(cornerRadius: isOn ? 8 : 28)
                    .fill(RadialGradient(colors: [Theme.hex(0xDE9278), Theme.hex(0xA9563F)], center: UnitPoint(x: 0.4, y: 0.35), startRadius: 0, endRadius: 34))
                    .frame(width: isOn ? 32 : 56, height: isOn ? 32 : 56)
                    .overlay(RoundedRectangle(cornerRadius: isOn ? 8 : 28).stroke(Theme.hex(0x8A4532), lineWidth: 3))
                    .shadow(color: Theme.rec.opacity(isOn ? (pulse ? 0.45 : 0.9) : 0.35), radius: isOn ? 13 : 7)
            }
        }
        .buttonStyle(.plain)
        .animation(.easeInOut(duration: 0.2), value: isOn)
        .onChange(of: isOn) { _, on in
            guard on, !reduceMotion else { pulse = false; return }
            withAnimation(.easeInOut(duration: 0.6).repeatForever(autoreverses: true)) { pulse = true }
        }
        .accessibilityLabel(Text(isOn ? "Stop recording" : "Record"))
    }
}
