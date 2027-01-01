import Foundation
import CoreGraphics

struct OwlLunaRGBA: Sendable, Hashable {
    var r, g, b, a: CGFloat

    init(hex: UInt32, alpha: CGFloat = 1) {
        r = CGFloat((hex >> 16) & 0xFF) / 255
        g = CGFloat((hex >> 8) & 0xFF) / 255
        b = CGFloat(hex & 0xFF) / 255
        a = alpha
    }

    init(white: CGFloat, alpha: CGFloat = 1) {
        r = white; g = white; b = white; a = alpha
    }

    var cgColor: CGColor { CGColor(srgbRed: r, green: g, blue: b, alpha: a) }
}

enum OwlLunaTheme: String, CaseIterable, Sendable {
    case mustard, cobalt, tomato, moss, oxblood, print
}

enum OwlLunaAppearance: String, CaseIterable, Sendable {
    case light, dark, tinted
}

/// Every colour of the logo. The tinted icon has no ground: it sits on the system's own backdrop.
struct OwlLunaPalette: Sendable {
    var ground: OwlLunaRGBA?
    /// Riso halftone dots over the ground, for the Print icon.
    var dots: OwlLunaRGBA?
    var mark: OwlLunaRGBA

    static func icon(_ theme: OwlLunaTheme, _ appearance: OwlLunaAppearance) -> OwlLunaPalette {
        func pair(_ ground: UInt32, _ mark: UInt32, night: UInt32, _ nightMark: UInt32) -> OwlLunaPalette {
            appearance == .light ? OwlLunaPalette(ground: OwlLunaRGBA(hex: ground), mark: OwlLunaRGBA(hex: mark))
                : OwlLunaPalette(ground: OwlLunaRGBA(hex: night), mark: OwlLunaRGBA(hex: nightMark))
        }
        // The system tints by brightness, so every tinted icon is the same pale mark.
        if appearance == .tinted { return OwlLunaPalette(ground: nil, mark: OwlLunaRGBA(hex: 0xF4F4F6)) }
        var palette = switch theme {
        case .mustard: pair(0xF2B824, 0x101B45, night: 0x101B45, 0xF2B824)
        case .cobalt: pair(0x2747B8, 0xF7F1E3, night: 0x131C3D, 0x8FA6F5)
        case .tomato: pair(0xC9452F, 0xFFF1DC, night: 0x35130D, 0xF2826C)
        case .moss: pair(0x24503A, 0xF4DE3C, night: 0x10241A, 0x86C9A3)
        case .oxblood: pair(0x6E2A2A, 0xF4C69E, night: 0x2A1010, 0xE59A8C)
        case .print: pair(0xF7F4EC, 0xFF48B0, night: 0x17171B, 0xFF48B0)
        }
        if theme == .print, appearance == .light { palette.dots = OwlLunaRGBA(hex: 0x0078BF, alpha: 0.55) }
        return palette
    }

    /// The in-app mark at night: the primary icon's dark look.
    static var night: OwlLunaPalette { icon(.mustard, .dark) }
}

/// The Divit logo: a handwritten d in one stroke. Drawn in a 200-unit square with y down.
enum OwlLunaArt {
    private static let canvas: CGFloat = 200
    static let markWidth: CGFloat = 20

    /// Draws the logo, back to front, into a bitmap of `size` points with (0, 0) at the bottom left.
    static func draw(in ctx: CGContext, size: CGFloat, palette: OwlLunaPalette) {
        ctx.saveGState()
        ctx.translateBy(x: 0, y: size)
        ctx.scaleBy(x: size / canvas, y: -size / canvas)
        if let ground = palette.ground {
            ctx.setFillColor(ground.cgColor)
            ctx.fill(CGRect(x: 0, y: 0, width: canvas, height: canvas))
        }
        if let dots = palette.dots { drawDots(ctx, dots) }
        ctx.addPath(mark)
        ctx.setStrokeColor(palette.mark.cgColor)
        ctx.setLineWidth(markWidth)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        ctx.strokePath()
        ctx.restoreGState()
    }

    /// The pen's way along the d: round the bowl, up the stem, back down it and off to the right.
    static var mark: CGPath {
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 121, y: 98))
        for (first, second, end) in [
            ((107, 72), (45, 80), (43, 128)),
            ((42, 170), (99, 168), (117, 120)),
            ((125, 98), (131, 64), (133, 36)),
            ((127, 76), (119, 114), (119, 140)),
            ((119, 164), (141, 166), (157, 146)),
        ] as [((CGFloat, CGFloat), (CGFloat, CGFloat), (CGFloat, CGFloat))] {
            path.addCurve(to: CGPoint(x: end.0, y: end.1), control1: CGPoint(x: first.0, y: first.1), control2: CGPoint(x: second.0, y: second.1))
        }
        return path
    }

    /// A halftone that deepens towards the foot.
    private static func drawDots(_ ctx: CGContext, _ colour: OwlLunaRGBA) {
        ctx.setFillColor(colour.cgColor)
        let cell: CGFloat = 6
        for y in stride(from: cell / 2, to: canvas, by: cell) {
            for x in stride(from: cell / 2, to: canvas, by: cell) {
                let depth = ((x - 100) * -0.34 + (y - 100) * 0.94) / 176 + 0.25
                let radius = cell * 0.34 * max(0, min(1, depth))
                guard radius > cell * 0.06 else { continue }
                ctx.fillEllipse(in: CGRect(x: x - radius, y: y - radius, width: radius * 2, height: radius * 2))
            }
        }
    }
}
