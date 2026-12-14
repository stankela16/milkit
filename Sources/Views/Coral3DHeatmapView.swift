import AppKit
import SwiftUI

/// High-craft GPU SwiftUI `Canvas` implementing the 2D ↔ 3D isometric prism heatmap
/// in `Primer Web coral-0`:
/// - Airy `~29°` architectural isometric geometry (`78%` cell width = crisp 22% gaps between towers)
///   so back rows remain legible even at rest.
/// - **Sticky 3D Orbit**: rotate freely with 2 fingers on trackpad or mouse drag (`yaw ±165°`, `pitch` to `~65°` bird's-eye);
///   the map stays parked where you leave it so you can hover & click every single historical day cleanly!
/// - **1-click `↺` Reset / Double-click** smoothly springs the camera back to hero rest (`0.0%` idle CPU).
/// - **Floating Callout Badge** directly above the hovered tower (`Nov 12 · $86.5`) with clean warm Coral highlight (no white roof, no dimming other towers).
public struct Coral3DHeatmapView: View {
    public let days: [DayActivity]
    public let weekCount: Int
    public let metric: HeatmapMetric
    public let is3D: Bool
    public let compact: Bool
    public let selectedDayID: String?
    public let spendPulseID: UUID?
    public let spendPulseIntensity: Double
    public let spendPulseColor: Color?
    public let onHoverDay: (DayActivity?) -> Void
    public let onSelectDay: (DayActivity) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var isHeatmapFocused: Bool

    @State private var morphFrom: Double
    @State private var morphTo: Double
    @State private var morphStart: Date = .distantPast
    @State private var morphDuration: Double = 0.72
    @State private var isMorphing = false
    @State private var isOrbitAnimating = false
    @State private var isCameraModified = false
    @State private var zoomPercent: Int = 100
    @State private var isHoveringHeatmap = false
    @State private var isHoveringHUD = false
    @State private var morphSettleTask: Task<Void, Never>?
    @State private var orbitSettleTask: Task<Void, Never>?
    @State private var orbitWatchdogTask: Task<Void, Never>?
    @State private var spendPulseStart: Date?
    @State private var spendPulseTask: Task<Void, Never>?
    @State private var activeSpendPulseIntensity: Double = 0.65
    @State private var activeSpendPulseColor: Color?
    @State private var orbitRig = HeatmapOrbitRig()
    @State private var cameraSnapRevision: Int = 0
    @State private var hoveredCellKey: String?
    @State private var focusedCellKey: String?
    @State private var canvasSize: CGSize = .zero
    @State private var cellCache = CellCache()

    public init(
        days: [DayActivity],
        weekCount: Int,
        metric: HeatmapMetric,
        is3D: Bool,
        compact: Bool = false,
        selectedDayID: String? = nil,
        spendPulseID: UUID? = nil,
        spendPulseIntensity: Double = 0,
        spendPulseColor: Color? = nil,
        onHoverDay: @escaping (DayActivity?) -> Void = { _ in },
        onSelectDay: @escaping (DayActivity) -> Void = { _ in }
    ) {
        let clampedWeeks = max(4, weekCount)
        self.days = days
        self.weekCount = clampedWeeks
        self.metric = metric
        self.is3D = is3D
        self.compact = compact
        self.selectedDayID = selectedDayID
        self.spendPulseID = spendPulseID
        self.spendPulseIntensity = spendPulseIntensity
        self.spendPulseColor = spendPulseColor
        self.onHoverDay = onHoverDay
        self.onSelectDay = onSelectDay

        let initialMorph = is3D ? 1.0 : 0.0
        self._morphFrom = State(initialValue: initialMorph)
        self._morphTo = State(initialValue: initialMorph)
    }

    @MainActor
    private final class CellCache {
        private var lastDays: [DayActivity]?
        private var lastWeekCount: Int = -1
        private var lastMetric: HeatmapMetric?
        private(set) var cells: [HeatmapGridCell] = []

        func resolve(
            days: [DayActivity],
            weekCount: Int,
            metric: HeatmapMetric
        ) -> [HeatmapGridCell] {
            if lastWeekCount == weekCount, lastMetric == metric, lastDays == days {
                return cells
            }
            let built = HeatmapProjection.buildCells(days: days, weekCount: weekCount, metric: metric)
            lastDays = days
            lastWeekCount = weekCount
            lastMetric = metric
            cells = built
            return built
        }
    }

    private var resolvedCells: [HeatmapGridCell] {
        cellCache.resolve(days: days, weekCount: weekCount, metric: metric)
    }

    private func morphProgress(at now: Date) -> Double {
        guard isMorphing else { return morphTo }
        let elapsed = now.timeIntervalSince(morphStart)
        if elapsed >= morphDuration {
            return morphTo
        }
        let t = max(0, min(1, elapsed / max(0.01, morphDuration)))
        return morphFrom + (morphTo - morphFrom) * t
    }

    private func easeInOutCubic(_ t: Double) -> Double {
        HeatmapProjection.easeInOutCubic(t)
    }

    private func easeOutCubic(_ t: Double) -> Double {
        HeatmapProjection.easeOutCubic(t)
    }

    private func calloutLabel(for activity: DayActivity) -> String {
        let dateStr = activity.date.formatted(.dateTime.month(.abbreviated).day())
        let valueStr: String = switch metric {
        case .usd: NumberFormatting.compactUSD(activity.costUSD)
        case .tokens: NumberFormatting.compactTokens(activity.totalTokens)
        case .sessions: "\(activity.sessions) sess"
        }
        return "\(dateStr) · \(valueStr)"
    }

    private var accessibilitySummary: String {
        let activeCount = resolvedCells.filter { $0.tier > 0 }.count
        let modeText = is3D ? "3D isometric view" : "2D calendar view"
        return "\(modeText), \(weekCount) weeks, \(activeCount) active days"
    }

    public var body: some View {
        let cells = resolvedCells
        let maxDiag = Double(max(1, (weekCount - 1) + 6))
        let tiers = CoralPalette.tiers(for: colorScheme)
        let shadowColor = CoralPalette.shadowTint(for: colorScheme)
        let isDark = colorScheme == .dark
        let highContrast = colorSchemeContrast == .increased
        let focusedKey = focusedCellKey.flatMap { key in cells.contains(where: { $0.id == key }) ? key : nil }
        let activeHoverID = hoveredCellKey ?? focusedKey
        let isPulsingSpend = spendPulseStart != nil
        let needsLoop = isMorphing || isOrbitAnimating || isPulsingSpend
        let pulseDuration: Double = reduceMotion ? 0.6 : 1.15
        let pulseTint = activeSpendPulseColor ?? CoralPalette.primaryAccent(for: colorScheme)
        let _ = cameraSnapRevision

        ZStack(alignment: .topLeading) {
            TimelineView(.animation(minimumInterval: 1.0 / 120.0, paused: !needsLoop)) { timeline in
                let p = morphProgress(at: timeline.date)
                let _ = {
                    if isOrbitAnimating {
                        _ = orbitRig.step(to: timeline.date)
                    }
                }()
                let easeP = easeInOutCubic(p)
                let yaw = orbitRig.yaw * easeP
                let pitchAdd = orbitRig.pitchAdd * easeP
                let zoom = CGFloat(1.0 + (orbitRig.zoom - 1.0) * easeP)
                let pan = CGPoint(x: orbitRig.panX * easeP, y: orbitRig.panY * easeP)
                let pulseProgress: Double? = spendPulseStart.flatMap { start in
                    let elapsed = timeline.date.timeIntervalSince(start)
                    guard elapsed >= 0, elapsed < pulseDuration else { return nil }
                    return elapsed / pulseDuration
                }

                Canvas(opaque: false, colorMode: .linear, rendersAsynchronously: false) { context, size in
                    let geom = HeatmapLayoutGeometry(
                        size: size,
                        weekCount: weekCount,
                        compact: compact,
                        cells: cells,
                        yaw: yaw,
                        pitchAdd: pitchAdd,
                        zoom: zoom,
                        pan: pan
                    )

                    // 1. Soft isometric ground shadow (blooms gently as board tilts into 3D)
                    let shadowAlpha = easeP * easeP
                    if shadowAlpha > 0.01 {
                        var shadowCtx = context
                        shadowCtx.opacity = shadowAlpha
                        shadowCtx.addFilter(.blur(radius: compact ? 14 : 22))
                        let shadowW = min(size.width * 1.6, geom.isoSpanWidth * 0.94)
                        let shadowRect = CGRect(
                            x: geom.isoCenterX - shadowW / 2.0,
                            y: geom.isoCenterY + geom.isoHeight * 0.14,
                            width: shadowW,
                            height: max(22, geom.isoHeight * 0.34)
                        )
                        shadowCtx.fill(Path(ellipseIn: shadowRect), with: .color(shadowColor))
                    }

                    // 2. Calendar-accurate 2D weekday labels (Mon / Wed / Fri) fading out as prisms rise
                    if !compact {
                        let lblAlpha = 1.0 - easeInOutCubic(min(1, p / 0.38))
                        if lblAlpha > 0.02 {
                            let lblColor = Color.secondary.opacity(0.85 * lblAlpha)
                            for (label, row) in [("M", 0), ("W", 2), ("F", 4)] {
                                let y = geom.flatOriginY + CGFloat(row) * geom.flatPitch + geom.flatCell * 0.5
                                context.draw(
                                    Text(label).font(.system(size: 10, weight: .semibold)).foregroundStyle(lblColor),
                                    at: CGPoint(x: max(12, geom.flatOriginX - 16), y: y)
                                )
                            }
                        }
                    }

                    // 3. Dynamically painter-sorted cells by rotated camera depth (exact 360° occlusion!)
                    let drawOrder: [HeatmapGridCell]
                    if abs(yaw) > 0.002 {
                        drawOrder = cells.sorted { a, b in
                            let da = geom.rotatedDepth(week: a.week, day: a.dayOfWeek)
                            let db = geom.rotatedDepth(week: b.week, day: b.dayOfWeek)
                            if abs(da - db) > 0.0001 { return da < db }
                            return a.week < b.week
                        }
                    } else {
                        drawOrder = cells
                    }

                    var hoveredCalloutTarget: (anchor: CGPoint, activity: DayActivity)?
                    let useContinuousMorph = !reduceMotion && p > 0.001 && p < 0.999
                    let morphFrame = useContinuousMorph ? geom.morphFrame(t: CGFloat(easeP), yaw: yaw) : nil

                    let show2DMicroLabels = geom.flatCell >= 16.5
                    let baseMicroFontSize = min(10.5, max(7.5, geom.flatCell * 0.39))

                    func drawMicroLabel(for cell: HeatmapGridCell, at pt: CGPoint, alpha: Double) {
                        guard show2DMicroLabels, alpha > 0.02, !cell.microLabel.isEmpty else { return }
                        let textColor: Color
                        if isDark {
                            textColor = (cell.tier <= 2)
                                ? Color.white.opacity(0.95 * alpha)
                                : CoralPalette.c900.color.opacity(0.92 * alpha)
                        } else {
                            textColor = (cell.tier <= 2)
                                ? CoralPalette.c900.color.opacity(0.90 * alpha)
                                : Color.white.opacity(0.96 * alpha)
                        }
                        let maxW = geom.flatCell - 2.0
                        var resolved = context.resolve(
                            Text(cell.microLabel)
                                .font(.system(size: baseMicroFontSize, weight: .bold, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle(textColor)
                        )
                        var measured = resolved.measure(in: size)
                        if measured.width > maxW {
                            let scaledSize = max(6.6, baseMicroFontSize * (maxW / max(1.0, measured.width)))
                            resolved = context.resolve(
                                Text(cell.microLabel)
                                    .font(.system(size: scaledSize, weight: .bold, design: .rounded))
                                    .monospacedDigit()
                                    .foregroundStyle(textColor)
                            )
                            measured = resolved.measure(in: size)
                            guard measured.width <= geom.flatCell - 0.5 else { return }
                        }
                        context.draw(resolved, at: pt, anchor: .center)
                    }

                    for cell in drawOrder {
                        let isHovered = (activeHoverID == cell.id) && !orbitRig.isInteracting && !isMorphing
                        let isSelected = (selectedDayID == cell.id)
                        let palette = tiers[cell.tier]

                        if let frame = morphFrame {
                            // Continuous single-geometry 3D camera tilt (90° overhead 2D square ↔ 29° isometric prism)
                            let waveDelay = (Double(cell.diag) / maxDiag) * 0.18
                            let extT = easeInOutCubic(min(1, max(0, (p - 0.16 - waveDelay) / (0.84 - waveDelay * 0.5))))
                            let baseH = geom.tierHeight(cell.tier)
                            let h = baseH * CGFloat(extT)

                            let center = frame.center(week: cell.week, day: cell.dayOfWeek, midWeek: geom.midWeek, midDay: geom.midDay)
                            let verts = frame.quadVertices(at: center)
                            let topVerts = h > 0.05 ? verts.map { CGPoint(x: $0.x, y: $0.y - h) } : verts

                            // Shaded front-facing side walls fade & rise seamlessly using exact same directional formula as rest
                            if h > 0.08 {
                                let wallAlpha = min(1.0, Double(h / 1.5))
                                var wallCtx = context
                                wallCtx.opacity = wallAlpha
                                for i in 0..<4 {
                                    let next = (i + 1) % 4
                                    let pA = verts[i]
                                    let pB = verts[next]
                                    let edgeDX = pB.x - pA.x
                                    guard edgeDX < -0.001 else { continue }

                                    let shadeFactor = HeatmapProjection.sideShadeFactor(edgeDX: edgeDX, edgeDY: pB.y - pA.y)

                                    var sidePath = Path()
                                    sidePath.move(to: topVerts[i])
                                    sidePath.addLine(to: topVerts[next])
                                    sidePath.addLine(to: pB)
                                    sidePath.addLine(to: pA)
                                    sidePath.closeSubpath()

                                    wallCtx.fill(sidePath, with: .color(palette.raw.scaled(shadeFactor).color))
                                }
                            }

                            let topPath = HeatmapProjection.roundedQuadPath(topVerts, radius: frame.cornerRadius)
                            if isDark && cell.tier == 4 && extT > 0.02 {
                                var glowCtx = context
                                let glowColor = CoralPalette.c300.color.opacity(0.38 * extT)
                                glowCtx.addFilter(.shadow(color: glowColor, radius: compact ? 4 : 6))
                                glowCtx.fill(topPath, with: .color(palette.top))
                            } else {
                                context.fill(topPath, with: .color(palette.top))
                            }
                            if isDark && cell.tier >= 3 && extT > 0.02 {
                                context.stroke(topPath, with: .color(.white.opacity(0.22 * extT)), lineWidth: 0.5)
                            }
                            if p < 0.22 {
                                let lblFade = 1.0 - easeInOutCubic(min(1.0, p / 0.20))
                                drawMicroLabel(for: cell, at: center, alpha: lblFade)
                            }
                            continue
                        }

                        let alpha2D = reduceMotion ? (1.0 - p) : (p <= 0.001 ? 1.0 : 0.0)
                        let alpha3D = reduceMotion ? p : (p >= 0.999 ? 1.0 : 0.0)
                        let todayPulseP: Double? = cell.isToday ? pulseProgress : nil

                        // Resting 2D rounded square (or Reduce Motion crossfade)
                        if alpha2D > 0.01 {
                            let flatPt = geom.flatCenter(week: cell.week, day: cell.dayOfWeek)
                            var lift: CGFloat = (isHovered || isSelected) ? 2.0 : 0
                            var expand2D: CGFloat = 0
                            if let pp = todayPulseP, !reduceMotion {
                                let rawPop = sin(pp * .pi * 2.0) * exp(-pp * 3.6) * activeSpendPulseIntensity
                                let popPos = max(0.0, rawPop)
                                lift = max(lift, CGFloat(min(2.4, popPos * 2.6)))
                                expand2D = CGFloat(min(1.5, popPos * 1.4))
                            }
                            let cellSide = geom.flatCell + expand2D * 2.0
                            let rect = CGRect(
                                x: flatPt.x - cellSide / 2,
                                y: flatPt.y - cellSide / 2 - lift,
                                width: cellSide,
                                height: cellSide
                            )
                            let cornerR = max(2.5, geom.flatCell * 0.22)
                            let rr = Path(roundedRect: rect, cornerRadius: cornerR, style: .continuous)
                            var ctx2D = context
                            ctx2D.opacity = alpha2D

                            // Expanding luminous coral border ring on live spend (2D mode)
                            if let pp = todayPulseP, !reduceMotion {
                                let ringExpand = CGFloat(easeOutCubic(pp)) * (compact ? 6.5 : 8.5)
                                let ringAlpha = pow(1.0 - pp, 1.75) * (0.72 + 0.22 * activeSpendPulseIntensity)
                                if ringAlpha > 0.01 {
                                    let ringRect = rect.insetBy(dx: -ringExpand, dy: -ringExpand)
                                    let ringPath = Path(
                                        roundedRect: ringRect,
                                        cornerRadius: cornerR + ringExpand * 0.45,
                                        style: .continuous
                                    )
                                    ctx2D.stroke(ringPath, with: .color(pulseTint.opacity(ringAlpha)), lineWidth: 1.4)
                                }
                            }

                            ctx2D.fill(rr, with: .color(palette.flat))

                            if let pp = todayPulseP {
                                let bloom = reduceMotion
                                    ? sin(pp * .pi) * 0.65
                                    : exp(-pp * 3.0) * (0.55 + 0.45 * activeSpendPulseIntensity)
                                if bloom > 0.01 {
                                    ctx2D.fill(rr, with: .color(pulseTint.opacity(bloom * (isDark ? 0.34 : 0.26))))
                                    let rim = isDark ? CoralPalette.c100.color : pulseTint
                                    ctx2D.stroke(rr, with: .color(rim.opacity(min(1.0, bloom * 0.92))), lineWidth: 1.4)
                                }
                            } else if isHovered || isSelected {
                                let rim = isDark ? CoralPalette.c200.color : CoralPalette.c700.color
                                ctx2D.stroke(rr, with: .color(rim), lineWidth: 1.4)
                            }
                            drawMicroLabel(
                                for: cell,
                                at: CGPoint(x: rect.midX, y: rect.midY),
                                alpha: alpha2D
                            )
                            if isHovered && alpha3D <= 0.5 {
                                hoveredCalloutTarget = (CGPoint(x: flatPt.x, y: rect.minY), cell.activity)
                            }
                        }

                        // Resting 3D rotated isometric prism (or Reduce Motion crossfade)
                        if alpha3D > 0.01 {
                            let baseH = geom.tierHeight(cell.tier)
                            let baseLift: CGFloat = isHovered ? geom.hoverLift : (isSelected ? geom.selectLift : 0)
                            let pulseLift: CGFloat
                            if let pp = todayPulseP, !reduceMotion {
                                let rawLift = sin(pp * .pi * 2.5) * exp(-pp * 3.8) * (4.5 * activeSpendPulseIntensity)
                                pulseLift = CGFloat(min(5.0, max(0.0, rawLift)))
                            } else {
                                pulseLift = 0
                            }
                            let lift: CGFloat = isHovered
                                ? max(baseLift, pulseLift)
                                : min(geom.hoverLift, baseLift + pulseLift)
                            let h = max(1.5, baseH) + lift * CGFloat(alpha3D)
                            let center = geom.isoCenter(week: cell.week, day: cell.dayOfWeek)

                            let verts = geom.diamondVertices(at: center) // [N, E, S, W] clockwise
                            let topVerts = verts.map { CGPoint(x: $0.x, y: $0.y - h) }

                            var ctx3D = context
                            ctx3D.opacity = alpha3D

                            // Expanding isometric diamond halo ring on the base floor around today's tower
                            if let pp = todayPulseP, !reduceMotion {
                                let ringScale = 1.0 + CGFloat(easeOutCubic(pp)) * (compact ? 0.92 : 1.12)
                                let ringAlpha = pow(1.0 - pp, 1.8) * (0.70 + 0.24 * activeSpendPulseIntensity)
                                if ringAlpha > 0.01 {
                                    let ringVerts = verts.map { v in
                                        CGPoint(
                                            x: center.x + (v.x - center.x) * ringScale,
                                            y: center.y + (v.y - center.y) * ringScale
                                        )
                                    }
                                    var ringPath = Path()
                                    ringPath.move(to: ringVerts[0])
                                    ringPath.addLine(to: ringVerts[1])
                                    ringPath.addLine(to: ringVerts[2])
                                    ringPath.addLine(to: ringVerts[3])
                                    ringPath.closeSubpath()
                                    ctx3D.stroke(
                                        ringPath,
                                        with: .color(pulseTint.opacity(ringAlpha)),
                                        lineWidth: compact ? 1.35 : 1.6
                                    )

                                    let innerScale = 1.0 + (ringScale - 1.0) * 0.55
                                    let innerVerts = verts.map { v in
                                        CGPoint(
                                            x: center.x + (v.x - center.x) * innerScale,
                                            y: center.y + (v.y - center.y) * innerScale
                                        )
                                    }
                                    var innerPath = Path()
                                    innerPath.move(to: innerVerts[0])
                                    innerPath.addLine(to: innerVerts[1])
                                    innerPath.addLine(to: innerVerts[2])
                                    innerPath.addLine(to: innerVerts[3])
                                    innerPath.closeSubpath()
                                    ctx3D.stroke(
                                        innerPath,
                                        with: .color(CoralPalette.c300.color.opacity(ringAlpha * 0.42)),
                                        lineWidth: 0.9
                                    )
                                }
                            }

                            // Draw front-facing side quads (edges moving right-to-left: pB.x < pA.x)
                            for i in 0..<4 {
                                let next = (i + 1) % 4
                                let pA = verts[i]
                                let pB = verts[next]
                                let edgeDX = pB.x - pA.x
                                guard edgeDX < -0.001 else { continue }

                                let shadeFactor = HeatmapProjection.sideShadeFactor(edgeDX: edgeDX, edgeDY: pB.y - pA.y)

                                var sidePath = Path()
                                sidePath.move(to: topVerts[i])
                                sidePath.addLine(to: topVerts[next])
                                sidePath.addLine(to: pB)
                                sidePath.addLine(to: pA)
                                sidePath.closeSubpath()

                                let sideRGB = isHovered
                                    ? palette.raw.scaled(min(1.0, shadeFactor * 1.12))
                                    : palette.raw.scaled(shadeFactor)
                                ctx3D.fill(sidePath, with: .color(sideRGB.color))
                            }

                            // Top face diamond — stays in its own warm Coral palette (zero white roof!)
                            var topPath = Path()
                            topPath.move(to: topVerts[0])
                            topPath.addLine(to: topVerts[1])
                            topPath.addLine(to: topVerts[2])
                            topPath.addLine(to: topVerts[3])
                            topPath.closeSubpath()

                            let topFillColor: Color
                            if isHovered {
                                if cell.tier == 0 {
                                    topFillColor = isDark ? CoralPalette.c700.color.opacity(0.80) : CoralPalette.c200.color
                                } else {
                                    topFillColor = palette.raw.scaled(isDark ? 1.10 : 1.08).color
                                }
                            } else {
                                topFillColor = palette.top
                            }

                            let pulseBloom: Double = {
                                guard let pp = todayPulseP else { return 0 }
                                return reduceMotion
                                    ? sin(pp * .pi) * 0.65
                                    : exp(-pp * 3.0) * (0.55 + 0.45 * activeSpendPulseIntensity)
                            }()

                            if pulseBloom > 0.01 && !reduceMotion {
                                var glowCtx = ctx3D
                                let glowAlpha = pulseBloom * (isDark ? 0.78 : 0.48)
                                glowCtx.addFilter(.shadow(color: pulseTint.opacity(glowAlpha), radius: compact ? 5.5 : 8))
                                glowCtx.fill(topPath, with: .color(topFillColor))
                                ctx3D.fill(topPath, with: .color(pulseTint.opacity(pulseBloom * (isDark ? 0.38 : 0.28))))
                            } else if isDark && (cell.tier == 4 || isHovered) {
                                var glowCtx = ctx3D
                                let glowColor = isHovered ? CoralPalette.c300.color.opacity(0.55) : CoralPalette.c300.color.opacity(0.38)
                                glowCtx.addFilter(.shadow(color: glowColor, radius: compact ? 4 : 6))
                                glowCtx.fill(topPath, with: .color(topFillColor))
                            } else {
                                ctx3D.fill(topPath, with: .color(topFillColor))
                                if pulseBloom > 0.01 {
                                    ctx3D.fill(topPath, with: .color(pulseTint.opacity(pulseBloom * 0.22)))
                                }
                            }

                            if pulseBloom > 0.01 {
                                let pulseRim = isDark ? CoralPalette.c100.color : pulseTint
                                ctx3D.stroke(
                                    topPath,
                                    with: .color(pulseRim.opacity(min(1.0, pulseBloom * 0.92))),
                                    lineWidth: 1.25
                                )
                            } else if isHovered || isSelected {
                                let rimColor = isDark ? CoralPalette.c200.color.opacity(0.88) : CoralPalette.c700.color.opacity(0.88)
                                ctx3D.stroke(topPath, with: .color(rimColor), lineWidth: isHovered ? 1.2 : 1.0)
                            } else if isDark && cell.tier >= 3 {
                                ctx3D.stroke(topPath, with: .color(.white.opacity(0.22)), lineWidth: 0.5)
                            }

                            if isHovered && alpha3D > 0.5 {
                                let topMostY = min(min(topVerts[0].y, topVerts[1].y), min(topVerts[2].y, topVerts[3].y))
                                hoveredCalloutTarget = (CGPoint(x: center.x, y: topMostY), cell.activity)
                            }
                        }
                    }

                    // 4. Crisp Floating Data Callout directly above the hovered tower (always topmost in Z-order)
                    if let callout = hoveredCalloutTarget {
                        let labelText = calloutLabel(for: callout.activity)
                        let resolved = context.resolve(
                            Text(labelText)
                                .font(.system(size: compact ? 10.5 : 11, weight: .semibold, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle(
                                    highContrast
                                        ? (isDark ? Color.white : Color.black)
                                        : (isDark ? Color.white : Color.black.opacity(0.92))
                                )
                        )
                        let textSize = resolved.measure(in: size)
                        let pillW = textSize.width + 16
                        let pillH: CGFloat = compact ? 20 : 22
                        let stemH: CGFloat = 10

                        // Keep callout & anchor strictly inside Canvas bounds (even when zoomed in)
                        let anchorX = min(max(callout.anchor.x, 6), size.width - 6)
                        let anchorY = min(max(callout.anchor.y, 6), size.height - 6)
                        let pillCenterX = min(max(anchorX, pillW / 2 + 6), size.width - pillW / 2 - 6)
                        let rawPillBottom = anchorY - stemH
                        let pillTopY = max(4, rawPillBottom - pillH)
                        let pillRect = CGRect(
                            x: pillCenterX - pillW / 2,
                            y: pillTopY,
                            width: pillW,
                            height: pillH
                        )

                        let accent = CoralPalette.primaryAccent(for: colorScheme)

                        // Connecting stem + tiny anchor dot on the tower roof
                        if anchorY > pillRect.maxY + 2 {
                            var stem = Path()
                            stem.move(to: CGPoint(x: anchorX, y: anchorY))
                            stem.addLine(to: CGPoint(x: anchorX, y: pillRect.maxY))
                            context.stroke(
                                stem,
                                with: .color(accent.opacity(highContrast ? 0.95 : 0.78)),
                                lineWidth: highContrast ? 1.25 : 1.0
                            )
                        }
                        let dotRect = CGRect(x: anchorX - 2, y: anchorY - 2, width: 4, height: 4)
                        context.fill(Path(ellipseIn: dotRect), with: .color(accent))

                        // High-contrast floating pill with subtle shadow & Increase Contrast support
                        let pillPath = Path(roundedRect: pillRect, cornerRadius: pillH / 2, style: .continuous)
                        var pillShadowCtx = context
                        pillShadowCtx.addFilter(.shadow(color: Color.black.opacity(isDark ? 0.45 : 0.18), radius: 5, y: 2))
                        let pillFillColor = highContrast
                            ? (isDark ? Color(red: 0.08, green: 0.07, blue: 0.08) : Color.white)
                            : (isDark ? Color(red: 0.13, green: 0.12, blue: 0.13).opacity(0.95) : Color.white.opacity(0.96))
                        pillShadowCtx.fill(pillPath, with: .color(pillFillColor))
                        context.stroke(
                            pillPath,
                            with: .color(accent.opacity(highContrast ? 0.95 : 0.55)),
                            lineWidth: highContrast ? 1.5 : 0.9
                        )
                        context.draw(resolved, at: CGPoint(x: pillRect.midX, y: pillRect.midY))
                    }
                }
                .clipped()
                .background(
                    GeometryReader { proxy in
                        Color.clear
                            .onAppear { canvasSize = proxy.size }
                            .onChange(of: proxy.size) { _, newSize in canvasSize = newSize }
                    }
                )
                .overlay {
                    HeatmapOrbitEventCatcher(
                        allowVerticalTwoFingerOrbit: compact,
                        is3DActive: is3D,
                        isCameraModified: isCameraModified,
                        onHoverMove: { pt in
                            if !isHoveringHeatmap {
                                isHoveringHeatmap = true
                            }
                            guard !isMorphing, !orbitRig.isInteracting, !isHoveringHUD else {
                                clearHoverState()
                                return
                            }
                            let curYaw = orbitRig.yaw * easeP
                            let curPitch = orbitRig.pitchAdd * easeP
                            let curZoom = CGFloat(1.0 + (orbitRig.zoom - 1.0) * easeP)
                            let curPan = CGPoint(x: orbitRig.panX * easeP, y: orbitRig.panY * easeP)
                            let hit = HeatmapProjection.hitTest(
                                point: pt,
                                cells: cells,
                                size: canvasSize,
                                weekCount: weekCount,
                                compact: compact,
                                progress: p,
                                yaw: curYaw,
                                pitchAdd: curPitch,
                                zoom: curZoom,
                                pan: curPan
                            )
                            if hit?.id != hoveredCellKey {
                                hoveredCellKey = hit?.id
                                if hit != nil {
                                    SoundEngine.shared.play(.hoverTick)
                                }
                                onHoverDay(hit?.activity)
                            }
                        },
                        onHoverExit: { leftBounds in
                            clearHoverState()
                            if leftBounds && isHoveringHeatmap {
                                isHoveringHeatmap = false
                            }
                        },
                        onClick: { pt in
                            let currentP = morphProgress(at: Date())
                            let eP = easeInOutCubic(currentP)
                            if let hit = HeatmapProjection.hitTest(
                                point: pt,
                                cells: cells,
                                size: canvasSize,
                                weekCount: weekCount,
                                compact: compact,
                                progress: currentP,
                                yaw: orbitRig.yaw * eP,
                                pitchAdd: orbitRig.pitchAdd * eP,
                                zoom: CGFloat(1.0 + (orbitRig.zoom - 1.0) * eP),
                                pan: CGPoint(x: orbitRig.panX * eP, y: orbitRig.panY * eP)
                            ) {
                                SoundEngine.shared.play(.click)
                                onSelectDay(hit.activity)
                            }
                        },
                        onDoubleClick: {
                            if isCameraModified {
                                resetOrbitToOrigin()
                                return true
                            }
                            return false
                        },
                        onOrbitDelta: { dx, dy in
                            guard is3D else { return }
                            clearHoverState()
                            orbitSettleTask?.cancel()
                            orbitRig.applyDelta(dx: dx, dy: dy)
                            syncCameraHUDState()
                            startOrbitLoopIfNeeded()
                            armOrbitWatchdog()
                        },
                        onPanDelta: { dx, dy in
                            guard is3D, orbitRig.targetZoom > 1.01 else { return false }
                            clearHoverState()
                            orbitSettleTask?.cancel()
                            orbitRig.applyPan(dx: dx, dy: dy, canvasSize: canvasSize)
                            syncCameraHUDState()
                            startOrbitLoopIfNeeded()
                            armOrbitWatchdog()
                            return true
                        },
                        onZoomFactor: { factor, anchor in
                            guard is3D else { return }
                            clearHoverState()
                            orbitSettleTask?.cancel()
                            orbitRig.applyZoom(factor: factor, anchor: anchor, canvasSize: canvasSize, continuous: true)
                            syncCameraHUDState()
                            startOrbitLoopIfNeeded()
                            armOrbitWatchdog()
                        },
                        onSmartMagnify: { anchor in
                            guard is3D else { return }
                            SoundEngine.shared.play(.click)
                            if orbitRig.isZoomed {
                                applyZoomStep(targetFactor: 1.0 / max(0.1, orbitRig.targetZoom), anchor: nil)
                            } else {
                                applyZoomStep(targetFactor: 1.65, anchor: anchor)
                            }
                        },
                        onOrbitEnd: {
                            settleStickyOrbit()
                        }
                    )
                }
            }

            // Discreet macOS Camera HUD pill (− / zoom% / + / ↺ Reset): visible on hover or whenever transformed
            if is3D && (isHoveringHeatmap || isCameraModified) {
                cameraHUD(isDark: isDark, highContrast: highContrast)
                    .padding(4)
                    .transition(.opacity.combined(with: .scale(scale: 0.94, anchor: .topLeading)))
            }
        }
        .onHover { hovering in
            isHoveringHeatmap = hovering
        }
        .animation(reduceMotion ? .none : .easeOut(duration: 0.16), value: isCameraModified)
        .animation(reduceMotion ? .none : .easeOut(duration: 0.16), value: isHoveringHeatmap)
        .focusable()
        .focused($isHeatmapFocused)
        .focusEffectDisabled()
        .onChange(of: isHeatmapFocused) { _, focused in
            if !focused && focusedCellKey != nil {
                focusedCellKey = nil
                if hoveredCellKey == nil {
                    onHoverDay(nil)
                }
            }
        }
        .onChange(of: spendPulseID) { oldID, newID in
            guard let newID, newID != oldID else { return }
            let duration: Double = reduceMotion ? 0.6 : 1.15
            activeSpendPulseIntensity = min(1.0, max(0.25, spendPulseIntensity > 0 ? spendPulseIntensity : 0.65))
            activeSpendPulseColor = spendPulseColor
            spendPulseStart = Date()
            spendPulseTask?.cancel()
            spendPulseTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(Int((duration + 0.05) * 1000)))
                guard !Task.isCancelled else { return }
                spendPulseStart = nil
            }
        }
        .onKeyPress(.leftArrow) { stepFocusedDay(by: -7); return .handled }
        .onKeyPress(.rightArrow) { stepFocusedDay(by: 7); return .handled }
        .onKeyPress(.upArrow) { stepFocusedDay(by: -1); return .handled }
        .onKeyPress(.downArrow) { stepFocusedDay(by: 1); return .handled }
        .onKeyPress(.return) { activateFocusedDay(); return .handled }
        .onKeyPress(.space) { activateFocusedDay(); return .handled }
        .onKeyPress(characters: CharacterSet(charactersIn: "+=")) { _ in
            guard is3D else { return .ignored }
            stepZoom(inward: true)
            return .handled
        }
        .onKeyPress(characters: CharacterSet(charactersIn: "-_")) { _ in
            guard is3D else { return .ignored }
            stepZoom(inward: false)
            return .handled
        }
        .onKeyPress(characters: CharacterSet(charactersIn: "0")) { _ in
            guard is3D && isCameraModified else { return .ignored }
            resetOrbitToOrigin()
            return .handled
        }
        .onChange(of: days) { _, newDays in
            syncSelectionAfterDataChange(days: newDays, weekCount: weekCount, metric: metric)
        }
        .onChange(of: weekCount) { _, newWeeks in
            clearHoverState()
            syncSelectionAfterDataChange(days: days, weekCount: newWeeks, metric: metric)
        }
        .onChange(of: metric) { _, newMetric in
            syncSelectionAfterDataChange(days: days, weekCount: weekCount, metric: newMetric)
        }
        .onChange(of: is3D) { _, newValue in
            clearHoverState()
            if !newValue {
                orbitWatchdogTask?.cancel()
                if isCameraModified {
                    resetOrbitToOrigin(silent: true)
                } else if isOrbitAnimating || orbitRig.isInteracting {
                    orbitSettleTask?.cancel()
                    orbitRig.snapToRest()
                    isOrbitAnimating = false
                    cameraSnapRevision &+= 1
                }
            }
            SoundEngine.shared.play(newValue ? .morph3D : .morph2D)
            let now = Date()
            let duration = reduceMotion ? 0.18 : 0.62
            morphFrom = morphProgress(at: now)
            morphTo = newValue ? 1.0 : 0.0
            morphDuration = duration
            morphStart = now
            isMorphing = true
            morphSettleTask?.cancel()
            morphSettleTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(Int((duration + 0.06) * 1000)))
                guard !Task.isCancelled else { return }
                isMorphing = false
            }
        }
        .onDisappear {
            morphSettleTask?.cancel()
            orbitSettleTask?.cancel()
            orbitWatchdogTask?.cancel()
            spendPulseTask?.cancel()
            isMorphing = false
            isOrbitAnimating = false
            spendPulseStart = nil
            focusedCellKey = nil
            isCameraModified = false
            zoomPercent = 100
            isHoveringHeatmap = false
            isHoveringHUD = false
            orbitRig.snapToRest()
            clearHoverState()
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Coral Activity Heatmap")
        .accessibilityValue(accessibilitySummary)
        .accessibilityHint(
            compact
                ? "Drag or two-finger slide to orbit, click widget then pinch on trackpad or use Command or Option scroll or mouse wheel to zoom, Shift-drag to pan when zoomed, and double-click to reset"
                : "Drag or two-finger slide to orbit, pinch on trackpad or scroll mouse wheel to zoom, Shift-drag to pan when zoomed, and double-click to reset"
        )
        .accessibilityAddTraits(.isButton)
    }

    // MARK: - Compact Floating 3D Camera Controls (− / Zoom% / + / ↺ Reset)

    @ViewBuilder
    private func cameraHUD(isDark: Bool, highContrast: Bool) -> some View {
        let canZoomOut = zoomPercent > Int((HeatmapOrbitRig.minZoom * 100).rounded()) + 1
        let canZoomIn = zoomPercent < Int((HeatmapOrbitRig.maxZoom * 100).rounded()) - 1
        let zoomOutHelp = compact
            ? "Zoom out (click widget then pinch, ⌘/⌥-scroll, mouse wheel, or −)"
            : "Zoom out (pinch, mouse wheel, or −)"
        let zoomInHelp = compact
            ? "Zoom in (click widget then pinch, ⌘/⌥-scroll, mouse wheel, or +)"
            : "Zoom in (pinch, mouse wheel, or +)"

        HStack(spacing: 2) {
            CameraHUDButton(
                isEnabled: canZoomOut,
                helpText: zoomOutHelp,
                accessibilityLabel: "Zoom out 3D heatmap",
                action: { stepZoom(inward: false) }
            ) {
                Image(systemName: "minus")
                    .font(.system(size: 9.5, weight: .bold))
                    .frame(width: 20, height: 20)
            }

            if zoomPercent != 100 {
                CameraHUDButton(
                    isEnabled: true,
                    helpText: "Reset zoom to 100%",
                    accessibilityLabel: "Zoom level \(zoomPercent) percent, click to reset zoom",
                    action: {
                        SoundEngine.shared.play(.hoverTick)
                        applyZoomStep(targetFactor: 1.0 / max(0.1, orbitRig.targetZoom), anchor: nil)
                    }
                ) {
                    Text("\(zoomPercent)%")
                        .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .padding(.horizontal, 4)
                        .frame(height: 20)
                }
            }

            CameraHUDButton(
                isEnabled: canZoomIn,
                helpText: zoomInHelp,
                accessibilityLabel: "Zoom in 3D heatmap",
                action: { stepZoom(inward: true) }
            ) {
                Image(systemName: "plus")
                    .font(.system(size: 9.5, weight: .bold))
                    .frame(width: 20, height: 20)
            }

            if isCameraModified {
                Rectangle()
                    .fill(Color.primary.opacity(0.14))
                    .frame(width: 1, height: 12)
                    .padding(.horizontal, 2)

                CameraHUDButton(
                    isEnabled: true,
                    helpText: "Reset 3D angle & zoom (or double-click map)",
                    accessibilityLabel: "Reset 3D camera angle and zoom",
                    action: { resetOrbitToOrigin() }
                ) {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.counterclockwise")
                            .font(.system(size: 9.5, weight: .semibold))
                        if !compact {
                            Text("Reset")
                                .font(.system(size: 10, weight: .semibold, design: .rounded))
                        }
                    }
                    .padding(.horizontal, compact ? 4 : 6)
                    .frame(height: 20)
                }
            }
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 2)
        .background(Color(nsColor: .controlBackgroundColor).opacity(isDark ? 0.84 : 0.92), in: Capsule())
        .overlay(
            Capsule().strokeBorder(
                Color.primary.opacity(highContrast ? 0.34 : 0.14),
                lineWidth: highContrast ? 1.25 : 0.75
            )
        )
        .contentShape(Capsule())
        .onHover { hovering in
            isHoveringHUD = hovering
            if hovering {
                clearHoverState()
            }
        }
        .onDisappear {
            isHoveringHUD = false
        }
    }

    // MARK: - Sticky Orbit & Zoom Settle / Explicit Spring Reset (0.0% Idle CPU)

    private func syncCameraHUDState() {
        let modified = orbitRig.isOffsetFromRest
        if modified != isCameraModified {
            isCameraModified = modified
        }
        let pct = orbitRig.zoomPercent
        if pct != zoomPercent {
            zoomPercent = pct
        }
    }

    private func startOrbitLoopIfNeeded() {
        if !isOrbitAnimating {
            orbitRig.resetTiming()
            isOrbitAnimating = true
        }
    }

    private func armOrbitWatchdog() {
        orbitWatchdogTask?.cancel()
        orbitWatchdogTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(450))
            guard !Task.isCancelled else { return }
            if orbitRig.isInteracting {
                settleStickyOrbit()
            }
        }
    }

    private func stepZoom(inward: Bool) {
        SoundEngine.shared.play(.hoverTick)
        applyZoomStep(targetFactor: inward ? 1.28 : (1.0 / 1.28), anchor: nil)
    }

    private func applyZoomStep(targetFactor: Double, anchor: CGPoint?) {
        clearHoverState()
        orbitRig.applyZoom(factor: targetFactor, anchor: anchor, canvasSize: canvasSize, continuous: false)
        syncCameraHUDState()
        if reduceMotion {
            orbitWatchdogTask?.cancel()
            orbitSettleTask?.cancel()
            orbitRig.snapToTarget()
            isOrbitAnimating = false
            cameraSnapRevision &+= 1
            return
        }
        startOrbitLoopIfNeeded()
        settleStickyOrbit()
    }

    private func settleStickyOrbit() {
        orbitWatchdogTask?.cancel()
        orbitRig.finishInteraction()
        syncCameraHUDState()
        guard isOrbitAnimating else { return }
        orbitSettleTask?.cancel()
        orbitSettleTask = Task { @MainActor in
            // Let exponential follow finish settling cleanly at parked angle/zoom, then pause TimelineView (0% CPU)
            try? await Task.sleep(for: .milliseconds(340))
            guard !Task.isCancelled else { return }
            if !orbitRig.isInteracting && !orbitRig.isResettingToOrigin {
                orbitRig.snapToTarget()
                isOrbitAnimating = false
            }
        }
    }

    private func resetOrbitToOrigin(silent: Bool = false) {
        if !silent {
            SoundEngine.shared.play(.click)
        }
        clearHoverState()
        orbitWatchdogTask?.cancel()
        orbitSettleTask?.cancel()
        isCameraModified = false
        zoomPercent = 100
        if reduceMotion {
            orbitRig.snapToRest()
            isOrbitAnimating = false
            cameraSnapRevision &+= 1
            return
        }
        orbitRig.resetToOrigin()
        orbitRig.resetTiming()
        isOrbitAnimating = true
        orbitSettleTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(800))
            guard !Task.isCancelled else { return }
            if !orbitRig.isInteracting {
                orbitRig.snapToRest()
                isOrbitAnimating = false
            }
        }
    }

    private func syncSelectionAfterDataChange(days: [DayActivity], weekCount: Int, metric: HeatmapMetric) {
        let updated = cellCache.resolve(days: days, weekCount: weekCount, metric: metric)
        if let hoveredKey = hoveredCellKey {
            if let refreshed = updated.first(where: { $0.id == hoveredKey }) {
                onHoverDay(refreshed.activity)
            } else {
                clearHoverState()
            }
        }
        if let focusedKey = focusedCellKey {
            if let refreshed = updated.first(where: { $0.id == focusedKey }) {
                if hoveredCellKey == nil {
                    onHoverDay(refreshed.activity)
                }
            } else {
                focusedCellKey = nil
                if hoveredCellKey == nil {
                    onHoverDay(nil)
                }
            }
        }
    }

    private func clearHoverState() {
        if hoveredCellKey != nil {
            hoveredCellKey = nil
            onHoverDay(nil)
        }
    }

    private func stepFocusedDay(by delta: Int) {
        let cells = resolvedCells
        guard !cells.isEmpty else { return }
        let chronological = cells.sorted { ($0.week * 7 + $0.dayOfWeek) < ($1.week * 7 + $1.dayOfWeek) }
        let currentChronIdx: Int
        if let key = focusedCellKey,
           let existingIdx = chronological.firstIndex(where: { $0.id == key }) {
            currentChronIdx = existingIdx
        } else {
            currentChronIdx = chronological.count - 1
        }
        let nextChronIdx = max(0, min(chronological.count - 1, currentChronIdx + delta))
        let target = chronological[nextChronIdx]
        focusedCellKey = target.id
        onHoverDay(target.activity)
    }

    private func activateFocusedDay() {
        guard let key = focusedCellKey,
              let cell = resolvedCells.first(where: { $0.id == key }) else { return }
        SoundEngine.shared.play(.click)
        onSelectDay(cell.activity)
    }
}

// MARK: - Native Camera HUD Button

private struct CameraHUDButton<Label: View>: View {
    let isEnabled: Bool
    let helpText: String
    let accessibilityLabel: String
    let action: () -> Void
    @ViewBuilder let label: () -> Label

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            label()
                .foregroundStyle(isEnabled ? Color.primary.opacity(isHovered ? 1.0 : 0.86) : Color.secondary.opacity(0.4))
                .background(
                    isHovered && isEnabled ? Color.primary.opacity(0.11) : Color.clear,
                    in: Capsule()
                )
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .onHover { isHovered = $0 }
        .help(helpText)
        .accessibilityLabel(accessibilityLabel)
    }
}

// MARK: - AppKit Trackpad 2-Finger Orbit, Pinch Zoom & Mouse-Drag Event Catcher

private struct HeatmapOrbitEventCatcher: NSViewRepresentable {
    let allowVerticalTwoFingerOrbit: Bool
    let is3DActive: Bool
    let isCameraModified: Bool
    let onHoverMove: (CGPoint) -> Void
    let onHoverExit: (Bool) -> Void
    let onClick: (CGPoint) -> Void
    let onDoubleClick: () -> Bool
    let onOrbitDelta: (CGFloat, CGFloat) -> Void
    let onPanDelta: (CGFloat, CGFloat) -> Bool
    let onZoomFactor: (Double, CGPoint) -> Void
    let onSmartMagnify: (CGPoint) -> Void
    let onOrbitEnd: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            onHoverMove: onHoverMove,
            onHoverExit: onHoverExit,
            onClick: onClick,
            onDoubleClick: onDoubleClick,
            onOrbitDelta: onOrbitDelta,
            onPanDelta: onPanDelta,
            onZoomFactor: onZoomFactor,
            onSmartMagnify: onSmartMagnify,
            onOrbitEnd: onOrbitEnd
        )
    }

    func makeNSView(context: Context) -> OrbitInteractionNSView {
        let view = OrbitInteractionNSView()
        view.coordinator = context.coordinator
        view.allowVerticalTwoFingerOrbit = allowVerticalTwoFingerOrbit
        view.is3DActive = is3DActive
        view.isCameraModified = isCameraModified
        return view
    }

    func updateNSView(_ nsView: OrbitInteractionNSView, context: Context) {
        context.coordinator.onHoverMove = onHoverMove
        context.coordinator.onHoverExit = onHoverExit
        context.coordinator.onClick = onClick
        context.coordinator.onDoubleClick = onDoubleClick
        context.coordinator.onOrbitDelta = onOrbitDelta
        context.coordinator.onPanDelta = onPanDelta
        context.coordinator.onZoomFactor = onZoomFactor
        context.coordinator.onSmartMagnify = onSmartMagnify
        context.coordinator.onOrbitEnd = onOrbitEnd
        nsView.allowVerticalTwoFingerOrbit = allowVerticalTwoFingerOrbit
        nsView.is3DActive = is3DActive
        nsView.isCameraModified = isCameraModified
    }

    static func dismantleNSView(_ nsView: OrbitInteractionNSView, coordinator: Coordinator) {
        nsView.teardownMonitors()
    }

    @MainActor
    final class Coordinator {
        var onHoverMove: (CGPoint) -> Void
        var onHoverExit: (Bool) -> Void
        var onClick: (CGPoint) -> Void
        var onDoubleClick: () -> Bool
        var onOrbitDelta: (CGFloat, CGFloat) -> Void
        var onPanDelta: (CGFloat, CGFloat) -> Bool
        var onZoomFactor: (Double, CGPoint) -> Void
        var onSmartMagnify: (CGPoint) -> Void
        var onOrbitEnd: () -> Void

        init(
            onHoverMove: @escaping (CGPoint) -> Void,
            onHoverExit: @escaping (Bool) -> Void,
            onClick: @escaping (CGPoint) -> Void,
            onDoubleClick: @escaping () -> Bool,
            onOrbitDelta: @escaping (CGFloat, CGFloat) -> Void,
            onPanDelta: @escaping (CGFloat, CGFloat) -> Bool,
            onZoomFactor: @escaping (Double, CGPoint) -> Void,
            onSmartMagnify: @escaping (CGPoint) -> Void,
            onOrbitEnd: @escaping () -> Void
        ) {
            self.onHoverMove = onHoverMove
            self.onHoverExit = onHoverExit
            self.onClick = onClick
            self.onDoubleClick = onDoubleClick
            self.onOrbitDelta = onOrbitDelta
            self.onPanDelta = onPanDelta
            self.onZoomFactor = onZoomFactor
            self.onSmartMagnify = onSmartMagnify
            self.onOrbitEnd = onOrbitEnd
        }
    }
}

private final class OrbitInteractionNSView: NSView {
    weak var coordinator: HeatmapOrbitEventCatcher.Coordinator?
    var allowVerticalTwoFingerOrbit: Bool = true
    var is3DActive: Bool = true {
        didSet {
            if oldValue && !is3DActive {
                resetGestureTracking()
            }
        }
    }
    var isCameraModified: Bool = false

    private var trackingArea: NSTrackingArea?
    private nonisolated(unsafe) var localGestureMonitor: Any?
    private var lastHandledMagnifyTimestamp: TimeInterval = -1
    private var isTwoFingerOrbiting = false
    private var isMagnifying = false
    private var isModifierZooming = false
    private var wheelReleaseTask: Task<Void, Never>?
    private var pendingClickTask: Task<Void, Never>?

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    deinit {
        if let monitor = localGestureMonitor {
            NSEvent.removeMonitor(monitor)
        }
    }

    private func resetGestureTracking() {
        isTwoFingerOrbiting = false
        isMagnifying = false
        isModifierZooming = false
        wheelReleaseTask?.cancel()
        wheelReleaseTask = nil
        pendingClickTask?.cancel()
        pendingClickTask = nil
    }

    func teardownMonitors() {
        resetGestureTracking()
        if let monitor = localGestureMonitor {
            NSEvent.removeMonitor(monitor)
            localGestureMonitor = nil
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            teardownMonitors()
        } else {
            installLocalGestureMonitorIfNeeded()
            updateTrackingAreas()
        }
    }

    /// Intercepts trackpad pinch (`.magnify`) and 2-finger double-tap (`.smartMagnify`) at the
    /// `NSApplication` level BEFORE `NSHostingView`, `NSScrollView`, or `NSGlassEffectView` can swallow them.
    private func installLocalGestureMonitorIfNeeded() {
        guard localGestureMonitor == nil else { return }
        localGestureMonitor = NSEvent.addLocalMonitorForEvents(matching: [.magnify, .smartMagnify]) { [weak self] event in
            guard let self else { return event }
            return self.interceptGestureEvent(event)
        }
    }

    private func interceptGestureEvent(_ event: NSEvent) -> NSEvent? {
        if isMagnifying && event.type == .magnify && (event.phase == .ended || event.phase == .cancelled) {
            isMagnifying = false
            lastHandledMagnifyTimestamp = event.timestamp
            wheelReleaseTask?.cancel()
            coordinator?.onOrbitEnd()
            return event
        }

        guard is3DActive,
              let win = window,
              win.isVisible,
              !isHiddenOrHasHiddenAncestor else {
            return event
        }

        // Route strictly to the topmost visible window under the cursor (works for both Dashboard and Desktop Widget)
        let screenPt = NSEvent.mouseLocation
        let topWinNum = NSWindow.windowNumber(at: screenPt, belowWindowWithWindowNumber: 0)
        if topWinNum != win.windowNumber {
            guard event.window === win, NSApp.window(withWindowNumber: topWinNum) == nil else {
                return event
            }
        }

        let winPt = win.convertPoint(fromScreen: screenPt)
        let localPt = convert(winPt, from: nil)
        guard bounds.contains(localPt) else { return event }

        if event.type == .magnify {
            handleMagnify(event, at: localPt)
            return nil
        }
        if event.type == .smartMagnify {
            handleSmartMagnify(event, at: localPt)
            return nil
        }
        return event
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        var options: NSTrackingArea.Options = [.mouseEnteredAndExited, .mouseMoved, .inVisibleRect]
        if window is NSPanel {
            options.insert(.activeAlways)
        } else {
            options.insert(.activeInKeyWindow)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: options,
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        self.trackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        guard let win = window else { return }
        if win is NSPanel {
            let topWinNum = NSWindow.windowNumber(at: NSEvent.mouseLocation, belowWindowWithWindowNumber: 0)
            guard topWinNum == win.windowNumber else {
                coordinator?.onHoverExit(true)
                return
            }
        }
        guard win.contentView?.hitTest(event.locationInWindow) === self else {
            coordinator?.onHoverExit(false)
            return
        }
        let pt = convert(event.locationInWindow, from: nil)
        coordinator?.onHoverMove(pt)
    }

    override func mouseExited(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        let leftBounds = !bounds.contains(pt)
        coordinator?.onHoverExit(leftBounds)
    }

    // MARK: - Trackpad Pinch-to-Zoom & 2-Finger Smart Magnify

    override func magnify(with event: NSEvent) {
        guard is3DActive else {
            super.magnify(with: event)
            return
        }
        let pt = convert(event.locationInWindow, from: nil)
        handleMagnify(event, at: pt)
    }

    private func handleMagnify(_ event: NSEvent, at pt: CGPoint) {
        if event.timestamp == lastHandledMagnifyTimestamp { return }
        lastHandledMagnifyTimestamp = event.timestamp

        let phase = event.phase
        if phase == .ended || phase == .cancelled {
            isMagnifying = false
            wheelReleaseTask?.cancel()
            coordinator?.onOrbitEnd()
            return
        }

        let delta = Double(event.magnification)
        if abs(delta) > 0.0001 {
            if phase == .began || phase == .changed {
                isMagnifying = true
            }
            // Exponential magnification is perfectly symmetric (pinch out +d then in -d returns to exact 1.0x)
            let factor = max(0.5, min(2.0, exp(delta * 1.45)))
            wheelReleaseTask?.cancel()
            coordinator?.onZoomFactor(factor, pt)
        }

        if phase == [] {
            scheduleWheelSettle()
        }
    }

    override func smartMagnify(with event: NSEvent) {
        guard is3DActive else {
            super.smartMagnify(with: event)
            return
        }
        let pt = convert(event.locationInWindow, from: nil)
        handleSmartMagnify(event, at: pt)
    }

    private func handleSmartMagnify(_ event: NSEvent, at pt: CGPoint) {
        if event.timestamp == lastHandledMagnifyTimestamp { return }
        lastHandledMagnifyTimestamp = event.timestamp
        coordinator?.onSmartMagnify(pt)
    }

    // MARK: - Mouse Wheel Direct Zoom, ⌘/⌥ + Trackpad Zoom, and 2-Finger Trackpad Sticky Orbit

    override func scrollWheel(with event: NSEvent) {
        guard is3DActive else {
            resetGestureTracking()
            super.scrollWheel(with: event)
            return
        }

        let phase = event.phase
        let isZoomModifier = !event.modifierFlags.intersection([.command, .option]).isEmpty
        // Physical mouse wheels (stepped OR smooth-scroll drivers like Logi Options+ / Mos) have no touch phase;
        // rolling the mouse wheel over the 3D heatmap zooms directly (no modifier key needed!), while drag orbits.
        let isMouseWheel = !event.hasPreciseScrollingDeltas || (phase == [] && event.momentumPhase == [])

        if isModifierZooming && (phase == .ended || phase == .cancelled) {
            isModifierZooming = false
            wheelReleaseTask?.cancel()
            coordinator?.onOrbitEnd()
            return
        }

        if isZoomModifier || isMouseWheel {
            if event.momentumPhase != [] { return }
            if phase == .ended || phase == .cancelled {
                isModifierZooming = false
                wheelReleaseTask?.cancel()
                coordinator?.onOrbitEnd()
                return
            }
            if phase == .began || phase == .changed {
                isModifierZooming = true
            }
            let rawY = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : (event.scrollingDeltaY * 14.0)
            // Physical scroll UP (wheel forward / fingers pushed up) always zooms IN
            let physicalUp = event.isDirectionInvertedFromDevice ? -rawY : rawY
            if abs(physicalUp) > 0.01 {
                let pt = convert(event.locationInWindow, from: nil)
                let factor = max(0.5, min(2.0, exp(Double(physicalUp) * 0.0085)))
                wheelReleaseTask?.cancel()
                coordinator?.onZoomFactor(factor, pt)
                if phase == [] {
                    scheduleWheelSettle()
                }
            }
            return
        }

        if isModifierZooming {
            isModifierZooming = false
            wheelReleaseTask?.cancel()
            coordinator?.onOrbitEnd()
        }

        if event.momentumPhase != [] {
            return
        }

        let dx = event.hasPreciseScrollingDeltas ? event.scrollingDeltaX : (event.scrollingDeltaX * 8.0)
        let dy = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : (event.scrollingDeltaY * 8.0)

        if phase == .ended || phase == .cancelled {
            if isTwoFingerOrbiting {
                isTwoFingerOrbiting = false
                wheelReleaseTask?.cancel()
                coordinator?.onOrbitEnd()
                return
            }
            if !allowVerticalTwoFingerOrbit {
                super.scrollWheel(with: event)
                return
            }
            wheelReleaseTask?.cancel()
            coordinator?.onOrbitEnd()
            return
        }

        if !allowVerticalTwoFingerOrbit && !isTwoFingerOrbiting {
            if abs(dx) < abs(dy) * 0.75 {
                super.scrollWheel(with: event)
                return
            }
        }

        if phase == .began || phase == .changed {
            isTwoFingerOrbiting = true
            wheelReleaseTask?.cancel()
            coordinator?.onOrbitDelta(dx, dy)
            return
        }

        if abs(dx) > 0.01 || abs(dy) > 0.01 {
            coordinator?.onOrbitDelta(dx, dy)
            scheduleWheelSettle()
        }
    }

    private func scheduleWheelSettle() {
        wheelReleaseTask?.cancel()
        wheelReleaseTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(160))
            guard !Task.isCancelled else { return }
            self?.coordinator?.onOrbitEnd()
        }
    }

    // MARK: - Mouse Click / Double-Click Reset / Sticky Drag-to-Orbit (or Shift-Drag Pan when Zoomed)

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }

        pendingClickTask?.cancel()
        pendingClickTask = nil

        // Double-click resets a rotated or zoomed 3D map cleanly back to default angle & 100%
        if event.clickCount == 2, coordinator?.onDoubleClick() == true {
            return
        }

        let startPt = convert(event.locationInWindow, from: nil)
        var lastPt = startPt
        var movedBeyondClickSlop = false
        var dragged = false
        var endedOrbit = false
        var didPushClosedHand = false
        defer {
            if didPushClosedHand {
                NSCursor.pop()
            }
            if dragged && !endedOrbit {
                coordinator?.onOrbitEnd()
            }
        }

        window.trackEvents(
            matching: [.leftMouseDragged, .leftMouseUp],
            timeout: .greatestFiniteMagnitude,
            mode: .eventTracking
        ) { [weak self] nextEvent, stop in
            guard let self, let nextEvent else { return }
            let pt = self.convert(nextEvent.locationInWindow, from: nil)

            if nextEvent.type == .leftMouseUp {
                stop.pointee = true
                if dragged {
                    endedOrbit = true
                    self.coordinator?.onOrbitEnd()
                } else if !movedBeyondClickSlop && hypot(pt.x - startPt.x, pt.y - startPt.y) < 4.0 {
                    if self.is3DActive && self.isCameraModified {
                        let delay = min(0.35, max(0.18, NSEvent.doubleClickInterval))
                        self.pendingClickTask = Task { @MainActor [weak self] in
                            try? await Task.sleep(for: .seconds(delay))
                            guard !Task.isCancelled else { return }
                            self?.pendingClickTask = nil
                            self?.coordinator?.onClick(pt)
                        }
                    } else {
                        self.coordinator?.onClick(pt)
                    }
                }
                return
            }

            if !movedBeyondClickSlop && hypot(pt.x - startPt.x, pt.y - startPt.y) >= 4.0 {
                movedBeyondClickSlop = true
            }
            guard self.is3DActive else { return }
            if !dragged {
                if movedBeyondClickSlop {
                    dragged = true
                    NSCursor.closedHand.push()
                    didPushClosedHand = true
                } else {
                    return
                }
            }
            let dx = pt.x - lastPt.x
            let dy = pt.y - lastPt.y
            lastPt = pt

            let wantsPan = !nextEvent.modifierFlags.intersection([.shift, .option]).isEmpty
            if wantsPan, self.coordinator?.onPanDelta(dx, dy) == true {
                return
            }
            // Direct-manipulation 3D grab-and-drag: dragging right rotates the front of the model right (-dx),
            // and dragging down tilts the skyline downward toward top-down (+dy), independent of 2-finger trackpad scroll.
            self.coordinator?.onOrbitDelta(-dx * 1.15, dy * 1.15)
        }
    }
}
