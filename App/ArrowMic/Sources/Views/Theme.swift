import SwiftUI
import UIKit

/// Colour tokens (shared with the Locus apps), light / dark.
enum Theme {
    static let paper = adaptive(0xFCFDFA, 0x202B25)
    static let panel = adaptive(0xFFFFFF, 0x2B382F)
    static let sunk = adaptive(0xEDF2E9, 0x19231D)
    static let ink = adaptive(0x26352D, 0xE6ECDF)
    static let ink2 = adaptive(0x516258, 0xBBC8B4)
    static let muted = adaptive(0x687565, 0xA9B7A0)
    static let rule = adaptive(0xE4E9DF, 0x39483C)
    static let green = adaptive(0x35AE6D, 0x43C681)
    static let accent = adaptive(0x237148, 0x7AD7A6)
    static let tint = adaptive(0xDDF1E6, 0x243E30)
    static let rec = single(0xBF7962)
    static let amber = single(0xD9B54A)
    static let body1 = adaptive(0xE3EADC, 0x34433A)
    static let body2 = adaptive(0xCFDAC7, 0x26332B)
    static let edge = adaptive(0xBFCBB6, 0x45574A)
    static let off = adaptive(0xD3DBCC, 0x3A493F)

    static func display(_ size: CGFloat, medium: Bool = true) -> Font {
        let name = medium ? "Jost-Medium" : "Jost-Regular"
        return UIFont(name: name, size: size) != nil ? .custom(name, size: size) : .system(size: size, weight: medium ? .medium : .regular)
    }

    static func hex(_ v: UInt32) -> Color {
        Color(red: Double((v >> 16) & 0xFF) / 255, green: Double((v >> 8) & 0xFF) / 255, blue: Double(v & 0xFF) / 255)
    }
    static func single(_ v: UInt32) -> Color { hex(v) }
    static func adaptive(_ light: UInt32, _ dark: UInt32) -> Color {
        Color(UIColor { t in
            let v = t.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255, blue: CGFloat(v & 0xFF) / 255, alpha: 1)
        })
    }
}
