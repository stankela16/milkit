import Foundation
import SwiftUI

/// Sticky 3D orbit & zoom camera rig with smooth damping while dragging/pinching/scrolling and
/// critically-damped spring return on explicit Reset (`↺` button or double-click). Auto-pauses at
/// `0.0%` idle CPU both when resting at origin AND while parked at any custom angle or zoom level.
@MainActor
public final class HeatmapOrbitRig {
    public var yaw: Double = 0.0           // radians (-2.88 ... +2.88, ~±165°)
    public var pitchAdd: Double = 0.0      // ratio offset (-0.14 ... +0.42, up to ~65° bird's-eye)
    public var zoom: Double = 1.0          // scale multiplier (0.65 ... 2.60)
    public var panX: Double = 0.0          // screen-pt horizontal pan (used when zoomed > 1.0)
    public var panY: Double = 0.0          // screen-pt vertical pan (used when zoomed > 1.0)

    public var targetYaw: Double = 0.0
    public var targetPitchAdd: Double = 0.0
    public var targetZoom: Double = 1.0
    public var targetPanX: Double = 0.0
    public var targetPanY: Double = 0.0

    public var velYaw: Double = 0.0
    public var velPitch: Double = 0.0
    public var velZoom: Double = 0.0
    public var velPanX: Double = 0.0
    public var velPanY: Double = 0.0

    public var isInteracting: Bool = false
    public var isResettingToOrigin: Bool = false
    private var lastTick: Date?

    public static let maxYaw: Double = 2.88       // ~165° left/right
    public static let minPitchAdd: Double = -0.14 // low dramatic angle
    public static let maxPitchAdd: Double = 0.42  // high bird's-eye angle (~65°)
    public static let minZoom: Double = 0.65      // comfortable overview zoom-out
    public static let maxZoom: Double = 2.60      // close-up inspection zoom-in

    public init() {}

    public var isOffsetFromRest: Bool {
        abs(targetYaw) > 0.025 ||
        abs(targetPitchAdd) > 0.02 ||
        abs(targetZoom - 1.0) > 0.015 ||
        abs(targetPanX) > 1.0 ||
        abs(targetPanY) > 1.0
    }

    public var isZoomed: Bool {
        abs(targetZoom - 1.0) > 0.015
    }

    public var zoomPercent: Int {
        Int((targetZoom * 100.0).rounded())
    }

    public func applyDelta(dx: CGFloat, dy: CGFloat) {
        guard dx.isFinite, dy.isFinite else { return }
        isInteracting = true
        isResettingToOrigin = false
        let yawSens = 0.0115
        let pitchSens = 0.0044
        targetYaw = max(-Self.maxYaw, min(Self.maxYaw, targetYaw + Double(dx) * yawSens))
        targetPitchAdd = max(Self.minPitchAdd, min(Self.maxPitchAdd, targetPitchAdd + Double(dy) * pitchSens))
    }

    /// Multiplicative cursor-anchored zoom (pinch, ⌘/⌥+scroll, or +/- button steps).
    public func applyZoom(factor: Double, anchor: CGPoint?, canvasSize: CGSize, continuous: Bool) {
        guard factor.isFinite, factor > 0.01 else { return }
        if continuous {
            isInteracting = true
        }
        isResettingToOrigin = false

        let oldZoom = targetZoom
        var newZoom = max(Self.minZoom, min(Self.maxZoom, oldZoom * factor))
        // Subtle magnetic snap right onto 100% when stepping through 1.0 via buttons
        if !continuous && abs(newZoom - 1.0) < 0.06 {
            newZoom = 1.0
        }
        let actualRatio = newZoom / max(0.01, oldZoom)
        targetZoom = newZoom

        if let anchor, anchor.x.isFinite, anchor.y.isFinite, canvasSize.width > 10, canvasSize.height > 10 {
            let baseX = Double(canvasSize.width / 2.0)
            let baseY = Double(canvasSize.height / 2.0)
            let curCenterX = baseX + targetPanX
            let curCenterY = baseY + targetPanY
            targetPanX += (Double(anchor.x) - curCenterX) * (1.0 - actualRatio)
            targetPanY += (Double(anchor.y) - curCenterY) * (1.0 - actualRatio)
        } else {
            targetPanX *= actualRatio
            targetPanY *= actualRatio
        }
        clampPan(canvasSize: canvasSize)
    }

    /// Smoothly pans the zoomed-in 3D canvas (Shift/Option + Drag).
    public func applyPan(dx: CGFloat, dy: CGFloat, canvasSize: CGSize) {
        guard dx.isFinite, dy.isFinite, targetZoom > 1.01 else { return }
        isInteracting = true
        isResettingToOrigin = false
        targetPanX += Double(dx)
        targetPanY += Double(dy)
        clampPan(canvasSize: canvasSize)
    }

    private func clampPan(canvasSize: CGSize) {
        let excess = max(0.0, targetZoom - 1.0)
        let maxX = max(0.0, Double(canvasSize.width)) * 0.48 * excess
        let maxY = max(0.0, Double(canvasSize.height)) * 0.48 * excess
        targetPanX = max(-maxX, min(maxX, targetPanX))
        targetPanY = max(-maxY, min(maxY, targetPanY))
    }

    /// Parks camera smoothly at its current rotated/zoomed target so the user can hover & click freely.
    public func finishInteraction() {
        isInteracting = false
    }

    /// Smoothly springs camera back to the resting hero angle `(0, 0)` and `100%` zoom.
    public func resetToOrigin() {
        isInteracting = false
        isResettingToOrigin = true
        targetYaw = 0.0
        targetPitchAdd = 0.0
        targetZoom = 1.0
        targetPanX = 0.0
        targetPanY = 0.0
    }

    /// Advances physics one frame; returns `true` when settled cleanly at target.
    @discardableResult
    public func step(to now: Date) -> Bool {
        let dt: Double
        if let last = lastTick {
            dt = min(0.033, max(0.001, now.timeIntervalSince(last)))
        } else {
            dt = 1.0 / 120.0
        }
        lastTick = now

        if isResettingToOrigin {
            // Smooth Apple critically-damped spring back to hero origin & 100% zoom
            let stiffness = 140.0
            let damping = 22.0

            let accYaw = -stiffness * (yaw - targetYaw) - damping * velYaw
            velYaw += accYaw * dt
            yaw += velYaw * dt

            let accPitch = -stiffness * (pitchAdd - targetPitchAdd) - damping * velPitch
            velPitch += accPitch * dt
            pitchAdd += velPitch * dt

            let accZoom = -stiffness * (zoom - targetZoom) - damping * velZoom
            velZoom += accZoom * dt
            zoom = max(0.4, zoom + velZoom * dt)

            let accPanX = -stiffness * (panX - targetPanX) - damping * velPanX
            velPanX += accPanX * dt
            panX += velPanX * dt

            let accPanY = -stiffness * (panY - targetPanY) - damping * velPanY
            velPanY += accPanY * dt
            panY += velPanY * dt

            if abs(yaw) < 0.0008 && abs(velYaw) < 0.004 &&
               abs(pitchAdd) < 0.0008 && abs(velPitch) < 0.004 &&
               abs(zoom - 1.0) < 0.0008 && abs(velZoom) < 0.004 &&
               abs(panX) < 0.25 && abs(velPanX) < 1.0 &&
               abs(panY) < 0.25 && abs(velPanY) < 1.0 {
                snapToRest()
                return true
            }
            return false
        } else {
            // Silky exponential follow during gesture + quick settle when fingers/mouse lift
            let rate = isInteracting ? 24.0 : 18.0
            let follow = 1.0 - exp(-dt * rate)
            let prevYaw = yaw
            let prevPitch = pitchAdd
            let prevZoom = zoom
            let prevPanX = panX
            let prevPanY = panY

            yaw += (targetYaw - yaw) * follow
            pitchAdd += (targetPitchAdd - pitchAdd) * follow
            zoom += (targetZoom - zoom) * follow
            panX += (targetPanX - panX) * follow
            panY += (targetPanY - panY) * follow

            velYaw = (yaw - prevYaw) / dt * 0.25
            velPitch = (pitchAdd - prevPitch) / dt * 0.25
            velZoom = (zoom - prevZoom) / dt * 0.25
            velPanX = (panX - prevPanX) / dt * 0.25
            velPanY = (panY - prevPanY) / dt * 0.25

            if !isInteracting &&
               abs(yaw - targetYaw) < 0.0006 &&
               abs(pitchAdd - targetPitchAdd) < 0.0006 &&
               abs(zoom - targetZoom) < 0.0006 &&
               abs(panX - targetPanX) < 0.2 &&
               abs(panY - targetPanY) < 0.2 {
                snapToTarget()
                return true
            }
            return false
        }
    }

    public func resetTiming() {
        lastTick = nil
    }

    public func snapToTarget() {
        yaw = targetYaw
        pitchAdd = targetPitchAdd
        zoom = targetZoom
        panX = targetPanX
        panY = targetPanY
        velYaw = 0
        velPitch = 0
        velZoom = 0
        velPanX = 0
        velPanY = 0
        lastTick = nil
    }

    public func snapToRest() {
        yaw = 0
        pitchAdd = 0
        zoom = 1.0
        panX = 0
        panY = 0
        targetYaw = 0
        targetPitchAdd = 0
        targetZoom = 1.0
        targetPanX = 0
        targetPanY = 0
        velYaw = 0
        velPitch = 0
        velZoom = 0
        velPanX = 0
        velPanY = 0
        isInteracting = false
        isResettingToOrigin = false
        lastTick = nil
    }
}

public struct HeatmapGridCell: Sendable, Identifiable, Equatable {
    public let id: String
    public let week: Int
    public let dayOfWeek: Int // Strictly 0 = Mon ... 6 = Sun
    public let diag: Int
    public let tier: Int      // 0..4
    public let isToday: Bool
    public let microLabel: String
    public let activity: DayActivity

    public init(
        id: String,
        week: Int,
        dayOfWeek: Int,
        diag: Int,
        tier: Int,
        isToday: Bool,
        microLabel: String,
        activity: DayActivity
    ) {
        self.id = id
        self.week = week
        self.dayOfWeek = dayOfWeek
        self.diag = diag
        self.tier = tier
        self.isToday = isToday
        self.microLabel = microLabel
        self.activity = activity
    }
}

public struct HeatmapMorphFrame: Sendable, Equatable {
    public let cosA: CGFloat
    public let sinA: CGFloat
    public let gridScale: CGFloat
    public let pitch: CGFloat
    public let centerX: CGFloat
    public let centerY: CGFloat
    public let eW: CGPoint
    public let eD: CGPoint
    public let cornerRadius: CGFloat

    public func center(week: Int, day: Int, midWeek: CGFloat, midDay: CGFloat) -> CGPoint {
        let u = CGFloat(week) - midWeek
        let v = CGFloat(day) - midDay
        let xr = u * cosA - v * sinA
        let yr = u * sinA + v * cosA
        return CGPoint(
            x: centerX + xr * gridScale,
            y: centerY + yr * gridScale * pitch
        )
    }

    public func quadVertices(at center: CGPoint) -> [CGPoint] {
        let n = CGPoint(x: center.x - eW.x - eD.x, y: center.y - eW.y - eD.y)
        let e = CGPoint(x: center.x + eW.x - eD.x, y: center.y + eW.y - eD.y)
        let s = CGPoint(x: center.x + eW.x + eD.x, y: center.y + eW.y + eD.y)
        let w = CGPoint(x: center.x - eW.x + eD.x, y: center.y - eW.y + eD.y)
        return [n, e, s, w]
    }
}

/// Pure, windowless 2D & 360°-rotated isometric (~29° elevation) layout projection for the Coral Heatmap.
public struct HeatmapLayoutGeometry: Sendable, Equatable {
    public let flatCell: CGFloat
    public let flatPitch: CGFloat
    public let flatOriginX: CGFloat
    public let flatOriginY: CGFloat

    public let midWeek: CGFloat
    public let midDay: CGFloat
    public let isoStepX: CGFloat
    public let isoPitchRatio: CGFloat
    public let cosYaw: CGFloat
    public let sinYaw: CGFloat
    public let eW: CGPoint
    public let eD: CGPoint
    public let isoCenterX: CGFloat
    public let isoCenterY: CGFloat
    public let isoHeight: CGFloat
    public let isoSpanWidth: CGFloat
    public let maxTowerHeight: CGFloat
    public let hoverLift: CGFloat
    public let selectLift: CGFloat

    public init(
        size: CGSize,
        weekCount: Int,
        compact: Bool,
        cells: [HeatmapGridCell],
        yaw: Double,
        pitchAdd: Double,
        zoom: CGFloat,
        pan: CGPoint
    ) {
        let clampedWeeks = max(1, weekCount)
        let wCount = CGFloat(clampedWeeks)
        let dCount: CGFloat = 7.0
        self.midWeek = (wCount - 1.0) / 2.0
        self.midDay = (dCount - 1.0) / 2.0

        // 1. Flat 2D calendar geometry centered in bounds
        let padX: CGFloat = compact ? 6 : 32
        let padY: CGFloat = compact ? 6 : 16
        let availW = max(40, size.width - padX * 2)
        let availH = max(40, size.height - padY * 2)
        let pitchByW = availW / wCount
        let pitchByH = availH / dCount
        self.flatPitch = min(pitchByW, pitchByH)
        self.flatCell = max(4, flatPitch * 0.80)
        let totalFlatW = wCount * flatPitch
        let totalFlatH = dCount * flatPitch
        self.flatOriginX = (size.width - totalFlatW) / 2 + (flatPitch - flatCell) / 2
        self.flatOriginY = (size.height - totalFlatH) / 2 + (flatPitch - flatCell) / 2

        // 2. Airy ~29° resting elevation (baseRatio = 0.50) + crisp 78% column width (22% breathing gaps!)
        let baseRatio: CGFloat = 0.50
        let spanUnits = (wCount - 1) + (dCount - 1) + 2.0
        let isoMarginX: CGFloat = compact ? 6 : 16
        let maxStepByW = (size.width - isoMarginX * 2) / spanUnits
        let maxStepByH = (size.height * (compact ? 0.72 : 0.70)) / (spanUnits * baseRatio)
        let stepX = max(4.0, min(maxStepByW, maxStepByH))
        let activeRatio = max(0.32, min(0.92, baseRatio + CGFloat(pitchAdd)))

        // Gentle scale compensation when looking steeply top-down so bottom diamond stays inside frame
        let pitchScaleComp: CGFloat = 1.0 - max(0, activeRatio - baseRatio) * 0.38
        let safeZoom = zoom.isFinite ? max(0.25, zoom) : 1.0
        let effStepX = stepX * pitchScaleComp * safeZoom

        self.isoStepX = effStepX
        self.isoPitchRatio = activeRatio
        self.cosYaw = CGFloat(cos(yaw))
        self.sinYaw = CGFloat(sin(yaw))

        // 78% column fill leaves crisp 22% visual channels between every tower & row
        let halfUnit = effStepX * 0.78 * 0.5
        self.eW = CGPoint(
            x: halfUnit * (cosYaw - sinYaw),
            y: halfUnit * (sinYaw + cosYaw) * activeRatio
        )
        self.eD = CGPoint(
            x: halfUnit * (-cosYaw - sinYaw),
            y: halfUnit * (-sinYaw + cosYaw) * activeRatio
        )

        let liftScale = min(1.5, max(0.75, safeZoom))
        self.hoverLift = (compact ? 5.0 : 7.0) * liftScale
        self.selectLift = (compact ? 3.0 : 5.0) * liftScale
        self.isoSpanWidth = spanUnits * effStepX
        self.isoHeight = ((wCount - 1) + (dCount - 1)) * effStepX * activeRatio
        self.isoCenterX = size.width / 2.0 + pan.x

        let baseElevationAngle = asin(min(0.95, Double(baseRatio)))
        let activeElevationAngle = asin(min(0.95, Double(activeRatio)))
        let verticalForeshorten = CGFloat(cos(activeElevationAngle) / max(0.25, cos(baseElevationAngle)))

        // Balanced architectural tower height so tall front peaks never swallow back rows
        let rawTowerMax = min(size.height * (compact ? 0.28 : 0.29), stepX * 3.0)
        let baseHoverLift: CGFloat = compact ? 5.0 : 7.0

        func relativeTowerHeight(_ tier: Int, cap: CGFloat) -> CGFloat {
            switch tier {
            case 0: max(1.5, cap * (3.0 / 96.0))
            case 1: cap * (19.0 / 96.0)
            case 2: cap * (38.0 / 96.0)
            case 3: cap * (64.0 / 96.0)
            default: cap
            }
        }

        let halfHBase = (stepX * 0.78) * baseRatio
        var minRelY: CGFloat = .greatestFiniteMagnitude
        var maxRelY: CGFloat = -.greatestFiniteMagnitude
        for cell in cells {
            let u = CGFloat(cell.week) - midWeek
            let v = CGFloat(cell.dayOfWeek) - midDay
            let baseY = (u + v) * stepX * baseRatio
            let topY = baseY - halfHBase - relativeTowerHeight(cell.tier, cap: rawTowerMax) - baseHoverLift
            let botY = baseY + halfHBase
            if topY < minRelY { minRelY = topY }
            if botY > maxRelY { maxRelY = botY }
        }
        if minRelY > maxRelY {
            minRelY = -isoHeight / 2
            maxRelY = isoHeight / 2
        }

        let availVisualH = max(40, size.height - 14.0)
        let totalVisualH = maxRelY - minRelY
        let baseTowerCap: CGFloat
        let baseCenterY: CGFloat
        if totalVisualH > availVisualH {
            baseTowerCap = max(14, rawTowerMax - (totalVisualH - availVisualH))
            var adjMinY: CGFloat = .greatestFiniteMagnitude
            var adjMaxY: CGFloat = -.greatestFiniteMagnitude
            for cell in cells {
                let u = CGFloat(cell.week) - midWeek
                let v = CGFloat(cell.dayOfWeek) - midDay
                let baseY = (u + v) * stepX * baseRatio
                let topY = baseY - halfHBase - relativeTowerHeight(cell.tier, cap: baseTowerCap) - baseHoverLift
                let botY = baseY + halfHBase
                if topY < adjMinY { adjMinY = topY }
                if botY > adjMaxY { adjMaxY = botY }
            }
            baseCenterY = (size.height / 2.0) - (adjMinY + adjMaxY) / 2.0 + 4.0
        } else {
            baseTowerCap = rawTowerMax
            baseCenterY = (size.height / 2.0) - (minRelY + maxRelY) / 2.0 + 4.0
        }
        self.isoCenterY = baseCenterY + pan.y
        self.maxTowerHeight = max(8, baseTowerCap * pitchScaleComp * verticalForeshorten * safeZoom)
    }

    public func morphFrame(t: CGFloat, yaw: Double) -> HeatmapMorphFrame {
        let angle = (.pi / 4.0) * Double(t) + yaw
        let cosA = CGFloat(cos(angle))
        let sinA = CGFloat(sin(angle))
        let pitch = 1.0 + (isoPitchRatio - 1.0) * t
        let isoGridScale = isoStepX * CGFloat(2.0).squareRoot()
        let gridScale = flatPitch + (isoGridScale - flatPitch) * t
        let flatMidX = flatOriginX + midWeek * flatPitch + flatCell * 0.5
        let flatMidY = flatOriginY + midDay * flatPitch + flatCell * 0.5
        let centerX = flatMidX + (isoCenterX - flatMidX) * t
        let centerY = flatMidY + (isoCenterY - flatMidY) * t
        let fillRatio = 0.80 + (0.78 - 0.80) * t
        let halfSide = gridScale * fillRatio * 0.5
        let eW = CGPoint(x: halfSide * cosA, y: halfSide * sinA * pitch)
        let eD = CGPoint(x: -halfSide * sinA, y: halfSide * cosA * pitch)
        let baseRadius = max(2.5, flatCell * 0.22)
        let cornerRadius = baseRadius * max(0, 1.0 - t * 2.2)
        return HeatmapMorphFrame(
            cosA: cosA,
            sinA: sinA,
            gridScale: gridScale,
            pitch: pitch,
            centerX: centerX,
            centerY: centerY,
            eW: eW,
            eD: eD,
            cornerRadius: cornerRadius
        )
    }

    public func flatCenter(week: Int, day: Int) -> CGPoint {
        CGPoint(
            x: flatOriginX + CGFloat(week) * flatPitch + flatCell / 2,
            y: flatOriginY + CGFloat(day) * flatPitch + flatCell / 2
        )
    }

    public func rotatedDepth(week: Int, day: Int) -> CGFloat {
        let u = CGFloat(week) - midWeek
        let v = CGFloat(day) - midDay
        let x0 = u - v
        let y0 = u + v
        return x0 * sinYaw + y0 * cosYaw
    }

    public func isoCenter(week: Int, day: Int) -> CGPoint {
        let u = CGFloat(week) - midWeek
        let v = CGFloat(day) - midDay
        let x0 = u - v
        let y0 = u + v
        let xr = x0 * cosYaw - y0 * sinYaw
        let yr = x0 * sinYaw + y0 * cosYaw
        return CGPoint(
            x: isoCenterX + xr * isoStepX,
            y: isoCenterY + yr * isoStepX * isoPitchRatio
        )
    }

    public func diamondVertices(at center: CGPoint) -> [CGPoint] {
        let n = CGPoint(x: center.x - eW.x - eD.x, y: center.y - eW.y - eD.y)
        let e = CGPoint(x: center.x + eW.x - eD.x, y: center.y + eW.y - eD.y)
        let s = CGPoint(x: center.x + eW.x + eD.x, y: center.y + eW.y + eD.y)
        let w = CGPoint(x: center.x - eW.x + eD.x, y: center.y - eW.y + eD.y)
        return [n, e, s, w]
    }

    public func prismBoundingRect(center: CGPoint, height: CGFloat) -> CGRect {
        let v = diamondVertices(at: center)
        let minX = min(min(v[0].x, v[1].x), min(v[2].x, v[3].x))
        let maxX = max(max(v[0].x, v[1].x), max(v[2].x, v[3].x))
        let minY = min(min(v[0].y, v[1].y), min(v[2].y, v[3].y)) - height
        let maxY = max(max(v[0].y, v[1].y), max(v[2].y, v[3].y))
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    public func tierHeight(_ tier: Int) -> CGFloat {
        switch tier {
        case 0: max(1.5, maxTowerHeight * (3.0 / 96.0))
        case 1: maxTowerHeight * (19.0 / 96.0)
        case 2: maxTowerHeight * (38.0 / 96.0)
        case 3: maxTowerHeight * (64.0 / 96.0)
        default: maxTowerHeight
        }
    }
}

/// Pure, unit-testable math for heatmap grid construction, micro-label formatting, lighting normals, and 2D/3D hit testing.
public enum HeatmapProjection {
    public static func formatMicroLabel(activity: DayActivity, metric: HeatmapMetric) -> String {
        switch metric {
        case .usd:
            let v = activity.costUSD
            guard v.isFinite, v > 0.005 else { return "" }
            if v < 0.95 { return "<1" }
            if v < 9.95 {
                let tenths = Int((v * 10.0).rounded())
                return (tenths % 10 == 0) ? "\(tenths / 10)" : String(format: "%.1f", Double(tenths) / 10.0)
            }
            if v < 999.5 { return "\(Int(v.rounded()))" }
            if v < 9_950 {
                let k10 = Int((v / 100.0).rounded())
                return (k10 % 10 == 0) ? "\(k10 / 10)K" : String(format: "%.1fK", Double(k10) / 10.0)
            }
            return "\(Int((v / 1_000.0).rounded()))K"

        case .tokens:
            let tok = activity.totalTokens
            guard tok > 0 else { return "" }
            let d = Double(tok)
            if d < 1_000 { return "\(tok)" }
            if d < 999_500 { return "\(Int((d / 1_000.0).rounded()))K" }
            if d < 9_950_000 {
                let m10 = Int((d / 100_000.0).rounded())
                return (m10 % 10 == 0) ? "\(m10 / 10)M" : String(format: "%.1fM", Double(m10) / 10.0)
            }
            if d < 999_500_000 { return "\(Int((d / 1_000_000.0).rounded()))M" }
            let b10 = Int((d / 100_000_000.0).rounded())
            return (b10 % 10 == 0) ? "\(b10 / 10)B" : String(format: "%.1fB", Double(b10) / 10.0)

        case .sessions:
            let s = activity.sessions
            guard s > 0 else { return "" }
            return s < 1_000 ? "\(s)" : "\(Int((Double(s) / 1_000.0).rounded()))K"
        }
    }

    public static func buildCells(
        days: [DayActivity],
        weekCount: Int,
        metric: HeatmapMetric,
        now: Date = Date(),
        calendar explicitCalendar: Calendar? = nil
    ) -> [HeatmapGridCell] {
        let clampedWeeks = max(1, weekCount)
        let cal: Calendar = {
            if let explicitCalendar { return explicitCalendar }
            var c = Calendar(identifier: .gregorian)
            c.timeZone = .autoupdatingCurrent
            return c
        }()
        let today = cal.startOfDay(for: now)
        let todayWeekday = (cal.component(.weekday, from: today) + 5) % 7
        guard let thisMonday = cal.date(byAdding: .day, value: -todayWeekday, to: today),
              let startMonday = cal.date(byAdding: .day, value: -(clampedWeeks - 1) * 7, to: thisMonday) else {
            return []
        }

        var byDay: [String: DayActivity] = Dictionary(minimumCapacity: days.count)
        for d in days { byDay[d.day] = d }

        let totalDays = (clampedWeeks - 1) * 7 + todayWeekday + 1
        var slotActivities: [(week: Int, dow: Int, activity: DayActivity)] = []
        slotActivities.reserveCapacity(totalDays)

        for offset in 0..<totalDays {
            guard let date = cal.date(byAdding: .day, value: offset, to: startMonday) else { continue }
            let dayKey = formatDayKey(date, calendar: cal)
            let act = byDay[dayKey] ?? .empty(day: dayKey, date: date)
            slotActivities.append((offset / 7, offset % 7, act))
        }

        let nonZero = slotActivities
            .map { $0.activity.value(for: metric) }
            .filter { $0.isFinite && $0 > 0.0001 }
            .sorted()
        let refMax: Double
        if nonZero.isEmpty {
            refMax = 1.0
        } else {
            let p92Idx = min(nonZero.count - 1, Int(Double(nonZero.count - 1) * 0.92))
            refMax = max(nonZero[p92Idx], 0.01)
        }

        func tier(for value: Double) -> Int {
            guard value.isFinite, value > 0.0001 else { return 0 }
            let ratio = min(1.0, value / refMax)
            if ratio < 0.20 { return 1 }
            if ratio < 0.48 { return 2 }
            if ratio < 0.78 { return 3 }
            return 4
        }

        var raw: [HeatmapGridCell] = []
        raw.reserveCapacity(slotActivities.count)
        let todaySlotIndex = slotActivities.count - 1
        for (slotIdx, slot) in slotActivities.enumerated() {
            let act = slot.activity
            let cellTier = tier(for: act.value(for: metric))
            raw.append(HeatmapGridCell(
                id: act.day.isEmpty ? "\(slot.week)_\(slot.dow)" : act.day,
                week: slot.week,
                dayOfWeek: slot.dow,
                diag: slot.week + slot.dow,
                tier: cellTier,
                isToday: slotIdx == todaySlotIndex,
                microLabel: cellTier > 0 ? formatMicroLabel(activity: act, metric: metric) : "",
                activity: act
            ))
        }
        return raw.sorted { a, b in
            if a.diag != b.diag { return a.diag < b.diag }
            return a.week < b.week
        }
    }

    @inline(__always)
    public static func easeInOutCubic(_ t: Double) -> Double {
        let clamped = max(0.0, min(1.0, t))
        return clamped < 0.5 ? 4 * clamped * clamped * clamped : 1 - pow(-2 * clamped + 2, 3) / 2
    }

    @inline(__always)
    public static func easeOutCubic(_ t: Double) -> Double {
        1.0 - pow(1.0 - max(0.0, min(1.0, t)), 3.0)
    }

    /// Continuous directional side-wall shade using outward normal of clockwise screen-space quads.
    /// Calibrated so at resting isometric (`yaw = 0`, `pitch = 0.50`) left face = 0.78 and right face = 0.60.
    @inline(__always)
    public static func sideShadeFactor(edgeDX: CGFloat, edgeDY: CGFloat) -> Double {
        let len = max(0.001, hypot(edgeDX, edgeDY))
        let nx = Double(edgeDY / len)
        return min(0.82, max(0.56, 0.69 - nx * 0.20125))
    }

    public static func pointInQuad(_ p: CGPoint, _ a: CGPoint, _ b: CGPoint, _ c: CGPoint, _ d: CGPoint) -> Bool {
        func cross(_ u: CGPoint, _ v: CGPoint, _ pt: CGPoint) -> CGFloat {
            (v.x - u.x) * (pt.y - u.y) - (v.y - u.y) * (pt.x - u.x)
        }
        let c1 = cross(a, b, p)
        let c2 = cross(b, c, p)
        let c3 = cross(c, d, p)
        let c4 = cross(d, a, p)
        let hasNeg = (c1 < 0) || (c2 < 0) || (c3 < 0) || (c4 < 0)
        let hasPos = (c1 > 0) || (c2 > 0) || (c3 > 0) || (c4 > 0)
        return !(hasNeg && hasPos)
    }

    public static func roundedQuadPath(_ pts: [CGPoint], radius: CGFloat) -> Path {
        var path = Path()
        guard pts.count == 4 else { return path }
        if radius <= 0.15 {
            path.move(to: pts[0])
            path.addLine(to: pts[1])
            path.addLine(to: pts[2])
            path.addLine(to: pts[3])
            path.closeSubpath()
            return path
        }
        let start = CGPoint(x: (pts[3].x + pts[0].x) * 0.5, y: (pts[3].y + pts[0].y) * 0.5)
        path.move(to: start)
        path.addArc(tangent1End: pts[0], tangent2End: pts[1], radius: radius)
        path.addArc(tangent1End: pts[1], tangent2End: pts[2], radius: radius)
        path.addArc(tangent1End: pts[2], tangent2End: pts[3], radius: radius)
        path.addArc(tangent1End: pts[3], tangent2End: pts[0], radius: radius)
        path.closeSubpath()
        return path
    }

    /// Reverse depth-order exact rotated & zoomed 3D prism (and 2D square) hit test across all 360° camera angles.
    public static func hitTest(
        point: CGPoint,
        cells: [HeatmapGridCell],
        size: CGSize,
        weekCount: Int,
        compact: Bool,
        progress: Double,
        yaw: Double,
        pitchAdd: Double,
        zoom: CGFloat,
        pan: CGPoint
    ) -> HeatmapGridCell? {
        guard size.width > 10, size.height > 10, point.x.isFinite, point.y.isFinite else { return nil }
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
        let isIn3D = progress > 0.5

        let ordered: [HeatmapGridCell]
        if isIn3D && abs(yaw) > 0.002 {
            ordered = cells.sorted { a, b in
                let da = geom.rotatedDepth(week: a.week, day: a.dayOfWeek)
                let db = geom.rotatedDepth(week: b.week, day: b.dayOfWeek)
                if abs(da - db) > 0.0001 { return da > db }
                return a.week > b.week
            }
        } else {
            ordered = Array(cells.reversed())
        }

        for cell in ordered {
            if isIn3D {
                let c = geom.isoCenter(week: cell.week, day: cell.dayOfWeek)
                let h = geom.tierHeight(cell.tier)
                guard geom.prismBoundingRect(center: c, height: h).contains(point) else { continue }
                let verts = geom.diamondVertices(at: c)
                let topVerts = verts.map { CGPoint(x: $0.x, y: $0.y - h) }

                if pointInQuad(point, topVerts[0], topVerts[1], topVerts[2], topVerts[3]) {
                    return cell
                }
                for i in 0..<4 {
                    let next = (i + 1) % 4
                    guard (verts[next].x - verts[i].x) < -0.001 else { continue }
                    if pointInQuad(point, topVerts[i], topVerts[next], verts[next], verts[i]) {
                        return cell
                    }
                }
            } else {
                let c = geom.flatCenter(week: cell.week, day: cell.dayOfWeek)
                let half = geom.flatPitch / 2
                let bounds = CGRect(x: c.x - half, y: c.y - half, width: geom.flatPitch, height: geom.flatPitch)
                if bounds.contains(point) {
                    return cell
                }
            }
        }
        return nil
    }

    private static func formatDayKey(_ date: Date, calendar cal: Calendar) -> String {
        let comps = cal.dateComponents([.year, .month, .day], from: date)
        let y = comps.year ?? 1970
        let m = comps.month ?? 1
        let d = comps.day ?? 1
        let yStr = y < 1000 ? String(format: "%04d", y) : "\(y)"
        return "\(yStr)-\(m < 10 ? "0" : "")\(m)-\(d < 10 ? "0" : "")\(d)"
    }
}
