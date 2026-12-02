import SwiftUI

/// The white broadcast mic, drawn pointing up (−y) from the origin, in design units
/// (the HTML `gun()`): head 58×86 at y −124…−38, collar, body, plug.
enum MicArt {
    static func broadcast(_ ctx: GraphicsContext) {
        let ctx = ctx
        let cyl = Gradient(stops: [
            .init(color: Theme.hex(0xA9B0A5), location: 0), .init(color: Theme.hex(0xE3E7E0), location: 0.22),
            .init(color: .white, location: 0.4), .init(color: Theme.hex(0xEEF1EC), location: 0.55),
            .init(color: Theme.hex(0xCDD3C9), location: 0.8), .init(color: Theme.hex(0x9AA197), location: 1)])
        let chrome = Gradient(stops: [
            .init(color: Theme.hex(0x565C55), location: 0), .init(color: Theme.hex(0xF4F6F2), location: 0.25),
            .init(color: Theme.hex(0x9AA197), location: 0.5), .init(color: Theme.hex(0xE6E9E3), location: 0.75),
            .init(color: Theme.hex(0x4A5049), location: 1)])
        let bodyG = Gradient(stops: [
            .init(color: Theme.hex(0xB9C0B5), location: 0), .init(color: .white, location: 0.33),
            .init(color: Theme.hex(0xEEF1EC), location: 0.5), .init(color: Theme.hex(0xA7AEA3), location: 1)])
        func lin(_ g: Gradient, _ x0: CGFloat, _ x1: CGFloat) -> GraphicsContext.Shading {
            .linearGradient(g, startPoint: CGPoint(x: x0, y: 0), endPoint: CGPoint(x: x1, y: 0))
        }
        // Shadow
        var sh = ctx
        sh.addFilter(.blur(radius: 5))
        sh.fill(Path(roundedRect: CGRect(x: -24, y: -117, width: 60, height: 156), cornerRadius: 30), with: .color(Theme.hex(0x0C1A12).opacity(0.24)))
        // Body + plug
        ctx.fill(Path(roundedRect: CGRect(x: -15, y: -36, width: 30, height: 62), cornerRadius: 9), with: lin(bodyG, -15, 15))
        ctx.fill(Path(CGRect(x: -15, y: -8, width: 30, height: 1.4)), with: .color(Theme.hex(0x7D867A).opacity(0.6)))
        ctx.fill(Path(roundedRect: CGRect(x: -9, y: 24, width: 18, height: 9), cornerRadius: 2), with: lin(chrome, -9, 9))
        // Head: cylinder shading + perforation + streak + cap shade + rim
        let head = Path(roundedRect: CGRect(x: -29, y: -124, width: 58, height: 86), cornerRadius: 27)
        ctx.fill(head, with: lin(cyl, -29, 29))
        var holes = Path()
        var row = 0
        var y: CGFloat = -122
        while y < -40 {
            var x: CGFloat = -28 + (row % 2 == 0 ? 0 : 1.3)
            while x < 28 { holes.addEllipse(in: CGRect(x: x, y: y, width: 1.2, height: 1.2)); x += 2.6 }
            y += 1.125; row += 1
        }
        var clip = ctx
        clip.clip(to: head)
        clip.fill(holes, with: .color(Theme.hex(0x3E4640).opacity(0.45)))
        clip.fill(Path(CGRect(x: -6, y: -124, width: 4, height: 86)), with: .color(.white.opacity(0.45)))
        clip.fill(Path(CGRect(x: -29, y: -124, width: 58, height: 22)),
                  with: .linearGradient(Gradient(colors: [Theme.hex(0x26352D).opacity(0.22), .clear]),
                                        startPoint: CGPoint(x: 0, y: -124), endPoint: CGPoint(x: 0, y: -102)))
        ctx.stroke(head, with: .color(Theme.hex(0x9AA197)), lineWidth: 1.4)
        // Collar rings + light
        ctx.fill(Path(roundedRect: CGRect(x: -30, y: -50, width: 60, height: 5), cornerRadius: 2), with: lin(chrome, -30, 30))
        ctx.fill(Path(roundedRect: CGRect(x: -19, y: -43, width: 38, height: 8), cornerRadius: 3), with: lin(chrome, -19, 19))
        ctx.fill(Path(ellipseIn: CGRect(x: -7, y: -46, width: 14, height: 14)),
                 with: .radialGradient(Gradient(colors: [Theme.hex(0xE9FFF2), Theme.hex(0x43C681).opacity(0.9), .clear]),
                                       center: CGPoint(x: 0, y: -39), startRadius: 0, endRadius: 7))
    }
}

extension MicArt {
    /// The flat round mic used in Group mode, centred on the origin, radius 50 design units.
    static func round(_ ctx: GraphicsContext) {
        var c = ctx
        let r: CGFloat = 50
        var sh = c
        sh.addFilter(.blur(radius: 8))
        sh.fill(Path(ellipseIn: CGRect(x: -r + 4, y: -r + 10, width: 2 * r, height: 2 * r)), with: .color(Theme.hex(0x14201A).opacity(0.35)))
        // Bezel
        c.fill(Path(ellipseIn: CGRect(x: -r, y: -r, width: 2 * r, height: 2 * r)),
               with: .conicGradient(Gradient(colors: [Theme.hex(0xFBFCFA), Theme.hex(0xA9B0A4), Theme.hex(0xEEF1EC), Theme.hex(0x878F84),
                                                      Theme.hex(0xF5F7F3), Theme.hex(0xAEB5A9), Theme.hex(0xFBFCFA)]), center: .zero, angle: .degrees(210)))
        // Dome
        let dr = r * 0.84
        let dome = Path(ellipseIn: CGRect(x: -dr, y: -dr, width: 2 * dr, height: 2 * dr))
        c.fill(dome, with: .radialGradient(Gradient(colors: [Theme.hex(0xEEF1EB), Theme.hex(0x9AA496), Theme.hex(0x5F695F)]),
                                           center: CGPoint(x: -dr * 0.16, y: -dr * 0.24), startRadius: 0, endRadius: dr * 1.2))
        var m = c
        m.clip(to: dome)
        var mesh = Path()
        var t = -2 * dr
        while t < 2 * dr {
            mesh.move(to: CGPoint(x: t - dr, y: -dr)); mesh.addLine(to: CGPoint(x: t + dr, y: dr))
            mesh.move(to: CGPoint(x: t + dr, y: -dr)); mesh.addLine(to: CGPoint(x: t - dr, y: dr))
            t += 3.6
        }
        m.stroke(mesh, with: .color(Theme.hex(0x19231C).opacity(0.45)), lineWidth: 0.9)
        m.fill(dome, with: .radialGradient(Gradient(colors: [.white.opacity(0.9), .white.opacity(0.3), .clear]),
                                           center: CGPoint(x: -dr * 0.34, y: -dr * 0.46), startRadius: 0, endRadius: dr * 0.75))
        m.fill(dome, with: .radialGradient(Gradient(colors: [.clear, .clear, Theme.hex(0x0C140F).opacity(0.55)]),
                                           center: .zero, startRadius: 0, endRadius: dr))
    }
}
