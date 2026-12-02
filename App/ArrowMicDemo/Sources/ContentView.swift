import SwiftUI
import ArrowMicKit

/// Consumer UI: pick how many people, aim, record, compare.
struct ContentView: View {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var engine = FOAEngine()
    @State private var mode: PickupMode = .solo
    @State private var azimuth: Float = 0
    @State private var focus: Float = 0.75
    @State private var voiceOnly = true
    @State private var autoFollow = false
    @State private var recordStart: Date?
    @State private var playingOriginal = false
    @State private var autoPlayPending = false
    /// Last direction the voice dot showed; kept while nobody talks.
    @State private var lastVoice: Float?

    var body: some View {
        ZStack {
            Theme.bg.ignoresSafeArea()
            ScrollView {
                VStack(spacing: 18) {
                    header
                    if let text = engine.probeText {
                        Text(text).font(.headline).foregroundColor(.red).multilineTextAlignment(.center)
                    }
                    modePicker
                    Text(mode.hint)
                        .font(.subheadline)
                        .foregroundColor(Theme.dim)
                    PickupView(
                        mode: mode,
                        focus: focus,
                        azimuth: $azimuth,
                        follow: engine.followAzimuth,
                        voice: engine.soundAzimuth ?? lastVoice,
                        voiceActive: engine.soundAzimuth != nil,
                        rotatable: mode != .group && !(autoFollow && mode == .solo),
                        probeTarget: engine.probeTarget
                    )
                    .frame(width: 290, height: 290)
                    .onChange(of: azimuth) { _, v in engine.setAzimuth(v) }
                    focusRow
                    toggles
                    LevelBar(db: engine.outputDb, active: engine.speechNow)
                        .frame(height: 8)
                        .padding(.horizontal, 8)
                    Text("平放手机，屏幕朝上")
                        .font(.footnote)
                        .foregroundColor(Theme.dim)
                        .padding(.bottom, 12)
                }
                .padding(.horizontal, 20)
                .padding(.top, 8)
            }
        }
        .safeAreaInset(edge: .bottom) { bottomBar }
        .preferredColorScheme(.dark)
        .onAppear {
            engine.setAzimuth(azimuth)
            push()
            engine.start()
        }
        .onChange(of: engine.soundAzimuth) { _, v in if let v { lastVoice = v } }
        .onChange(of: mode) { _, _ in push() }
        .onChange(of: focus) { _, _ in push() }
        .onChange(of: voiceOnly) { _, _ in push() }
        .onChange(of: autoFollow) { _, _ in push() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { engine.handleBecameActive() }
        }
        .onChange(of: engine.isRecording) { _, rec in
            recordStart = rec ? Date() : nil
            // Record -> stop -> hear the enhanced take right away.
            autoPlayPending = !rec
        }
        .onChange(of: engine.recordings.first) { _, newest in
            guard autoPlayPending, let url = newest, !engine.isRecording else { return }
            autoPlayPending = false
            playingOriginal = false
            engine.play(url)
        }
    }

    private func push() {
        engine.setPickup(mode: mode, focus: focus, voiceOnly: voiceOnly, autoFollow: autoFollow)
    }

    // MARK: header

    private var header: some View {
        HStack {
            Text("定向收音")
                .font(.title2.bold())
                .foregroundColor(.white)
            Spacer()
            HStack(spacing: 6) {
                Circle()
                    .fill(engine.isRecording ? Color.red : (engine.foaSupported && engine.isRunning ? Theme.ok : .yellow))
                    .frame(width: 8, height: 8)
                Text(engine.isRecording ? "录音中" : (engine.foaSupported && engine.isRunning ? "就绪" : engine.status))
                    .font(.footnote)
                    .foregroundColor(Theme.dim)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Capsule().fill(Theme.card))
        }
        .overlay(alignment: .bottom) {
            if let err = engine.errorMessage {
                Text(err).font(.caption).foregroundColor(.red).offset(y: 18)
            }
        }
    }

    // MARK: mode

    private var modePicker: some View {
        HStack(spacing: 10) {
            ForEach(PickupMode.allCases, id: \.self) { m in
                Button {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { mode = m }
                } label: {
                    VStack(spacing: 8) {
                        PatternGlyph(mode: m, selected: m == mode)
                            .frame(width: 44, height: 44)
                        Image(systemName: m.icon)
                            .font(.system(size: 15, weight: .semibold))
                        Text(m.title)
                            .font(.subheadline.weight(.semibold))
                    }
                    .foregroundColor(m == mode ? .white : Theme.dim)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(
                        RoundedRectangle(cornerRadius: 16)
                            .fill(m == mode ? Theme.accent.opacity(0.22) : Theme.card)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 16)
                            .stroke(m == mode ? Theme.accent : Color.clear, lineWidth: 1.5)
                    )
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: focus + toggles

    private var focusRow: some View {
        VStack(spacing: 6) {
            HStack {
                Text("聚焦").font(.subheadline.weight(.semibold)).foregroundColor(.white)
                Spacer()
            }
            HStack(spacing: 10) {
                Text("自然").font(.caption).foregroundColor(Theme.dim)
                Slider(value: $focus, in: 0...1).tint(Theme.accent)
                Text("最强").font(.caption).foregroundColor(Theme.dim)
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 16).fill(Theme.card))
    }

    private var toggles: some View {
        HStack(spacing: 10) {
            Pill(on: $voiceOnly, icon: "waveform.and.person.filled", text: "只收人声")
            if mode == .solo {
                Pill(on: $autoFollow, icon: "scope", text: "自动对准")
            }
        }
    }

    // MARK: record + play

    /// Pinned bar: original ▶ | record | enhanced ▶ for the newest take.
    private var bottomBar: some View {
        let url = engine.recordings.first
        return VStack(spacing: 8) {
            HStack(alignment: .center, spacing: 18) {
                sideButton(label: "原声", url: url, original: true)
                recordButton
                sideButton(label: "增强", url: url, original: false)
            }
            Group {
                if engine.isPlaying, engine.playbackDuration > 0 {
                    Text(String(format: "%@  %.0f / %.0f s", playingOriginal ? "原声" : "增强", engine.playbackTime, engine.playbackDuration))
                        .foregroundColor(Theme.accent)
                } else if let u = url, !engine.isRecording {
                    Text(Self.title(for: u)).foregroundColor(Theme.dim)
                } else if !engine.isRecording {
                    Text("点红色按钮开始录音").foregroundColor(Theme.dim)
                } else {
                    Text("再点一次停止，自动回放").foregroundColor(Theme.dim)
                }
            }
            .font(.caption.monospacedDigit())
        }
        .padding(.top, 10)
        .padding(.bottom, 6)
        .frame(maxWidth: .infinity)
        .background(Theme.bg.opacity(0.96).ignoresSafeArea(edges: .bottom))
        .overlay(alignment: .top) { Rectangle().fill(Color.white.opacity(0.08)).frame(height: 1) }
    }

    private func sideButton(label: String, url: URL?, original: Bool) -> some View {
        let active = engine.isPlaying && playingOriginal == original
        return Button {
            guard let u = url else { return }
            if engine.isPlaying {
                let same = playingOriginal == original
                engine.stopPlayback()
                if same { return }
            }
            playingOriginal = original
            let o = engine.originalURL(for: u)
            engine.play(original && FileManager.default.fileExists(atPath: o.path) ? o : u)
        } label: {
            VStack(spacing: 5) {
                ZStack {
                    Circle()
                        .fill(active ? Theme.accent : (original ? Color.white.opacity(0.12) : Theme.accent.opacity(0.25)))
                        .frame(width: 56, height: 56)
                    Image(systemName: active ? "stop.fill" : "play.fill")
                        .font(.title3)
                        .foregroundColor(active ? .black : .white)
                }
                Text(label).font(.caption.weight(.semibold)).foregroundColor(.white)
            }
            .opacity(url == nil || engine.isRecording ? 0.35 : 1)
        }
        .buttonStyle(.plain)
        .disabled(url == nil || engine.isRecording)
    }

    private var recordButton: some View {
        VStack(spacing: 8) {
            Button { engine.toggleRecord() } label: {
                ZStack {
                    Circle().stroke(Color.white.opacity(0.25), lineWidth: 4).frame(width: 78, height: 78)
                    if engine.isRecording {
                        RoundedRectangle(cornerRadius: 7).fill(Color.red).frame(width: 28, height: 28)
                    } else {
                        Circle().fill(Color.red).frame(width: 62, height: 62)
                    }
                }
            }
            .disabled(!engine.isRunning || engine.isPlaying)
            if let start = recordStart {
                TimelineView(.periodic(from: start, by: 0.5)) { ctx in
                    Text(Self.clock(ctx.date.timeIntervalSince(start)))
                        .font(.callout.monospacedDigit())
                        .foregroundColor(.red)
                }
            }
        }
    }

    @ViewBuilder private var playbackCard: some View {
        if let url = engine.recordings.first {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Image(systemName: "waveform").foregroundColor(Theme.accent)
                    Text(Self.title(for: url)).font(.subheadline.weight(.semibold)).foregroundColor(.white)
                    Spacer()
                    if engine.isPlaying {
                        Text(String(format: "%.0f / %.0f s", engine.playbackTime, engine.playbackDuration))
                            .font(.caption.monospacedDigit())
                            .foregroundColor(Theme.dim)
                    }
                }
                HStack(spacing: 10) {
                    playButton(label: "原声", active: engine.isPlaying && playingOriginal) {
                        playingOriginal = true
                        let o = engine.originalURL(for: url)
                        if engine.isPlaying { engine.stopPlayback() } else { engine.play(FileManager.default.fileExists(atPath: o.path) ? o : url) }
                    }
                    playButton(label: "增强", active: engine.isPlaying && !playingOriginal, strong: true) {
                        playingOriginal = false
                        if engine.isPlaying { engine.stopPlayback() } else { engine.play(url) }
                    }
                }
            }
            .padding(14)
            .background(RoundedRectangle(cornerRadius: 16).fill(Theme.card))
        }
    }

    private func playButton(label: String, active: Bool, strong: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: active ? "stop.fill" : "play.fill")
                Text(label).font(.subheadline.weight(.semibold))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 11)
            .foregroundColor(strong ? .black : .white)
            .background(RoundedRectangle(cornerRadius: 12).fill(strong ? Theme.accent : Color.white.opacity(0.12)))
        }
        .buttonStyle(.plain)
    }

    static func clock(_ t: TimeInterval) -> String {
        String(format: "%02d:%02d", Int(t) / 60, Int(t) % 60)
    }

    static func title(for url: URL) -> String {
        let stamp = url.deletingPathExtension().lastPathComponent.split(separator: "-").last.flatMap { Double($0) }
        guard let s = stamp else { return url.lastPathComponent }
        let f = DateFormatter()
        f.dateFormat = "M月d日 HH:mm"
        return "录音 " + f.string(from: Date(timeIntervalSince1970: s))
    }
}

// MARK: - Theme

enum Theme {
    static let bg = Color(red: 0.06, green: 0.07, blue: 0.09)
    static let card = Color.white.opacity(0.06)
    static let accent = Color(red: 0.30, green: 0.85, blue: 0.95)
    static let voice = Color(red: 1.0, green: 0.62, blue: 0.2)
    static let ok = Color(red: 0.3, green: 0.85, blue: 0.5)
    static let dim = Color.white.opacity(0.55)
}

extension PickupMode {
    var title: String {
        switch self {
        case .solo: return "一个人"
        case .duo: return "两个人"
        case .group: return "多人会议"
        }
    }

    var icon: String {
        switch self {
        case .solo: return "person.fill"
        case .duo: return "person.2.fill"
        case .group: return "person.3.fill"
        }
    }

    var hint: String {
        switch self {
        case .solo: return "对准说话的人，其他方向变小"
        case .duo: return "两人面对面，手机放中间"
        case .group: return "放在桌子中间，每个方向一样"
        }
    }

    /// Pattern drawn in the UI: relative gain for angle φ from the arrow.
    func gain(_ phi: Double, focus: Double) -> Double {
        // Same as Enhancer: floor, exponent, and the mask blended in by Focus.
        let floorG = pow(10, (-6 - 18 * focus) / 20)
        let wet = min(1, 1.25 * focus)
        let lin: Double
        let m: Double
        switch self {
        case .solo:
            lin = abs(0.25 + 0.75 * cos(phi))
            m = max(floorG, pow(max(0, (1 + cos(phi)) / 2), 1 + 7 * focus))
        case .duo:
            lin = abs(cos(phi))
            m = max(floorG, pow(abs(cos(phi)), 1 + 5 * focus))
        case .group: return 1
        }
        return lin * (1 - wet * (1 - m))
    }
}

// MARK: - Views

/// Small pattern icon on the mode cards.
struct PatternGlyph: View {
    var mode: PickupMode
    var selected: Bool

    var body: some View {
        Canvas { ctx, size in
            let r = min(size.width, size.height) / 2 - 2
            let c = CGPoint(x: size.width / 2, y: size.height / 2)
            ctx.stroke(Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r)),
                       with: .color(.white.opacity(0.15)), lineWidth: 1)
            let p = PatternShape.path(mode: mode, focus: 0.5, center: c, radius: r, azimuth: 0)
            ctx.fill(p, with: .color(selected ? Theme.accent : Color.white.opacity(0.45)))
        }
    }
}

enum PatternShape {
    /// Polar shape of the pickup pattern, 0 rad = up, clockwise.
    static func path(mode: PickupMode, focus: Double, center: CGPoint, radius: CGFloat, azimuth: Double) -> Path {
        var p = Path()
        let steps = 180
        for i in 0...steps {
            let phi = Double(i) / Double(steps) * 2 * .pi
            let g = mode.gain(phi, focus: focus)
            let rr = radius * CGFloat(0.12 + 0.88 * g)
            let a = phi + azimuth
            let pt = CGPoint(x: center.x + rr * CGFloat(sin(a)), y: center.y - rr * CGFloat(cos(a)))
            if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
        }
        p.closeSubpath()
        return p
    }
}

/// Top view: phone in the middle, pickup pattern around it, voice dot.
struct PickupView: View {
    var mode: PickupMode
    var focus: Float
    @Binding var azimuth: Float
    var follow: Float?
    var voice: Float?
    /// False while nobody talks: the dot stays at its last place, dimmed.
    var voiceActive: Bool = true
    var rotatable: Bool
    var probeTarget: Float?

    var body: some View {
        GeometryReader { geo in
            let s = min(geo.size.width, geo.size.height)
            let c = CGPoint(x: s / 2, y: s / 2)
            let shown = Double(follow ?? azimuth)
            ZStack {
                Circle().fill(Color.white.opacity(0.03))
                Circle().stroke(Color.white.opacity(0.10), lineWidth: 1)
                Circle().stroke(Color.white.opacity(0.06), lineWidth: 1).padding(s * 0.18)
                PatternShape.path(mode: mode, focus: Double(focus), center: c, radius: s * 0.46, azimuth: mode == .group ? 0 : shown)
                    .fill(RadialGradient(colors: [Theme.accent.opacity(0.55), Theme.accent.opacity(0.12)],
                                         center: .center, startRadius: 0, endRadius: s * 0.46))
                    .animation(.easeOut(duration: 0.25), value: shown)
                PatternShape.path(mode: mode, focus: Double(focus), center: c, radius: s * 0.46, azimuth: mode == .group ? 0 : shown)
                    .stroke(Theme.accent, lineWidth: 1.5)
                // Phone, top edge up.
                RoundedRectangle(cornerRadius: 9)
                    .fill(Color(white: 0.12))
                    .overlay(RoundedRectangle(cornerRadius: 9).stroke(Color.white.opacity(0.5), lineWidth: 1.5))
                    .overlay(Capsule().fill(Color.white.opacity(0.5)).frame(width: 14, height: 3).offset(y: -s * 0.085 + 7))
                    .frame(width: s * 0.11, height: s * 0.20)
                if mode != .group {
                    // Aim handle(s).
                    ForEach(mode == .duo ? [0.0, Double.pi] : [0.0], id: \.self) { extra in
                        Circle()
                            .fill(Color.white)
                            .frame(width: 18, height: 18)
                            .shadow(color: Theme.accent, radius: 6)
                            .offset(y: -s * 0.44)
                            .rotationEffect(.radians(shown + extra))
                    }
                }
                if let t = probeTarget {
                    Image(systemName: "arrow.up").font(.system(size: s * 0.12, weight: .bold)).foregroundColor(.red)
                        .offset(y: -s * 0.30).rotationEffect(.radians(Double(t)))
                }
                if let v = voice {
                    // Always drawn once a voice was heard, so it never jumps back
                    // to 12 o'clock; dimmed while nobody talks.
                    Circle()
                        .fill(Theme.voice)
                        .frame(width: 16, height: 16)
                        .shadow(color: Theme.voice, radius: voiceActive ? 8 : 0)
                        .opacity(voiceActive ? 1 : 0.35)
                        .offset(y: -s * 0.36)
                        .rotationEffect(.radians(Double(v)))
                        .animation(.easeOut(duration: 0.2), value: v)
                        .animation(.easeOut(duration: 0.3), value: voiceActive)
                }
            }
            .frame(width: s, height: s)
            .contentShape(Circle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                guard rotatable else { return }
                let dx = value.location.x - c.x, dy = value.location.y - c.y
                var a = Float(atan2(dx, -dy))
                if mode == .duo, abs(TableFrame.wrap(a - azimuth)) > .pi / 2 { a = TableFrame.wrap(a + .pi) }
                azimuth = a
            })
        }
    }
}

struct Pill: View {
    @Binding var on: Bool
    var icon: String
    var text: String

    var body: some View {
        Button { on.toggle() } label: {
            HStack(spacing: 6) {
                Image(systemName: icon)
                Text(text).font(.subheadline.weight(.semibold))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .foregroundColor(on ? .black : .white)
            .background(Capsule().fill(on ? Theme.accent : Theme.card))
        }
        .buttonStyle(.plain)
    }
}

struct LevelBar: View {
    var db: Float
    var active: Bool

    var body: some View {
        GeometryReader { geo in
            let v = CGFloat(max(0, min(1, (db + 60) / 60)))
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.08))
                Capsule()
                    .fill(active ? Theme.accent : Color.white.opacity(0.35))
                    .frame(width: geo.size.width * v)
                    .animation(.linear(duration: 0.08), value: v)
            }
        }
    }
}
