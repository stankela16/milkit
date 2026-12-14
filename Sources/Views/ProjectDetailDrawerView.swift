import AppKit
import SwiftUI

/// Dismissible deep-dive drawer for a selected project inside the Projects tab.
/// Mirrors `DayBreakdownDrawerView`'s visual craft with interactive daily trend, 24h strip, and top models.
public struct ProjectDetailDrawerView: View {
    public let projectName: String
    public let detail: ProjectDetailBreakdown?
    public let isLoading: Bool
    public let timeRangeLabel: String
    public let onClose: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var isCloseHovered = false
    @State private var didCopy = false
    @State private var copyResetTask: Task<Void, Never>?

    public init(
        projectName: String,
        detail: ProjectDetailBreakdown?,
        isLoading: Bool,
        timeRangeLabel: String,
        onClose: @escaping () -> Void
    ) {
        self.projectName = projectName
        self.detail = detail
        self.isLoading = isLoading
        self.timeRangeLabel = timeRangeLabel
        self.onClose = onClose
    }

    private var activeDetail: ProjectDetailBreakdown? {
        guard let detail, detail.project == projectName else { return nil }
        return detail
    }

    public var body: some View {
        let currentDetail = activeDetail

        VStack(alignment: .leading, spacing: 12) {
            headerRow

            Divider()

            if isLoading && currentDetail == nil {
                HStack(spacing: 12) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Loading telemetry for \(projectName)…")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 120, alignment: .center)
            } else if let detail = currentDetail {
                statPillsRow(detail)

                HStack(alignment: .top, spacing: 16) {
                    // Left: Daily Spend Trend + Compact 24h Hourly Strip
                    VStack(alignment: .leading, spacing: 12) {
                        ProjectDailyTrendChart(
                            series: detail.dailySeries,
                            timeRangeLabel: timeRangeLabel
                        )
                        ProjectHourlyStripChart(hourlyCosts: detail.hourlyCosts)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    Divider()

                    // Right: Top Models Used
                    topModelsColumn(detail.topModels, totalCost: detail.totalCostUSD)
                        .frame(width: 288, alignment: .leading)
                }
                .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("No detailed telemetry available for \(projectName) in \(timeRangeLabel).")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 80, alignment: .center)
            }
        }
        .dashboardCard(padding: 16, tinted: true)
        .onKeyPress(.escape) {
            onClose()
            return .handled
        }
        .onChange(of: projectName) { _, _ in
            copyResetTask?.cancel()
            copyResetTask = nil
            didCopy = false
        }
        .onDisappear {
            copyResetTask?.cancel()
            copyResetTask = nil
        }
    }

    // MARK: - Header

    private var headerRow: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Image(systemName: "folder.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(CoralPalette.primaryAccent(for: colorScheme))

                    Text(projectName)
                        .font(.system(size: 14, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Text(timeRangeLabel)
                        .font(AppTypography.monoCaption(10))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.primary.opacity(0.07), in: Capsule())

                    if isLoading && activeDetail != nil {
                        ProgressView()
                            .controlSize(.mini)
                    }
                }

                HStack(spacing: 8) {
                    if let lastDay = activeDetail?.lastActiveDay {
                        Text("Last active \(AnalyticsFormat.shortDayKey(lastDay)) (\(AnalyticsFormat.relativeDayLabel(lastDay)))")
                            .font(AppTypography.monoCaption(10.5))
                            .foregroundStyle(.secondary)
                    } else if !isLoading {
                        Text("No activity in \(timeRangeLabel)")
                            .font(AppTypography.monoCaption(10.5))
                            .foregroundStyle(.secondary)
                    }

                    if let detail = activeDetail {
                        providerSplitPills(detail)
                    }
                }
            }

            Spacer(minLength: 8)

            if let detail = activeDetail {
                Button {
                    copySummary(detail)
                } label: {
                    Label(didCopy ? "Copied" : "Copy Summary", systemImage: didCopy ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(didCopy ? CoralPalette.cacheAccent(for: colorScheme) : .primary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.plain)
                .help("Copy project telemetry summary to clipboard")
                .accessibilityLabel("Copy Summary for \(projectName)")
            }

            Button(action: onClose) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 16))
                    .foregroundStyle(isCloseHovered ? .primary : .secondary)
            }
            .buttonStyle(.plain)
            .onHover { isCloseHovered = $0 }
            .keyboardShortcut(.escape, modifiers: [])
            .help("Close project breakdown (Esc)")
            .accessibilityLabel("Close project breakdown")
        }
    }

    @ViewBuilder
    private func providerSplitPills(_ detail: ProjectDetailBreakdown) -> some View {
        let total = max(0.0001, detail.claudeCostUSD + detail.codexCostUSD + detail.agyCostUSD)
        HStack(spacing: 4) {
            if detail.claudeCostUSD > 0.0001 {
                providerPill(
                    name: "Claude",
                    share: detail.claudeCostUSD / total,
                    color: CoralPalette.claudeAccent(for: colorScheme)
                )
            }
            if detail.codexCostUSD > 0.0001 {
                providerPill(
                    name: "Codex",
                    share: detail.codexCostUSD / total,
                    color: CoralPalette.codexAccent(for: colorScheme)
                )
            }
            if detail.agyCostUSD > 0.0001 {
                providerPill(
                    name: "AGY",
                    share: detail.agyCostUSD / total,
                    color: CoralPalette.agyAccent(for: colorScheme)
                )
            }
        }
    }

    private func providerPill(name: String, share: Double, color: Color) -> some View {
        let pct = AnalyticsFormat.percentInt(share)
        return HStack(spacing: 4) {
            Circle()
                .fill(color)
                .frame(width: 6, height: 6)
            Text("\(name) \(pct)%")
                .font(AppTypography.monoCaption(10))
                .foregroundStyle(.primary.opacity(0.85))
                .monospacedDigit()
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(color.opacity(0.12), in: Capsule())
    }

    // MARK: - 4 Compact Stat Pills

    private func statPillsRow(_ detail: ProjectDetailBreakdown) -> some View {
        let costPerTurn = detail.turns > 0 ? detail.totalCostUSD / Double(detail.turns) : 0
        let tokPerTurn = detail.turns > 0 ? detail.totalTokens / detail.turns : 0
        let hitPct = AnalyticsFormat.percentInt(detail.cacheHitRate)

        return HStack(spacing: 12) {
            statPill(
                title: "API EQ.",
                value: NumberFormatting.compactUSD(detail.totalCostUSD),
                subtitle: detail.turns > 0 ? "\(AnalyticsFormat.unitUSD(costPerTurn))/turn" : "No turns",
                valueColor: .primary
            )

            statPill(
                title: "TOKENS",
                value: NumberFormatting.compactTokens(detail.totalTokens),
                subtitle: detail.turns > 0 ? "\(NumberFormatting.compactTokens(tokPerTurn))/turn" : "—",
                valueColor: .primary
            )

            statPill(
                title: "TURNS & SESSIONS",
                value: "\(AnalyticsFormat.compactInt(detail.turns)) turns",
                subtitle: "\(detail.sessions) \(detail.sessions == 1 ? "session" : "sessions")",
                valueColor: .primary
            )

            statPill(
                title: "CACHE HIT",
                value: "\(hitPct)%",
                subtitle: "+\(NumberFormatting.compactUSD(detail.cacheSavedUSD)) saved",
                valueColor: CoralPalette.cacheAccent(for: colorScheme),
                subtitleColor: CoralPalette.cacheAccent(for: colorScheme)
            )
        }
    }

    private func statPill(
        title: String,
        value: String,
        subtitle: String,
        valueColor: Color,
        subtitleColor: Color = .secondary
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(AppTypography.monoCaption(9.5))
                .foregroundStyle(.secondary)
            Text(value)
                .font(AppTypography.metricNumber(15))
                .foregroundStyle(valueColor)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.85)
            Text(subtitle)
                .font(AppTypography.monoCaption(10))
                .foregroundStyle(subtitleColor)
                .monospacedDigit()
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            Color(nsColor: .controlBackgroundColor).opacity(colorScheme == .dark ? 0.50 : 0.72),
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
        )
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title): \(value), \(subtitle)")
    }

    // MARK: - Top Models Column

    private func topModelsColumn(_ models: [ModelStat], totalCost: Double) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("TOP MODELS USED")
                    .font(AppTypography.monoCaption(10))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("\(models.count)")
                    .font(AppTypography.monoCaption(10))
                    .foregroundStyle(.secondary)
            }

            if models.isEmpty {
                Text("No model breakdown available.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 8)
            } else {
                VStack(spacing: 8) {
                    ForEach(models.prefix(6)) { m in
                        modelRow(m, totalCost: totalCost)
                    }
                    if models.count > 6 {
                        Text("+\(models.count - 6) more models")
                            .font(AppTypography.monoCaption(10))
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func modelRow(_ m: ModelStat, totalCost: Double) -> some View {
        let provider = ProviderKind(rawValue: m.provider)
        let providerColor: Color = switch provider {
        case .claude: CoralPalette.claudeAccent(for: colorScheme)
        case .codex: CoralPalette.codexAccent(for: colorScheme)
        case .antigravity, .none: CoralPalette.agyAccent(for: colorScheme)
        }
        let hitPct = AnalyticsFormat.percentInt(m.cacheHitRate)
        let share = totalCost > 0.0001 ? max(0, min(1, m.costUSD / totalCost)) : 0

        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Circle()
                    .fill(providerColor)
                    .frame(width: 6, height: 6)

                Text(m.model)
                    .font(.system(size: 11.5, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)

                if m.isEstimated {
                    Text("~est.")
                        .font(AppTypography.monoCaption(9.5))
                        .foregroundStyle(.secondary)
                        .help("Estimated API pricing from closest model family")
                }

                Spacer(minLength: 4)

                Text(NumberFormatting.compactUSD(m.costUSD))
                    .font(AppTypography.monoCaption(11.5))
                    .fontWeight(.semibold)
                    .monospacedDigit()
            }

            HStack(spacing: 8) {
                Text("\(AnalyticsFormat.compactInt(m.turns)) turns")
                    .font(AppTypography.monoCaption(10))
                    .foregroundStyle(.secondary)
                Text("·")
                    .font(AppTypography.monoCaption(10))
                    .foregroundStyle(.secondary)
                Text("Cache \(hitPct)%")
                    .font(AppTypography.monoCaption(10))
                    .foregroundStyle(hitPct > 0 ? CoralPalette.cacheAccent(for: colorScheme) : .secondary)
                Spacer(minLength: 4)
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.primary.opacity(0.08))
                        if share > 0 {
                            Capsule()
                                .fill(providerColor.opacity(0.85))
                                .frame(width: max(4, geo.size.width * CGFloat(share)))
                        }
                    }
                }
                .frame(width: 48, height: 4)
            }
            .monospacedDigit()
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(m.model): \(NumberFormatting.compactUSD(m.costUSD)), \(m.turns) turns, \(hitPct) percent cache hit")
    }

    // MARK: - Clipboard Summary

    private func copySummary(_ detail: ProjectDetailBreakdown) {
        let hitPct = AnalyticsFormat.percentInt(detail.cacheHitRate)
        let topModel = detail.topModels.first?.model ?? "—"
        let text = """
        \(detail.project) (\(timeRangeLabel)): \(NumberFormatting.compactUSD(detail.totalCostUSD)) API eq. · \(NumberFormatting.compactTokens(detail.totalTokens)) tokens · \(detail.turns) turns · \(detail.sessions) sessions · \(hitPct)% cache hit (+\(NumberFormatting.compactUSD(detail.cacheSavedUSD)) saved) · Top model: \(topModel)
        """
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        SoundEngine.shared.play(.click)
        didCopy = true
        copyResetTask?.cancel()
        copyResetTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            didCopy = false
        }
    }
}

// MARK: - Isolated Interactive Daily Spend Trend Bar Chart

private struct ProjectDailyTrendChart: View {
    let series: [ProjectDayPoint]
    let timeRangeLabel: String

    @Environment(\.colorScheme) private var colorScheme
    @State private var hoveredIdx: Int?
    @State private var chartWidth: CGFloat = 0

    var body: some View {
        let accent = CoralPalette.primaryAccent(for: colorScheme)
        let peakColor = CoralPalette.brightPeak(for: colorScheme)
        let isDark = colorScheme == .dark
        let maxCost = series.map(\.costUSD).max() ?? 0
        let peakPoint = series.max(by: { $0.costUSD < $1.costUSD })

        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("DAILY SPEND TREND (\(timeRangeLabel))")
                    .font(AppTypography.monoCaption(10))
                    .foregroundStyle(.secondary)

                Spacer(minLength: 4)

                if let idx = hoveredIdx, series.indices.contains(idx) {
                    let pt = series[idx]
                    HStack(spacing: 4) {
                        Circle().fill(accent).frame(width: 6, height: 6)
                        Text("\(AnalyticsFormat.shortDayKey(pt.dayKey)) · \(NumberFormatting.compactUSD(pt.costUSD)) · \(AnalyticsFormat.compactInt(pt.turns))t")
                            .font(AppTypography.monoCaption(10.5))
                            .foregroundStyle(accent)
                            .monospacedDigit()
                    }
                    .lineLimit(1)
                } else if let peak = peakPoint, peak.costUSD > 0.0001 {
                    Text("Peak \(AnalyticsFormat.shortDayKey(peak.dayKey)) · \(NumberFormatting.compactUSD(peak.costUSD))")
                        .font(AppTypography.monoCaption(10))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .lineLimit(1)
                }
            }

            if series.isEmpty || maxCost <= 0.0001 {
                Text("No daily spend recorded in this period.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 84, alignment: .center)
            } else {
                Canvas { context, size in
                    let bottomAxisH: CGFloat = 16
                    let topPad: CGFloat = 6
                    let plotH = max(16, size.height - bottomAxisH - topPad)
                    let count = series.count
                    guard size.width > 4, count > 0 else { return }
                    let step = size.width / CGFloat(count)
                    let desiredGap: CGFloat = count > 90 ? 0.5 : (count > 35 ? 1.5 : 3.0)
                    let gap = min(desiredGap, step * 0.35)
                    let barW = max(0.5, step - gap)
                    let corner = max(0, min(3.0, barW * 0.35))

                    for (idx, pt) in series.enumerated() {
                        let x = CGFloat(idx) * step + gap * 0.5
                        let norm = maxCost > 0 ? CGFloat(pt.costUSD / maxCost) : 0
                        let h = pt.costUSD > 0 ? max(3.0, plotH * norm) : 1.5
                        let y = topPad + (plotH - h)
                        let rect = CGRect(x: x, y: y, width: barW, height: h)
                        let path = Path(roundedRect: rect, cornerRadius: corner)

                        let isHovered = hoveredIdx == idx
                        let color: Color = {
                            if pt.costUSD <= 0.0001 {
                                return isHovered ? accent.opacity(0.35) : Color.primary.opacity(0.08)
                            }
                            if isHovered {
                                return isDark ? peakColor : accent
                            }
                            if hoveredIdx != nil {
                                return accent.opacity(0.40)
                            }
                            return accent.opacity(0.84)
                        }()

                        context.fill(path, with: .color(color))
                    }

                    // Start / Mid / End labels
                    let tickIndices = [0, count / 2, count - 1]
                    for ti in Set(tickIndices) where series.indices.contains(ti) {
                        let xCenter = CGFloat(ti) * step + step * 0.5
                        let clampedX = min(max(xCenter, 22), max(22, size.width - 22))
                        context.draw(
                            Text(AnalyticsFormat.shortDayKey(series[ti].dayKey))
                                .font(AppTypography.monoCaption(9.5))
                                .foregroundStyle(.secondary),
                            at: CGPoint(x: clampedX, y: size.height - 6),
                            anchor: .center
                        )
                    }
                }
                .frame(height: 92)
                .background(
                    GeometryReader { proxy in
                        Color.clear
                            .onAppear { chartWidth = proxy.size.width }
                            .onChange(of: proxy.size.width) { _, w in chartWidth = w }
                    }
                )
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let loc):
                        guard !series.isEmpty, chartWidth > 0 else { return }
                        let norm = max(0, min(0.9999, loc.x / chartWidth))
                        hoveredIdx = max(0, min(series.count - 1, Int(norm * Double(series.count))))
                    case .ended:
                        hoveredIdx = nil
                    }
                }
                .onDisappear { hoveredIdx = nil }
                .onChange(of: series) { _, _ in hoveredIdx = nil }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Daily spend trend for \(timeRangeLabel)")
        .accessibilityValue(maxCost > 0 ? "Peak daily spend \(NumberFormatting.compactUSD(maxCost))" : "No daily spend recorded")
    }
}

// MARK: - Isolated 24h Hourly Activity Strip

private struct ProjectHourlyStripChart: View {
    let hourlyCosts: [Double]

    @Environment(\.colorScheme) private var colorScheme
    @State private var hoveredHour: Int?
    @State private var stripWidth: CGFloat = 0

    private func tierIndex(cost: Double, maxCost: Double) -> Int {
        guard cost > 0.0001, maxCost > 0.0001 else { return 0 }
        let curved = sqrt(max(0, min(1, cost / maxCost)))
        if curved >= 0.78 { return 4 }
        if curved >= 0.52 { return 3 }
        if curved >= 0.28 { return 2 }
        return 1
    }

    var body: some View {
        let tiers = CoralPalette.tiers(for: colorScheme)
        let accent = CoralPalette.primaryAccent(for: colorScheme)
        let maxCost = hourlyCosts.max() ?? 0
        let peakHour: Int? = {
            guard maxCost > 0.0001 else { return nil }
            return hourlyCosts.enumerated().max(by: { $0.element < $1.element })?.offset
        }()

        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("24H HOURLY ACTIVITY")
                    .font(AppTypography.monoCaption(10))
                    .foregroundStyle(.secondary)

                Spacer(minLength: 4)

                if let h = hoveredHour, hourlyCosts.indices.contains(h) {
                    Text("\(AnalyticsFormat.hourLabel(h)) · \(NumberFormatting.compactUSD(hourlyCosts[h]))")
                        .font(AppTypography.monoCaption(10))
                        .foregroundStyle(accent)
                        .monospacedDigit()
                } else if let pk = peakHour {
                    Text("Peak \(AnalyticsFormat.hourLabel(pk))")
                        .font(AppTypography.monoCaption(10))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                } else {
                    Text("—")
                        .font(AppTypography.monoCaption(10))
                        .foregroundStyle(.secondary)
                }
            }

            Canvas { context, size in
                let axisH: CGFloat = 14
                let stripH = max(12, size.height - axisH)
                let gap: CGFloat = 2
                let cellW = max(2, (size.width - gap * 23) / 24.0)
                let rimColor: Color = colorScheme == .dark ? .white : Color.primary

                for h in 0..<24 {
                    let c = h < hourlyCosts.count ? hourlyCosts[h] : 0
                    let tier = tierIndex(cost: c, maxCost: maxCost)
                    let x = CGFloat(h) * (cellW + gap)
                    let rect = CGRect(x: x, y: 0, width: cellW, height: stripH)
                    let path = Path(roundedRect: rect, cornerRadius: 3)

                    context.fill(path, with: .color(tiers[tier].flat))
                    if hoveredHour == h {
                        context.stroke(path, with: .color(rimColor.opacity(0.90)), lineWidth: 1.25)
                    }
                }

                for h in [0, 6, 12, 18, 23] {
                    let xCenter = CGFloat(h) * (cellW + gap) + cellW / 2.0
                    let clampedX = min(max(xCenter, 10), size.width - 10)
                    let label = h < 10 ? "0\(h)" : "\(h)"
                    context.draw(
                        Text(label)
                            .font(AppTypography.monoCaption(9))
                            .foregroundStyle(hoveredHour == h ? Color.primary : Color.secondary),
                        at: CGPoint(x: clampedX, y: size.height - 5),
                        anchor: .center
                    )
                }
            }
            .frame(height: 32)
            .background(
                GeometryReader { proxy in
                    Color.clear
                        .onAppear { stripWidth = proxy.size.width }
                        .onChange(of: proxy.size.width) { _, w in stripWidth = w }
                }
            )
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let loc):
                    guard stripWidth > 0 else { return }
                    let norm = max(0, min(0.9999, loc.x / stripWidth))
                    hoveredHour = max(0, min(23, Int(norm * 24.0)))
                case .ended:
                    hoveredHour = nil
                }
            }
            .onDisappear { hoveredHour = nil }
            .onChange(of: hourlyCosts) { _, _ in hoveredHour = nil }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("24-hour project activity strip")
        .accessibilityValue(peakHour.map { "Peak hour \(AnalyticsFormat.hourLabel($0))" } ?? "No hourly activity")
    }
}
