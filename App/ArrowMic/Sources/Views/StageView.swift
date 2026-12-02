import SwiftUI
import ArrowMicKit

/// The table seen from above: range circles, pickup glow, people at fixed seats, the mic(s).
/// Design units: a 340×340 box centred on the phone (the HTML viewBox −170…170).
struct StageView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        GeometryReader { geo in
            let side = min(geo.size.width, geo.size.height)
            ZStack {
                Canvas { ctx, size in
                    let k = side / 340
                    ctx.translateBy(x: size.width / 2, y: size.height / 2)
                    ctx.scaleBy(x: k, y: k)
                    draw(ctx)
                }
            }
            .frame(width: side, height: side)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { g in
                guard model.canAim, model.mode != .group else { return }
                let dx = g.location.x - side / 2, dy = g.location.y - side / 2
                var d = atan2(dx, -dy) * 180 / .pi
                if d < 0 { d += 360 }
                model.aimDeg = d.rounded().truncatingRemainder(dividingBy: 360)
            })
            .accessibilityElement()
            .accessibilityLabel(Text("Aim"))
            .accessibilityValue(Text(model.mode == .group || !model.canAim ? String(localized: "All around") : "\(Int(model.aimDeg))°"))
            .accessibilityAdjustableAction { dir in
                guard model.canAim, model.mode != .group else { return }
                model.aimDeg = (model.aimDeg + (dir == .increment ? 15 : 345)).truncatingRemainder(dividingBy: 360)
            }
        }
        .aspectRatio(1, contentMode: .fit)
    }

    private func draw(_ ctx: GraphicsContext) {
        let mode: PickupMode = model.canAim ? model.mode : .group
        let aim = model.aimDeg, focus = model.focus
        // Range circles
        for (r, dashed) in [(50.0, true), (100.0, true), (150.0, false)] {
            ctx.stroke(Path(ellipseIn: CGRect(x: -r, y: -r, width: 2 * r, height: 2 * r)), with: .color(Theme.rule),
                       style: StrokeStyle(lineWidth: 1, dash: dashed ? [3, 4] : []))
        }
        // Pickup glow, turned to the aim
        var lobe = Path()
        for i in 0...180 {
            let th = Double(i) / 180 * 2 * .pi
            let v = PolarModel.radius(theta: th, mode: mode, focus: focus) * 150
            let p = CGPoint(x: sin(th) * v, y: -cos(th) * v)
            i == 0 ? lobe.move(to: p) : lobe.addLine(to: p)
        }
        lobe.closeSubpath()
        var turned = ctx
        turned.rotate(by: .degrees(aim))
        turned.fill(lobe, with: .radialGradient(Gradient(colors: [Theme.hex(0x43C681).opacity(0.55), Theme.hex(0x43C681).opacity(0.22), Theme.hex(0x43C681).opacity(0.08)]),
                                                center: .zero, startRadius: 0, endRadius: 150))
        turned.stroke(lobe, with: .color(Theme.green.opacity(0.8)), lineWidth: 2)
        // People at fixed seats
        for seat in PolarModel.seats(mode) {
            let on = PolarModel.picked(seatDeg: seat, aimDeg: aim, mode: mode, focus: focus)
            let a = seat * .pi / 180
            Self.person(ctx, at: CGPoint(x: sin(a) * 142, y: -cos(a) * 142), scale: 1.3, on: on)
        }
        // Mic(s)
        guard mode != .group else { MicArt.round(ctx); return }
        var m = ctx
        m.rotate(by: .degrees(aim))
        MicArt.broadcast(m)
        if mode == .duo {
            var b = m
            b.rotate(by: .degrees(180))
            MicArt.broadcast(b)
            m.fill(Path(ellipseIn: CGRect(x: -15, y: -15, width: 30, height: 30)),
                   with: .linearGradient(Gradient(colors: [Theme.hex(0x6F786D), Theme.hex(0xF6F8F4), Theme.hex(0xC3C9BD), Theme.hex(0x5F685D)]),
                                         startPoint: CGPoint(x: -15, y: 0), endPoint: CGPoint(x: 15, y: 0)))
            m.fill(Path(ellipseIn: CGRect(x: -5, y: -5, width: 10, height: 10)), with: .color(Theme.hex(0x2A312C)))
        }
    }

    /// Head + shoulders, upright, in design units.
    static func person(_ ctx: GraphicsContext, at p: CGPoint, scale s: CGFloat, on: Bool) {
        var c = ctx
        c.translateBy(x: p.x, y: p.y)
        c.scaleBy(x: s, y: s)
        let fill = on ? Theme.green : Theme.muted
        var body = Path()
        body.move(to: CGPoint(x: -10, y: 9))
        body.addQuadCurve(to: CGPoint(x: 0, y: -1), control: CGPoint(x: -10, y: -1))
        body.addQuadCurve(to: CGPoint(x: 10, y: 9), control: CGPoint(x: 10, y: -1))
        body.closeSubpath()
        let head = Path(ellipseIn: CGRect(x: -6, y: -13, width: 12, height: 12))
        for p in [body, head] {
            c.fill(p, with: .color(fill))
            c.stroke(p, with: .color(Theme.paper), lineWidth: 1.5)
        }
    }
}

/// Small iPhone + green arrow that turn together toward the aim (a compass needle).
struct MiniPhone: View {
    var aimDeg: Double
    var showsArrow: Bool

    var body: some View {
        Canvas { ctx, size in
            ctx.translateBy(x: size.width / 2, y: size.height / 2)
            let k = size.width / 72
            ctx.scaleBy(x: k, y: k)
            if showsArrow { ctx.rotate(by: .degrees(aimDeg)) }
            let phone = Path(roundedRect: CGRect(x: -17, y: -32, width: 34, height: 64), cornerRadius: 7)
            ctx.fill(phone, with: .color(Theme.panel))
            ctx.stroke(phone, with: .color(Theme.ink2), lineWidth: 2)
            ctx.fill(Path(roundedRect: CGRect(x: -6, y: -28, width: 12, height: 4), cornerRadius: 2), with: .color(Theme.ink2))
            ctx.fill(Path(roundedRect: CGRect(x: -4, y: 28, width: 8, height: 2), cornerRadius: 1), with: .color(Theme.ink2))
            if showsArrow {
                var line = Path(); line.move(to: CGPoint(x: 0, y: 2)); line.addLine(to: CGPoint(x: 0, y: -8))
                ctx.stroke(line, with: .color(Theme.green), style: StrokeStyle(lineWidth: 3, lineCap: .round))
                var tip = Path(); tip.move(to: CGPoint(x: 0, y: -15)); tip.addLine(to: CGPoint(x: -6, y: -6)); tip.addLine(to: CGPoint(x: 6, y: -6)); tip.closeSubpath()
                ctx.fill(tip, with: .color(Theme.green))
                ctx.fill(Path(ellipseIn: CGRect(x: -2.6, y: -0.6, width: 5.2, height: 5.2)), with: .color(Theme.green))
            } else {
                ctx.stroke(Path(ellipseIn: CGRect(x: -9, y: -9, width: 18, height: 18)), with: .color(Theme.green), lineWidth: 2.5)
            }
        }
        .accessibilityHidden(true)
    }
}

/// Mini polar diagram for the pattern buttons (follows Focus).
struct PatternGlyph: View {
    var mode: PickupMode
    var focus: Double

    var body: some View {
        Canvas { ctx, size in
            ctx.translateBy(x: size.width / 2, y: size.height / 2)
            let k = size.width / 48
            ctx.scaleBy(x: k, y: k)
            ctx.stroke(Path(ellipseIn: CGRect(x: -21, y: -21, width: 42, height: 42)), with: .color(Theme.ink2.opacity(0.2)), lineWidth: 1)
            var lobe = Path()
            for i in 0...120 {
                let th = Double(i) / 120 * 2 * .pi
                let v = PolarModel.radius(theta: th, mode: mode, focus: focus) * 15
                let p = CGPoint(x: sin(th) * v, y: -cos(th) * v)
                i == 0 ? lobe.move(to: p) : lobe.addLine(to: p)
            }
            lobe.closeSubpath()
            ctx.fill(lobe, with: .color(Theme.hex(0x43C681).opacity(0.25)))
            ctx.stroke(lobe, with: .color(Theme.hex(0x35AE6D)), lineWidth: 1.3)
            // mini mic(s)
            func one(_ a: Double) {
                var c = ctx; c.rotate(by: .degrees(a))
                c.fill(Path(roundedRect: CGRect(x: -1.8, y: -6, width: 3.6, height: 7), cornerRadius: 1.2), with: .color(Theme.hex(0xF4F6F2)))
                c.stroke(Path(roundedRect: CGRect(x: -1.8, y: -6, width: 3.6, height: 7), cornerRadius: 1.2), with: .color(Theme.hex(0x7D867A)), lineWidth: 0.7)
                c.fill(Path(roundedRect: CGRect(x: -3.4, y: -13.5, width: 6.8, height: 8.5), cornerRadius: 3.4), with: .color(.white))
                c.stroke(Path(roundedRect: CGRect(x: -3.4, y: -13.5, width: 6.8, height: 8.5), cornerRadius: 3.4), with: .color(Theme.hex(0x7D867A)), lineWidth: 0.7)
            }
            switch mode {
            case .solo: one(0)
            case .duo: one(0); one(180); ctx.fill(Path(ellipseIn: CGRect(x: -2.6, y: -2.6, width: 5.2, height: 5.2)), with: .color(Theme.hex(0x5F685D)))
            case .group: ctx.fill(Path(ellipseIn: CGRect(x: -5, y: -5, width: 10, height: 10)), with: .color(Theme.hex(0xC9CFC5)))
            }
            for seat in PolarModel.seats(mode) {
                let a = seat * .pi / 180
                StageView.person(ctx, at: CGPoint(x: sin(a) * 18, y: -cos(a) * 18), scale: 0.42,
                                 on: PolarModel.picked(seatDeg: seat, aimDeg: 0, mode: mode, focus: focus))
            }
        }
        .accessibilityHidden(true)
    }
}
