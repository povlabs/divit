import SwiftUI

/// The mark tile: a pencil comes in and writes the logo's d on a ruled line, in one stroke, then lifts off the tile.
enum BentoMarkTile {
    static func draw(_ context: GraphicsContext, size: CGSize, scene: BentoScene) {
        let time = scene.time, palette = scene.palette
        let fit = CGAffineTransform.fitting(CGSize(width: 200, height: 200), in: CGRect(origin: .zero, size: size))

        let across = CGAffineTransform(translationX: 0, y: fit.ty).scaledBy(x: size.width * lineGrows.progress(time), y: fit.a)
        context.moved(by: across).paint(line, fill: palette.markLine)

        let art = context.moved(by: fit)
        let written = writes.progress(time)
        let drawn = written >= 1 ? mark : mark.trimmedPath(from: 0, to: written)
        if written > 0 { art.paint(drawn, stroke: palette.mark, width: OwlLunaArt.markWidth) }

        let away = 1 - arrives.progress(time) + leaves.progress(time)
        if time > arrives.delay, away < 1 {
            let tip = written > 0 ? drawn.currentPoint ?? start : start
            drawPencil(art.moved(by: CGAffineTransform(translationX: tip.x + travel.dx * away, y: tip.y + travel.dy * away).rotated(by: lean)),
                       palette: palette)
        }

        let inset = scene.labelSize * 1.45
        context.label(BentoWords.notebook, corner: CGPoint(x: inset, y: inset), shown: labelRises.progress(time), scene: scene)
    }

    private static func drawPencil(_ pencil: GraphicsContext, palette: SplashPalette) {
        pencil.paint(barrel, fill: palette.tomato)
        pencil.paint(shade, fill: palette.pencilShade)
        pencil.paint(wood, fill: palette.pencilWood)
        pencil.paint(lead, fill: palette.ink)
        pencil.paint(casing, stroke: palette.ink, width: 2.5)
    }

    private static let lineGrows = SplashBeat(delay: 330, duration: 600)
    private static let labelRises = SplashBeat(delay: 500, duration: 450)
    private static let arrives = SplashBeat(delay: 420, duration: 300)
    private static let writes = SplashBeat(delay: 660, duration: 780, curve: .easeInOut)
    private static let leaves = SplashBeat(delay: 1440, duration: 250, curve: .easeIn)

    /// The logo's own stroke, in its 200-unit square.
    private static let mark = Path(OwlLunaArt.mark)
    private static let start = CGPoint(x: 121, y: 98)
    /// One unit of the line's length, under the letter's foot; it is stretched across the tile.
    private static let line = Path(CGRect(x: 0, y: 172, width: 1, height: 3))

    /// Where the pencil comes from and goes to, from its point on the paper: up and to the right, clear of the tile.
    private static let travel = CGVector(dx: 190, dy: -190)
    private static let lean = -48 * Double.pi / 180
    /// The pencil lies along x with its point at zero.
    private static let barrel = Path(CGRect(x: 20, y: -8, width: 76, height: 16))
    private static let shade = Path(CGRect(x: 20, y: 2, width: 76, height: 6))
    private static let wood = Path(svg: "M0,0 L20,-8 V8 Z")
    private static let lead = Path(svg: "M0,0 L8,-3.2 V3.2 Z")
    private static let casing = Path(svg: "M0,0 L20,-8 H96 V8 H20 Z")
}
