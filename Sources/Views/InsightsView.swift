import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Shared Pure Analytics Formatting Helpers (zero DateFormatter allocation in body)

internal enum AnalyticsFormat {
    private static let shortMonths = [
        "Jan", "Feb", "Mar", "Apr", "May", "Jun",
        "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"
    ]

    static func hourLabel(_ hour: Int) -> String {
        let clamped = max(0, min(23, hour))
        return clamped < 10 ? "0\(clamped):00" : "\(clamped):00"
    }

    static func shortDayKey(_ dayKey: String?) -> String {
        guard let dayKey, !dayKey.isEmpty else { return "—" }
        let parts = dayKey.split(separator: "-")
        guard parts.count == 3,
              let month = Int(parts[1]),
              let day = Int(parts[2]),
              month >= 1 && month <= 12 else {
            return dayKey
        }
        return "\(shortMonths[month - 1]) \(day)"
    }

    static func relativeDayLabel(_ dayKey: String?, now: Date = Date()) -> String {
        guard let dayKey, !dayKey.isEmpty else { return "No activity" }
        let parts = dayKey.split(separator: "-")
        guard parts.count == 3,
              let year = Int(parts[0]),
              let month = Int(parts[1]),
              let day = Int(parts[2]) else {
            return shortDayKey(dayKey)
        }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .autoupdatingCurrent
        guard let dayDate = cal.date(from: DateComponents(year: year, month: month, day: day)) else {
            return shortDayKey(dayKey)
        }
        let todayStart = cal.startOfDay(for: now)
        let daysAgo = cal.dateComponents([.day], from: dayDate, to: todayStart).day ?? 0
        if daysAgo <= 0 { return "Today" }
        if daysAgo == 1 { return "Yesterday" }
        if daysAgo < 30 { return "\(daysAgo)d ago" }
        return shortDayKey(dayKey)
    }

    static func unitUSD(_ value: Double) -> String {
        let v = max(0, value)
        if v == 0 { return "$0.00" }
        if v < 0.01 { return String(format: "$%.3f", v) }
        if v < 10 { return String(format: "$%.2f", v) }
        return NumberFormatting.compactUSD(v)
    }

    static func compactInt(_ count: Int64) -> String {
        let clamped = max(0, count)
        let d = Double(clamped)
        if d >= 1_000_000 { return String(format: "%.1fM", d / 1_000_000) }
        if d >= 1_000 { return String(format: "%.1fK", d / 1_000) }
        return "\(clamped)"
    }

    static func percentInt(_ ratio: Double) -> Int {
        guard ratio.isFinite else { return 0 }
        return Int((max(0, min(1, ratio)) * 100.0).rounded())
    }

    static func deltaBadgeText(_ ratio: Double?, rangeLabel: String) -> String? {
        guard let ratio, ratio.isFinite else { return nil }
        let rawPct = (ratio * 100.0).rounded()
        if rawPct > 999.0 {
            return ">+999% vs prev \(rangeLabel)"
        }
        if rawPct < -100.0 {
            return "<-100% vs prev \(rangeLabel)"
        }
        let pct = Int(rawPct)
        let sign = pct > 0 ? "+" : ""
        return "\(sign)\(pct)% vs prev \(rangeLabel)"
    }
}

// MARK: - Insights Tab (4th Tab, ⌘4)

/// Deep-analytics canvas consuming precomputed `UsageSnapshot.analytics` directly with zero heavy work in `body`.
public struct InsightsView: View {
    @Bindable var state: AppState
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(state: AppState) {
        self.state = state
    }

    public var body: some View {
        let analytics = state.snapshot.analytics
        let eff = analytics.efficiency
        let burn = analytics.burnRate
        let delta = analytics.periodDelta
        let rangeLabel = state.timeRange.rawValue
        let cacheSavedUSD = max(0, eff.grossAPIEquivalentUSD * eff.effectiveCacheDiscount)
        let netCostUSD = max(0, eff.grossAPIEquivalentUSD - cacheSavedUSD)

        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                // Header
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text("Insights · \(rangeLabel)")
                        .font(.system(size: 18, weight: .semibold))

                    if state.providerFilter != .all {
                        Text(state.providerFilter.rawValue)
                            .font(AppTypography.monoCaption(10.5))
                            .foregroundStyle(CoralPalette.primaryAccent(for: colorScheme))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(
                                CoralPalette.primaryAccent(for: colorScheme).opacity(0.12),
                                in: Capsule()
                            )
                    }

                    Spacer()

                    Text("\(AnalyticsFormat.compactInt(eff.totalTurns)) turns · \(NumberFormatting.compactUSD(netCostUSD)) net")
                        .font(AppTypography.monoCaption(11))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }

                // 1. Top 4-Card KPI Strip
                HStack(alignment: .top, spacing: 16) {
                    monthlyRunRateCard(burn: burn, delta: delta, rangeLabel: rangeLabel)
                    efficiencyCard(eff: eff)
                    cacheEconomicsCard(eff: eff, savedUSD: cacheSavedUSD)
                    recordsCard(burn: burn)
                }
                .fixedSize(horizontal: false, vertical: true)

                // 1b. Subscription ROI ("Milking Multiplier") + Shareable Summary / PNG Card Export
                SubscriptionROICard(state: state)

                // 2. Interactive 7×24 Time-of-Day Activity Heatmap Card
                ActivityMatrixCard(
                    costMatrix: analytics.activityCostMatrix,
                    turnsMatrix: analytics.activityTurnsMatrix,
                    peakWeekday: analytics.peakWeekday,
                    peakHour: analytics.peakHour
                )

                // 3. 2-Up Middle Row: Weekday Breakdown + Provider Comparison
                HStack(alignment: .top, spacing: 16) {
                    WeekdayBreakdownCard(
                        buckets: analytics.weekdayBreakdown,
                        peakWeekday: analytics.peakWeekday
                    )
                    ProviderComparisonCard(
                        summaries: analytics.providerSummaries,
                        activeFilter: state.providerFilter,
                        rangeLabel: rangeLabel
                    )
                }
                .fixedSize(horizontal: false, vertical: true)

                // 4. Bottom Card: Cache & Token Anatomy
                CacheAndTokenAnatomyCard(
                    efficiency: eff,
                    netCostUSD: netCostUSD,
                    cacheSavedUSD: cacheSavedUSD
                )
            }
            .padding(16)
        }
    }

    // MARK: - Top 4 KPI Cards

    private func monthlyRunRateCard(
        burn: BurnRateSummary,
        delta: PeriodDelta,
        rangeLabel: String
    ) -> some View {
        let deltaRatio = delta.costChangeRatio
        let deltaLabel = AnalyticsFormat.deltaBadgeText(deltaRatio, rangeLabel: rangeLabel)
        let deltaColor: Color = {
            guard let r = deltaRatio else { return .secondary }
            if r <= -0.02 { return CoralPalette.cacheAccent(for: colorScheme) }
            if r >= 0.02 { return CoralPalette.primaryAccent(for: colorScheme) }
            return .secondary
        }()
        let todayActive = state.snapshot.today.costUSD > 0.0001

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 4) {
                Text("MONTHLY RUN-RATE")
                    .font(AppTypography.monoCaption(10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Image(systemName: "gauge.with.dots.needle.67percent")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(CoralPalette.primaryAccent(for: colorScheme))
            }

            Text(NumberFormatting.compactUSD(burn.projectedMonthlyUSD))
                .font(AppTypography.metricNumber(22))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .contentTransition(.numericText(value: burn.projectedMonthlyUSD))
                .animation(reduceMotion ? .none : .snappy(duration: 0.25), value: burn.projectedMonthlyUSD)

            if let deltaLabel {
                Text(deltaLabel)
                    .font(AppTypography.monoCaption(10))
                    .foregroundStyle(deltaColor)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(deltaColor.opacity(0.12), in: Capsule())
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            } else {
                Text("Avg \(NumberFormatting.compactUSD(burn.avgCalendarDayCostUSD))/day")
                    .font(AppTypography.monoCaption(10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 0)

            Text(
                todayActive
                    ? "Today \(AnalyticsFormat.unitUSD(burn.todayHourlyRateUSD))/hr · est. \(NumberFormatting.compactUSD(burn.projectedTodayUSD))"
                    : "Avg \(NumberFormatting.compactUSD(burn.avgActiveDayCostUSD))/active day"
            )
            .font(AppTypography.monoCaption(10))
            .foregroundStyle(.secondary)
            .monospacedDigit()
            .lineLimit(1)
            .minimumScaleFactor(0.85)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .dashboardCard(padding: 16)
        .help("Projected 30-day API equivalent based on active calendar pace in the selected window")
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Monthly run-rate: \(NumberFormatting.compactUSD(burn.projectedMonthlyUSD))")
    }

    private func efficiencyCard(eff: EfficiencySummary) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 4) {
                Text("EFFICIENCY")
                    .font(AppTypography.monoCaption(10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Image(systemName: "bolt.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(CoralPalette.primaryAccent(for: colorScheme))
            }

            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(AnalyticsFormat.unitUSD(eff.costPerTurn))
                    .font(AppTypography.metricNumber(22))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .contentTransition(.numericText(value: eff.costPerTurn))
                    .animation(reduceMotion ? .none : .snappy(duration: 0.25), value: eff.costPerTurn)
                Text("/turn")
                    .font(AppTypography.monoCaption(11))
                    .foregroundStyle(.secondary)
            }

            Text("\(NumberFormatting.compactTokens(Int64(eff.tokensPerTurn.rounded()))) tok/turn")
                .font(AppTypography.monoCaption(10.5))
                .foregroundStyle(.primary.opacity(0.85))
                .monospacedDigit()
                .lineLimit(1)

            Spacer(minLength: 0)

            Text("\(AnalyticsFormat.unitUSD(eff.costPerSession))/ses · \(String(format: "%.1f", eff.turnsPerSession)) turns/ses")
                .font(AppTypography.monoCaption(10))
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.85)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .dashboardCard(padding: 16)
        .help("Average API equivalent cost and token footprint per assistant turn and per session")
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Efficiency: \(AnalyticsFormat.unitUSD(eff.costPerTurn)) per turn")
    }

    private func cacheEconomicsCard(eff: EfficiencySummary, savedUSD: Double) -> some View {
        let discountPct = AnalyticsFormat.percentInt(eff.effectiveCacheDiscount)
        let hitPct = AnalyticsFormat.percentInt(eff.cacheHitRate)
        let green = CoralPalette.cacheAccent(for: colorScheme)

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 4) {
                Text("CACHE ECONOMICS")
                    .font(AppTypography.monoCaption(10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(green)
            }

            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text("\(discountPct)%")
                    .font(AppTypography.metricNumber(22))
                    .foregroundStyle(green)
                    .monospacedDigit()
                    .lineLimit(1)
                    .contentTransition(.numericText(value: Double(discountPct)))
                    .animation(reduceMotion ? .none : .snappy(duration: 0.25), value: discountPct)
                Text("discount")
                    .font(AppTypography.monoCaption(11))
                    .foregroundStyle(.secondary)
            }

            Text("+\(NumberFormatting.compactUSD(savedUSD)) saved")
                .font(AppTypography.monoCaption(10.5))
                .foregroundStyle(green)
                .monospacedDigit()
                .lineLimit(1)

            Spacer(minLength: 0)

            Text("Hit rate \(hitPct)% · \(NumberFormatting.compactTokens(eff.cacheReadTokens)) read")
                .font(AppTypography.monoCaption(10))
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.85)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .dashboardCard(padding: 16)
        .help("Effective prompt cache discount relative to gross uncached API value")
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Cache economics: \(discountPct) percent discount, \(NumberFormatting.compactUSD(savedUSD)) saved")
    }

    private func recordsCard(burn: BurnRateSummary) -> some View {
        let hasPeak = burn.peakDayCostUSD > 0.0001
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 4) {
                Text("RECORDS")
                    .font(AppTypography.monoCaption(10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Image(systemName: "flame.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(CoralPalette.primaryAccent(for: colorScheme))
            }

            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(hasPeak ? NumberFormatting.compactUSD(burn.peakDayCostUSD) : "—")
                    .font(AppTypography.metricNumber(22))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .contentTransition(.numericText(value: burn.peakDayCostUSD))
                    .animation(reduceMotion ? .none : .snappy(duration: 0.25), value: burn.peakDayCostUSD)
                Text("peak day")
                    .font(AppTypography.monoCaption(11))
                    .foregroundStyle(.secondary)
            }

            Text(hasPeak ? AnalyticsFormat.shortDayKey(burn.peakDayKey) : "No peak recorded")
                .font(AppTypography.monoCaption(10.5))
                .foregroundStyle(.primary.opacity(0.85))
                .lineLimit(1)

            Spacer(minLength: 0)

            Text("\(state.snapshot.longestStreakDays)d best streak · \(state.snapshot.currentStreakDays)d current")
                .font(AppTypography.monoCaption(10))
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.85)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .dashboardCard(padding: 16)
        .help("Highest single-day API equivalent spend in window and all-time consecutive active-day streaks")
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Records: peak day \(NumberFormatting.compactUSD(burn.peakDayCostUSD)), longest streak \(state.snapshot.longestStreakDays) days")
    }
}

// MARK: - Isolated 7×24 Time-of-Day Activity Matrix Card

private struct MatrixCell: Equatable {
    let day: Int
    let hour: Int
}

private struct ActivityMatrixCard: View {
    let costMatrix: [[Double]]
    let turnsMatrix: [[Int64]]
    let peakWeekday: Int?
    let peakHour: Int?

    @Environment(\.colorScheme) private var colorScheme
    @State private var hoveredCell: MatrixCell?
    @State private var canvasSize: CGSize = .zero

    private static let labelWidth: CGFloat = 36
    private static let axisHeight: CGFloat = 20
    private static let cellGap: CGFloat = 3

    private var matrixStats: (maxCost: Double, maxTurns: Int64, peakSlot: MatrixCell?, activeSlots: Int) {
        var maxC = 0.0
        var maxT: Int64 = 0
        var peak: MatrixCell?
        var active = 0
        for d in 0..<min(7, costMatrix.count) {
            let cRow = costMatrix[d]
            let tRow = d < turnsMatrix.count ? turnsMatrix[d] : []
            for h in 0..<min(24, cRow.count) {
                let c = cRow[h]
                let t = h < tRow.count ? tRow[h] : 0
                if c > 0.0001 || t > 0 { active += 1 }
                if c > maxC {
                    maxC = c
                    peak = MatrixCell(day: d, hour: h)
                }
                if t > maxT {
                    maxT = t
                    if maxC <= 0.0001 {
                        peak = MatrixCell(day: d, hour: h)
                    }
                }
            }
        }
        return (maxC, maxT, peak, active)
    }

    private func tierIndex(cost: Double, turns: Int64, maxCost: Double, maxTurns: Int64) -> Int {
        if cost <= 0.0001 && turns <= 0 { return 0 }
        let ratio: Double
        if maxCost > 0.0001 {
            ratio = max(0, min(1, cost / maxCost))
        } else if maxTurns > 0 {
            ratio = max(0, min(1, Double(turns) / Double(maxTurns)))
        } else {
            return 0
        }
        let curved = sqrt(ratio)
        if curved >= 0.78 { return 4 }
        if curved >= 0.52 { return 3 }
        if curved >= 0.28 { return 2 }
        return 1
    }

    var body: some View {
        let stats = matrixStats
        let tiers = CoralPalette.tiers(for: colorScheme)
        let accent = CoralPalette.primaryAccent(for: colorScheme)

        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Time-of-Day Activity Matrix")
                        .font(.system(size: 13, weight: .semibold))
                    Text("Weekday × 24h coding cadence")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 8)

                if let cell = hoveredCell,
                   cell.day < costMatrix.count,
                   cell.hour < costMatrix[cell.day].count {
                    let c = costMatrix[cell.day][cell.hour]
                    let t = cell.day < turnsMatrix.count && cell.hour < turnsMatrix[cell.day].count
                        ? turnsMatrix[cell.day][cell.hour] : 0
                    HStack(spacing: 8) {
                        Circle()
                            .fill(accent)
                            .frame(width: 6, height: 6)
                        Text("\(WeekdayBucket.shortLabels[cell.day]) · \(AnalyticsFormat.hourLabel(cell.hour))")
                            .font(.system(size: 11.5, weight: .semibold))
                        Text("— \(NumberFormatting.compactUSD(c)) · \(AnalyticsFormat.compactInt(t)) turns")
                            .font(AppTypography.monoCaption(11))
                            .foregroundStyle(accent)
                            .monospacedDigit()
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 4)
                    .background(accent.opacity(0.10), in: Capsule())
                    .lineLimit(1)
                } else if let peak = stats.peakSlot {
                    HStack(spacing: 4) {
                        Image(systemName: "sparkles")
                            .font(.system(size: 10, weight: .semibold))
                        Text("Peak \(WeekdayBucket.shortLabels[peak.day]) · \(AnalyticsFormat.hourLabel(peak.hour))")
                            .font(AppTypography.monoCaption(10.5))
                    }
                    .foregroundStyle(accent)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(accent.opacity(0.10), in: Capsule())
                } else if let wd = peakWeekday, let hr = peakHour, wd >= 0, wd < 7 {
                    Text("Peak \(WeekdayBucket.shortLabels[wd]) · \(AnalyticsFormat.hourLabel(hr))")
                        .font(AppTypography.monoCaption(10.5))
                        .foregroundStyle(accent)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(accent.opacity(0.10), in: Capsule())
                } else {
                    Text("No hourly activity")
                        .font(AppTypography.monoCaption(10.5))
                        .foregroundStyle(.secondary)
                }
            }

            Canvas { context, size in
                let gridOriginX = Self.labelWidth
                guard size.width > gridOriginX + Self.cellGap * 23,
                      size.height > Self.axisHeight + Self.cellGap * 6 else {
                    return
                }
                let gridWidth = size.width - gridOriginX
                let gridHeight = size.height - Self.axisHeight
                let cellW = (gridWidth - Self.cellGap * 23) / 24.0
                let cellH = (gridHeight - Self.cellGap * 6) / 7.0
                let corner = max(0, min(4.0, min(cellW, cellH) * 0.25))
                let rimColor: Color = colorScheme == .dark ? .white : Color.primary

                // Row labels (Mon..Sun)
                for d in 0..<7 {
                    let yCenter = CGFloat(d) * (cellH + Self.cellGap) + cellH / 2.0
                    let isRowHovered = hoveredCell?.day == d
                    context.draw(
                        Text(WeekdayBucket.shortLabels[d])
                            .font(AppTypography.monoCaption(10))
                            .foregroundStyle(isRowHovered ? Color.primary : Color.secondary),
                        at: CGPoint(x: 16, y: yCenter),
                        anchor: .center
                    )
                }

                // 7×24 Cells
                for d in 0..<7 {
                    let cRow = d < costMatrix.count ? costMatrix[d] : []
                    let tRow = d < turnsMatrix.count ? turnsMatrix[d] : []
                    let y = CGFloat(d) * (cellH + Self.cellGap)
                    for h in 0..<24 {
                        let c = h < cRow.count ? cRow[h] : 0
                        let t = h < tRow.count ? tRow[h] : 0
                        let tier = tierIndex(cost: c, turns: t, maxCost: stats.maxCost, maxTurns: stats.maxTurns)
                        let x = gridOriginX + CGFloat(h) * (cellW + Self.cellGap)
                        let rect = CGRect(x: x, y: y, width: cellW, height: cellH)
                        let path = Path(roundedRect: rect, cornerRadius: corner)

                        context.fill(path, with: .color(tiers[tier].flat))

                        if hoveredCell == MatrixCell(day: d, hour: h) {
                            context.stroke(path, with: .color(rimColor.opacity(0.92)), lineWidth: 1.5)
                        }
                    }
                }

                // X-axis hour ticks
                let ticks = [0, 3, 6, 9, 12, 15, 18, 21, 23]
                let tickY = gridHeight + 11
                for h in ticks {
                    let xCenter = gridOriginX + CGFloat(h) * (cellW + Self.cellGap) + cellW / 2.0
                    let isColHovered = hoveredCell?.hour == h
                    let text = h < 10 ? "0\(h)" : "\(h)"
                    context.draw(
                        Text(text)
                            .font(AppTypography.monoCaption(10))
                            .foregroundStyle(isColHovered ? Color.primary : Color.secondary),
                        at: CGPoint(x: xCenter, y: tickY),
                        anchor: .center
                    )
                }
            }
            .frame(height: 184)
            .background(
                GeometryReader { proxy in
                    Color.clear
                        .onAppear { canvasSize = proxy.size }
                        .onChange(of: proxy.size) { _, s in canvasSize = s }
                }
            )
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let loc):
                    let gridOriginX = Self.labelWidth
                    let gridWidth = max(1, canvasSize.width - gridOriginX)
                    let gridHeight = max(1, canvasSize.height - Self.axisHeight)
                    guard loc.x >= gridOriginX,
                          loc.x <= canvasSize.width,
                          loc.y >= 0,
                          loc.y <= gridHeight else {
                        hoveredCell = nil
                        return
                    }
                    let colStep = (gridWidth + Self.cellGap) / 24.0
                    let rowStep = (gridHeight + Self.cellGap) / 7.0
                    let h = max(0, min(23, Int((loc.x - gridOriginX) / colStep)))
                    let d = max(0, min(6, Int(loc.y / rowStep)))
                    hoveredCell = MatrixCell(day: d, hour: h)
                case .ended:
                    hoveredCell = nil
                }
            }
            .onDisappear { hoveredCell = nil }

            // Legend footer
            HStack(spacing: 12) {
                Text(stats.activeSlots > 0 ? "\(stats.activeSlots) active hour slots · Hover any cell to inspect" : "Start a coding session to populate hourly cadence")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                Spacer(minLength: 8)

                HStack(spacing: 4) {
                    Text("Less")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                    ForEach(0..<tiers.count, id: \.self) { idx in
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .fill(tiers[idx].flat)
                            .frame(width: 11, height: 11)
                    }
                    Text("More")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
                .fixedSize()
            }
        }
        .dashboardCard(padding: 16)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("7 by 24 time-of-day activity matrix")
        .accessibilityValue(
            stats.peakSlot.map { "Peak activity on \(WeekdayBucket.shortLabels[$0.day]) at \(AnalyticsFormat.hourLabel($0.hour))" }
                ?? "No hourly activity recorded"
        )
    }
}

// MARK: - Isolated Weekday Breakdown Card

private struct WeekdayBreakdownCard: View {
    let buckets: [WeekdayBucket]
    let peakWeekday: Int?

    @Environment(\.colorScheme) private var colorScheme
    @State private var hoveredWeekday: Int?
    @State private var canvasSize: CGSize = .zero

    var body: some View {
        let accent = CoralPalette.primaryAccent(for: colorScheme)
        let peakColor = CoralPalette.brightPeak(for: colorScheme)
        let isDark = colorScheme == .dark
        let maxCost = buckets.map(\.costUSD).max() ?? 0
        let weekdayCost = buckets.filter { $0.weekday < 5 }.reduce(0.0) { $0 + $1.costUSD }
        let weekendCost = buckets.filter { $0.weekday >= 5 }.reduce(0.0) { $0 + $1.costUSD }
        let totalCost = weekdayCost + weekendCost
        let weekdayShare = totalCost > 0 ? weekdayCost / totalCost : 0
        let weekendShare = totalCost > 0 ? weekendCost / totalCost : 0

        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text("Weekday Rhythm")
                    .font(.system(size: 13, weight: .semibold))
                Spacer(minLength: 4)
                if let wd = hoveredWeekday, wd >= 0, wd < buckets.count {
                    let b = buckets[wd]
                    Text("\(b.shortLabel) · \(NumberFormatting.compactUSD(b.costUSD)) · \(AnalyticsFormat.compactInt(b.turns)) turns · \(b.activeDays)d")
                        .font(AppTypography.monoCaption(10.5))
                        .foregroundStyle(accent)
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                } else if let pk = peakWeekday, pk >= 0, pk < buckets.count {
                    Text("Peak \(buckets[pk].shortLabel) · \(NumberFormatting.compactUSD(buckets[pk].costUSD))")
                        .font(AppTypography.monoCaption(10.5))
                        .foregroundStyle(accent)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(accent.opacity(0.10), in: Capsule())
                        .lineLimit(1)
                } else {
                    Text("—")
                        .font(AppTypography.monoCaption(10.5))
                        .foregroundStyle(.secondary)
                }
            }

            if maxCost <= 0.0001 {
                Text("No weekday spend recorded for this window.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 120, alignment: .center)
            } else {
                Canvas { context, size in
                    let count = max(1, buckets.count)
                    let bottomH: CGFloat = 20
                    let topPad: CGFloat = 12
                    let plotH = max(20, size.height - bottomH - topPad)
                    let gap: CGFloat = 8
                    let barW = max(10, (size.width - gap * CGFloat(count - 1)) / CGFloat(count))

                    for (idx, bucket) in buckets.enumerated() {
                        let x = CGFloat(idx) * (barW + gap)
                        let norm = maxCost > 0 ? CGFloat(bucket.costUSD / maxCost) : 0
                        let barH = bucket.costUSD > 0 ? max(4, plotH * norm) : 2
                        let y = topPad + (plotH - barH)
                        let rect = CGRect(x: x, y: y, width: barW, height: barH)
                        let path = Path(roundedRect: rect, cornerRadius: 5)

                        let isHovered = hoveredWeekday == idx
                        let isPeak = peakWeekday == idx
                        let isWeekend = idx >= 5

                        let fill: Color = {
                            if bucket.costUSD <= 0.0001 {
                                return Color.primary.opacity(0.08)
                            }
                            if isHovered {
                                return isDark ? peakColor : accent
                            }
                            if hoveredWeekday != nil {
                                return accent.opacity(isWeekend ? 0.28 : 0.40)
                            }
                            if isPeak {
                                return accent
                            }
                            return accent.opacity(isWeekend ? 0.45 : 0.72)
                        }()

                        context.fill(path, with: .color(fill))

                        context.draw(
                            Text(bucket.shortLabel)
                                .font(AppTypography.monoCaption(10))
                                .foregroundStyle(isHovered || isPeak ? Color.primary : Color.secondary),
                            at: CGPoint(x: x + barW / 2.0, y: size.height - 8),
                            anchor: .center
                        )
                    }
                }
                .frame(height: 128)
                .background(
                    GeometryReader { proxy in
                        Color.clear
                            .onAppear { canvasSize = proxy.size }
                            .onChange(of: proxy.size) { _, s in canvasSize = s }
                    }
                )
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let loc):
                        guard !buckets.isEmpty, canvasSize.width > 0 else { return }
                        let step = canvasSize.width / CGFloat(buckets.count)
                        let idx = max(0, min(buckets.count - 1, Int(loc.x / step)))
                        hoveredWeekday = idx
                    case .ended:
                        hoveredWeekday = nil
                    }
                }
                .onDisappear { hoveredWeekday = nil }
            }

            Divider()

            // Weekday vs Weekend Split Summary
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(accent)
                            .frame(width: 6, height: 6)
                        Text("Weekdays \(AnalyticsFormat.percentInt(weekdayShare))%")
                            .font(AppTypography.monoCaption(10.5))
                            .foregroundStyle(.primary)
                        Text("(\(NumberFormatting.compactUSD(weekdayCost)))")
                            .font(AppTypography.monoCaption(10.5))
                            .foregroundStyle(.secondary)
                    }

                    Spacer(minLength: 8)

                    HStack(spacing: 4) {
                        Circle()
                            .fill(accent.opacity(0.45))
                            .frame(width: 6, height: 6)
                        Text("Weekend \(AnalyticsFormat.percentInt(weekendShare))%")
                            .font(AppTypography.monoCaption(10.5))
                            .foregroundStyle(.primary)
                        Text("(\(NumberFormatting.compactUSD(weekendCost)))")
                            .font(AppTypography.monoCaption(10.5))
                            .foregroundStyle(.secondary)
                    }
                }
                .lineLimit(1)
                .minimumScaleFactor(0.85)

                DualRatioBar(
                    leadingWeight: weekdayCost,
                    trailingWeight: weekendCost,
                    leadingColor: accent,
                    trailingColor: accent.opacity(0.45),
                    height: 6,
                    spacing: 2,
                    minSegmentWidth: 4
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .dashboardCard(padding: 16)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Weekday rhythm: Weekdays \(AnalyticsFormat.percentInt(weekdayShare)) percent, Weekend \(AnalyticsFormat.percentInt(weekendShare)) percent")
    }
}

// MARK: - Provider Comparison Card

private struct ProviderComparisonCard: View {
    let summaries: [ProviderSummary]
    let activeFilter: ProviderFilter
    let rangeLabel: String

    @Environment(\.colorScheme) private var colorScheme

    private func accent(for provider: ProviderKind) -> Color {
        switch provider {
        case .claude: CoralPalette.claudeAccent(for: colorScheme)
        case .codex: CoralPalette.codexAccent(for: colorScheme)
        case .antigravity: CoralPalette.agyAccent(for: colorScheme)
        }
    }

    var body: some View {
        let activeSummaries = summaries.filter { $0.costUSD > 0.0001 }
        let totalActiveCost = activeSummaries.reduce(0.0) { $0 + $1.costUSD }

        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text("Provider Comparison")
                    .font(.system(size: 13, weight: .semibold))
                Spacer(minLength: 4)
                Text("All providers · \(rangeLabel)")
                    .font(AppTypography.monoCaption(10))
                    .foregroundStyle(.secondary)
            }

            if summaries.isEmpty {
                Text("No provider telemetry detected yet.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 140, alignment: .center)
            } else {
                // Proportional spend share bar across active providers
                GeometryReader { geo in
                    let count = activeSummaries.count
                    if count == 0 || totalActiveCost <= 0.0001 {
                        Capsule().fill(Color.primary.opacity(0.09))
                    } else {
                        let gapTotal = CGFloat(max(0, count - 1)) * 2
                        let usable = max(0, geo.size.width - gapTotal)
                        let minSeg: CGFloat = 6
                        let remaining = max(0, usable - minSeg * CGFloat(count))
                        HStack(spacing: 2) {
                            ForEach(activeSummaries) { item in
                                let w = minSeg + remaining * CGFloat(item.costUSD / totalActiveCost)
                                Capsule()
                                    .fill(accent(for: item.provider))
                                    .frame(width: w)
                            }
                        }
                    }
                }
                .frame(height: 8)
                .accessibilityHidden(true)

                VStack(spacing: 12) {
                    ForEach(summaries) { item in
                        providerRow(item)
                    }
                }
            }

            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .dashboardCard(padding: 16)
    }

    private func providerRow(_ item: ProviderSummary) -> some View {
        let color = accent(for: item.provider)
        let hasSpend = item.costUSD > 0.0001 || item.tokens > 0
        let sharePct = AnalyticsFormat.percentInt(item.costShare)
        let hitPct = AnalyticsFormat.percentInt(item.cacheHitRate)
        let isFilteredTarget = activeFilter.providerRawValue == item.provider.rawValue

        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Circle()
                    .fill(hasSpend ? color : Color.secondary.opacity(0.45))
                    .frame(width: 8, height: 8)

                Text(item.provider.displayName)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(hasSpend ? .primary : .secondary)

                if hasSpend {
                    Text("\(sharePct)%")
                        .font(AppTypography.monoCaption(10))
                        .foregroundStyle(color)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(color.opacity(0.12), in: Capsule())
                }

                Spacer(minLength: 4)

                Text(AnalyticsFormat.relativeDayLabel(item.lastActiveDay))
                    .font(AppTypography.monoCaption(10))
                    .foregroundStyle(.secondary)
                    .help(item.lastActiveDay.map { "Last active on \($0)" } ?? "No activity recorded")

                Text(NumberFormatting.compactUSD(item.costUSD))
                    .font(AppTypography.monoCaption(12))
                    .fontWeight(.semibold)
                    .foregroundStyle(hasSpend ? .primary : .secondary)
                    .monospacedDigit()
                    .frame(minWidth: 52, alignment: .trailing)
            }

            HStack(spacing: 8) {
                Text("\(NumberFormatting.compactTokens(item.tokens)) tok")
                Text("·")
                Text("\(AnalyticsFormat.compactInt(item.turns)) turns")
                Text("·")
                Text("\(item.sessions) ses")
                Spacer(minLength: 4)
                Text("Hit \(hitPct)%")
                    .foregroundStyle(hasSpend && hitPct > 0 ? CoralPalette.cacheAccent(for: colorScheme) : .secondary)
                Text("·")
                Text("\(AnalyticsFormat.unitUSD(item.avgCostPerTurn))/t")
            }
            .font(AppTypography.monoCaption(10))
            .foregroundStyle(.secondary)
            .monospacedDigit()
            .lineLimit(1)
            .minimumScaleFactor(0.85)
        }
        .padding(8)
        .background(
            isFilteredTarget
                ? color.opacity(0.08)
                : Color.primary.opacity(colorScheme == .dark ? 0.035 : 0.025),
            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
        )
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(item.provider.displayName): \(NumberFormatting.compactUSD(item.costUSD)), \(sharePct) percent share, last active \(AnalyticsFormat.relativeDayLabel(item.lastActiveDay))")
    }
}

// MARK: - Cache & Token Anatomy Card

private struct CacheAndTokenAnatomyCard: View {
    let efficiency: EfficiencySummary
    let netCostUSD: Double
    let cacheSavedUSD: Double

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let coral = CoralPalette.primaryAccent(for: colorScheme)
        let green = CoralPalette.cacheAccent(for: colorScheme)
        let agyBlue = CoralPalette.agyAccent(for: colorScheme)
        let gross = max(efficiency.grossAPIEquivalentUSD, netCostUSD + cacheSavedUSD)
        let netShare = gross > 0.0001 ? max(0, min(1, netCostUSD / gross)) : 0
        let savedShare = gross > 0.0001 ? max(0, min(1, cacheSavedUSD / gross)) : 0

        let hasSpend = gross > 0.0001
        let estShare = hasSpend ? max(0, min(1, efficiency.estimatedCostShare)) : 0
        let exactShare = hasSpend ? max(0, min(1, 1.0 - estShare)) : 0
        let exactPct = AnalyticsFormat.percentInt(exactShare)
        let estPct = AnalyticsFormat.percentInt(estShare)

        let ioDescriptor: String = {
            let r = efficiency.outputToInputRatio
            if r <= 0.001 { return "No token data" }
            if r >= 1.25 { return "Output-heavy generation" }
            if r >= 0.40 { return "Balanced prompt/reply" }
            return "Context-heavy prompting"
        }()

        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Cache & Token Anatomy")
                        .font(.system(size: 13, weight: .semibold))
                    Text("Net API equivalent vs. prompt cache savings")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }

                Spacer()

                VStack(alignment: .trailing, spacing: 4) {
                    Text("GROSS API VALUE")
                        .font(AppTypography.monoCaption(9.5))
                        .foregroundStyle(.secondary)
                    Text(NumberFormatting.compactUSD(gross))
                        .font(AppTypography.metricNumber(15))
                        .monospacedDigit()
                }
            }

            // Visual Stacked Bar: Net API Eq. vs Cache Saved
            VStack(alignment: .leading, spacing: 8) {
                DualRatioBar(
                    leadingWeight: netCostUSD,
                    trailingWeight: cacheSavedUSD,
                    leadingColor: coral,
                    trailingColor: green,
                    height: 12,
                    spacing: 4,
                    minSegmentWidth: 6
                )

                HStack(spacing: 16) {
                    HStack(spacing: 8) {
                        Circle().fill(coral).frame(width: 8, height: 8)
                        Text("Net API Eq.")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.secondary)
                        Text("\(NumberFormatting.compactUSD(netCostUSD)) (\(AnalyticsFormat.percentInt(netShare))%)")
                            .font(AppTypography.monoCaption(11))
                            .monospacedDigit()
                    }

                    HStack(spacing: 8) {
                        Circle().fill(green).frame(width: 8, height: 8)
                        Text("Cache Saved")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.secondary)
                        Text("+\(NumberFormatting.compactUSD(cacheSavedUSD)) (\(AnalyticsFormat.percentInt(savedShare))%)")
                            .font(AppTypography.monoCaption(11))
                            .foregroundStyle(green)
                            .monospacedDigit()
                    }

                    Spacer()
                }
            }

            Divider()

            // 3-column detailed breakdown
            HStack(alignment: .top, spacing: 16) {
                // 1. Cache Read vs Write
                VStack(alignment: .leading, spacing: 8) {
                    Text("CACHE READ VS WRITE")
                        .font(AppTypography.monoCaption(10))
                        .foregroundStyle(.secondary)

                    HStack(spacing: 8) {
                        Text("Read \(NumberFormatting.compactTokens(efficiency.cacheReadTokens))")
                            .font(AppTypography.monoCaption(11))
                            .foregroundStyle(green)
                        Spacer()
                        Text("Write \(NumberFormatting.compactTokens(efficiency.cacheCreateTokens))")
                            .font(AppTypography.monoCaption(11))
                            .foregroundStyle(agyBlue)
                    }
                    .monospacedDigit()

                    DualRatioBar(
                        leadingWeight: Double(efficiency.cacheReadTokens),
                        trailingWeight: Double(efficiency.cacheCreateTokens),
                        leadingColor: green,
                        trailingColor: agyBlue,
                        height: 6,
                        spacing: 2,
                        minSegmentWidth: 4
                    )

                    Text("Cache hit rate \(AnalyticsFormat.percentInt(efficiency.cacheHitRate))% of prompt input")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Divider()

                // 2. Output : Input Ratio
                VStack(alignment: .leading, spacing: 8) {
                    Text("OUTPUT : INPUT RATIO")
                        .font(AppTypography.monoCaption(10))
                        .foregroundStyle(.secondary)

                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(efficiency.outputToInputRatio > 0 ? String(format: "%.2fx", efficiency.outputToInputRatio) : "—")
                            .font(AppTypography.metricNumber(16))
                            .monospacedDigit()
                        Text("\(AnalyticsFormat.unitUSD(efficiency.costPerMillionTokens))/1M tok")
                            .font(AppTypography.monoCaption(10.5))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }

                    Text(ioDescriptor)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Divider()

                // 3. Pricing Confidence
                VStack(alignment: .leading, spacing: 8) {
                    Text("PRICING CONFIDENCE")
                        .font(AppTypography.monoCaption(10))
                        .foregroundStyle(.secondary)

                    HStack(spacing: 8) {
                        Text(hasSpend ? "\(exactPct)% exact" : "—")
                            .font(AppTypography.monoCaption(11))
                            .foregroundStyle(hasSpend ? green : .secondary)
                        Spacer()
                        Text(hasSpend ? "\(estPct)% ~est." : "0% ~est.")
                            .font(AppTypography.monoCaption(11))
                            .foregroundStyle(.secondary)
                            .opacity(hasSpend && estPct > 0 ? 1.0 : 0.6)
                    }
                    .monospacedDigit()

                    DualRatioBar(
                        leadingWeight: hasSpend ? exactShare : 0,
                        trailingWeight: hasSpend ? estShare : 0,
                        leadingColor: green,
                        trailingColor: Color.orange.opacity(0.75),
                        height: 6,
                        spacing: 2,
                        minSegmentWidth: 4
                    )

                    Text(
                        !hasSpend
                            ? "No spend recorded in this window"
                            : (estPct == 0 ? "100% matched against local pricing catalog" : "Estimated rows use nearest model-family rates")
                    )
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .dashboardCard(padding: 16)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Cache and token anatomy: Gross value \(NumberFormatting.compactUSD(gross)), net \(NumberFormatting.compactUSD(netCostUSD)), saved \(NumberFormatting.compactUSD(cacheSavedUSD))")
    }
}

/// Overflow-proof 2-segment proportional bar used across Insights cards.
private struct DualRatioBar: View {
    let leadingWeight: Double
    let trailingWeight: Double
    let leadingColor: Color
    let trailingColor: Color
    let height: CGFloat
    let spacing: CGFloat
    let minSegmentWidth: CGFloat

    var body: some View {
        GeometryReader { geo in
            let hasLeading = leadingWeight > 0.0001
            let hasTrailing = trailingWeight > 0.0001
            let total = (hasLeading ? leadingWeight : 0) + (hasTrailing ? trailingWeight : 0)

            if total <= 0.0001 {
                Capsule().fill(Color.primary.opacity(0.09))
            } else if hasLeading && hasTrailing {
                let usable = max(0, geo.size.width - spacing)
                let minW = min(minSegmentWidth, usable / 2)
                let remaining = max(0, usable - minW * 2)
                let leadW = minW + remaining * CGFloat(leadingWeight / total)
                let trailW = max(minW, usable - leadW)
                HStack(spacing: spacing) {
                    Capsule().fill(leadingColor).frame(width: leadW)
                    Capsule().fill(trailingColor).frame(width: trailW)
                }
            } else {
                Capsule().fill(hasLeading ? leadingColor : trailingColor)
            }
        }
        .frame(height: height)
        .accessibilityHidden(true)
    }
}

// MARK: - Subscription ROI ("Milking Multiplier") Card & Retina PNG Share Card Exporter

private struct SubscriptionROICard: View {
    @Bindable var state: AppState
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var feedbackLabel: String?
    @State private var feedbackTask: Task<Void, Never>?

    private var dailyWindowCosts: [Double] {
        state.snapshot.dailySeries
            .suffix(max(1, min(30, state.timeRange.dayCount)))
            .map(\.costUSD)
    }

    private func providerAccent(_ kind: ProviderKind) -> Color {
        switch kind {
        case .claude: CoralPalette.claudeAccent(for: colorScheme)
        case .codex: CoralPalette.codexAccent(for: colorScheme)
        case .antigravity: CoralPalette.agyAccent(for: colorScheme)
        }
    }

    var body: some View {
        let roi = state.subscriptionROI
        let rangeLabel = state.timeRange.rawValue
        let coral = CoralPalette.primaryAccent(for: colorScheme)
        let green = CoralPalette.cacheAccent(for: colorScheme)

        if !roi.hasConfiguredPlan {
            HStack(spacing: 12) {
                Image(systemName: "sparkles.rectangle.stack.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(coral)

                VStack(alignment: .leading, spacing: 4) {
                    Text("Subscription ROI · Milking Multiplier")
                        .font(.system(size: 13, weight: .semibold))
                    Text("Add your monthly AI plan costs ($20 / $100 / $200) in Settings to track real API-equivalent ROI and export share cards.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }

                Spacer(minLength: 8)

                Button("Configure Plans…") {
                    SoundEngine.shared.play(.click)
                    state.onOpenSettings?()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Open Settings to set monthly subscription prices per provider")
            }
            .dashboardCard(padding: 16)
        } else {
            let mult = roi.roiMultiplier ?? 0
            let net = roi.netValueExtractedUSD
            let isProfitable = net >= -0.005
            let configuredProviders = roi.providerItems.filter { $0.isConfigured }

            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            Text("SUBSCRIPTION ROI · MILKING MULTIPLIER")
                                .font(AppTypography.monoCaption(10))
                                .foregroundStyle(coral)
                            Text(rangeLabel)
                                .font(AppTypography.monoCaption(10))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(Color.primary.opacity(0.07), in: Capsule())
                        }
                        Text(
                            roi.rangeDays == 30
                                ? "\(NumberFormatting.compactUSD(roi.subscribedAPIEquivalentUSD)) API-equivalent value extracted from \(NumberFormatting.compactUSD(roi.configuredMonthlyUSD))/mo plans"
                                : "\(NumberFormatting.compactUSD(roi.subscribedAPIEquivalentUSD)) API-equivalent value vs \(NumberFormatting.compactUSD(roi.periodSubscriptionUSD)) prorated (\(NumberFormatting.compactUSD(roi.configuredMonthlyUSD))/mo)"
                        )
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    }

                    Spacer(minLength: 8)

                    HStack(spacing: 8) {
                        if let feedbackLabel {
                            Text(feedbackLabel)
                                .font(AppTypography.monoCaption(10.5))
                                .foregroundStyle(green)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(green.opacity(0.12), in: Capsule())
                                .transition(.opacity)
                        }

                        Button {
                            copySummaryText(roi: roi, rangeLabel: rangeLabel)
                        } label: {
                            Label("Copy Summary", systemImage: "doc.on.doc")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help("Copy a privacy-safe text summary of your Subscription ROI to the clipboard")

                        Button {
                            copyPNGCard(roi: roi, rangeLabel: rangeLabel)
                        } label: {
                            Label("Copy Card", systemImage: "photo.on.rectangle")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help("Copy a 2× Retina PNG ROI card to the clipboard")

                        Button {
                            exportPNGCard(roi: roi, rangeLabel: rangeLabel)
                        } label: {
                            Label("Export PNG…", systemImage: "square.and.arrow.up")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help("Save a shareable 1200×640 PNG ROI card to disk")
                    }
                }

                HStack(alignment: .center, spacing: 24) {
                    // Hero Multiplier
                    VStack(alignment: .leading, spacing: 4) {
                        Text("MULTIPLIER")
                            .font(AppTypography.monoCaption(10))
                            .foregroundStyle(.secondary)
                        Text(NumberFormatting.formatMultiplier(mult))
                            .font(AppTypography.heroNumber(28))
                            .foregroundStyle(mult >= 1.0 ? coral : .primary)
                            .monospacedDigit()
                            .contentTransition(.numericText(value: mult))
                            .animation(reduceMotion ? .none : .snappy(duration: 0.25), value: mult)
                    }

                    Divider()
                        .frame(height: 40)

                    // Net Value Extracted
                    VStack(alignment: .leading, spacing: 4) {
                        Text(isProfitable ? "NET VALUE EXTRACTED" : "TO BREAK-EVEN")
                            .font(AppTypography.monoCaption(10))
                            .foregroundStyle(.secondary)
                        Text(NumberFormatting.signedCompactUSD(net))
                            .font(AppTypography.metricNumber(22))
                            .foregroundStyle(isProfitable ? green : .secondary)
                            .monospacedDigit()
                            .contentTransition(.numericText(value: net))
                            .animation(reduceMotion ? .none : .snappy(duration: 0.25), value: net)
                    }

                    Divider()
                        .frame(height: 40)

                    // Subscribed API Eq vs Plan Spend Bar
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("Plan Cost \(NumberFormatting.compactUSD(roi.periodSubscriptionUSD))")
                                .font(AppTypography.monoCaption(10.5))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text("API Value \(NumberFormatting.compactUSD(roi.subscribedAPIEquivalentUSD))")
                                .font(AppTypography.monoCaption(10.5))
                                .foregroundStyle(coral)
                        }
                        .monospacedDigit()

                        let surplus = roi.subscribedAPIEquivalentUSD - roi.periodSubscriptionUSD
                        if surplus > 0.005 {
                            DualRatioBar(
                                leadingWeight: roi.periodSubscriptionUSD,
                                trailingWeight: surplus,
                                leadingColor: Color.secondary.opacity(0.45),
                                trailingColor: coral,
                                height: 8,
                                spacing: 4,
                                minSegmentWidth: 6
                            )
                        } else {
                            DualRatioBar(
                                leadingWeight: roi.subscribedAPIEquivalentUSD,
                                trailingWeight: max(0, roi.periodSubscriptionUSD - roi.subscribedAPIEquivalentUSD),
                                leadingColor: coral,
                                trailingColor: Color.primary.opacity(0.09),
                                height: 8,
                                spacing: 4,
                                minSegmentWidth: 6
                            )
                        }
                    }
                    .frame(maxWidth: .infinity)
                }

                if !configuredProviders.isEmpty {
                    HStack(spacing: 12) {
                        ForEach(configuredProviders) { item in
                            let accent = providerAccent(item.provider)
                            let itemMult = item.roiMultiplier ?? 0
                            let denomLabel = roi.rangeDays == 30
                                ? "\(NumberFormatting.compactUSD(item.monthlySubscriptionUSD)) mo"
                                : NumberFormatting.compactUSD(item.periodSubscriptionUSD)
                            HStack(spacing: 8) {
                                Circle()
                                    .fill(accent)
                                    .frame(width: 8, height: 8)
                                Text(item.provider.shortName)
                                    .font(.system(size: 11.5, weight: .semibold))
                                Text(NumberFormatting.formatMultiplier(itemMult))
                                    .font(AppTypography.monoCaption(11))
                                    .foregroundStyle(accent)
                                Text("(\(NumberFormatting.compactUSD(item.apiEquivalentUSD)) / \(denomLabel))")
                                    .font(AppTypography.monoCaption(10.5))
                                    .foregroundStyle(.secondary)
                            }
                            .monospacedDigit()
                            .padding(.horizontal, 12)
                            .padding(.vertical, 4)
                            .background(accent.opacity(0.08), in: Capsule())
                        }

                        if roi.unconfiguredAPIEquivalentUSD > 0.01 {
                            Text("+\(NumberFormatting.compactUSD(roi.unconfiguredAPIEquivalentUSD)) on $0/mo tools")
                                .font(AppTypography.monoCaption(10.5))
                                .foregroundStyle(.secondary)
                        }

                        Spacer(minLength: 0)
                    }
                }
            }
            .dashboardCard(padding: 16, tinted: true)
            .onDisappear {
                feedbackTask?.cancel()
            }
        }
    }

    private func flashFeedback(_ text: String) {
        feedbackTask?.cancel()
        withAnimation(reduceMotion ? .none : .easeOut(duration: 0.16)) {
            feedbackLabel = text
        }
        feedbackTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(2.0))
            guard !Task.isCancelled else { return }
            withAnimation(reduceMotion ? .none : .easeOut(duration: 0.2)) {
                feedbackLabel = nil
            }
        }
    }

    private func copySummaryText(roi: SubscriptionROISummary, rangeLabel: String) {
        SoundEngine.shared.play(.click)
        let summary = roi.shareSummaryText(
            timeRangeLabel: rangeLabel,
            currentStreakDays: state.snapshot.currentStreakDays
        )
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(summary, forType: .string)
        flashFeedback("Summary copied")
    }

    private func copyPNGCard(roi: SubscriptionROISummary, rangeLabel: String) {
        SoundEngine.shared.play(.click)
        guard let pngData = MilkingROIShareCardRenderer.renderPNGData(
            roi: roi,
            timeRangeLabel: rangeLabel,
            currentStreakDays: state.snapshot.currentStreakDays,
            dailyCosts: dailyWindowCosts
        ) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setData(pngData, forType: .png)
        flashFeedback("Card copied")
    }

    private func exportPNGCard(roi: SubscriptionROISummary, rangeLabel: String) {
        SoundEngine.shared.play(.click)
        guard let pngData = MilkingROIShareCardRenderer.renderPNGData(
            roi: roi,
            timeRangeLabel: rangeLabel,
            currentStreakDays: state.snapshot.currentStreakDays,
            dailyCosts: dailyWindowCosts
        ) else { return }

        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = "milkit-roi-\(rangeLabel.lowercased()).png"
        panel.title = "Export Milkit ROI Card"
        if panel.runModal() == .OK, let url = panel.url {
            do {
                try pngData.write(to: url, options: .atomic)
                flashFeedback("Saved PNG")
            } catch {
                flashFeedback("Export failed")
            }
        }
    }
}

/// Pure SwiftUI Retina PNG renderer for the privacy-safe Subscription ROI Share Card (1200×640 px @ 2×).
@MainActor
public enum MilkingROIShareCardRenderer {
    public static let cardSize = CGSize(width: 600, height: 320)

    public static func renderPNGData(
        roi: SubscriptionROISummary,
        timeRangeLabel: String,
        currentStreakDays: Int,
        dailyCosts: [Double],
        scale: CGFloat = 2.0
    ) -> Data? {
        let view = MilkingROIShareCardView(
            roi: roi,
            timeRangeLabel: timeRangeLabel,
            currentStreakDays: currentStreakDays,
            dailyCosts: dailyCosts
        )
        .frame(width: cardSize.width, height: cardSize.height)
        .environment(\.colorScheme, .dark)

        let renderer = ImageRenderer(content: view)
        renderer.scale = max(1.0, scale)
        renderer.proposedSize = ProposedViewSize(cardSize)
        guard let cgImage = renderer.cgImage else { return nil }
        let rep = NSBitmapImageRep(cgImage: cgImage)
        return rep.representation(using: .png, properties: [:])
    }
}

private struct MilkingROIShareCardView: View {
    let roi: SubscriptionROISummary
    let timeRangeLabel: String
    let currentStreakDays: Int
    let dailyCosts: [Double]

    var body: some View {
        let mult = roi.roiMultiplier ?? 0
        let net = roi.netValueExtractedUSD
        let coralBright = CoralPalette.c300.color
        let coralMid = CoralPalette.c400.color
        let coralDeep = CoralPalette.c700.color
        let green = CoralPalette.cacheAccent(for: .dark)
        let bars: [Double] = {
            let trimmed = Array(dailyCosts.suffix(30))
            return trimmed.isEmpty ? Array(repeating: 0.0, count: 14) : trimmed
        }()
        let maxBar = max(0.01, bars.max() ?? 1.0)
        let configuredProviders = roi.providerItems.filter { $0.isConfigured }

        ZStack {
            LinearGradient(
                colors: [
                    Color(red: 0.08, green: 0.07, blue: 0.08),
                    Color(red: 0.13, green: 0.09, blue: 0.09),
                    Color(red: 0.09, green: 0.08, blue: 0.09)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            RadialGradient(
                colors: [coralDeep.opacity(0.38), Color.clear],
                center: .topTrailing,
                startRadius: 16,
                endRadius: 340
            )

            VStack(alignment: .leading, spacing: 16) {
                // Header
                HStack(alignment: .center, spacing: 8) {
                    Circle()
                        .fill(coralBright)
                        .frame(width: 8, height: 8)
                    Text("MILKIT · SUBSCRIPTION ROI")
                        .font(AppTypography.monoCaption(11))
                        .foregroundStyle(coralBright)
                    Spacer()
                    Text("\(timeRangeLabel) · \(roi.providerFilter == .all ? "ALL PLANS" : roi.providerFilter.rawValue.uppercased())")
                        .font(AppTypography.monoCaption(10.5))
                        .foregroundStyle(Color.white.opacity(0.75))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 4)
                        .background(Color.white.opacity(0.08), in: Capsule())
                }

                // Hero Multiplier + Metrics
                HStack(alignment: .lastTextBaseline, spacing: 24) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(roi.hasConfiguredPlan ? NumberFormatting.formatMultiplier(mult) : NumberFormatting.compactUSD(roi.totalAPIEquivalentUSD))
                            .font(AppTypography.heroNumber(48))
                            .foregroundStyle(.white)
                            .monospacedDigit()
                        Text(roi.hasConfiguredPlan ? "MILKING MULTIPLIER" : "API-EQUIVALENT BURN")
                            .font(AppTypography.monoCaption(10.5))
                            .foregroundStyle(coralBright)
                    }

                    Spacer()

                    if roi.hasConfiguredPlan {
                        VStack(alignment: .trailing, spacing: 4) {
                            Text(NumberFormatting.signedCompactUSD(net))
                                .font(AppTypography.metricNumber(26))
                                .foregroundStyle(net >= 0 ? green : Color.white.opacity(0.8))
                                .monospacedDigit()
                            Text("NET VALUE (\(NumberFormatting.compactUSD(roi.subscribedAPIEquivalentUSD)) vs \(NumberFormatting.compactUSD(roi.periodSubscriptionUSD)))")
                                .font(AppTypography.monoCaption(10))
                                .foregroundStyle(Color.white.opacity(0.68))
                        }
                    }
                }

                // Mini Coral Skyline Bars
                HStack(alignment: .bottom, spacing: 4) {
                    ForEach(Array(bars.enumerated()), id: \.offset) { _, val in
                        let norm = max(0, min(1, val / maxBar))
                        let barH = val > 0.0001 ? max(6, 56 * CGFloat(sqrt(norm))) : 3
                        RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                            .fill(
                                val > 0.0001
                                    ? LinearGradient(
                                        colors: [coralBright, coralMid],
                                        startPoint: .top,
                                        endPoint: .bottom
                                    )
                                    : LinearGradient(
                                        colors: [Color.white.opacity(0.10), Color.white.opacity(0.08)],
                                        startPoint: .top,
                                        endPoint: .bottom
                                    )
                            )
                            .frame(maxWidth: .infinity)
                            .frame(height: barH)
                    }
                }
                .frame(height: 60, alignment: .bottom)

                Spacer(minLength: 0)

                // Footer KPIs (strictly privacy-safe: zero repo names, zero paths)
                HStack(spacing: 12) {
                    Text("\(NumberFormatting.compactTokens(roi.totalTokens)) tokens")
                    Text("·")
                    Text("+\(NumberFormatting.compactUSD(roi.cacheSavedUSD)) cache saved")
                    if currentStreakDays > 0 {
                        Text("·")
                        Text("\(currentStreakDays)d streak")
                    }
                    if !configuredProviders.isEmpty {
                        Text("·")
                        Text(
                            configuredProviders.map {
                                "\($0.provider.shortName) \(NumberFormatting.formatMultiplier($0.roiMultiplier ?? 0))"
                            }.joined(separator: " / ")
                        )
                        .lineLimit(1)
                    }
                    Spacer()
                    Text("milkit")
                        .foregroundStyle(coralBright)
                }
                .font(AppTypography.monoCaption(10.5))
                .foregroundStyle(Color.white.opacity(0.70))
                .monospacedDigit()
            }
            .padding(24)
        }
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(coralBright.opacity(0.32), lineWidth: 1.25)
        )
    }
}
