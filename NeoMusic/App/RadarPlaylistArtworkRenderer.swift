import SwiftUI
import UIKit

enum RadarPlaylistArtworkRenderer {
    private static let lineWidth: CGFloat = 14
    private static let tau: CGFloat = .pi * 2
    private static let heroPixelByteCost = 1024 * 1024 * 4
    static let maxCachedHeroCount = 4
    private nonisolated(unsafe) static let heroCache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = maxCachedHeroCount
        cache.totalCostLimit = maxCachedHeroCount * heroPixelByteCost
        return cache
    }()
    @MainActor private static var inFlightHeroTasks: [RadarPlaylistTheme: Task<UIImage, Never>] = [:]

    static func cachedHeroImage(for theme: RadarPlaylistTheme) -> UIImage? {
        heroCache.object(forKey: theme.rawValue as NSString)
    }

    static func clearHeroCacheForTesting() {
        heroCache.removeAllObjects()
    }

    @MainActor static func loadHeroImage(for theme: RadarPlaylistTheme) async -> UIImage {
        if let cached = cachedHeroImage(for: theme) { return cached }
        if let existing = inFlightHeroTasks[theme] { return await existing.value }
        let task = Task<UIImage, Never> { @MainActor in
            let rendered = await renderHeroOffMain(for: theme)
            inFlightHeroTasks[theme] = nil
            heroCache.setObject(rendered, forKey: theme.rawValue as NSString, cost: heroPixelByteCost)
            return rendered
        }
        inFlightHeroTasks[theme] = task
        return await task.value
    }

    @concurrent
    private static func renderHeroOffMain(for theme: RadarPlaylistTheme) async -> UIImage {
        autoreleasepool {
            render(theme: theme, size: 1024, includeBadge: false)
        }
    }

    @MainActor static func heroImage(for theme: RadarPlaylistTheme) -> UIImage {
        if let cached = cachedHeroImage(for: theme) {
            return cached
        }
        // 与卡片封面保持完全一致的 1:1 图案比例与线宽（仅去掉右上角标），保证 Zoom 转场逐像素连贯
        let rendered = render(theme: theme, size: 1024, includeBadge: false)
        heroCache.setObject(rendered, forKey: theme.rawValue as NSString, cost: heroPixelByteCost)
        return rendered
    }

    static func render(theme: RadarPlaylistTheme, size: CGFloat, includeBadge: Bool) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: size, height: size), format: format)
        return renderer.image { context in
            let cg = context.cgContext
            cg.saveGState()
            cg.scaleBy(x: size / 1000, y: size / 1000)

            setupPaper(cg, paper: theme.paperRGB.uiColor, stroke: theme.strokeRGB.uiColor, lineWidth: lineWidth)
            drawMotif(theme, in: cg, lineWidth: lineWidth)

            if includeBadge {
                drawBadge(in: cg, color: theme.brandRGB.uiColor)
            }
            cg.restoreGState()
        }
    }

    private static func setupPaper(_ cg: CGContext, paper: UIColor, stroke: UIColor, lineWidth: CGFloat) {
        cg.setFillColor(paper.cgColor)
        cg.fill(CGRect(x: 0, y: 0, width: 1000, height: 1000))
        setupStroke(cg, stroke: stroke, lineWidth: lineWidth)
    }

    private static func setupStroke(_ cg: CGContext, stroke: UIColor, lineWidth: CGFloat) {
        cg.setStrokeColor(stroke.cgColor)
        cg.setLineWidth(lineWidth)
        cg.setLineCap(.round)
        cg.setLineJoin(.round)
        cg.setLineDash(phase: 0, lengths: [])
    }

    private static func drawBadge(in cg: CGContext, color: UIColor) {
        cg.saveGState()
        cg.translateBy(x: 944, y: 46)
        cg.scaleBy(x: 1.2, y: 1.0)
        let font = UIFont.systemFont(ofSize: 40, weight: .heavy)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color,
            .kern: CGFloat(-40.0 / 15.0 * 0.5)
        ]
        let text = "NeoMusic" as NSString
        let textSize = text.size(withAttributes: attrs)
        text.draw(at: CGPoint(x: -textSize.width, y: 0), withAttributes: attrs)
        cg.restoreGState()
    }

    private static func strokeRoundRect(_ cg: CGContext, x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat, r: CGFloat) {
        let rr = min(r, w / 2, h / 2)
        let path = UIBezierPath(roundedRect: CGRect(x: x, y: y, width: w, height: h), cornerRadius: rr)
        cg.addPath(path.cgPath)
        cg.strokePath()
    }

    private static func makeConcaveStar4Path(cx: CGFloat, cy: CGFloat, R: CGFloat, pinch: CGFloat = 0.24) -> CGPath {
        let path = CGMutablePath()
        for i in 0..<4 {
            let a0 = -CGFloat.pi / 2 + CGFloat(i) * (CGFloat.pi / 2)
            let a1 = a0 + CGFloat.pi / 2
            let am = a0 + CGFloat.pi / 4
            let x0 = cx + R * cos(a0), y0 = cy + R * sin(a0)
            let x1 = cx + R * cos(a1), y1 = cy + R * sin(a1)
            let rc = R * pinch * sqrt(2)
            let xm = cx + rc * cos(am), ym = cy + rc * sin(am)
            if i == 0 { path.move(to: CGPoint(x: x0, y: y0)) }
            path.addQuadCurve(to: CGPoint(x: x1, y: y1), control: CGPoint(x: xm, y: ym))
        }
        path.closeSubpath()
        return path
    }

    private static func drawMotif(_ theme: RadarPlaylistTheme, in cg: CGContext, lineWidth lw: CGFloat) {
        let paper = theme.paperRGB.uiColor
        let stroke = theme.strokeRGB.uiColor

        switch theme {
        case .privateRadar:
            for r in [CGFloat(144), 272, 400] {
                cg.addArc(center: CGPoint(x: 500, y: 508), radius: r, startAngle: 0, endAngle: tau, clockwise: false)
                cg.strokePath()
            }

        case .newSongRadar:
            cg.saveGState()
            cg.setLineJoin(.miter)
            cg.setMiterLimit(6)
            cg.addPath(makeConcaveStar4Path(cx: 500, cy: 508, R: 408, pinch: 0.24))
            cg.strokePath()
            cg.restoreGState()

        case .timeRadar:
            let path = CGMutablePath()
            path.move(to: CGPoint(x: 500, y: 508))
            path.addCurve(to: CGPoint(x: 500, y: 114), control1: CGPoint(x: 792, y: 312), control2: CGPoint(x: 775, y: 114))
            path.addCurve(to: CGPoint(x: 500, y: 508), control1: CGPoint(x: 225, y: 114), control2: CGPoint(x: 208, y: 312))
            path.addCurve(to: CGPoint(x: 500, y: 902), control1: CGPoint(x: 792, y: 704), control2: CGPoint(x: 775, y: 902))
            path.addCurve(to: CGPoint(x: 500, y: 508), control1: CGPoint(x: 225, y: 902), control2: CGPoint(x: 208, y: 704))
            path.closeSubpath()
            cg.addPath(path)
            cg.strokePath()

        case .treasureRadar:
            let topY: CGFloat = 195, midY: CGFloat = 395, botY: CGFloat = 885
            let topL: CGFloat = 290, topR: CGFloat = 710, midL: CGFloat = 112, midR: CGFloat = 888
            cg.beginPath()
            cg.move(to: CGPoint(x: topL, y: topY))
            cg.addLine(to: CGPoint(x: topR, y: topY))
            cg.addLine(to: CGPoint(x: midR, y: midY))
            cg.addLine(to: CGPoint(x: 500, y: botY))
            cg.addLine(to: CGPoint(x: midL, y: midY))
            cg.closePath()
            cg.strokePath()

            cg.beginPath()
            cg.move(to: CGPoint(x: midL, y: midY)); cg.addLine(to: CGPoint(x: midR, y: midY))
            cg.move(to: CGPoint(x: topL, y: topY)); cg.addLine(to: CGPoint(x: 355, y: midY)); cg.addLine(to: CGPoint(x: 500, y: botY))
            cg.move(to: CGPoint(x: topR, y: topY)); cg.addLine(to: CGPoint(x: 645, y: midY)); cg.addLine(to: CGPoint(x: 500, y: botY))
            cg.move(to: CGPoint(x: 355, y: midY)); cg.addLine(to: CGPoint(x: 500, y: topY)); cg.addLine(to: CGPoint(x: 645, y: midY))
            cg.strokePath()

        case .fanRadar:
            cg.addArc(center: CGPoint(x: 358, y: 508), radius: 256, startAngle: 0, endAngle: tau, clockwise: false)
            cg.strokePath()
            cg.addArc(center: CGPoint(x: 642, y: 508), radius: 256, startAngle: 0, endAngle: tau, clockwise: false)
            cg.strokePath()

        case .mysteryRadar:
            let u: CGFloat = 110, cx: CGFloat = 500, cy: CGFloat = 588
            cg.saveGState()
            cg.setLineJoin(.miter)
            cg.setMiterLimit(6)
            let basePts: [(CGFloat, CGFloat)] = [
                (-1.0, 0.57735),
                (0.5, -2.02073),
                (3.0, 2.30940),
                (-3.0, 2.30940),
                (-3.5, 1.44338)
            ]
            for k in 0..<3 {
                let ang = CGFloat(k) * tau / 3
                let c = cos(ang), s = sin(ang)
                cg.beginPath()
                for (idx, pt) in basePts.enumerated() {
                    let rx = (pt.0 * c - pt.1 * s) * u + cx
                    let ry = (pt.0 * s + pt.1 * c) * u + cy
                    if idx == 0 { cg.move(to: CGPoint(x: rx, y: ry)) }
                    else { cg.addLine(to: CGPoint(x: rx, y: ry)) }
                }
                cg.strokePath()
            }
            cg.restoreGState()

        case .hotRadar:
            cg.saveGState()
            cg.setLineJoin(.miter)
            cg.setMiterLimit(6)
            cg.beginPath()
            cg.move(to: CGPoint(x: 495, y: 175))
            cg.addLine(to: CGPoint(x: 805, y: 175))
            cg.addLine(to: CGPoint(x: 560, y: 482))
            cg.addLine(to: CGPoint(x: 795, y: 482))
            cg.addLine(to: CGPoint(x: 235, y: 880))
            cg.addLine(to: CGPoint(x: 445, y: 552))
            cg.addLine(to: CGPoint(x: 205, y: 552))
            cg.closePath()
            cg.strokePath()
            cg.restoreGState()

        case .nostalgiaRadar:
            strokeRoundRect(cg, x: 104, y: 244, w: 792, h: 528, r: 68)
            cg.beginPath()
            cg.move(to: CGPoint(x: 256, y: 772))
            cg.addLine(to: CGPoint(x: 304, y: 672))
            cg.addLine(to: CGPoint(x: 696, y: 672))
            cg.addLine(to: CGPoint(x: 744, y: 772))
            cg.strokePath()
            strokeRoundRect(cg, x: 212, y: 366, w: 576, h: 204, r: 102)
            cg.addArc(center: CGPoint(x: 320, y: 468), radius: 56, startAngle: 0, endAngle: tau, clockwise: false)
            cg.strokePath()
            cg.addArc(center: CGPoint(x: 680, y: 468), radius: 56, startAngle: 0, endAngle: tau, clockwise: false)
            cg.strokePath()

        case .vipRadar:
            cg.saveGState()
            cg.setLineJoin(.miter)
            cg.setMiterLimit(6)
            cg.beginPath()
            cg.move(to: CGPoint(x: 212, y: 705))
            cg.addLine(to: CGPoint(x: 132, y: 295))
            cg.addLine(to: CGPoint(x: 344, y: 505))
            cg.addLine(to: CGPoint(x: 500, y: 198))
            cg.addLine(to: CGPoint(x: 656, y: 505))
            cg.addLine(to: CGPoint(x: 868, y: 295))
            cg.addLine(to: CGPoint(x: 788, y: 705))
            cg.closePath()
            cg.strokePath()
            cg.beginPath()
            cg.move(to: CGPoint(x: 224, y: 804))
            cg.addLine(to: CGPoint(x: 776, y: 804))
            cg.strokePath()
            cg.restoreGState()

        case .mandopopRadar:
            let a: CGFloat = 104
            cg.saveGState()
            cg.translateBy(x: 500, y: 508)
            cg.rotate(by: .pi / 4)
            cg.beginPath()
            cg.addArc(center: CGPoint(x: 2 * a, y: -2 * a), radius: a, startAngle: .pi / 2, endAngle: -.pi, clockwise: true)
            cg.addArc(center: CGPoint(x: 2 * a, y: 2 * a), radius: a, startAngle: .pi, endAngle: -.pi / 2, clockwise: true)
            cg.addArc(center: CGPoint(x: -2 * a, y: 2 * a), radius: a, startAngle: -.pi / 2, endAngle: 0, clockwise: true)
            cg.addArc(center: CGPoint(x: -2 * a, y: -2 * a), radius: a, startAngle: 0, endAngle: .pi / 2, clockwise: true)
            cg.closePath()
            cg.strokePath()
            cg.restoreGState()

        case .westernRadar:
            let cx: CGFloat = 500, cy: CGFloat = 508, R: CGFloat = 416, w: CGFloat = 62, rc: CGFloat = 272
            let gap: CGFloat = 0.145
            for k in 0..<4 {
                let a0 = CGFloat(k) * (.pi / 2) + gap
                let a1 = CGFloat(k + 1) * (.pi / 2) - gap
                cg.addArc(center: CGPoint(x: cx, y: cy), radius: rc, startAngle: a0, endAngle: a1, clockwise: false)
                cg.strokePath()
            }
            cg.saveGState()
            cg.setLineJoin(.miter)
            cg.setMiterLimit(8)
            cg.beginPath()
            cg.move(to: CGPoint(x: cx, y: cy - R))
            cg.addLine(to: CGPoint(x: cx + w, y: cy - w))
            cg.addLine(to: CGPoint(x: cx + R, y: cy))
            cg.addLine(to: CGPoint(x: cx + w, y: cy + w))
            cg.addLine(to: CGPoint(x: cx, y: cy + R))
            cg.addLine(to: CGPoint(x: cx - w, y: cy + w))
            cg.addLine(to: CGPoint(x: cx - R, y: cy))
            cg.addLine(to: CGPoint(x: cx - w, y: cy - w))
            cg.closePath()
            cg.strokePath()
            cg.restoreGState()

        case .jpopRadar:
            let cx: CGFloat = 500, cy: CGFloat = 514, d: CGFloat = 224, rp: CGFloat = 168, beta: CGFloat = 1.5290
            cg.beginPath()
            for k in 0..<5 {
                let a = -.pi / 2 + CGFloat(k) * tau / 5
                cg.addArc(center: CGPoint(x: cx + d * cos(a), y: cy + d * sin(a)),
                          radius: rp, startAngle: a - beta, endAngle: a + beta, clockwise: false)
            }
            cg.closePath()
            cg.strokePath()
            cg.addArc(center: CGPoint(x: cx, y: cy), radius: 74, startAngle: 0, endAngle: tau, clockwise: false)
            cg.strokePath()

        case .kpopRadar:
            let cx: CGFloat = 500, cy: CGFloat = 508, rx: CGFloat = 422, ry: CGFloat = 166, tilt: CGFloat = 0.56
            let paramT: (CGFloat) -> CGFloat = { phi in atan2(sin(phi) / ry, cos(phi) / rx) }

            func makeEllipseSegment(angle: CGFloat, t0: CGFloat, t1: CGFloat) -> CGPath {
                let raw = CGMutablePath()
                raw.addArc(center: .zero, radius: rx, startAngle: t0, endAngle: t1, clockwise: false)
                var xform = CGAffineTransform(translationX: cx, y: cy)
                    .rotated(by: angle)
                    .scaledBy(x: 1, y: ry / rx)
                return raw.copy(using: &xform) ?? raw
            }

            func drawSeg(angle: CGFloat, t0: CGFloat, t1: CGFloat, mask: Bool) {
                let path = makeEllipseSegment(angle: angle, t0: t0, t1: t1)
                if mask {
                    cg.saveGState()
                    cg.setLineCap(.butt)
                    cg.setStrokeColor(paper.cgColor)
                    cg.setLineWidth(lw * 2.8)
                    cg.addPath(path)
                    cg.strokePath()
                    cg.restoreGState()
                }
                cg.saveGState()
                cg.setLineCap(.round)
                cg.setStrokeColor(stroke.cgColor)
                cg.setLineWidth(lw)
                cg.addPath(path)
                cg.strokePath()
                cg.restoreGState()
            }

            drawSeg(angle: -tilt, t0: 0, t1: tau, mask: false)
            drawSeg(angle: tilt, t0: 0, t1: tau, mask: false)

            let dt: CGFloat = 0.16
            for worldA in [-CGFloat.pi / 2, CGFloat.pi / 2] {
                let t = paramT(worldA - tilt)
                drawSeg(angle: tilt, t0: t - dt, t1: t + dt, mask: true)
            }
            for worldA in [CGFloat(0), CGFloat.pi] {
                let t = paramT(worldA + tilt)
                drawSeg(angle: -tilt, t0: t - dt, t1: t + dt, mask: true)
            }

            cg.saveGState()
            cg.setFillColor(paper.cgColor)
            cg.addArc(center: CGPoint(x: cx, y: cy), radius: 74, startAngle: 0, endAngle: tau, clockwise: false)
            cg.drawPath(using: .fillStroke)
            cg.restoreGState()

        case .youthEcho:
            let ox: CGFloat = 496, oy: CGFloat = 496
            func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: ox + (x - 500), y: oy + (y - 500)) }
            let N = pt(864, 196), WL = pt(116, 434), C1 = pt(346, 574)
            let K = pt(372, 772), C2 = pt(426, 642), WR = pt(646, 882)
            let dx1 = N.x - K.x, dy1 = N.y - K.y
            let dx2 = WR.x - C2.x, dy2 = WR.y - C2.y
            let denom = dx1 * dy2 - dy1 * dx2
            let t = ((C2.x - K.x) * dy2 - (C2.y - K.y) * dx2) / denom
            let U = CGPoint(x: K.x + t * dx1, y: K.y + t * dy1)

            cg.saveGState()
            cg.setLineJoin(.round)
            cg.setLineCap(.round)
            cg.beginPath(); cg.move(to: N); cg.addLine(to: WL); cg.addLine(to: C1); cg.closePath(); cg.strokePath()
            cg.beginPath(); cg.move(to: N); cg.addLine(to: C2); cg.addLine(to: WR); cg.closePath(); cg.strokePath()
            cg.beginPath(); cg.move(to: C1); cg.addLine(to: K); cg.addLine(to: U); cg.strokePath()
            cg.beginPath(); cg.move(to: K); cg.addLine(to: C2); cg.strokePath()
            cg.restoreGState()

        case .hotComments:
            let cx: CGFloat = 508, cy: CGFloat = 486, rx: CGFloat = 386, ry: CGFloat = 338
            let aStart: CGFloat = 2.38, aEnd: CGFloat = 1.84
            let arcRaw = CGMutablePath()
            arcRaw.addArc(center: .zero, radius: rx, startAngle: aStart, endAngle: aEnd, clockwise: false)
            var xform = CGAffineTransform(translationX: cx, y: cy).scaledBy(x: 1, y: ry / rx)
            let bubble = CGMutablePath()
            if let transformed = arcRaw.copy(using: &xform) {
                bubble.addPath(transformed)
            }
            bubble.addQuadCurve(to: CGPoint(x: 178, y: 882), control: CGPoint(x: 285, y: 878))
            bubble.addQuadCurve(to: CGPoint(x: cx + rx * cos(aStart), y: cy + ry * sin(aStart)),
                                control: CGPoint(x: 222, y: 800))
            bubble.closeSubpath()
            cg.addPath(bubble)
            cg.strokePath()

        case .hotFavorites:
            drawSolidHeart(in: cg)

        case .pastFavorites:
            drawDashedHeart(in: cg)

        case .weeklyPicks:
            cg.beginPath()
            cg.move(to: CGPoint(x: 92, y: 508))
            cg.addLine(to: CGPoint(x: 116, y: 508))
            cg.addArc(center: CGPoint(x: 116, y: 472), radius: 36, startAngle: .pi / 2, endAngle: 0, clockwise: true)
            cg.addArc(center: CGPoint(x: 210, y: 330), radius: 58, startAngle: .pi, endAngle: 0, clockwise: false)
            cg.addArc(center: CGPoint(x: 326, y: 736), radius: 58, startAngle: .pi, endAngle: 0, clockwise: true)
            cg.addArc(center: CGPoint(x: 442, y: 186), radius: 58, startAngle: .pi, endAngle: 0, clockwise: false)
            cg.addArc(center: CGPoint(x: 558, y: 824), radius: 58, startAngle: .pi, endAngle: 0, clockwise: true)
            cg.addArc(center: CGPoint(x: 674, y: 248), radius: 58, startAngle: .pi, endAngle: 0, clockwise: false)
            cg.addArc(center: CGPoint(x: 790, y: 686), radius: 58, startAngle: .pi, endAngle: 0, clockwise: true)
            cg.addArc(center: CGPoint(x: 884, y: 544), radius: 36, startAngle: .pi, endAngle: -.pi / 2, clockwise: false)
            cg.addLine(to: CGPoint(x: 908, y: 508))
            cg.strokePath()

        case .genericRadar:
            let cx: CGFloat = 500, ny: CGFloat = 376, nr: CGFloat = 44
            cg.addArc(center: CGPoint(x: cx, y: ny), radius: nr, startAngle: 0, endAngle: tau, clockwise: false)
            cg.strokePath()

            for r in [CGFloat(162), 290] {
                cg.addArc(center: CGPoint(x: cx, y: ny), radius: r, startAngle: -0.78, endAngle: 0.78, clockwise: false)
                cg.strokePath()
                cg.addArc(center: CGPoint(x: cx, y: ny), radius: r, startAngle: .pi - 0.78, endAngle: .pi + 0.78, clockwise: false)
                cg.strokePath()
            }

            let aLeg: CGFloat = 0.42
            let lx0 = cx - nr * sin(aLeg), ly0 = ny + nr * cos(aLeg)
            let rx0 = cx + nr * sin(aLeg), ry0 = ny + nr * cos(aLeg)
            let baseY: CGFloat = 856, lx1: CGFloat = 338, rx1: CGFloat = 662
            func lerp(_ a: CGFloat, _ b: CGFloat, _ t: CGFloat) -> CGFloat { a + (b - a) * t }

            cg.beginPath()
            cg.move(to: CGPoint(x: lx0, y: ly0)); cg.addLine(to: CGPoint(x: lx1, y: baseY))
            cg.move(to: CGPoint(x: rx0, y: ry0)); cg.addLine(to: CGPoint(x: rx1, y: baseY))
            cg.move(to: CGPoint(x: lerp(lx0, lx1, 0.46), y: lerp(ly0, baseY, 0.46)))
            cg.addLine(to: CGPoint(x: lerp(rx0, rx1, 0.46), y: lerp(ry0, baseY, 0.46)))
            cg.move(to: CGPoint(x: lerp(lx0, lx1, 0.76), y: lerp(ly0, baseY, 0.76)))
            cg.addLine(to: CGPoint(x: lerp(rx0, rx1, 0.76), y: lerp(ry0, baseY, 0.76)))
            cg.move(to: CGPoint(x: 268, y: baseY)); cg.addLine(to: CGPoint(x: 732, y: baseY))
            cg.strokePath()
        }
    }

    private static func drawSolidHeart(in cg: CGContext) {
        let cxL: CGFloat = 302, cxR: CGFloat = 698, cy: CGFloat = 360, r: CGFloat = 212
        let bx: CGFloat = 500, by: CGFloat = 884
        let dyCleft = -sqrt(r * r - 198 * 198)
        let aCleftR = atan2(dyCleft, -198)
        let aCleftL = atan2(dyCleft, 198)
        let D = hypot(bx - cxR, by - cy)
        let alpha = acos(r / D)
        let aTanR = atan2(by - cy, bx - cxR) - alpha
        let aTanL = atan2(by - cy, bx - cxL) + alpha

        cg.saveGState()
        cg.setLineJoin(.miter)
        cg.setMiterLimit(6)
        cg.beginPath()
        cg.addArc(center: CGPoint(x: cxR, y: cy), radius: r, startAngle: aCleftR, endAngle: aTanR, clockwise: false)
        cg.addLine(to: CGPoint(x: bx, y: by))
        cg.addLine(to: CGPoint(x: cxL + r * cos(aTanL), y: cy + r * sin(aTanL)))
        cg.addArc(center: CGPoint(x: cxL, y: cy), radius: r, startAngle: aTanL, endAngle: aCleftL, clockwise: false)
        cg.closePath()
        cg.strokePath()
        cg.restoreGState()
    }

    private static func drawDashedHeart(in cg: CGContext) {
        let r: CGFloat = 212
        let dyCleft = -sqrt(r * r - 198 * 198)
        let aCleftR = atan2(dyCleft, -198)
        let D: CGFloat = hypot(CGFloat(500 - 698), CGFloat(884 - 360))
        let alpha = acos(r / D)
        let aTanR = atan2(CGFloat(884 - 360), CGFloat(500 - 698)) - alpha
        let arcLen = r * (aTanR - aCleftR)
        let segLen = sqrt(D * D - r * r)
        let halfLen = arcLen + segLen
        let pitch = halfLen / 9
        let dash = pitch * 0.60, gap = pitch - dash

        func strokeHalf(_ side: CGFloat) {
            let cx = 500 + side * 198, cy: CGFloat = 360, bx: CGFloat = 500, by: CGFloat = 884
            let aCleft = atan2(dyCleft, -side * 198)
            let phi = atan2(by - cy, bx - cx)
            let aTan = phi - side * alpha
            cg.beginPath()
            cg.addArc(center: CGPoint(x: cx, y: cy), radius: r, startAngle: aCleft, endAngle: aTan, clockwise: side < 0)
            cg.addLine(to: CGPoint(x: bx, y: by))
            cg.strokePath()
        }

        cg.saveGState()
        cg.setLineCap(.butt)
        cg.setLineDash(phase: dash / 2, lengths: [dash, gap])
        strokeHalf(1)
        strokeHalf(-1)

        cg.setLineDash(phase: 0, lengths: [])
        cg.setLineJoin(.miter)
        cg.setMiterLimit(6)
        let tipArm: CGFloat = 26, cleftY = 360 + dyCleft
        let tCleftR = aCleftR + .pi / 2
        cg.beginPath()
        cg.move(to: CGPoint(x: 500 - cos(tCleftR) * tipArm, y: cleftY + sin(tCleftR) * tipArm))
        cg.addLine(to: CGPoint(x: 500, y: cleftY))
        cg.addLine(to: CGPoint(x: 500 + cos(tCleftR) * tipArm, y: cleftY + sin(tCleftR) * tipArm))
        cg.strokePath()

        let txR = 698 + r * cos(aTanR), tyR = 360 + r * sin(aTanR)
        let ux = (txR - 500) / segLen, uy = (tyR - 884) / segLen
        cg.beginPath()
        cg.move(to: CGPoint(x: 500 - ux * tipArm, y: 884 + uy * tipArm))
        cg.addLine(to: CGPoint(x: 500, y: 884))
        cg.addLine(to: CGPoint(x: 500 + ux * tipArm, y: 884 + uy * tipArm))
        cg.strokePath()
        cg.restoreGState()
    }
}

struct RadarHeroWaveRing: Equatable, Sendable {
    let radius: Double
    let opacity: Double
}

enum RadarHeroWaveGeometry {
    static let ringSpacingFraction: Double = 0.1255
    static let strokeWidthFraction: Double = 0.0188
    static let centerYFraction: Double = 0.393
    static let cycleSeconds: Double = 2.78
    static let ringSlots: Int = 4

    static let fadeInEndFraction: Double = 0.045
    static let fadeOutStartFraction: Double = 0.375
    static let fadeOutEndFraction: Double = 0.455

    static func opacity(radiusFraction r: Double) -> Double {
        guard r > 0, r < fadeOutEndFraction else { return 0 }
        if r < fadeInEndFraction {
            let t = r / fadeInEndFraction
            return t * t * (3 - 2 * t)
        }
        if r <= fadeOutStartFraction {
            return 1.0
        }
        let t = (r - fadeOutStartFraction) / (fadeOutEndFraction - fadeOutStartFraction)
        let smooth = t * t * (3 - 2 * t)
        return max(0, 1.0 - smooth)
    }

    static func rings(elapsed: Double, width: Double, reduceMotion: Bool) -> [RadarHeroWaveRing] {
        guard width > 0 else { return [] }
        if reduceMotion {
            return [0.112, 0.239, 0.363].map { frac in
                RadarHeroWaveRing(radius: frac * width, opacity: 1.0)
            }
        }
        let normalized = (elapsed / cycleSeconds).truncatingRemainder(dividingBy: 1.0)
        let phase = normalized < 0 ? normalized + 1.0 : normalized
        return (0..<ringSlots).map { index in
            let frac = (phase + Double(index)) * ringSpacingFraction
            return RadarHeroWaveRing(radius: frac * width, opacity: opacity(radiusFraction: frac))
        }
    }
}

@MainActor
private enum RadarHeroWaveClock {
    static let clock = ForegroundAnimationClock()
}

struct RadarHeroWaveBackdrop: View {
    let theme: RadarPlaylistTheme
    let isActive: Bool
    var centerYFraction: Double = RadarHeroWaveGeometry.centerYFraction
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: reduceMotion || !isActive)) { _ in
            let elapsed = reduceMotion ? 0 : RadarHeroWaveClock.clock.elapsed()
            Canvas { context, size in
                context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(theme.paperRGB.color))
                let center = CGPoint(
                    x: size.width * 0.5,
                    y: size.height * centerYFraction
                )
                let lineWidth = max(1, size.width * RadarHeroWaveGeometry.strokeWidthFraction)
                let strokeColor = theme.strokeRGB.color
                let rings = RadarHeroWaveGeometry.rings(
                    elapsed: elapsed,
                    width: size.width,
                    reduceMotion: reduceMotion
                )
                for ring in rings where ring.opacity > 0.002 && ring.radius > 0.5 {
                    let rect = CGRect(
                        x: center.x - ring.radius,
                        y: center.y - ring.radius,
                        width: ring.radius * 2,
                        height: ring.radius * 2
                    )
                    context.stroke(
                        Path(ellipseIn: rect),
                        with: .color(strokeColor.opacity(ring.opacity)),
                        style: StrokeStyle(lineWidth: lineWidth)
                    )
                }
            }
        }
        .accessibilityHidden(true)
    }
}
