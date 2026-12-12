import SwiftUI

/// 60fps native SwiftUI Canvas loader: 1920s Accordion-Bellows Hand-Crank Cinematograph
/// in Coachpotato Palette B (Ice-Blue & Cyan), with pure volumetric dust-mote light beam
/// (no play triangle inside the beam).
struct BellowsProjectorView: View {
    @Environment(\.colorScheme) private var colorScheme
    let isLocked: Bool

    private struct DustMote {
        let u: Double
        let v: Double
        let r: Double
        let speed: Double
        let phase: Double
    }

    @State private var startDate = Date()
    @State private var lockDate: Date? = nil
    @State private var motes: [DustMote] = (0..<18).map { i in
        DustMote(
            u: Double.random(in: 0..<1),
            v: (Double.random(in: 0..<1) - 0.5) * 0.80,
            r: 0.9 + Double(i % 3) * 0.62,
            speed: 0.15 + Double.random(in: 0..<0.20),
            phase: Double.random(in: 0..<(Double.pi * 2))
        )
    }

    var body: some View {
        TimelineView(.animation) { timeline in
            let now = timeline.date
            let wallSec = max(0, now.timeIntervalSince(startDate))
            let lockElapsed = lockDate.map { max(0, now.timeIntervalSince($0)) } ?? 0
            let animTime: Double = {
                if let ld = lockDate {
                    let before = max(0, ld.timeIntervalSince(startDate))
                    return before + lockElapsed * 2.6
                }
                return wallSec
            }()
            let lockP = isLocked ? min(1.0, lockElapsed / 0.55) : 0.0

            Canvas { ctx, size in
                let logicalW: CGFloat = 296
                let logicalH: CGFloat = 136
                let scale = min(size.width / logicalW, size.height / logicalH)
                let ox = (size.width - logicalW * scale) * 0.5
                let oy = (size.height - logicalH * scale) * 0.5

                ctx.translateBy(x: ox, y: oy)
                ctx.scaleBy(x: scale, y: scale)

                let wellRect = CGRect(x: 0, y: 0, width: logicalW, height: logicalH)
                let wellPath = Path(roundedRect: wellRect, cornerRadius: 16)
                let wellColor = colorScheme == .dark
                    ? Color(red: 0x12 / 255.0, green: 0x20 / 255.0, blue: 0x2B / 255.0)
                    : Color(red: 0xF0 / 255.0, green: 0xF9 / 255.0, blue: 1.0)
                ctx.fill(wellPath, with: .color(wellColor))
                ctx.clip(to: wellPath)

                let cx: CGFloat = logicalW * 0.5
                let cy: CGFloat = logicalH * 0.5 + 10
                let px: CGFloat = cx - 50
                let py: CGFloat = cy - 4
                let hum: CGFloat = isLocked ? 0 : CGFloat(sin(wallSec * 26.0) * 0.45)
                let bellowsExt: CGFloat = isLocked ? 6.5 : CGFloat(sin(wallSec * 3.4) * 3.8)

                // 1. Pure Volumetric Ice-Cyan Projection Beam (NO play triangle inside)
                let beamX: CGFloat = px + 64 + bellowsExt
                let beamY: CGFloat = py - 2 + hum
                let beamLen: CGFloat = 148 - bellowsExt
                let flk = isLocked ? 1.0 : (0.82 + 0.12 * sin(wallSec * 16.0) + 0.06 * cos(wallSec * 29.0))
                let spread: CGFloat = 42 + CGFloat(isLocked ? lockP * 10.0 : 0.0)

                var beamPath = Path()
                beamPath.move(to: CGPoint(x: beamX, y: beamY - 5.5))
                beamPath.addLine(to: CGPoint(x: beamX + beamLen, y: beamY - spread))
                beamPath.addLine(to: CGPoint(x: beamX + beamLen, y: beamY + spread))
                beamPath.addLine(to: CGPoint(x: beamX, y: beamY + 5.5))
                beamPath.closeSubpath()

                let cCyan = Color(red: 56 / 255.0, green: 199 / 255.0, blue: 232 / 255.0)
                let cBrand = Color(red: 0 / 255.0, green: 123 / 255.0, blue: 167 / 255.0)
                ctx.fill(
                    beamPath,
                    with: .linearGradient(
                        Gradient(stops: [
                            .init(color: cCyan.opacity(0.78 * flk), location: 0.0),
                            .init(color: cBrand.opacity(0.34 * flk), location: 0.48),
                            .init(color: cBrand.opacity(0.0), location: 1.0)
                        ]),
                        startPoint: CGPoint(x: beamX, y: beamY),
                        endPoint: CGPoint(x: beamX + beamLen, y: beamY)
                    )
                )

                // Floating dust motes drifting across the pure light cone
                for m in motes {
                    let u = (m.u + wallSec * m.speed).truncatingRemainder(dividingBy: 1.0)
                    let mx = beamX + 8 + CGFloat(u) * (beamLen - 16)
                    let my = beamY + CGFloat(m.v) * (6 + CGFloat(u) * (spread - 8)) + CGFloat(sin(wallSec * 2.5 + m.phase) * 2.0)
                    let alpha = sin(u * .pi) * 0.88 * flk
                    let moteCol = u < 0.42
                        ? Color(red: 1.0, green: 250 / 255.0, blue: 235 / 255.0).opacity(alpha)
                        : Color.white.opacity(alpha)
                    let r = CGFloat(m.r)
                    ctx.fill(Path(ellipseIn: CGRect(x: mx - r, y: my - r, width: r * 2, height: r * 2)), with: .color(moteCol))
                }

                // 2. Cinematograph Mechanical Body
                var bodyCtx = ctx
                bodyCtx.translateBy(x: 0, y: hum)

                let cDeep = Color(red: 17 / 255.0, green: 71 / 255.0, blue: 94 / 255.0)
                let cBlue = Color(red: 0 / 255.0, green: 111 / 255.0, blue: 152 / 255.0)
                let cIce = Color(red: 221 / 255.0, green: 246 / 255.0, blue: 1.0)
                let cGold = Color(red: 235 / 255.0, green: 197 / 255.0, blue: 138 / 255.0)
                let cRoll = Color(red: 22 / 255.0, green: 78 / 255.0, blue: 104 / 255.0)

                // Film strip curves
                var filmPath = Path()
                filmPath.move(to: CGPoint(x: px - 42, y: py - 46))
                filmPath.addQuadCurve(to: CGPoint(x: px - 24, y: py - 20), control: CGPoint(x: px - 34, y: py - 24))
                filmPath.move(to: CGPoint(x: px + 34, y: py - 40))
                filmPath.addQuadCurve(to: CGPoint(x: px + 18, y: py - 20), control: CGPoint(x: px + 28, y: py - 24))
                bodyCtx.stroke(filmPath, with: .color(cDeep), lineWidth: 1.6)

                // Swan-neck curved support arms
                var armPath = Path()
                armPath.move(to: CGPoint(x: px - 18, y: py - 18))
                armPath.addQuadCurve(to: CGPoint(x: px - 26, y: py - 50), control: CGPoint(x: px - 36, y: py - 34))
                armPath.move(to: CGPoint(x: px + 12, y: py - 18))
                armPath.addQuadCurve(to: CGPoint(x: px + 22, y: py - 44), control: CGPoint(x: px + 28, y: py - 30))
                bodyCtx.stroke(armPath, with: .color(cDeep), style: StrokeStyle(lineWidth: 3.8, lineCap: .round))

                // Ornate 6-spoke vintage reels
                func drawReel(rx: CGFloat, ry: CGFloat, r: CGFloat, rad: Double, rimColor: Color) {
                    let rr = r - 2.6
                    bodyCtx.fill(Path(ellipseIn: CGRect(x: rx - rr, y: ry - rr, width: rr * 2, height: rr * 2)), with: .color(cRoll))
                    var rCtx = bodyCtx
                    rCtx.translateBy(x: rx, y: ry)
                    rCtx.rotate(by: .radians(rad))
                    rCtx.stroke(Path(ellipseIn: CGRect(x: -r, y: -r, width: r * 2, height: r * 2)), with: .color(rimColor), lineWidth: 2.3)
                    var spokes = Path()
                    for i in 0..<6 {
                        let a = Double(i) * .pi / 3.0
                        let ca = CGFloat(cos(a)), sa = CGFloat(sin(a))
                        spokes.move(to: CGPoint(x: ca * 3.5, y: sa * 3.5))
                        spokes.addLine(to: CGPoint(x: ca * r, y: sa * r))
                    }
                    rCtx.stroke(spokes, with: .color(rimColor), lineWidth: 2.3)
                    bodyCtx.fill(Path(ellipseIn: CGRect(x: rx - 4.3, y: ry - 4.3, width: 8.6, height: 8.6)), with: .color(cGold))
                    bodyCtx.fill(Path(ellipseIn: CGRect(x: rx - 1.5, y: ry - 1.5, width: 3.0, height: 3.0)), with: .color(cDeep))
                }
                drawReel(rx: px - 26, ry: py - 50, r: 19.0, rad: animTime * 1.75, rimColor: cBlue)
                drawReel(rx: px + 22, ry: py - 44, r: 15.5, rad: animTime * 2.30, rimColor: cCyan)

                // Tripod legs + cyan collar
                var tripod = Path()
                tripod.move(to: CGPoint(x: px - 12, y: py + 24)); tripod.addLine(to: CGPoint(x: px - 28, y: py + 52))
                tripod.move(to: CGPoint(x: px + 10, y: py + 24)); tripod.addLine(to: CGPoint(x: px + 26, y: py + 52))
                tripod.move(to: CGPoint(x: px - 1, y: py + 24)); tripod.addLine(to: CGPoint(x: px - 1, y: py + 54))
                bodyCtx.stroke(tripod, with: .color(cBlue), style: StrokeStyle(lineWidth: 4.0, lineCap: .round))
                bodyCtx.fill(Path(roundedRect: CGRect(x: px - 18, y: py + 23, width: 34, height: 4.5), cornerRadius: 2.2), with: .color(cCyan))

                // Camera Box + Recessed Side Panel + 4 Ice-Blue Corner Plates
                let boxRect = CGRect(x: px - 36, y: py - 22, width: 64, height: 48)
                bodyCtx.fill(
                    Path(roundedRect: boxRect, cornerRadius: 8),
                    with: .linearGradient(
                        Gradient(colors: [cCyan, cBrand]),
                        startPoint: CGPoint(x: boxRect.minX, y: boxRect.minY),
                        endPoint: CGPoint(x: boxRect.maxX, y: boxRect.maxY)
                    )
                )
                bodyCtx.fill(Path(roundedRect: CGRect(x: px - 30, y: py - 16, width: 52, height: 36), cornerRadius: 5), with: .color(cDeep.opacity(0.28)))

                let corners: [(CGFloat, CGFloat)] = [(-36, -22), (20, -22), (-36, 18), (20, 18)]
                for (bx, by) in corners {
                    bodyCtx.fill(Path(roundedRect: CGRect(x: px + bx, y: py + by, width: 8, height: 8), cornerRadius: 2.2), with: .color(cIce))
                }

                // Central Flywheel Dial + Rotating S-Curved Hand-Crank
                let dx = px - 4, dy = py + 2
                let dialCircle = Path(ellipseIn: CGRect(x: dx - 12.2, y: dy - 12.2, width: 24.4, height: 24.4))
                bodyCtx.fill(dialCircle, with: .color(cDeep))
                bodyCtx.stroke(dialCircle, with: .color(cCyan), lineWidth: 1.8)
                bodyCtx.fill(Path(ellipseIn: CGRect(x: dx - 7.5, y: dy - 7.5, width: 15, height: 15)), with: .color(cCyan.opacity(0.22)))

                var cCtx = bodyCtx
                cCtx.translateBy(x: dx, y: dy)
                cCtx.rotate(by: .radians(animTime * 3.4))
                var crank = Path()
                crank.move(to: .zero)
                crank.addQuadCurve(to: CGPoint(x: 16.5, y: 0), control: CGPoint(x: 9, y: -6.5))
                cCtx.stroke(crank, with: .color(cIce), style: StrokeStyle(lineWidth: 3.0, lineCap: .round))
                cCtx.fill(Path(ellipseIn: CGRect(x: -3.2, y: -3.2, width: 6.4, height: 6.4)), with: .color(cGold))
                let knob = Path(ellipseIn: CGRect(x: 16.5 - 3.8, y: -3.8, width: 7.6, height: 7.6))
                cCtx.fill(knob, with: .color(cGold))
                cCtx.stroke(knob, with: .color(.white), lineWidth: 1.2)

                // Breathing 4-Fold Accordion Bellows
                let bStart = px + 28
                let bWidth = 22 + bellowsExt
                let fw = bWidth / 4.0
                let cBelMid = Color(red: 23 / 255.0, green: 94 / 255.0, blue: 124 / 255.0)
                let cBelDark = Color(red: 13 / 255.0, green: 68 / 255.0, blue: 91 / 255.0)
                for i in 0..<4 {
                    let fx = bStart + CGFloat(i) * fw
                    var pL = Path()
                    pL.move(to: CGPoint(x: fx, y: py - 12.5))
                    pL.addLine(to: CGPoint(x: fx + fw * 0.5, y: py - 16))
                    pL.addLine(to: CGPoint(x: fx + fw * 0.5, y: py + 12))
                    pL.addLine(to: CGPoint(x: fx, y: py + 8.5))
                    pL.closeSubpath()
                    bodyCtx.fill(pL, with: .color(cBelMid))

                    var pR = Path()
                    pR.move(to: CGPoint(x: fx + fw * 0.5, y: py - 16))
                    pR.addLine(to: CGPoint(x: fx + fw, y: py - 12.5))
                    pR.addLine(to: CGPoint(x: fx + fw, y: py + 8.5))
                    pR.addLine(to: CGPoint(x: fx + fw * 0.5, y: py + 12))
                    pR.closeSubpath()
                    bodyCtx.fill(pR, with: .color(cBelDark))

                    var ridge = Path()
                    ridge.move(to: CGPoint(x: fx + fw * 0.5, y: py - 16))
                    ridge.addLine(to: CGPoint(x: fx + fw * 0.5, y: py + 12))
                    bodyCtx.stroke(ridge, with: .color(cCyan), lineWidth: 0.85)
                }

                // Front Objective Lens Barrel + Cyan Flared Hood + Warm Optical Glass
                let lx = bStart + bWidth
                bodyCtx.fill(Path(roundedRect: CGRect(x: lx, y: py - 14, width: 7, height: 24), cornerRadius: 2), with: .color(cDeep))
                var hood = Path()
                hood.move(to: CGPoint(x: lx + 7, y: py - 12))
                hood.addLine(to: CGPoint(x: lx + 14, y: py - 16))
                hood.addLine(to: CGPoint(x: lx + 14, y: py + 12))
                hood.addLine(to: CGPoint(x: lx + 7, y: py + 8))
                hood.closeSubpath()
                bodyCtx.fill(hood, with: .color(cCyan))
                bodyCtx.fill(Path(CGRect(x: lx + 12.2, y: py - 14, width: 2.2, height: 24)), with: .color(Color(red: 1.0, green: 243 / 255.0, blue: 214 / 255.0)))
            }
        }
        .onChange(of: isLocked) { locked in
            if locked && lockDate == nil {
                lockDate = Date()
            } else if !locked {
                lockDate = nil
            }
        }
        .onAppear {
            startDate = Date()
            lockDate = isLocked ? Date() : nil
        }
    }
}
