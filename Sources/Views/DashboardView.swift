import AppKit
import SwiftUI

/// Native macOS 27 Analytics Dashboard window with unified Liquid Glass toolbar
/// (`Overview` | `Projects` | `Models` | `Insights`), full 22–36w Coral 3D Heatmap,
/// clickable Day & Project Breakdown drawers, Coral Velocity Curve, sortable tables, and honest Live Quotas rail.
public struct DashboardView: View {
    @Bindable var state: AppState
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var showRebuildConfirm = false
    @State private var projectSearch = ""
    @State private var projectSort: ProjectSortColumn = .cost
    @State private var projectSortAscending = false
    @State private var modelSort: ModelSortColumn = .cost
    @State private var modelSortAscending = false

    public init(state: AppState) {
        self.state = state
    }

    private enum ProjectSortColumn {
        case name, turns, cacheHit, tokens, cacheSaved, cost
    }

    private enum ModelSortColumn {
        case name, turns, input, output, cache, cacheHit, costPerMillion, cost
    }

    private var visibleRangeDays: [DayActivity] {
        Array(state.snapshot.dailySeries.suffix(state.timeRange.dayCount))
    }

    /// Explicit future quota reset & health-threshold dates so `TimelineView(.explicit)` transitions cleanly at 0% idle CPU.
    private var quotaWakeDates: [Date] {
        let now = Date()
        var dates: [Date] = []
        dates.reserveCapacity(state.snapshot.quotas.count * 5)
        for q in state.snapshot.quotas {
            if let r = q.resetsAt, r > now {
                dates.append(r.addingTimeInterval(1))
            }
            if let sr = q.secondaryResetsAt, sr > now {
                dates.append(sr.addingTimeInterval(1))
            }
            if let fetched = q.fetchedAt {
                for offset in [3_601.0, 172_801.0, 604_801.0] {
                    let wake = fetched.addingTimeInterval(offset)
                    if wake > now {
                        dates.append(wake)
                    }
                }
            }
        }
        return dates.sorted()
    }

    private var filteredSortedProjects: [ProjectStat] {
        let needle = projectSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = needle.isEmpty
            ? state.snapshot.projects
            : state.snapshot.projects.filter { $0.project.localizedCaseInsensitiveContains(needle) }

        return base.sorted { a, b in
            let asc: Bool = switch projectSort {
            case .name: a.project.localizedCaseInsensitiveCompare(b.project) == .orderedAscending
            case .turns: a.turns < b.turns
            case .cacheHit: a.cacheHitRate < b.cacheHitRate
            case .tokens: a.totalTokens < b.totalTokens
            case .cacheSaved: a.cacheSavedUSD < b.cacheSavedUSD
            case .cost: a.costUSD < b.costUSD
            }
            return projectSortAscending ? asc : !asc
        }
    }

    private var sortedModels: [ModelStat] {
        state.snapshot.models.sorted { a, b in
            let cpmA = a.totalTokens > 0 ? (a.costUSD * 1_000_000.0 / Double(a.totalTokens)) : 0
            let cpmB = b.totalTokens > 0 ? (b.costUSD * 1_000_000.0 / Double(b.totalTokens)) : 0
            let asc: Bool = switch modelSort {
            case .name: a.model.localizedCaseInsensitiveCompare(b.model) == .orderedAscending
            case .turns: a.turns < b.turns
            case .input: a.inputTokens < b.inputTokens
            case .output: a.outputTokens < b.outputTokens
            case .cache: (a.cacheReadTokens + a.cacheCreateTokens) < (b.cacheReadTokens + b.cacheCreateTokens)
            case .cacheHit: a.cacheHitRate < b.cacheHitRate
            case .costPerMillion: cpmA < cpmB
            case .cost: a.costUSD < b.costUSD
            }
            return modelSortAscending ? asc : !asc
        }
    }

    public var body: some View {
        Group {
            switch state.selectedTab {
            case .overview:
                overviewContent
            case .projects:
                projectsContent
            case .models:
                modelsContent
            case .insights:
                InsightsView(state: state)
            }
        }
        .frame(minWidth: 900, minHeight: 620)
        .background(Color(nsColor: .windowBackgroundColor))
        .toolbar {
            // Left-aligned section switcher (window title hidden) guarantees zero clipping at 900pt–1400pt+
            ToolbarItem(placement: .navigation) {
                Picker("Section", selection: $state.selectedTab) {
                    ForEach(DashboardTab.allCases) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .fixedSize()
                .help("Switch Dashboard section (⌘1 Overview · ⌘2 Projects · ⌘3 Models · ⌘4 Insights)")
                .accessibilityLabel("Dashboard Section")
            }

            ToolbarItemGroup(placement: .primaryAction) {
                Picker("Range", selection: $state.timeRange) {
                    ForEach(TimeRangeFilter.allCases) { r in
                        Text(r.rawValue).tag(r)
                    }
                }
                .pickerStyle(.segmented)
                .fixedSize()
                .help("Analytics time window")
                .accessibilityLabel("Time Range")

                Picker("AI Provider", selection: $state.providerFilter) {
                    ForEach(ProviderFilter.allCases) { p in
                        Text(p.rawValue).tag(p)
                    }
                }
                .pickerStyle(.menu)
                .help("Filter analytics by AI provider")
                .accessibilityLabel("AI Provider Filter")

                Button {
                    state.refreshNow()
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .help("Refresh local logs and quotas (⌘R)")
                .accessibilityLabel("Refresh local logs and quotas")

                Button {
                    state.onOpenSettings?()
                } label: {
                    Label("Settings", systemImage: "gearshape")
                }
                .help("Open Settings (⌘,)")
                .accessibilityLabel("Settings")
            }
        }
        .preferredColorScheme(state.preferredColorScheme)
        .confirmationDialog(
            "Rebuild Local SQLite Index?",
            isPresented: $showRebuildConfirm,
            titleVisibility: .visible
        ) {
            Button("Rebuild Index", role: .destructive) {
                state.rebuildIndex()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This clears the cached rollup database and re-parses all local Claude Code, Codex CLI, and Antigravity logs from scratch.")
        }
    }

    // MARK: - Tab 1: Overview

    private var overviewContent: some View {
        ScrollView {
            HStack(alignment: .top, spacing: 16) {
                // Main Left Column: Hero 3D Coral Heatmap + Day Breakdown + Velocity Curve
                VStack(spacing: 16) {
                    HeroHeatmapCardView(
                        state: state,
                        visibleRangeDays: visibleRangeDays,
                        weekCount: state.dashboardHeatmapWeeks
                    )

                    if let detail = state.selectedDayDetail {
                        DayBreakdownDrawerView(detail: detail) {
                            state.clearSelectedDay()
                        }
                        .transition(
                            reduceMotion
                                ? .opacity
                                : .opacity.combined(with: .move(edge: .top))
                        )
                    }

                    VelocityCurveView(
                        days: visibleRangeDays,
                        selectedMetric: $state.velocityMetric
                    )

                    HStack(alignment: .top, spacing: 16) {
                        OverviewHourlyRhythmCard(
                            hourlyRhythm: state.snapshot.analytics.hourlyRhythm,
                            peakHour: state.snapshot.analytics.peakHour
                        )
                        OverviewEfficiencyBurnCard(
                            analytics: state.snapshot.analytics,
                            timeRangeLabel: state.timeRange.rawValue,
                            longestStreakDays: state.snapshot.longestStreakDays
                        )
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity)

                // Right Rail (consistent 280pt across Overview and Models)
                VStack(spacing: 16) {
                    liveQuotasRailCard
                    subscriptionROIRailCard
                    tokenMixCard
                    topProjectsCompactCard
                }
                .frame(width: 280)
            }
            .padding(16)
        }
        .animation(reduceMotion ? .easeOut(duration: 0.16) : .snappy(duration: 0.28), value: state.selectedDayDetail?.day.id)
    }

    // MARK: - Right Rail Cards

    private func quotaHealthSortRank(_ health: QuotaHealth) -> Int {
        switch health {
        case .active: 0
        case .ready: 1
        case .stale: 2
        case .inactive: 3
        }
    }

    private var liveQuotasRailCard: some View {
        TimelineView(.explicit(quotaWakeDates)) { timeline in
            let now = max(timeline.date, Date())
            let quotas = state.snapshot.quotas
            let healths = quotas.map { $0.health(at: now) }
            let headerStatus: String = {
                if healths.contains(where: { $0 == .active || $0 == .ready }) {
                    return "Local · Live"
                } else if !healths.isEmpty && healths.allSatisfy({ $0 == .stale || $0 == .inactive }) {
                    return "Cached · Inactive"
                } else {
                    return "Local"
                }
            }()
            let orderedQuotas = quotas
                .enumerated()
                .sorted { a, b in
                    let rankA = quotaHealthSortRank(a.element.health(at: now))
                    let rankB = quotaHealthSortRank(b.element.health(at: now))
                    if rankA != rankB { return rankA < rankB }
                    return a.offset < b.offset
                }
                .map(\.element)
            let liveGroup = orderedQuotas.filter { $0.health(at: now) != .inactive }
            let inactiveGroup = orderedQuotas.filter { $0.health(at: now) == .inactive }

            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("Live Quotas")
                        .font(.system(size: 13, weight: .semibold))
                    Spacer()
                    Text(headerStatus)
                        .font(AppTypography.monoCaption(10))
                        .foregroundStyle(.secondary)
                }

                if let err = state.engineInitError {
                    Text("Index error: \(err)")
                        .font(.system(size: 11))
                        .foregroundStyle(CoralPalette.primaryAccent(for: colorScheme))
                } else if orderedQuotas.isEmpty {
                    Text("No local quota caches detected yet. Start an Antigravity, Claude Code, or Codex CLI session to populate quotas.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                } else {
                    VStack(spacing: 12) {
                        ForEach(liveGroup) { q in
                            quotaRow(q, at: now)
                        }

                        if !liveGroup.isEmpty && !inactiveGroup.isEmpty {
                            Divider()
                        }

                        ForEach(inactiveGroup) { q in
                            quotaRow(q, at: now)
                        }
                    }
                }
            }
            .dashboardCard(padding: 16)
        }
    }

    private func quotaRow(_ q: QuotaItem, at now: Date) -> some View {
        let accent: Color = switch q.provider {
        case .claude: CoralPalette.claudeAccent(for: colorScheme)
        case .codex: CoralPalette.codexAccent(for: colorScheme)
        case .antigravity: CoralPalette.agyAccent(for: colorScheme)
        }
        let health = q.health(at: now)
        let usedFraction = q.effectiveUsedFraction(at: now)
        let usedPct = q.effectiveUsedPercent(at: now)
        let stale = q.staleLabel(at: now)
        let effectiveReset = q.effectiveResetsAt(at: now)
        let isInactive = health == .inactive
        let isStale = health == .stale
        let isReady = health == .ready

        let segments = 20
        let lit = isInactive ? 0 : Int((usedFraction * Double(segments)).rounded())

        let tooltipText: String = {
            if isInactive {
                return "Cached quota is outdated — start a session to refresh"
            }
            var parts = ["\(q.label) (\(q.provider.displayName))"]
            if isReady {
                parts.append("Window reset — ready at 0%")
            } else {
                parts.append("\(usedPct)% used")
                if let reset = effectiveReset, reset > now {
                    parts.append("Resets \(reset.formatted(.dateTime.month(.abbreviated).day().hour().minute()))")
                }
            }
            if let fetched = q.fetchedAt {
                parts.append("Cached \(fetched.formatted(.dateTime.month(.abbreviated).day().hour().minute()))")
            }
            return parts.joined(separator: " · ")
        }()

        let dotColor: Color = {
            if isInactive { return Color.secondary.opacity(0.45) }
            if isStale { return accent.opacity(0.60) }
            return accent
        }()

        let a11yValue: String = {
            switch health {
            case .inactive:
                return "Inactive\(stale.map { ", last seen \($0)" } ?? "")"
            case .ready:
                return "Ready, 0 percent used"
            case .stale:
                return "\(usedPct) percent used\(stale.map { ", cached \($0)" } ?? "")"
            case .active:
                return "\(usedPct) percent used"
            }
        }()

        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                HStack(spacing: 8) {
                    Circle()
                        .fill(dotColor)
                        .frame(width: 8, height: 8)
                    Text(q.label)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(isInactive ? .secondary : .primary)
                }
                Spacer()
                if isInactive {
                    Text("Inactive")
                        .font(AppTypography.monoCaption(11))
                        .foregroundStyle(.secondary)
                } else if isReady {
                    Text("Ready (0%)")
                        .font(AppTypography.monoCaption(11))
                        .foregroundStyle(CoralPalette.cacheAccent(for: colorScheme))
                } else {
                    Text("\(usedPct)%")
                        .font(AppTypography.monoCaption(11.5))
                        .monospacedDigit()
                        .foregroundStyle(isStale ? .secondary : .primary)
                }
            }

            // Segmented hardware LED bar (20 ticks — muted flat bar when inactive)
            HStack(spacing: 2) {
                ForEach(0..<segments, id: \.self) { i in
                    RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                        .fill(
                            !isInactive && i < lit
                                ? accent.opacity(isStale ? 0.50 : 0.95)
                                : Color.primary.opacity(0.11)
                        )
                        .frame(maxWidth: .infinity)
                }
            }
            .frame(height: 8)
            .opacity(isInactive ? 0.35 : 1.0)

            HStack(spacing: 8) {
                Text(q.sublabel)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .opacity(isInactive ? 0.8 : 1.0)
                    .lineLimit(1)
                Spacer()
                if isInactive {
                    Text(stale.map { "Last seen \($0)" } ?? "Outdated")
                        .font(AppTypography.monoCaption(10))
                        .foregroundStyle(.secondary)
                } else if let stale, isStale {
                    Text(stale)
                        .font(AppTypography.monoCaption(10))
                        .foregroundStyle(.secondary)
                } else if let reset = effectiveReset, !isReady, reset > now {
                    HStack(spacing: 4) {
                        Text("Resets")
                        Text(reset, style: .relative)
                    }
                    .font(AppTypography.monoCaption(10))
                    .foregroundStyle(.secondary)
                }
            }
        }
        .help(tooltipText)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(q.label)
        .accessibilityValue(a11yValue)
    }

    private var tokenMixCard: some View {
        let inputTok = visibleRangeDays.reduce(Int64(0)) { $0 + $1.inputTokens }
        let outTok = visibleRangeDays.reduce(Int64(0)) { $0 + $1.outputTokens }
        let cacheTok = visibleRangeDays.reduce(Int64(0)) { $0 + $1.cacheReadTokens + $1.cacheCreateTokens }
        let total = max(Int64(1), inputTok + outTok + cacheTok)
        let saved = visibleRangeDays.reduce(0.0) { $0 + $1.cacheSavedUSD }

        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Token Mix (\(state.timeRange.rawValue))")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                Text("+\(NumberFormatting.compactUSD(saved))")
                    .font(AppTypography.monoCaption(11))
                    .foregroundStyle(CoralPalette.cacheAccent(for: colorScheme))
                    .help("Estimated API cost saved via prompt caching")
            }

            mixBarRow("Cache Read/Write", tokens: cacheTok, share: Double(cacheTok) / Double(total), color: CoralPalette.cacheAccent(for: colorScheme))
            mixBarRow("Input Prompt", tokens: inputTok, share: Double(inputTok) / Double(total), color: CoralPalette.agyAccent(for: colorScheme))
            mixBarRow("Output Gen", tokens: outTok, share: Double(outTok) / Double(total), color: CoralPalette.claudeAccent(for: colorScheme))
        }
        .dashboardCard(padding: 16)
    }

    private func mixBarRow(_ title: String, tokens: Int64, share: Double, color: Color) -> some View {
        let pct = Int((share * 100).rounded())
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("\(NumberFormatting.compactTokens(tokens)) · \(pct)%")
                    .font(AppTypography.monoCaption(10.5))
                    .monospacedDigit()
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.09))
                    if tokens > 0 {
                        Capsule().fill(color).frame(width: max(4, geo.size.width * CGFloat(share)))
                    }
                }
            }
            .frame(height: 6)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(title)
        .accessibilityValue("\(NumberFormatting.compactTokens(tokens)) tokens, \(pct) percent")
    }

    private var topProjectsCompactCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Top Projects")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                HoverLinkButton(title: "See All", helpText: "View all projects in the Projects tab") {
                    state.selectedTab = .projects
                }
            }

            if state.snapshot.projects.isEmpty {
                Text("No project activity in the selected range.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            } else {
                VStack(spacing: 8) {
                    ForEach(state.snapshot.projects.prefix(4)) { proj in
                        CompactProjectRow(proj: proj) {
                            state.selectedTab = .projects
                            state.selectProject(proj.project)
                        }
                    }
                }
            }
        }
        .dashboardCard(padding: 16)
    }

    @ViewBuilder
    private var subscriptionROIRailCard: some View {
        let roi = state.subscriptionROI
        let coral = CoralPalette.primaryAccent(for: colorScheme)
        let green = CoralPalette.cacheAccent(for: colorScheme)

        if roi.hasConfiguredPlan, let mult = roi.roiMultiplier {
            let net = roi.netValueExtractedUSD
            let isProfitable = net >= -0.005
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("Milking Multiplier")
                        .font(.system(size: 13, weight: .semibold))
                    Spacer()
                    HoverLinkButton(title: "Insights", helpText: "Inspect full Subscription ROI breakdown and export share card") {
                        state.selectedTab = .insights
                    }
                }

                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(NumberFormatting.formatMultiplier(mult))
                        .font(AppTypography.heroNumber(22))
                        .foregroundStyle(mult >= 1.0 ? coral : .primary)
                        .monospacedDigit()

                    Text(NumberFormatting.signedCompactUSD(net))
                        .font(AppTypography.monoCaption(11.5))
                        .foregroundStyle(isProfitable ? green : .secondary)
                        .monospacedDigit()

                    Spacer()
                }

                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.primary.opacity(0.09))
                        if roi.breakEvenProgress > 0.0001 {
                            Capsule()
                                .fill(coral)
                                .frame(width: max(6, geo.size.width * CGFloat(roi.breakEvenProgress)))
                        }
                    }
                }
                .frame(height: 6)

                HStack {
                    Text("\(NumberFormatting.compactUSD(roi.subscribedAPIEquivalentUSD)) API eq.")
                        .font(AppTypography.monoCaption(10.5))
                    Spacer()
                    Text(
                        roi.rangeDays == 30
                            ? "\(NumberFormatting.compactUSD(roi.configuredMonthlyUSD))/mo"
                            : "\(NumberFormatting.compactUSD(roi.periodSubscriptionUSD)) (\(state.timeRange.rawValue))"
                    )
                    .font(AppTypography.monoCaption(10.5))
                    .foregroundStyle(.secondary)
                }
                .monospacedDigit()
            }
            .dashboardCard(padding: 16, tinted: true)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Milking Multiplier: \(NumberFormatting.formatMultiplier(mult)), net value \(NumberFormatting.signedCompactUSD(net))")
        } else {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Subscription ROI")
                        .font(.system(size: 13, weight: .semibold))
                    Spacer()
                    HoverLinkButton(title: "Set Plans…", helpText: "Configure monthly AI subscription prices in Settings") {
                        state.onOpenSettings?()
                    }
                }
                Text("Enter your monthly AI subscription prices to see your live API Milking Multiplier.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }
            .dashboardCard(padding: 16)
        }
    }

    // MARK: - Tab 2: Projects (KPI strip + Detail Drawer + Searchable, sortable flat table)

    private var projectsContent: some View {
        let allProjects = state.snapshot.projects
        let displayedProjects = filteredSortedProjects
        let trackedCount = allProjects.filter { $0.project.caseInsensitiveCompare("general") != .orderedSame }.count
        let totalCost = allProjects.reduce(0.0) { $0 + $1.costUSD }
        let topProject = allProjects.max(by: { $0.costUSD < $1.costUSD })
        let topShare = (totalCost > 0.0001 && topProject != nil) ? ((topProject?.costUSD ?? 0) / totalCost) : 0
        let avgCost = allProjects.isEmpty ? 0 : (totalCost / Double(allProjects.count))
        let generalCost = allProjects.first(where: { $0.project.caseInsensitiveCompare("general") == .orderedSame })?.costUSD ?? 0
        let unattributedShare = totalCost > 0.0001 ? (generalCost / totalCost) : 0
        let unattributedPct = AnalyticsFormat.percentInt(unattributedShare)
        let unattributedColor: Color = {
            if totalCost <= 0.0001 { return .secondary }
            return unattributedShare < 0.10 ? CoralPalette.cacheAccent(for: colorScheme) : Color.orange
        }()

        return ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .center, spacing: 12) {
                    Text("Projects · \(state.timeRange.rawValue)")
                        .font(.system(size: 18, weight: .semibold))
                    Spacer()
                    Text("\(displayedProjects.count) of \(allProjects.count) projects")
                        .font(AppTypography.monoCaption(11))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }

                // 4-Card KPI Strip
                HStack(alignment: .top, spacing: 16) {
                    projectKPICard(
                        title: "TRACKED PROJECTS",
                        value: "\(trackedCount)",
                        numericValue: Double(trackedCount),
                        subtitle: "\(allProjects.count) active in \(state.timeRange.rawValue)",
                        valueColor: .primary,
                        helpText: "Named projects with recorded activity (excluding unattributed general sessions)"
                    )

                    projectKPICard(
                        title: "TOP PROJECT SHARE",
                        value: topProject != nil ? "\(AnalyticsFormat.percentInt(topShare))%" : "—",
                        numericValue: topShare * 100.0,
                        subtitle: topProject?.project ?? "No activity",
                        valueColor: CoralPalette.primaryAccent(for: colorScheme),
                        helpText: "Share of range spend concentrated in your highest-usage project"
                    )

                    projectKPICard(
                        title: "AVG / PROJECT",
                        value: NumberFormatting.compactUSD(avgCost),
                        numericValue: avgCost,
                        subtitle: "\(NumberFormatting.compactUSD(totalCost)) range total",
                        valueColor: .primary,
                        helpText: "Mean API equivalent spend across active projects"
                    )

                    projectKPICard(
                        title: "UNATTRIBUTED",
                        value: "\(unattributedPct)%",
                        numericValue: Double(unattributedPct),
                        subtitle: generalCost > 0.0001 ? "\(NumberFormatting.compactUSD(generalCost)) general" : "All spend attributed",
                        valueColor: unattributedColor,
                        helpText: "Percentage of spend mapped to general (green when under 10%)"
                    )
                }
                .fixedSize(horizontal: false, vertical: true)

                // Dismissible Project Detail Drawer
                if let selectedName = state.selectedProject {
                    ProjectDetailDrawerView(
                        projectName: selectedName,
                        detail: state.selectedProjectDetail,
                        isLoading: state.isLoadingProjectDetail,
                        timeRangeLabel: state.timeRange.rawValue
                    ) {
                        state.clearSelectedProject()
                    }
                    .id(selectedName)
                    .transition(
                        reduceMotion
                            ? .opacity
                            : .opacity.combined(with: .move(edge: .top))
                    )
                }

                VStack(spacing: 0) {
                    // Inline table search bar + column headers
                    HStack(spacing: 12) {
                        HStack(spacing: 8) {
                            Image(systemName: "magnifyingglass")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(.secondary)
                            TextField("Filter projects…", text: $projectSearch)
                                .textFieldStyle(.plain)
                                .font(.system(size: 12))
                                .accessibilityLabel("Filter projects")
                            if !projectSearch.isEmpty {
                                Button {
                                    projectSearch = ""
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.system(size: 12))
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .help("Clear project filter")
                                .accessibilityLabel("Clear project filter")
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .frame(width: 240)
                        .background(
                            Color(nsColor: .controlBackgroundColor).opacity(colorScheme == .dark ? 0.65 : 0.90),
                            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.75)
                        )
                        .help("Filter projects by name")

                        Spacer()

                        Text("Click any row to inspect daily trend & models")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)

                    Divider()

                    HStack(spacing: 8) {
                        sortableHeader("Project", active: projectSort == .name, ascending: projectSortAscending, alignment: .leading) {
                            toggleProjectSort(.name)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)

                        Text("14D")
                            .font(AppTypography.monoCaption(10.5))
                            .foregroundStyle(.secondary)
                            .frame(width: 68, alignment: .leading)

                        Text("Split")
                            .font(AppTypography.monoCaption(10.5))
                            .foregroundStyle(.secondary)
                            .frame(width: 112, alignment: .leading)
                            .help("Provider spend split: Claude / Codex / Antigravity")

                        sortableHeader("Turns", active: projectSort == .turns, ascending: projectSortAscending, alignment: .trailing) {
                            toggleProjectSort(.turns)
                        }
                        .frame(width: 56, alignment: .trailing)

                        sortableHeader("Cache %", active: projectSort == .cacheHit, ascending: projectSortAscending, alignment: .trailing) {
                            toggleProjectSort(.cacheHit)
                        }
                        .frame(width: 60, alignment: .trailing)

                        sortableHeader("Tokens", active: projectSort == .tokens, ascending: projectSortAscending, alignment: .trailing) {
                            toggleProjectSort(.tokens)
                        }
                        .frame(width: 72, alignment: .trailing)

                        sortableHeader("Cache Saved", active: projectSort == .cacheSaved, ascending: projectSortAscending, alignment: .trailing) {
                            toggleProjectSort(.cacheSaved)
                        }
                        .frame(width: 80, alignment: .trailing)

                        sortableHeader("API Eq.", active: projectSort == .cost, ascending: projectSortAscending, alignment: .trailing) {
                            toggleProjectSort(.cost)
                        }
                        .frame(width: 76, alignment: .trailing)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)

                    Divider()

                    if displayedProjects.isEmpty {
                        Text(projectSearch.isEmpty
                             ? "No project activity found for this period and filter."
                             : "No projects match “\(projectSearch)”.")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(24)
                    } else {
                        ForEach(Array(displayedProjects.enumerated()), id: \.element.id) { idx, proj in
                            if idx > 0 { Divider().padding(.leading, 16) }
                            ProjectTableRow(
                                proj: proj,
                                isSelected: state.selectedProject == proj.project
                            ) {
                                SoundEngine.shared.play(.click)
                                if state.selectedProject == proj.project {
                                    state.clearSelectedProject()
                                } else {
                                    state.selectProject(proj.project)
                                }
                            }
                        }
                    }
                }
                .dashboardCard(padding: 0)
            }
            .padding(16)
        }
        .animation(reduceMotion ? .easeOut(duration: 0.16) : .snappy(duration: 0.28), value: state.selectedProject)
    }

    private func projectKPICard(
        title: String,
        value: String,
        numericValue: Double,
        subtitle: String,
        valueColor: Color,
        helpText: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(AppTypography.monoCaption(10))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Text(value)
                .font(AppTypography.metricNumber(20))
                .foregroundStyle(valueColor)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .contentTransition(.numericText(value: numericValue))
                .animation(reduceMotion ? .none : .snappy(duration: 0.25), value: numericValue)
            Text(subtitle)
                .font(AppTypography.monoCaption(10.5))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .dashboardCard(padding: 16)
        .help(helpText)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title): \(value), \(subtitle)")
    }

    // MARK: - Tab 3: Models

    private var modelsContent: some View {
        ScrollView {
            HStack(alignment: .top, spacing: 16) {
                // Models breakdown flat sortable table
                VStack(alignment: .leading, spacing: 12) {
                    HStack(alignment: .firstTextBaseline) {
                        Text("Models · \(state.timeRange.rawValue)")
                            .font(.system(size: 18, weight: .semibold))
                        Spacer()
                        Text("\(state.snapshot.models.count) models")
                            .font(AppTypography.monoCaption(11))
                            .foregroundStyle(.secondary)
                    }

                    VStack(spacing: 0) {
                        HStack(spacing: 8) {
                            sortableHeader("Model", active: modelSort == .name, ascending: modelSortAscending, alignment: .leading) {
                                toggleModelSort(.name)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)

                            sortableHeader("Turns", active: modelSort == .turns, ascending: modelSortAscending, alignment: .trailing) {
                                toggleModelSort(.turns)
                            }
                            .frame(width: 44, alignment: .trailing)

                            sortableHeader("Input", active: modelSort == .input, ascending: modelSortAscending, alignment: .trailing) {
                                toggleModelSort(.input)
                            }
                            .frame(width: 50, alignment: .trailing)

                            sortableHeader("Output", active: modelSort == .output, ascending: modelSortAscending, alignment: .trailing) {
                                toggleModelSort(.output)
                            }
                            .frame(width: 50, alignment: .trailing)

                            sortableHeader("Cache", active: modelSort == .cache, ascending: modelSortAscending, alignment: .trailing) {
                                toggleModelSort(.cache)
                            }
                            .frame(width: 50, alignment: .trailing)

                            sortableHeader("Hit", active: modelSort == .cacheHit, ascending: modelSortAscending, alignment: .trailing) {
                                toggleModelSort(.cacheHit)
                            }
                            .frame(width: 40, alignment: .trailing)
                            .help("Prompt cache hit rate")

                            sortableHeader("$/1M", active: modelSort == .costPerMillion, ascending: modelSortAscending, alignment: .trailing) {
                                toggleModelSort(.costPerMillion)
                            }
                            .frame(width: 50, alignment: .trailing)
                            .help("Effective blended API cost per 1M total tokens")

                            sortableHeader("API Eq.", active: modelSort == .cost, ascending: modelSortAscending, alignment: .trailing) {
                                toggleModelSort(.cost)
                            }
                            .frame(width: 60, alignment: .trailing)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)

                        Divider()

                        if sortedModels.isEmpty {
                            Text("No model usage recorded for this period and filter.")
                                .font(.system(size: 13))
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .center)
                                .padding(24)
                        } else {
                            ForEach(Array(sortedModels.enumerated()), id: \.element.id) { idx, m in
                                if idx > 0 { Divider().padding(.leading, 16) }
                                ModelTableRow(model: m)
                            }
                        }
                    }
                    .dashboardCard(padding: 0)
                }
                .frame(maxWidth: .infinity)

                // Right column (consistent 280pt rail): Full Quotas + Local Engine Diagnostics
                VStack(spacing: 16) {
                    liveQuotasRailCard
                    engineDiagnosticsCard
                }
                .frame(width: 280)
            }
            .padding(16)
        }
    }

    private var engineDiagnosticsCard: some View {
        let ing = state.snapshot.ingestion
        let modeText: String = {
            if ing.isBackfilling {
                return "Indexing…"
            } else if state.engineInitError != nil {
                return "Error"
            } else {
                return "FSEvents · 0% idle"
            }
        }()

        return VStack(alignment: .leading, spacing: 12) {
            Text("Local Ingestion Engine")
                .font(.system(size: 13, weight: .semibold))

            VStack(spacing: 8) {
                diagRow("Claude JSONL files", value: "\(ing.claudeFileCount)")
                diagRow("Codex JSONL files", value: "\(ing.codexFileCount)")
                diagRow("Antigravity SQLite DBs", value: "\(ing.agyDBCount)")
                if let ms = ing.lastDeltaMs {
                    diagRow("Last scan latency", value: String(format: "%.1f ms", ms))
                }
                diagRow("Mode", value: modeText)
            }

            Divider()

            HStack(spacing: 8) {
                Button("Refresh Now") {
                    state.refreshNow()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Scan for newly written local session logs and quota files")

                Button("Rebuild Index", role: .destructive) {
                    showRebuildConfirm = true
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Clear SQLite rollup cache and re-index all local logs from scratch")
            }
        }
        .dashboardCard(padding: 16)
    }

    private func diagRow(_ key: String, value: String) -> some View {
        HStack {
            Text(key)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .font(AppTypography.monoCaption(11.5))
                .monospacedDigit()
        }
    }

    private func sortableHeader(
        _ title: String,
        active: Bool,
        ascending: Bool,
        alignment: Alignment,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if alignment == .trailing && active {
                    Image(systemName: ascending ? "chevron.up" : "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                }
                Text(title)
                    .font(AppTypography.monoCaption(10.5))
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                if alignment == .leading && active {
                    Image(systemName: ascending ? "chevron.up" : "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                }
            }
            .foregroundStyle(active ? CoralPalette.primaryAccent(for: colorScheme) : .secondary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Sort by \(title)")
    }

    private func toggleProjectSort(_ col: ProjectSortColumn) {
        if projectSort == col {
            projectSortAscending.toggle()
        } else {
            projectSort = col
            projectSortAscending = (col == .name)
        }
    }

    private func toggleModelSort(_ col: ModelSortColumn) {
        if modelSort == col {
            modelSortAscending.toggle()
        } else {
            modelSort = col
            modelSortAscending = (col == .name)
        }
    }
}

// MARK: - Isolated Hero Heatmap Card (hover state stays local — zero sibling invalidation)

private struct HeroHeatmapCardView: View {
    @Bindable var state: AppState
    let visibleRangeDays: [DayActivity]
    let weekCount: Int

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hoveredDay: DayActivity?

    var body: some View {
        let rangeCost = visibleRangeDays.reduce(0.0) { $0 + $1.costUSD }
        let rangeTokens = visibleRangeDays.reduce(Int64(0)) { $0 + $1.totalTokens }
        let parts = NumberFormatting.splitUSD(rangeCost)
        let tiers = CoralPalette.tiers(for: colorScheme)

        VStack(alignment: .leading, spacing: 12) {
            // Row 1: Eyebrow + Streak on left | Coral Metric Switcher + 2D/3D Toggle on right
            HStack(alignment: .center, spacing: 12) {
                HStack(spacing: 8) {
                    Text("ACTIVITY · \(weekCount) WEEKS")
                        .font(AppTypography.monoCaption(10.5))
                        .foregroundStyle(CoralPalette.primaryAccent(for: colorScheme))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)

                    if state.snapshot.currentStreakDays > 0 {
                        Label("\(state.snapshot.currentStreakDays)d streak", systemImage: "flame.fill")
                            .font(.system(size: 11, weight: .semibold, design: .rounded))
                            .foregroundStyle(CoralPalette.primaryAccent(for: colorScheme))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }

                Spacer(minLength: 8)

                HStack(spacing: 8) {
                    // Coral-themed capsule switcher (replaces oversized blue NSSegmentedControl)
                    HStack(spacing: 2) {
                        ForEach(HeatmapMetric.allCases) { metric in
                            let active = state.heatmapMetric == metric
                            Button {
                                SoundEngine.shared.play(.metricPop)
                                withAnimation(reduceMotion ? .none : .snappy(duration: 0.2)) {
                                    state.heatmapMetric = metric
                                }
                            } label: {
                                Text(metric.rawValue)
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(active ? Color.white : .secondary)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(
                                        active ? CoralPalette.prominentButtonFill(for: colorScheme) : Color.clear,
                                        in: Capsule()
                                    )
                                    .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            .help("Scale heatmap by \(metric.rawValue)")
                            .accessibilityAddTraits(active ? .isSelected : [])
                        }
                    }
                    .padding(2)
                    .background(Color.primary.opacity(0.08), in: Capsule())
                    .fixedSize()

                    // Prominent 2D | 3D Toggle with guaranteed >= 5.0:1 WCAG AA contrast
                    Button {
                        state.dashboardIs3D.toggle()
                    } label: {
                        Label(
                            state.dashboardIs3D ? "Back to 2D" : "View in 3D",
                            systemImage: state.dashboardIs3D ? "square.grid.3x3" : "cube"
                        )
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(
                            CoralPalette.prominentButtonFill(for: colorScheme),
                            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                        )
                        .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                    .help("Toggle 2D / 3D isometric heatmap (⌘D)")
                    .accessibilityLabel(state.dashboardIs3D ? "Switch heatmap to 2D" : "Switch heatmap to 3D")
                }
            }

            // Row 2: Unbreakable single-line Hero KPI readout + range subtitle
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                HStack(alignment: .firstTextBaseline, spacing: 0) {
                    Text(parts.major)
                        .font(AppTypography.heroNumber(28))
                        .monospacedDigit()
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .contentTransition(.numericText(value: rangeCost))
                        .animation(reduceMotion ? .none : .snappy(duration: 0.28), value: rangeCost)
                    if !parts.subCents.isEmpty {
                        Text(parts.subCents)
                            .font(AppTypography.monoCaption(14))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .contentTransition(.numericText(value: rangeCost))
                            .animation(reduceMotion ? .none : .snappy(duration: 0.28), value: rangeCost)
                    }
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel(String(format: "$%.2f API equivalent", rangeCost))

                Text("API eq. (\(state.timeRange.rawValue)) · \(NumberFormatting.compactTokens(rangeTokens)) tok")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)

                Spacer(minLength: 0)
            }

            Coral3DHeatmapView(
                days: state.snapshot.dailySeries,
                weekCount: weekCount,
                metric: state.heatmapMetric,
                is3D: state.dashboardIs3D,
                compact: false,
                selectedDayID: state.selectedDayDetail?.day.id,
                onHoverDay: { hoveredDay = $0 },
                onSelectDay: { day in
                    if state.selectedDayDetail?.day.id == day.id {
                        state.clearSelectedDay()
                    } else {
                        state.selectDay(day)
                    }
                }
            )
            .frame(height: 292)

            HStack(spacing: 12) {
                if let h = hoveredDay {
                    HStack(spacing: 8) {
                        Circle()
                            .fill(CoralPalette.primaryAccent(for: colorScheme))
                            .frame(width: 6, height: 6)
                        Text(h.date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day().year()))
                            .font(.system(size: 11.5, weight: .semibold))
                        Text("· \(NumberFormatting.compactUSD(h.costUSD)) · \(NumberFormatting.compactTokens(h.totalTokens)) tok · \(h.sessions) sessions")
                            .font(AppTypography.monoCaption(11))
                            .foregroundStyle(.secondary)
                        if !h.topProject.isEmpty {
                            Text("(\(h.topProject))")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .lineLimit(1)
                    .truncationMode(.tail)
                } else {
                    Text(
                        state.dashboardIs3D
                            ? "Drag or 2-finger slide to orbit · Pinch or mouse wheel to zoom · Click tower to inspect"
                            : "Click any day square to inspect daily projects and models"
                    )
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                }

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
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Heatmap intensity scale from less to more")
            }
            .frame(height: 18)
        }
        .dashboardCard(padding: 16)
        .onChange(of: state.selectedTab) { _, _ in hoveredDay = nil }
        .onChange(of: state.timeRange) { _, _ in hoveredDay = nil }
        .onChange(of: state.providerFilter) { _, _ in hoveredDay = nil }
    }
}

// MARK: - Day Breakdown Drawer

private struct DayBreakdownDrawerView: View {
    let detail: DayDetailBreakdown
    let onClose: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var isCloseHovered = false

    var body: some View {
        let day = detail.day
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Day Breakdown · \(day.date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day().year()))")
                        .font(.system(size: 13, weight: .semibold))
                    Text("\(NumberFormatting.compactUSD(day.costUSD)) API eq. · \(NumberFormatting.compactTokens(day.totalTokens)) tok · +\(NumberFormatting.compactUSD(day.cacheSavedUSD)) cache saved · \(day.sessions) sessions")
                        .font(AppTypography.monoCaption(11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }
                Spacer()
                Button(action: onClose) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 15))
                        .foregroundStyle(isCloseHovered ? .primary : .secondary)
                }
                .buttonStyle(.plain)
                .onHover { isCloseHovered = $0 }
                .keyboardShortcut(.escape, modifiers: [])
                .help("Close day breakdown (Esc)")
                .accessibilityLabel("Close day breakdown")
            }

            Divider()

            HStack(alignment: .top, spacing: 16) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("PROJECTS")
                        .font(AppTypography.monoCaption(10))
                        .foregroundStyle(.secondary)
                    if detail.projects.isEmpty {
                        Text("No activity recorded for this day.")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(detail.projects.prefix(5)) { p in
                            HStack(spacing: 8) {
                                Text(p.project)
                                    .font(.system(size: 12, weight: .medium))
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                Spacer()
                                Text(NumberFormatting.compactTokens(p.totalTokens))
                                    .font(AppTypography.monoCaption(11))
                                    .foregroundStyle(.secondary)
                                Text(NumberFormatting.compactUSD(p.costUSD))
                                    .font(AppTypography.monoCaption(11.5))
                                    .frame(width: 56, alignment: .trailing)
                            }
                        }
                        if detail.projects.count > 5 {
                            Text("+\(detail.projects.count - 5) more projects")
                                .font(AppTypography.monoCaption(10))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Divider()

                VStack(alignment: .leading, spacing: 8) {
                    Text("MODELS")
                        .font(AppTypography.monoCaption(10))
                        .foregroundStyle(.secondary)
                    if detail.models.isEmpty {
                        Text("—")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(detail.models.prefix(5)) { m in
                            let provider = ProviderKind(rawValue: m.provider)
                            let providerColor: Color = switch provider {
                            case .claude: CoralPalette.claudeAccent(for: colorScheme)
                            case .codex: CoralPalette.codexAccent(for: colorScheme)
                            case .antigravity, .none: CoralPalette.agyAccent(for: colorScheme)
                            }
                            let providerLabel: String = switch provider {
                            case .claude: "Claude"
                            case .codex: "Codex"
                            case .antigravity, .none: "AGY"
                            }
                            HStack(spacing: 8) {
                                Circle()
                                    .fill(providerColor)
                                    .frame(width: 6, height: 6)
                                Text(m.model)
                                    .font(.system(size: 12, weight: .medium))
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                Text(providerLabel)
                                    .font(AppTypography.monoCaption(10))
                                    .foregroundStyle(.secondary)
                                if m.isEstimated {
                                    Text("~est.")
                                        .font(AppTypography.monoCaption(10))
                                        .foregroundStyle(.secondary)
                                        .help("Estimated API pricing from closest model family")
                                }
                                Spacer()
                                Text(NumberFormatting.compactUSD(m.costUSD))
                                    .font(AppTypography.monoCaption(11.5))
                                    .frame(width: 56, alignment: .trailing)
                            }
                        }
                        if detail.models.count > 5 {
                            Text("+\(detail.models.count - 5) more models")
                                .font(AppTypography.monoCaption(10))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .dashboardCard(padding: 16, tinted: true)
    }
}

// MARK: - Overview 2-Up Analytics Row (Isolated Hover State per Card)

private struct OverviewHourlyRhythmCard: View {
    let hourlyRhythm: [HourlyBucket]
    let peakHour: Int?

    @Environment(\.colorScheme) private var colorScheme
    @State private var hoveredHour: Int?
    @State private var chartWidth: CGFloat = 0

    var body: some View {
        let accent = CoralPalette.primaryAccent(for: colorScheme)
        let peakColor = CoralPalette.brightPeak(for: colorScheme)
        let isDark = colorScheme == .dark
        let maxCost = hourlyRhythm.map(\.costUSD).max() ?? 0
        let maxTurns = hourlyRhythm.map(\.turns).max() ?? 0
        let hasData = maxCost > 0.0001 || maxTurns > 0

        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text("Coding Rhythm")
                    .font(.system(size: 13, weight: .semibold))
                Spacer(minLength: 4)
                Text(peakHour.map { "Peak \(AnalyticsFormat.hourLabel($0))" } ?? "—")
                    .font(AppTypography.monoCaption(10))
                    .foregroundStyle(peakHour != nil ? accent : .secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        peakHour != nil ? accent.opacity(0.11) : Color.primary.opacity(0.06),
                        in: Capsule()
                    )
                    .lineLimit(1)
            }

            // Live inline hover callout
            HStack(spacing: 8) {
                if let h = hoveredHour, hourlyRhythm.indices.contains(h) {
                    let b = hourlyRhythm[h]
                    Circle()
                        .fill(accent)
                        .frame(width: 6, height: 6)
                    Text("\(AnalyticsFormat.hourLabel(h)) · \(NumberFormatting.compactUSD(b.costUSD)) · \(AnalyticsFormat.compactInt(b.turns)) turns")
                        .font(AppTypography.monoCaption(10.5))
                        .foregroundStyle(accent)
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                } else {
                    Text(hasData ? "24h spend cadence · Hover bars to inspect" : "No hourly coding activity in range")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .frame(height: 16)

            Canvas { context, size in
                let axisH: CGFloat = 16
                let topPad: CGFloat = 4
                let plotH = max(16, size.height - axisH - topPad)
                let gap: CGFloat = 2
                let barW = max(2, (size.width - gap * 23) / 24.0)

                for h in 0..<24 {
                    let bucket = h < hourlyRhythm.count ? hourlyRhythm[h] : HourlyBucket(hour: h)
                    let norm: CGFloat = {
                        if maxCost > 0.0001 { return CGFloat(bucket.costUSD / maxCost) }
                        if maxTurns > 0 { return CGFloat(Double(bucket.turns) / Double(maxTurns)) }
                        return 0
                    }()
                    let active = bucket.costUSD > 0.0001 || bucket.turns > 0
                    let barH = active ? max(3, plotH * norm) : 2
                    let x = CGFloat(h) * (barW + gap)
                    let y = topPad + (plotH - barH)
                    let rect = CGRect(x: x, y: y, width: barW, height: barH)
                    let path = Path(roundedRect: rect, cornerRadius: min(2.5, barW * 0.4))

                    let isHovered = hoveredHour == h
                    let isPeak = peakHour == h
                    let fill: Color = {
                        if !active {
                            return isHovered ? accent.opacity(0.35) : Color.primary.opacity(0.09)
                        }
                        if isHovered {
                            return isDark ? peakColor : accent
                        }
                        if hoveredHour != nil {
                            return accent.opacity(0.38)
                        }
                        return isPeak ? accent : accent.opacity(0.72)
                    }()

                    context.fill(path, with: .color(fill))
                }

                for h in [0, 6, 12, 18, 23] {
                    let xCenter = CGFloat(h) * (barW + gap) + barW / 2.0
                    let clampedX = min(max(xCenter, 10), size.width - 10)
                    let label = h < 10 ? "0\(h)" : "\(h)"
                    context.draw(
                        Text(label)
                            .font(AppTypography.monoCaption(9.5))
                            .foregroundStyle(hoveredHour == h ? Color.primary : Color.secondary),
                        at: CGPoint(x: clampedX, y: size.height - 6),
                        anchor: .center
                    )
                }
            }
            .frame(height: 96)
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
                    guard chartWidth > 0 else { return }
                    let norm = max(0, min(0.9999, loc.x / chartWidth))
                    hoveredHour = max(0, min(23, Int(norm * 24.0)))
                case .ended:
                    hoveredHour = nil
                }
            }
            .onDisappear { hoveredHour = nil }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .dashboardCard(padding: 16)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Coding rhythm 24-hour distribution")
        .accessibilityValue(peakHour.map { "Peak hour \(AnalyticsFormat.hourLabel($0))" } ?? "No hourly activity")
    }
}

private struct OverviewEfficiencyBurnCard: View {
    let analytics: AnalyticsSummary
    let timeRangeLabel: String
    let longestStreakDays: Int

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let burn = analytics.burnRate
        let eff = analytics.efficiency
        let deltaRatio = analytics.periodDelta.costChangeRatio
        let deltaText = AnalyticsFormat.deltaBadgeText(deltaRatio, rangeLabel: timeRangeLabel)
        let deltaColor: Color = {
            guard let r = deltaRatio else { return .secondary }
            if r <= -0.02 { return CoralPalette.cacheAccent(for: colorScheme) }
            if r >= 0.02 { return CoralPalette.primaryAccent(for: colorScheme) }
            return .secondary
        }()
        let discountPct = AnalyticsFormat.percentInt(eff.effectiveCacheDiscount)
        let hitPct = AnalyticsFormat.percentInt(eff.cacheHitRate)
        let peakSub: String = {
            if let key = burn.peakDayKey, burn.peakDayCostUSD > 0.0001 {
                return "\(AnalyticsFormat.shortDayKey(key)) · \(NumberFormatting.compactUSD(burn.peakDayCostUSD))"
            }
            return "No peak day yet"
        }()

        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text("Pace & Efficiency")
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)

                Spacer(minLength: 4)

                if let deltaText {
                    Text(deltaText)
                        .font(AppTypography.monoCaption(10))
                        .foregroundStyle(deltaColor)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(deltaColor.opacity(0.12), in: Capsule())
                        .lineLimit(1)
                        .minimumScaleFactor(0.82)
                        .help("Spend change compared to the previous \(timeRangeLabel) period")
                }
            }

            VStack(spacing: 12) {
                HStack(alignment: .top, spacing: 12) {
                    metricCell(
                        label: "Monthly Run-Rate",
                        value: NumberFormatting.compactUSD(burn.projectedMonthlyUSD),
                        sub: "Avg \(NumberFormatting.compactUSD(burn.avgActiveDayCostUSD))/active day",
                        valueColor: .primary,
                        helpText: "Projected 30-day spend based on active window pace"
                    )

                    metricCell(
                        label: "Unit Cost",
                        value: "\(AnalyticsFormat.unitUSD(eff.costPerTurn))/turn",
                        sub: "\(NumberFormatting.compactUSD(eff.costPerMillionTokens))/1M tok",
                        valueColor: .primary,
                        helpText: "Average API equivalent cost per turn and per 1M total tokens"
                    )
                }

                HStack(alignment: .top, spacing: 12) {
                    metricCell(
                        label: "Cache Discount",
                        value: "\(discountPct)%",
                        sub: "Hit \(hitPct)%",
                        valueColor: CoralPalette.cacheAccent(for: colorScheme),
                        helpText: "Effective prompt caching savings share of gross API value"
                    )

                    metricCell(
                        label: "Records",
                        value: "\(longestStreakDays)d best streak",
                        sub: peakSub,
                        valueColor: .primary,
                        helpText: "All-time longest consecutive coding streak and peak day in range"
                    )
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .dashboardCard(padding: 16)
    }

    private func metricCell(
        label: String,
        value: String,
        sub: String,
        valueColor: Color,
        helpText: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Text(value)
                .font(AppTypography.metricNumber(14))
                .foregroundStyle(valueColor)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Text(sub)
                .font(AppTypography.monoCaption(10))
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.82)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .help(helpText)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(label): \(value), \(sub)")
    }
}

// MARK: - Shared Proportional Provider Bar & Sparkline

/// Exact-width proportional split bar guaranteeing active small provider shares never collapse to 0pt or overflow.
private struct ProviderSplitBar: View {
    let claudeCost: Double
    let codexCost: Double
    let agyCost: Double

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        GeometryReader { geo in
            let segments: [(color: Color, weight: Double)] = [
                (CoralPalette.claudeAccent(for: colorScheme), claudeCost),
                (CoralPalette.codexAccent(for: colorScheme), codexCost),
                (CoralPalette.agyAccent(for: colorScheme), agyCost)
            ].filter { $0.weight > 0.0001 }

            let totalWeight = segments.reduce(0.0) { $0 + $1.weight }
            if segments.isEmpty || totalWeight <= 0.0001 {
                Capsule().fill(Color.primary.opacity(0.09))
            } else {
                let gap: CGFloat = 2
                let gapTotal = gap * CGFloat(max(0, segments.count - 1))
                let usableWidth = max(0, geo.size.width - gapTotal)
                let minSegWidth: CGFloat = min(4, usableWidth / CGFloat(segments.count))
                let remainingWidth = max(0, usableWidth - minSegWidth * CGFloat(segments.count))

                HStack(spacing: gap) {
                    ForEach(Array(segments.enumerated()), id: \.offset) { _, seg in
                        let w = minSegWidth + remainingWidth * CGFloat(seg.weight / totalWeight)
                        Capsule()
                            .fill(seg.color)
                            .frame(width: w)
                    }
                }
            }
        }
        .frame(height: 6)
    }
}

private struct ProjectMiniSparkline: View {
    let dailyCosts: [Double]
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let accent = CoralPalette.primaryAccent(for: colorScheme)
        let maxVal = dailyCosts.max() ?? 0

        Canvas { context, size in
            let count = max(1, dailyCosts.count)
            let gap: CGFloat = 1.5
            let barW = max(1.5, (size.width - gap * CGFloat(max(0, count - 1))) / CGFloat(count))

            if maxVal <= 0.0001 {
                var base = Path()
                base.move(to: CGPoint(x: 0, y: size.height - 2))
                base.addLine(to: CGPoint(x: size.width, y: size.height - 2))
                context.stroke(base, with: .color(Color.primary.opacity(0.14)), lineWidth: 1)
                return
            }

            for (idx, val) in dailyCosts.enumerated() {
                let x = CGFloat(idx) * (barW + gap)
                let norm = CGFloat(val / maxVal)
                let h = val > 0.0001 ? max(2.5, (size.height - 2) * norm) : 1.5
                let rect = CGRect(x: x, y: size.height - h, width: barW, height: h)
                let path = Path(roundedRect: rect, cornerRadius: 1)
                let color = val > 0.0001 ? accent.opacity(0.45 + 0.55 * Double(norm)) : Color.primary.opacity(0.09)
                context.fill(path, with: .color(color))
            }
        }
        .frame(width: 68, height: 22)
        .accessibilityHidden(true)
    }
}

// MARK: - Interactive Rows & Helpers

private struct HoverLinkButton: View {
    let title: String
    let helpText: String
    let action: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(CoralPalette.primaryAccent(for: colorScheme))
                .underline(isHovered)
        }
        .buttonStyle(.plain)
        .pointerStyle(.link)
        .onHover { isHovered = $0 }
        .help(helpText)
    }
}

private struct CompactProjectRow: View {
    let proj: ProjectStat
    let onOpenProjects: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovered = false

    var body: some View {
        Button(action: onOpenProjects) {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(proj.project)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer()
                    Text(NumberFormatting.compactUSD(proj.costUSD))
                        .font(AppTypography.monoCaption(11.5))
                        .foregroundStyle(.primary)
                        .monospacedDigit()
                }
                if proj.claudeCostUSD > 0 || proj.codexCostUSD > 0 || proj.agyCostUSD > 0 {
                    ProviderSplitBar(
                        claudeCost: proj.claudeCostUSD,
                        codexCost: proj.codexCostUSD,
                        agyCost: proj.agyCostUSD
                    )
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(isHovered ? Color.primary.opacity(0.05) : Color.clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help("Inspect \(proj.project) in Projects")
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(proj.project): \(NumberFormatting.compactUSD(proj.costUSD))")
    }
}

private struct ProjectTableRow: View {
    let proj: ProjectStat
    let isSelected: Bool
    let onSelect: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovered = false

    var body: some View {
        let accent = CoralPalette.primaryAccent(for: colorScheme)
        let hitPct = AnalyticsFormat.percentInt(proj.cacheHitRate)

        Button(action: onSelect) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 4) {
                        Text(proj.project)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(isSelected ? accent : .primary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        if isSelected {
                            Image(systemName: "chevron.up")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(accent)
                        }
                    }
                    HStack(spacing: 4) {
                        Text("\(proj.sessions) \(proj.sessions == 1 ? "session" : "sessions")")
                        if let lastDay = proj.lastActiveDay {
                            Text("· \(AnalyticsFormat.relativeDayLabel(lastDay))")
                        }
                    }
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                ProjectMiniSparkline(dailyCosts: proj.dailyCosts)
                    .frame(width: 68, alignment: .leading)
                    .help("14-day daily spend sparkline")

                ProviderSplitBar(
                    claudeCost: proj.claudeCostUSD,
                    codexCost: proj.codexCostUSD,
                    agyCost: proj.agyCostUSD
                )
                .frame(width: 112, alignment: .leading)
                .help("Claude \(AnalyticsFormat.percentInt(proj.claudeShare))% · Codex \(AnalyticsFormat.percentInt(proj.codexShare))% · Antigravity \(AnalyticsFormat.percentInt(proj.agyShare))%")
                .accessibilityLabel("Claude \(AnalyticsFormat.percentInt(proj.claudeShare)) percent, Codex \(AnalyticsFormat.percentInt(proj.codexShare)) percent, Antigravity \(AnalyticsFormat.percentInt(proj.agyShare)) percent")

                Text(AnalyticsFormat.compactInt(proj.turns))
                    .font(AppTypography.monoCaption(11.5))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .frame(width: 56, alignment: .trailing)

                Text("\(hitPct)%")
                    .font(AppTypography.monoCaption(11.5))
                    .foregroundStyle(hitPct > 0 ? CoralPalette.cacheAccent(for: colorScheme) : .secondary)
                    .monospacedDigit()
                    .frame(width: 60, alignment: .trailing)

                Text(NumberFormatting.compactTokens(proj.totalTokens))
                    .font(AppTypography.monoCaption(11.5))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .frame(width: 72, alignment: .trailing)

                Text("+\(NumberFormatting.compactUSD(proj.cacheSavedUSD))")
                    .font(AppTypography.monoCaption(11.5))
                    .foregroundStyle(CoralPalette.cacheAccent(for: colorScheme))
                    .monospacedDigit()
                    .frame(width: 80, alignment: .trailing)

                Text(NumberFormatting.compactUSD(proj.costUSD))
                    .font(AppTypography.monoCaption(12.5))
                    .fontWeight(.semibold)
                    .foregroundStyle(.primary)
                    .monospacedDigit()
                    .frame(width: 76, alignment: .trailing)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(
                isSelected
                    ? accent.opacity(0.09)
                    : (isHovered ? Color.primary.opacity(0.04) : Color.clear)
            )
            .overlay(alignment: .leading) {
                if isSelected {
                    Rectangle()
                        .fill(accent)
                        .frame(width: 3)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help("Click to inspect daily trend, hourly cadence, and models for \(proj.project)")
        .contextMenu {
            Button("Inspect Project Details") {
                onSelect()
            }
            Button("Copy Project Summary") {
                let text = "\(proj.project): \(NumberFormatting.compactUSD(proj.costUSD)) API eq. · \(NumberFormatting.compactTokens(proj.totalTokens)) tokens · \(proj.turns) turns · \(hitPct)% cache hit · \(proj.sessions) sessions"
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(proj.project): \(NumberFormatting.compactUSD(proj.costUSD)), \(proj.turns) turns, \(hitPct) percent cache hit")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityHint("Click to toggle project detail breakdown")
    }
}

private struct ModelTableRow: View {
    let model: ModelStat

    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovered = false

    var body: some View {
        let provider = ProviderKind(rawValue: model.provider)
        let providerLabel: String = switch provider {
        case .claude: "Claude"
        case .codex: "Codex"
        case .antigravity, .none: "AGY"
        }
        let providerColor: Color = switch provider {
        case .claude: CoralPalette.claudeAccent(for: colorScheme)
        case .codex: CoralPalette.codexAccent(for: colorScheme)
        case .antigravity, .none: CoralPalette.agyAccent(for: colorScheme)
        }
        let hitPct = AnalyticsFormat.percentInt(model.cacheHitRate)
        let costPerMillion = model.totalTokens > 0
            ? (model.costUSD * 1_000_000.0 / Double(model.totalTokens))
            : 0.0
        let totalCacheTok = model.cacheReadTokens + model.cacheCreateTokens

        let rowTooltip: String = {
            var parts = [
                "\(model.model) (\(providerLabel))",
                "\(model.turns) turns",
                "Cache hit \(hitPct)%",
                "\(AnalyticsFormat.unitUSD(costPerMillion))/1M tok"
            ]
            if model.cacheSavedUSD > 0.0001 {
                parts.append("+\(NumberFormatting.compactUSD(model.cacheSavedUSD)) cache saved")
            }
            if model.isEstimated {
                parts.append("Estimated pricing")
            }
            return parts.joined(separator: " · ")
        }()

        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Circle()
                        .fill(providerColor)
                        .frame(width: 7, height: 7)
                    Text(model.model)
                        .font(.system(size: 12.5, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                HStack(spacing: 4) {
                    Text(providerLabel)
                        .font(AppTypography.monoCaption(9.5))
                        .foregroundStyle(providerColor)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(providerColor.opacity(0.11), in: Capsule())
                        .fixedSize()
                    if model.isEstimated {
                        Text("~est.")
                            .font(AppTypography.monoCaption(9.5))
                            .foregroundStyle(.secondary)
                            .fixedSize()
                            .help("Estimated API pricing from closest model family")
                    }
                    if model.cacheSavedUSD > 0.0001 {
                        Text("+\(NumberFormatting.compactUSD(model.cacheSavedUSD)) saved")
                            .font(AppTypography.monoCaption(9.5))
                            .foregroundStyle(CoralPalette.cacheAccent(for: colorScheme))
                            .lineLimit(1)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Text(AnalyticsFormat.compactInt(model.turns))
                .font(AppTypography.monoCaption(11))
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .frame(width: 44, alignment: .trailing)

            Text(NumberFormatting.compactTokens(model.inputTokens))
                .font(AppTypography.monoCaption(11))
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .frame(width: 50, alignment: .trailing)

            Text(NumberFormatting.compactTokens(model.outputTokens))
                .font(AppTypography.monoCaption(11))
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .frame(width: 50, alignment: .trailing)

            Text(NumberFormatting.compactTokens(totalCacheTok))
                .font(AppTypography.monoCaption(11))
                .foregroundStyle(CoralPalette.cacheAccent(for: colorScheme))
                .monospacedDigit()
                .frame(width: 50, alignment: .trailing)

            Text("\(hitPct)%")
                .font(AppTypography.monoCaption(11))
                .foregroundStyle(hitPct > 0 ? CoralPalette.cacheAccent(for: colorScheme) : .secondary)
                .monospacedDigit()
                .frame(width: 40, alignment: .trailing)

            Text(AnalyticsFormat.unitUSD(costPerMillion))
                .font(AppTypography.monoCaption(11))
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .frame(width: 50, alignment: .trailing)

            Text(NumberFormatting.compactUSD(model.costUSD))
                .font(AppTypography.monoCaption(11.5))
                .fontWeight(.semibold)
                .monospacedDigit()
                .frame(width: 60, alignment: .trailing)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(isHovered ? Color.primary.opacity(0.04) : Color.clear)
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .help(rowTooltip)
        .contextMenu {
            Button("Copy Model Summary") {
                let text = "\(model.model) (\(providerLabel)): \(NumberFormatting.compactUSD(model.costUSD)) API eq. · \(model.turns) turns · \(hitPct)% cache hit · \(AnalyticsFormat.unitUSD(costPerMillion))/1M tok · \(NumberFormatting.compactTokens(model.totalTokens)) tokens"
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(model.model) on \(providerLabel): \(NumberFormatting.compactUSD(model.costUSD)), \(model.turns) turns, \(hitPct) percent cache hit, \(AnalyticsFormat.unitUSD(costPerMillion)) per million tokens")
    }
}
