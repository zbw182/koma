// Koma's look, taken from the app icon: washi paper, sumi ink and the 「」 corner brackets of a viewfinder.
// Paper for the grid and the panel, ink for type and marks. The loupe shows the photo as a print on paper,
// or on ink (View > Dark Loupe) for judging exposure without a bright surround.
import AppKit
import SwiftUI

enum Theme {
    // paper
    static let washi = NSColor(srgbRed: 0.957, green: 0.945, blue: 0.918, alpha: 1)      // #F4F1EA
    static let washiDeep = NSColor(srgbRed: 0.925, green: 0.910, blue: 0.878, alpha: 1)  // #ECE8E0 panel
    static let card = NSColor(srgbRed: 0.984, green: 0.979, blue: 0.962, alpha: 1)       // #FBFAF5 cell
    static let selectedCard = NSColor(srgbRed: 0.894, green: 0.878, blue: 0.843, alpha: 1)
    static let hairline = NSColor(srgbRed: 0.835, green: 0.816, blue: 0.776, alpha: 1)   // #D5D0C6
    // ink
    static let sumi = NSColor(srgbRed: 0.078, green: 0.078, blue: 0.086, alpha: 1)       // #141416
    static let sumiSoft = NSColor(srgbRed: 0.42, green: 0.40, blue: 0.37, alpha: 1)      // #6B665E
    static let inkMat = NSColor(srgbRed: 0.075, green: 0.073, blue: 0.070, alpha: 1)     // dark loupe

    // SwiftUI
    static let washiC = Color(nsColor: washi)
    static let washiDeepC = Color(nsColor: washiDeep)
    static let cardC = Color(nsColor: card)
    static let hairlineC = Color(nsColor: hairline)
    static let sumiC = Color(nsColor: sumi)
    static let sumiSoftC = Color(nsColor: sumiSoft)

    /// The icon's 「 (top-left) and 」 (bottom-right) brackets inside `r`, in a flipped (y-down) context.
    static func drawBrackets(_ ctx: CGContext, in r: CGRect, arm: CGFloat, thickness: CGFloat, color: NSColor) {
        ctx.saveGState()
        ctx.setFillColor(color.cgColor)
        ctx.fill(CGRect(x: r.minX, y: r.minY, width: arm, height: thickness))
        ctx.fill(CGRect(x: r.minX, y: r.minY, width: thickness, height: arm))
        ctx.fill(CGRect(x: r.maxX - arm, y: r.maxY - thickness, width: arm, height: thickness))
        ctx.fill(CGRect(x: r.maxX - thickness, y: r.maxY - arm, width: thickness, height: arm))
        ctx.restoreGState()
    }

    /// The same brackets as a path, for a CAShapeLayer (any coordinate system: corners are min/max).
    static func bracketPath(in r: CGRect, arm: CGFloat, thickness t: CGFloat, flipped: Bool) -> CGPath {
        let p = CGMutablePath()
        let top = flipped ? r.minY : r.maxY - t, armTop = flipped ? r.minY : r.maxY - arm
        let bottom = flipped ? r.maxY - t : r.minY, armBottom = flipped ? r.maxY - arm : r.minY
        p.addRect(CGRect(x: r.minX, y: top, width: arm, height: t))
        p.addRect(CGRect(x: r.minX, y: armTop, width: t, height: arm))
        p.addRect(CGRect(x: r.maxX - arm, y: bottom, width: arm, height: t))
        p.addRect(CGRect(x: r.maxX - t, y: armBottom, width: t, height: arm))
        return p
    }
}

/// Section titles open with the icon's 「, in ink, followed by a hairline.
struct SectionTitle: View {
    let text: String

    var body: some View {
        HStack(alignment: .center, spacing: 5) {
            Text("「").font(.system(size: 13, weight: .heavy)).offset(y: -2)
            Text(text.uppercased())
                .font(.system(size: 11, weight: .bold))
                .tracking(1.2)
            Rectangle().fill(Theme.hairlineC).frame(height: 1).padding(.leading, 4)
        }
        .foregroundStyle(Theme.sumiC)
    }
}

/// Primary action: a solid sumi block with paper-white type, like a hanko stamp.
struct InkButtonStyle: ButtonStyle {
    var prominent = true
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: .semibold))
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .foregroundStyle(prominent ? Theme.washiC : Theme.sumiC)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(prominent ? Theme.sumiC.opacity(configuration.isPressed ? 0.75 : 1) : Theme.cardC)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .stroke(Theme.sumiC.opacity(prominent ? 0 : 0.55), lineWidth: 1)
            )
            .opacity(enabled ? 1 : 0.35)
            .contentShape(Rectangle())
    }
}
