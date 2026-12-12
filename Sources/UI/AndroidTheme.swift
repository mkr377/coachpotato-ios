import SwiftUI
import UIKit

// MARK: - Exact Android Light / Dark Color Palette (NativeShell.java)

func adaptiveColor(light: UInt32, dark: UInt32, lightAlpha: CGFloat = 1.0, darkAlpha: CGFloat = 1.0) -> Color {
    Color(uiColor: UIColor { trait in
        let hex = trait.userInterfaceStyle == .dark ? dark : light
        let alpha = trait.userInterfaceStyle == .dark ? darkAlpha : lightAlpha
        return UIColor(
            red: CGFloat((hex >> 16) & 0xFF) / 255.0,
            green: CGFloat((hex >> 8) & 0xFF) / 255.0,
            blue: CGFloat(hex & 0xFF) / 255.0,
            alpha: alpha
        )
    })
}

func resolveCanvasColor(_ color: Color, for scheme: ColorScheme) -> Color {
    let traits = UITraitCollection(userInterfaceStyle: scheme == .dark ? .dark : .light)
    return Color(uiColor: UIColor(color).resolvedColor(with: traits))
}

let appBgColor = adaptiveColor(light: 0xFFFFFF, dark: 0x10171F)
let surfaceBgColor = adaptiveColor(light: 0xFFFFFF, dark: 0x1A232D)
let inkColor = adaptiveColor(light: 0x1A1D22, dark: 0xE6EEF5)
let secondaryColor = adaptiveColor(light: 0x5C6570, dark: 0x8EA4B5)
let bodyTextColor = adaptiveColor(light: 0x444B54, dark: 0xC8D6E2)
let navBgColor = adaptiveColor(light: 0xFAFBFC, dark: 0x141D26)
let navActivePillColor = adaptiveColor(light: 0xE0F4FB, dark: 0x164A66)
let selectedBgColor = adaptiveColor(light: 0xDDF2FC, dark: 0x164A66)
let episodeActiveBgColor = adaptiveColor(light: 0xDDF2FC, dark: 0x0F5E82)
let episodeActiveBorderColor = adaptiveColor(light: 0x00739B, dark: 0x38BDF8)
let episodeActiveTextColor = adaptiveColor(light: 0x00739B, dark: 0xFFFFFF)
let episodeInactiveTextColor = adaptiveColor(light: 0x00739B, dark: 0xB8C9D8)
let cardSurfaceColor = adaptiveColor(light: 0xF4F7FA, dark: 0x1A232D)
let posterPlaceholderColor = adaptiveColor(light: 0xEDF0F4, dark: 0x1B2632)
let pillInactiveColor = adaptiveColor(light: 0xF3F5F6, dark: 0x222E3B)
let pillActiveColor = adaptiveColor(light: 0xE7F5FC, dark: 0x1D3546)
let chipBgColor = adaptiveColor(light: 0xF2F5F8, dark: 0x222E3B)
let borderStrokeColor = adaptiveColor(light: 0xE4E8EC, dark: 0x263443)
let pressedNeutralColor = adaptiveColor(light: 0x000000, dark: 0xFFFFFF, lightAlpha: 0.078, darkAlpha: 0.10)
let navPressedColor = adaptiveColor(light: 0xF2F3F5, dark: 0x243342)
let footerBgColor = adaptiveColor(light: 0xFFFFFF, dark: 0x10171F, lightAlpha: 0.96, darkAlpha: 0.96)
let directScrimColor = adaptiveColor(light: 0xF5FAFE, dark: 0x0A1017, lightAlpha: 0.42, darkAlpha: 0.56)
let directCardBgColor = adaptiveColor(light: 0xFFFFFF, dark: 0x1A232D, lightAlpha: 0.98, darkAlpha: 0.96)
let directCardBorderColor = adaptiveColor(light: 0xDAE6EF, dark: 0x263443)
let errorRedColor = adaptiveColor(light: 0xB42318, dark: 0xF97066)
let seekCyanColor = Color(red: 0.0, green: 180.0 / 255.0, blue: 230.0 / 255.0) // #00B4E6

// MARK: - Exact Android neutral_press Button Style

struct NeutralPressButtonStyle: ButtonStyle {
    var cornerRadius: CGFloat = 8
    var normalColor: Color = .clear
    var pressedColor: Color = pressedNeutralColor

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                RoundedRectangle(cornerRadius: cornerRadius)
                    .fill(configuration.isPressed ? pressedColor : normalColor)
            )
    }
}

/// Exact Android `NativeShell.button(label, listener)` — 14pt BLUE text, transparent normal, #14000000 rounded press
struct AndroidTextButton: View {
    let title: String
    var fontSize: CGFloat = 14
    var fontWeight: Font.Weight = .regular
    var color: Color = brandBlue
    var alignment: Alignment = .center
    var height: CGFloat = 48
    var horizontalPadding: CGFloat = 8
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: fontSize, weight: fontWeight))
                .foregroundStyle(color)
                .lineLimit(1)
                .padding(.horizontal, horizontalPadding)
                .frame(maxWidth: alignment == .center ? nil : .infinity, alignment: alignment)
                .frame(height: height)
                .contentShape(Rectangle())
        }
        .buttonStyle(NeutralPressButtonStyle(cornerRadius: 8))
    }
}

// MARK: - Exact SVG Vector Path Parser (renders Android res/drawable/*.xml pathData 1:1)

enum SVGPathBuilder {
    static func build(_ d: String, in rect: CGRect, viewport: CGSize) -> Path {
        var path = Path()
        let sx = rect.width / max(1, viewport.width)
        let sy = rect.height / max(1, viewport.height)
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x * sx, y: rect.minY + y * sy)
        }

        let tokens = tokenize(d)
        var i = 0
        var cur = CGPoint.zero
        var start = CGPoint.zero
        var cmd: Character = " "

        func nextNum() -> CGFloat? {
            guard i < tokens.count, let v = Double(tokens[i]) else { return nil }
            i += 1
            return CGFloat(v)
        }

        while i < tokens.count {
            let t = tokens[i]
            if t.count == 1, let c = t.first, c.isLetter {
                cmd = c
                i += 1
                if cmd == "Z" || cmd == "z" {
                    path.closeSubpath()
                    cur = start
                    continue
                }
            }
            switch cmd {
            case "M":
                guard let x = nextNum(), let y = nextNum() else { break }
                cur = CGPoint(x: x, y: y)
                start = cur
                path.move(to: pt(cur.x, cur.y))
                cmd = "L"
            case "L":
                guard let x = nextNum(), let y = nextNum() else { break }
                cur = CGPoint(x: x, y: y)
                path.addLine(to: pt(cur.x, cur.y))
            case "H":
                guard let x = nextNum() else { break }
                cur.x = x
                path.addLine(to: pt(cur.x, cur.y))
            case "V":
                guard let y = nextNum() else { break }
                cur.y = y
                path.addLine(to: pt(cur.x, cur.y))
            case "A":
                guard let rx = nextNum(),
                      let ry = nextNum(),
                      let xAxisRot = nextNum(),
                      let largeArcFlag = nextNum(),
                      let sweepFlag = nextNum(),
                      let x = nextNum(),
                      let y = nextNum() else { break }
                addSVGArc(
                    to: &path,
                    from: cur,
                    end: CGPoint(x: x, y: y),
                    rx: rx,
                    ry: ry,
                    phiDeg: xAxisRot,
                    largeArc: largeArcFlag != 0,
                    sweep: sweepFlag != 0,
                    map: pt
                )
                cur = CGPoint(x: x, y: y)
            default:
                i += 1
            }
        }
        return path
    }

    private static func tokenize(_ d: String) -> [String] {
        let pattern = #"([A-Za-z])|([-+]?(?:\d+\.?\d*|\.\d+)(?:[eE][-+]?\d+)?)"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let ns = d as NSString
        return regex.matches(in: d, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range) }
    }

    // Standard W3C SVG elliptical arc to cubic Bezier segments
    private static func addSVGArc(
        to path: inout Path,
        from p1: CGPoint,
        end p2: CGPoint,
        rx rawRx: CGFloat,
        ry rawRy: CGFloat,
        phiDeg: CGFloat,
        largeArc: Bool,
        sweep: Bool,
        map: (CGFloat, CGFloat) -> CGPoint
    ) {
        if p1 == p2 { return }
        var rx = abs(rawRx), ry = abs(rawRy)
        if rx == 0 || ry == 0 {
            path.addLine(to: map(p2.x, p2.y))
            return
        }
        let phi = phiDeg * .pi / 180.0
        let cosPhi = cos(phi), sinPhi = sin(phi)
        let dx2 = (p1.x - p2.x) / 2.0, dy2 = (p1.y - p2.y) / 2.0
        let x1p = cosPhi * dx2 + sinPhi * dy2
        let y1p = -sinPhi * dx2 + cosPhi * dy2

        var rxSq = rx * rx, rySq = ry * ry
        let x1pSq = x1p * x1p, y1pSq = y1p * y1p
        let radicandCheck = x1pSq / rxSq + y1pSq / rySq
        if radicandCheck > 1 {
            let scale = sqrt(radicandCheck)
            rx *= scale; ry *= scale
            rxSq = rx * rx; rySq = ry * ry
        }
        let sign: CGFloat = (largeArc == sweep) ? -1.0 : 1.0
        let num = max(0, rxSq * rySq - rxSq * y1pSq - rySq * x1pSq)
        let den = max(1e-9, rxSq * y1pSq + rySq * x1pSq)
        let coef = sign * sqrt(num / den)
        let cxp = coef * (rx * y1p / ry)
        let cyp = coef * (-ry * x1p / rx)

        let cx = cosPhi * cxp - sinPhi * cyp + (p1.x + p2.x) / 2.0
        let cy = sinPhi * cxp + cosPhi * cyp + (p1.y + p2.y) / 2.0

        func angle(_ ux: CGFloat, _ uy: CGFloat, _ vx: CGFloat, _ vy: CGFloat) -> CGFloat {
            let dot = ux * vx + uy * vy
            let len = max(1e-9, sqrt(ux * ux + uy * uy) * sqrt(vx * vx + vy * vy))
            let a = acos(max(-1, min(1, dot / len)))
            return (ux * vy - uy * vx < 0) ? -a : a
        }

        let ux = (x1p - cxp) / rx, uy = (y1p - cyp) / ry
        let vx = (-x1p - cxp) / rx, vy = (-y1p - cyp) / ry
        let theta1 = angle(1, 0, ux, uy)
        var dTheta = angle(ux, uy, vx, vy)
        if !sweep && dTheta > 0 { dTheta -= 2 * .pi }
        else if sweep && dTheta < 0 { dTheta += 2 * .pi }

        let segs = max(1, Int(ceil(abs(dTheta) / (.pi / 2.0))))
        let delta = dTheta / CGFloat(segs)
        let alpha = (4.0 / 3.0) * tan(delta / 4.0)

        var t = theta1
        for _ in 0..<segs {
            let t2 = t + delta
            let c1 = cos(t), s1 = sin(t)
            let c2 = cos(t2), s2 = sin(t2)

            let q1 = CGPoint(x: c1 - alpha * s1, y: s1 + alpha * c1)
            let q2 = CGPoint(x: c2 + alpha * s2, y: s2 - alpha * c2)
            let ep = CGPoint(x: c2, y: s2)

            func transform(_ p: CGPoint) -> CGPoint {
                let x = cosPhi * (rx * p.x) - sinPhi * (ry * p.y) + cx
                let y = sinPhi * (rx * p.x) + cosPhi * (ry * p.y) + cy
                return map(x, y)
            }

            path.addCurve(to: transform(ep), control1: transform(q1), control2: transform(q2))
            t = t2
        }
    }
}

struct AndroidVectorIcon: View {
    @Environment(\.colorScheme) private var colorScheme
    let pathData: String
    let viewport: CGFloat
    var strokeWidth: CGFloat = 1.8
    var color: Color = brandBlue
    var size: CGFloat = 22

    var body: some View {
        let resolved = resolveCanvasColor(color, for: colorScheme)
        Canvas { ctx, sz in
            let rect = CGRect(origin: .zero, size: sz)
            let p = SVGPathBuilder.build(pathData, in: rect, viewport: CGSize(width: viewport, height: viewport))
            let scale = sz.width / viewport
            ctx.stroke(
                p,
                with: .color(resolved),
                style: StrokeStyle(lineWidth: strokeWidth * scale, lineCap: .round, lineJoin: .round)
            )
        }
        .frame(width: size, height: size)
    }
}

private struct AdaptiveCanvasIcon: View {
    @Environment(\.colorScheme) private var colorScheme
    let width: CGFloat
    let height: CGFloat
    let draw: (inout GraphicsContext, CGSize, ColorScheme) -> Void

    var body: some View {
        let scheme = colorScheme
        Canvas { ctx, sz in
            draw(&ctx, sz, scheme)
        }
        .frame(width: width, height: height)
    }
}

// MARK: - 1:1 Android Drawable Icons

enum AndroidIcons {
    // res/drawable/ic_history.xml (viewport 24x24, stroke 1.8)
    static func history(size: CGFloat = 22, color: Color = brandBlue) -> some View {
        AndroidVectorIcon(
            pathData: "M4,8 A9,9 0,1 1,3,14 M3,4 L3,9 L8,9 M12,7 L12,12 L16,14",
            viewport: 24,
            strokeWidth: 1.8,
            color: color,
            size: size
        )
    }

    // res/drawable/ic_download.xml (viewport 24x24, stroke 1.8)
    static func download(size: CGFloat = 22, color: Color = brandBlue) -> some View {
        AndroidVectorIcon(
            pathData: "M12,3.6 L12,15.6 M7.2,11.4 L12,16.2 L16.8,11.4 M4.2,19.8 L19.8,19.8",
            viewport: 24,
            strokeWidth: 1.8,
            color: color,
            size: size
        )
    }

    // res/drawable/ic_media_sources.xml (viewport 20x20, stroke 1.55)
    static func mediaSources(size: CGFloat = 22, color: Color = brandBlue) -> some View {
        AndroidVectorIcon(
            pathData: "M3,4 H17 V8 H3 Z M3,12 H17 V16 H3 Z M5.5,6 H6 M5.5,14 H6",
            viewport: 20,
            strokeWidth: 1.55,
            color: color,
            size: size
        )
    }

    // res/drawable/ic_cloud_sync.xml (viewport 20x20, stroke 1.65)
    static func cloudSync(size: CGFloat = 22, color: Color = brandBlue) -> some View {
        AndroidVectorIcon(
            pathData: "M5.7,15.5 H15.6 A3.1,3.1 0,0 0,15.7 9.3 A5.1,5.1 0,0 0,5.8 8.6 A3.45,3.45 0,0 0,5.7 15.5 Z",
            viewport: 20,
            strokeWidth: 1.65,
            color: color,
            size: size
        )
    }

    // res/drawable/ic_sync.xml (viewport 20x20, stroke 1.75)
    static func syncArrows(size: CGFloat = 18, color: Color = brandBlue) -> some View {
        AndroidVectorIcon(
            pathData: "M15.6,7.4 A6.2,6.2 0,0 0,5.3 5.8 M5.3,2.8 L5.3,5.8 L8.3,5.8 M4.4,12.6 A6.2,6.2 0,0 0,14.7 14.2 M14.7,17.2 L14.7,14.2 L11.7,14.2",
            viewport: 20,
            strokeWidth: 1.75,
            color: color,
            size: size
        )
    }

    // res/drawable/ic_check_circle_sync.xml (viewport 20x20, stroke 1.65)
    static func checkCircleSync(size: CGFloat = 15, color: Color = brandBlue) -> some View {
        AndroidVectorIcon(
            pathData: "M10,2.5 A7.5,7.5 0,1 1,9.999 2.5 Z M6.4,10.1 L8.9,12.6 L13.7,7.8",
            viewport: 20,
            strokeWidth: 1.65,
            color: color,
            size: size
        )
    }

    // res/drawable/ic_moon.xml (viewport 20x20, stroke 1.65 — matches Desktop & Android dark mode icon)
    static func moon(size: CGFloat = 22, color: Color = brandBlue) -> some View {
        AndroidVectorIcon(
            pathData: "M15.8,13.1 A6.5,6.5 0,0 1,6.9 4.2 A6.8,6.8 0,1 0,15.8 13.1 Z",
            viewport: 20,
            strokeWidth: 1.65,
            color: color,
            size: size
        )
    }

    // res/drawable/ic_sun.xml (viewport 20x20, stroke 1.65 — matches Desktop & Android light mode icon)
    static func sun(size: CGFloat = 22, color: Color = brandBlue) -> some View {
        AndroidVectorIcon(
            pathData: "M10,6.2 A3.8,3.8 0,1 1,9.99 6.2 Z M10,2.2 L10,3.8 M10,16.2 L10,17.8 M2.2,10 L3.8,10 M16.2,10 L17.8,10 M4.5,4.5 L5.7,5.7 M14.3,14.3 L15.5,15.5 M15.5,4.5 L14.3,5.7 M5.7,14.3 L4.5,15.5",
            viewport: 20,
            strokeWidth: 1.65,
            color: color,
            size: size
        )
    }

    // NativeShell.hotChevron(color, sizeDp)
    static func chevronDown(size: CGFloat = 16, color: Color = inkColor) -> some View {
        AdaptiveCanvasIcon(width: size, height: size) { ctx, sz, scheme in
            let cx = sz.width / 2, cy = sz.height / 2
            var p = Path()
            p.move(to: CGPoint(x: cx - 4, y: cy - 2))
            p.addLine(to: CGPoint(x: cx, y: cy + 2))
            p.addLine(to: CGPoint(x: cx + 4, y: cy - 2))
            ctx.stroke(p, with: .color(resolveCanvasColor(color, for: scheme)), style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round))
        }
    }

    // SourceRow custom chevron (open/closed)
    static func expandChevron(isOpen: Bool, color: Color = secondaryColor) -> some View {
        AdaptiveCanvasIcon(width: 24, height: 24) { ctx, sz, scheme in
            let cx = sz.width / 2, cy = sz.height / 2, s: CGFloat = 4.5
            var p = Path()
            if isOpen {
                p.move(to: CGPoint(x: cx - s, y: cy + s * 0.5))
                p.addLine(to: CGPoint(x: cx, y: cy - s * 0.5))
                p.addLine(to: CGPoint(x: cx + s, y: cy + s * 0.5))
            } else {
                p.move(to: CGPoint(x: cx - s, y: cy - s * 0.5))
                p.addLine(to: CGPoint(x: cx, y: cy + s * 0.5))
                p.addLine(to: CGPoint(x: cx + s, y: cy - s * 0.5))
            }
            ctx.stroke(p, with: .color(resolveCanvasColor(color, for: scheme)), style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round))
        }
    }

    // SourceRow solid blue circle + white triangle
    static func playCircle(size: CGFloat = 28) -> some View {
        AdaptiveCanvasIcon(width: size, height: size) { ctx, sz, scheme in
            let cx = sz.width / 2, cy = sz.height / 2, r = min(cx, cy)
            let circle = Path(ellipseIn: CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2))
            ctx.fill(circle, with: .color(resolveCanvasColor(brandBlue, for: scheme)))
            let t = r * 0.42
            var tri = Path()
            tri.move(to: CGPoint(x: cx - t * 0.65, y: cy - t))
            tri.addLine(to: CGPoint(x: cx + t * 0.95, y: cy))
            tri.addLine(to: CGPoint(x: cx - t * 0.65, y: cy + t))
            tri.closeSubpath()
            ctx.fill(tri, with: .color(.white))
        }
    }

    // MainActivity inlineAction: search magnifier or clear X
    static func searchInlineIcon(showClear: Bool, active: Bool) -> some View {
        AdaptiveCanvasIcon(width: 44, height: 48) { ctx, sz, scheme in
            let cx = sz.width / 2, cy = sz.height / 2
            let color = resolveCanvasColor(active ? inkColor : secondaryColor, for: scheme)
            let style = StrokeStyle(lineWidth: 1.8, lineCap: .round)
            if showClear {
                var p = Path()
                p.move(to: CGPoint(x: cx - 5, y: cy - 5))
                p.addLine(to: CGPoint(x: cx + 5, y: cy + 5))
                p.move(to: CGPoint(x: cx - 5, y: cy + 5))
                p.addLine(to: CGPoint(x: cx + 5, y: cy - 5))
                ctx.stroke(p, with: .color(color), style: style)
            } else {
                let circle = Path(ellipseIn: CGRect(x: cx - 2 - 6.5, y: cy - 2 - 6.5, width: 13, height: 13))
                ctx.stroke(circle, with: .color(color), style: style)
                var handle = Path()
                handle.move(to: CGPoint(x: cx + 3, y: cy + 3))
                handle.addLine(to: CGPoint(x: cx + 8, y: cy + 8))
                ctx.stroke(handle, with: .color(color), style: style)
            }
        }
    }

    // MainActivity vertical 3-dots "more" icon (history options)
    static func verticalMore(color: Color = inkColor) -> some View {
        AdaptiveCanvasIcon(width: 48, height: 48) { ctx, sz, scheme in
            let cx = sz.width / 2, cy = sz.height / 2
            let resolved = resolveCanvasColor(color, for: scheme)
            for dy: CGFloat in [-6, 0, 6] {
                let dot = Path(ellipseIn: CGRect(x: cx - 1.6, y: cy + dy - 1.6, width: 3.2, height: 3.2))
                ctx.fill(dot, with: .color(resolved))
            }
        }
    }

    // Favorites card top-right unfollow X
    static func unfollowX() -> some View {
        AdaptiveCanvasIcon(width: 24, height: 24) { ctx, sz, scheme in
            let cx = sz.width / 2, cy = sz.height / 2, r: CGFloat = 4.2
            var p = Path()
            p.move(to: CGPoint(x: cx - r, y: cy - r))
            p.addLine(to: CGPoint(x: cx + r, y: cy + r))
            p.move(to: CGPoint(x: cx + r, y: cy - r))
            p.addLine(to: CGPoint(x: cx - r, y: cy + r))
            ctx.stroke(p, with: .color(resolveCanvasColor(secondaryColor, for: scheme)), style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
        }
        .background(surfaceBgColor.opacity(0.92))
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    // PlayerButton exact Canvas icons (play, pause, close, bookmark, episodes, fullscreen)
    enum PlayerGlyph {
        case play, pause, close, bookmark(filled: Bool), episodes, fullscreen(exit: Bool)
    }

    static func playerGlyph(_ glyph: PlayerGlyph, color: Color = .white, scale: CGFloat = 0.8) -> some View {
        AdaptiveCanvasIcon(width: 48, height: 48) { ctx, sz, scheme in
            let cx = sz.width / 2, cy = sz.height / 2
            let resolved = resolveCanvasColor(color, for: scheme)
            func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: cx + x * scale, y: cy + y * scale) }
            let stroke = StrokeStyle(lineWidth: 2.0 * scale, lineCap: .round, lineJoin: .round)

            switch glyph {
            case .play:
                var p = Path()
                p.move(to: pt(-6, -10)); p.addLine(to: pt(10, 0)); p.addLine(to: pt(-6, 10)); p.closeSubpath()
                ctx.fill(p, with: .color(resolved))
            case .pause:
                let r1 = Path(roundedRect: CGRect(x: cx - 8 * scale, y: cy - 10 * scale, width: 5 * scale, height: 20 * scale), cornerRadius: 1 * scale)
                let r2 = Path(roundedRect: CGRect(x: cx + 3 * scale, y: cy - 10 * scale, width: 5 * scale, height: 20 * scale), cornerRadius: 1 * scale)
                ctx.fill(r1, with: .color(resolved))
                ctx.fill(r2, with: .color(resolved))
            case .close:
                var p = Path()
                p.move(to: pt(-7, -7)); p.addLine(to: pt(7, 7))
                p.move(to: pt(-7, 7)); p.addLine(to: pt(7, -7))
                ctx.stroke(p, with: .color(resolved), style: stroke)
            case .bookmark(let filled):
                var p = Path()
                p.move(to: pt(-7, -10)); p.addLine(to: pt(7, -10)); p.addLine(to: pt(7, 10)); p.addLine(to: pt(0, 5)); p.addLine(to: pt(-7, 10)); p.closeSubpath()
                if filled { ctx.fill(p, with: .color(resolved)) }
                ctx.stroke(p, with: .color(resolved), style: stroke)
            case .episodes:
                for sx: CGFloat in [-1, 1] {
                    for sy: CGFloat in [-1, 1] {
                        let x0 = (sx < 0 ? -9 : 2) * scale, y0 = (sy < 0 ? -9 : 2) * scale
                        let rect = CGRect(x: cx + x0, y: cy + y0, width: 7 * scale, height: 7 * scale)
                        ctx.stroke(Path(roundedRect: rect, cornerRadius: 1 * scale), with: .color(resolved), style: stroke)
                    }
                }
            case .fullscreen(let exit):
                var p = Path()
                let a: CGFloat = exit ? 4 : 10, b: CGFloat = exit ? 11 : 4
                for sx: CGFloat in [-1, 1] {
                    for sy: CGFloat in [-1, 1] {
                        p.move(to: pt(sx * a, sy * b))
                        p.addLine(to: pt(sx * a, sy * a))
                        p.addLine(to: pt(sx * b, sy * a))
                    }
                }
                ctx.stroke(p, with: .color(resolved), style: stroke)
            }
        }
    }
}

// MARK: - 1:1 Android Bottom Navigation Bar (NativeShell.java:162-168, 526)

struct AndroidBottomNavBar: View {
    @Environment(\.colorScheme) private var colorScheme
    let selectedTab: Int
    let onSelectTab: (Int) -> Void

    private let items: [(tag: Int, title: String)] = [
        (0, "推荐"),
        (1, "收藏"),
        (2, "我的")
    ]

    private var bottomPadding: CGFloat {
        let inset = (UIApplication.shared.connectedScenes.first as? UIWindowScene)?
            .windows.first?.safeAreaInsets.bottom ?? 0
        return inset > 0 ? 18 : 6
    }

    var body: some View {
        HStack(spacing: 0) {
            ForEach(items, id: \.tag) { item in
                let active = selectedTab == item.tag
                Button {
                    onSelectTab(item.tag)
                } label: {
                    VStack(spacing: 2) {
                        navIcon(tag: item.tag)
                            .frame(width: 28, height: 28)
                        Text(item.title)
                            .font(.system(size: 12))
                            .foregroundStyle(secondaryColor)
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 52)
                    .background(
                        RoundedRectangle(cornerRadius: 18)
                            .fill(active ? navActivePillColor : Color.clear)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(NeutralPressButtonStyle(
                    cornerRadius: 18,
                    normalColor: active ? navActivePillColor : .clear,
                    pressedColor: navPressedColor
                ))
            }
        }
        .padding(.horizontal, 8)
        .padding(.top, 4)
        .padding(.bottom, bottomPadding)
        .background(navBgColor)
    }

    @ViewBuilder
    private func navIcon(tag: Int) -> some View {
        let iconColor = resolveCanvasColor(secondaryColor, for: colorScheme)
        Canvas { ctx, sz in
            let cx = sz.width / 2, cy = sz.height / 2
            func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: cx + x, y: cy + y) }
            let style = StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round)
            var p = Path()
            if tag == 0 {
                // 推荐 (House)
                p.move(to: pt(-10, -1)); p.addLine(to: pt(0, -9)); p.addLine(to: pt(10, -1))
                p.move(to: pt(-7, -2)); p.addLine(to: pt(-7, 9)); p.addLine(to: pt(7, 9)); p.addLine(to: pt(7, -2))
            } else if tag == 1 {
                // 收藏 (Bookmark)
                p.move(to: pt(-7, -9)); p.addLine(to: pt(7, -9)); p.addLine(to: pt(7, 10)); p.addLine(to: pt(0, 5)); p.addLine(to: pt(-7, 10)); p.closeSubpath()
            } else {
                // 我的 (Person)
                let head = Path(ellipseIn: CGRect(x: cx - 4, y: cy - 5 - 4, width: 8, height: 8))
                ctx.stroke(head, with: .color(iconColor), style: style)
                p.addArc(center: CGPoint(x: cx, y: cy + 9.5), radius: 9, startAngle: .degrees(180), endAngle: .degrees(360), clockwise: false)
            }
            ctx.stroke(p, with: .color(iconColor), style: style)
        }
    }
}

// MARK: - Responsive Column Helper (Exact Android: screenWidthDp >= 600 ? 5 : 3)

func androidPosterGridColumns(width: CGFloat) -> [GridItem] {
    let count = width >= 600 ? 5 : (width >= 340 ? 3 : 2)
    return Array(repeating: GridItem(.flexible(), spacing: 12), count: count)
}

func androidEpisodeGridColumns(width: CGFloat) -> [GridItem] {
    let count = width >= 600 ? 6 : 4
    return Array(repeating: GridItem(.flexible(), spacing: 4), count: count)
}

// MARK: - 1:1 Android Material Switch (slim track + floating thumb)

struct AndroidMaterialSwitch: View {
    @Binding var isOn: Bool

    private let accentThumb = brandBlue
    private let activeTrack = adaptiveColor(light: 0x80C3DC, dark: 0x1E5E7A)
    private let inactiveTrack = adaptiveColor(light: 0xB9BFC7, dark: 0x394857)
    private let inactiveThumb = adaptiveColor(light: 0xFAFAFA, dark: 0xB8C7D4)

    var body: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.16)) {
                isOn.toggle()
            }
        } label: {
            ZStack(alignment: isOn ? .trailing : .leading) {
                Capsule()
                    .fill(isOn ? activeTrack : inactiveTrack)
                    .frame(width: 34, height: 14)

                Circle()
                    .fill(isOn ? accentThumb : inactiveThumb)
                    .frame(width: 20, height: 20)
                    .shadow(color: .black.opacity(0.22), radius: 1.5, x: 0, y: 1)
            }
            .frame(width: 40, height: 28)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - 1:1 Android SeekBar (thin track + compact #00B4E6 cyan dot thumb)

struct AndroidSeekBar: View {
    let current: Double
    let total: Double
    let enabled: Bool
    let onScrubChanged: (Double) -> Void
    let onScrubEnded: (Double) -> Void

    @State private var dragging = false

    var body: some View {
        GeometryReader { geo in
            let w = max(1, geo.size.width - 14)
            let ratio = (enabled && total > 0) ? CGFloat(min(1, max(0, current / total))) : 0
            let thumbSize: CGFloat = dragging ? 16 : 12
            let centerX = 7 + ratio * w

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.gray.opacity(0.65))
                    .frame(width: w, height: 2.4)
                    .offset(x: 7)

                Capsule()
                    .fill(seekCyanColor)
                    .frame(width: max(0, ratio * w), height: 2.4)
                    .offset(x: 7)

                Circle()
                    .fill(enabled ? seekCyanColor : Color.gray)
                    .frame(width: thumbSize, height: thumbSize)
                    .position(x: centerX, y: geo.size.height / 2)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { val in
                        guard enabled && total > 0 else { return }
                        dragging = true
                        let r = min(1, max(0, (val.location.x - 7) / w))
                        onScrubChanged(Double(r) * total)
                    }
                    .onEnded { val in
                        guard enabled && total > 0 else {
                            dragging = false
                            return
                        }
                        let r = min(1, max(0, (val.location.x - 7) / w))
                        let target = Double(r) * total
                        dragging = false
                        onScrubEnded(target)
                    }
            )
        }
        .frame(height: 48)
    }
}

// MARK: - 1:1 Android Floating Rounded Dialog Overlay (matches Android AlertDialog + 20dp white card)

struct FloatingDialogModifier<DialogContent: View>: ViewModifier {
    @Binding var isPresented: Bool
    @ViewBuilder let dialogContent: () -> DialogContent

    func body(content: Content) -> some View {
        ZStack {
            content

            if isPresented {
                ZStack {
                    Color.black.opacity(0.45)
                        .ignoresSafeArea()
                        .onTapGesture {
                            dismissKeyboard()
                            withAnimation(.easeOut(duration: 0.15)) {
                                isPresented = false
                            }
                        }

                    dialogContent()
                        .padding(20)
                        .frame(maxWidth: 380)
                        .background(surfaceBgColor)
                        .clipShape(RoundedRectangle(cornerRadius: 20))
                        .overlay(
                            RoundedRectangle(cornerRadius: 20)
                                .stroke(borderStrokeColor, lineWidth: 1)
                        )
                        .shadow(color: .black.opacity(0.28), radius: 20, x: 0, y: 8)
                        .padding(.horizontal, 24)
                        .transition(.scale(scale: 0.94).combined(with: .opacity))
                }
                .zIndex(999)
            }
        }
        .animation(.easeOut(duration: 0.16), value: isPresented)
    }
}

extension View {
    func floatingDialog<DialogContent: View>(
        isPresented: Binding<Bool>,
        @ViewBuilder content: @escaping () -> DialogContent
    ) -> some View {
        modifier(FloatingDialogModifier(isPresented: isPresented, dialogContent: content))
    }
}
