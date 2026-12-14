import AppKit
import os
import SwiftUI

@MainActor
@Observable
public final class AppState {
    @ObservationIgnored private let logger = Logger(subsystem: "io.github.stankela16.milkit", category: "AppState")

    // Dashboard snapshot (respects Dashboard providerFilter & timeRange)
    public var snapshot: UsageSnapshot = .empty
    // Desktop Widget snapshot (always unfiltered All providers so Dashboard filters never corrupt Widget)
    public var widgetSnapshot: UsageSnapshot = .empty
    public var selectedDayDetail: DayDetailBreakdown?
    public var engineInitError: String?

    // Project Detail Drawer state
    public var selectedProject: String? = nil
    public var selectedProjectDetail: ProjectDetailBreakdown? = nil
    public var isLoadingProjectDetail: Bool = false

    // Widget controls (persisted explicitly on mutation, never read inside body)
    public var heatmapMetric: HeatmapMetric {
        didSet {
            guard oldValue != heatmapMetric else { return }
            UserDefaults.standard.set(heatmapMetric.rawValue, forKey: Keys.metric)
        }
    }
    public var widgetIs3D: Bool {
        didSet {
            guard oldValue != widgetIs3D else { return }
            UserDefaults.standard.set(widgetIs3D, forKey: Keys.widgetIs3D)
        }
    }
    public var widgetWeeks: Int {
        didSet {
            guard oldValue != widgetWeeks else { return }
            UserDefaults.standard.set(widgetWeeks, forKey: Keys.widgetWeeks)
        }
    }
    public var floatOnTop: Bool {
        didSet {
            guard oldValue != floatOnTop else { return }
            UserDefaults.standard.set(floatOnTop, forKey: Keys.floatOnTop)
            onFloatOnTopChanged?(floatOnTop)
        }
    }
    public var widgetLockPosition: Bool {
        didSet {
            guard oldValue != widgetLockPosition else { return }
            UserDefaults.standard.set(widgetLockPosition, forKey: Keys.lockPosition)
            onLockPositionChanged?(widgetLockPosition)
        }
    }
    public var soundEffectsEnabled: Bool {
        didSet {
            guard oldValue != soundEffectsEnabled else { return }
            UserDefaults.standard.set(soundEffectsEnabled, forKey: Keys.soundEnabled)
            SoundEngine.shared.isEnabled = soundEffectsEnabled
        }
    }
    public var soundVolume: Double {
        didSet {
            guard abs(oldValue - soundVolume) > 0.001 else { return }
            UserDefaults.standard.set(soundVolume, forKey: Keys.soundVolume)
            SoundEngine.shared.volume = Float(soundVolume)
        }
    }
    public var appearanceOverride: AppearanceOverride {
        didSet {
            guard oldValue != appearanceOverride else { return }
            UserDefaults.standard.set(appearanceOverride.rawValue, forKey: Keys.appearance)
            onAppearanceChanged?(appearanceOverride)
        }
    }

    // Dashboard view state
    public var selectedTab: DashboardTab = .overview
    public var dashboardIs3D: Bool = true
    public var timeRange: TimeRangeFilter = .days30 {
        didSet {
            guard oldValue != timeRange else { return }
            reloadFilteredSnapshot()
        }
    }
    public var providerFilter: ProviderFilter = .all {
        didSet {
            guard oldValue != providerFilter else { return }
            reloadFilteredSnapshot()
        }
    }
    public var velocityMetric: VelocityMetric = .apiCost

    // Live spend delta & burst state (`lastSpendDelta` strictly holds real live FSEvents deltas)
    public var livePulseCount: Int = 0
    public var lastSpendDelta: SpendDeltaEvent? = nil
    public var lastSpendPreview: SpendDeltaEvent? = nil
    public var spendEventID: UUID = UUID()
    public var recentSpendDeltas: [SpendDeltaEvent] = []

    // Callbacks wired by AppDelegate
    @ObservationIgnored public var onOpenDashboard: (() -> Void)?
    @ObservationIgnored public var onOpenSettings: (() -> Void)?
    @ObservationIgnored public var onFloatOnTopChanged: ((Bool) -> Void)?
    @ObservationIgnored public var onLockPositionChanged: ((Bool) -> Void)?
    @ObservationIgnored public var onApplyWidgetSizePreset: ((WidgetSizePreset) -> Void)?
    @ObservationIgnored public var onAppearanceChanged: ((AppearanceOverride) -> Void)?

    @ObservationIgnored private var engine: UsageEngine?
    @ObservationIgnored private var started = false
    @ObservationIgnored nonisolated(unsafe) private var startupTask: Task<Void, Never>?
    @ObservationIgnored nonisolated(unsafe) private var queryTask: Task<Void, Never>?
    @ObservationIgnored nonisolated(unsafe) private var detailTask: Task<Void, Never>?
    @ObservationIgnored nonisolated(unsafe) private var projectDetailTask: Task<Void, Never>?
    @ObservationIgnored nonisolated(unsafe) private var midnightTask: Task<Void, Never>?
    @ObservationIgnored nonisolated(unsafe) private var dayChangeObserver: NSObjectProtocol?
    @ObservationIgnored nonisolated(unsafe) private var timeZoneObserver: NSObjectProtocol?
    @ObservationIgnored private var filterGeneration: UInt64 = 0
    @ObservationIgnored private var appliedFilterGeneration: UInt64 = 0
    @ObservationIgnored private var lastDashboardSnapshotSeq: UInt64 = 0

    private enum Keys {
        static let metric = "milkit.metric"
        static let widgetIs3D = "milkit.widgetIs3D"
        static let widgetWeeks = "milkit.widgetWeeks"
        static let floatOnTop = "milkit.floatOnTop"
        static let lockPosition = "milkit.lockPosition"
        static let soundEnabled = "milkit.soundEnabled"
        static let soundVolume = "milkit.soundVolume"
        static let appearance = "milkit.appearance"
    }

    public init() {
        let ud = UserDefaults.standard
        self.heatmapMetric = ud.string(forKey: Keys.metric).flatMap(HeatmapMetric.init(rawValue:)) ?? .usd
        self.widgetIs3D = ud.object(forKey: Keys.widgetIs3D) == nil ? true : ud.bool(forKey: Keys.widgetIs3D)
        let savedWeeks = ud.integer(forKey: Keys.widgetWeeks)
        self.widgetWeeks = [8, 10, 12, 14, 16].contains(savedWeeks) ? savedWeeks : 14
        self.floatOnTop = ud.bool(forKey: Keys.floatOnTop)
        self.widgetLockPosition = ud.bool(forKey: Keys.lockPosition)
        self.soundEffectsEnabled = ud.object(forKey: Keys.soundEnabled) == nil ? true : ud.bool(forKey: Keys.soundEnabled)
        self.soundVolume = ud.object(forKey: Keys.soundVolume) == nil ? 0.65 : ud.double(forKey: Keys.soundVolume)
        self.appearanceOverride = ud.string(forKey: Keys.appearance).flatMap(AppearanceOverride.init(rawValue:)) ?? .system

        SoundEngine.shared.isEnabled = self.soundEffectsEnabled
        SoundEngine.shared.volume = Float(self.soundVolume)
    }

    deinit {
        startupTask?.cancel()
        queryTask?.cancel()
        detailTask?.cancel()
        projectDetailTask?.cancel()
        midnightTask?.cancel()
        if let dayChangeObserver {
            NotificationCenter.default.removeObserver(dayChangeObserver)
        }
        if let timeZoneObserver {
            NotificationCenter.default.removeObserver(timeZoneObserver)
        }
    }

    /// Most recent spend reaction (either real live delta or explicit Settings preview) for widget bursts.
    public var activeSpendReaction: SpendDeltaEvent? {
        switch (lastSpendDelta, lastSpendPreview) {
        case (let live?, let preview?):
            if preview.id == spendEventID { return preview }
            if live.id == spendEventID { return live }
            return preview.timestamp >= live.timestamp ? preview : live
        case (let live?, nil):
            return live
        case (nil, let preview?):
            return preview
        case (nil, nil):
            return nil
        }
    }

    public var preferredColorScheme: ColorScheme? {
        switch appearanceOverride {
        case .system: nil
        case .dark: .dark
        case .light: .light
        }
    }

    public var dashboardHeatmapWeeks: Int {
        switch timeRange {
        case .days7, .days30, .days90: 22
        case .year1: 36
        }
    }

    public var rolling60sSpendUSD: Double {
        let cutoff = Date().addingTimeInterval(-60)
        return recentSpendDeltas
            .filter { $0.timestamp >= cutoff }
            .reduce(0.0) { $0 + $1.costUSD }
    }

    public var lastActiveProject: String? {
        let cutoff = Date().addingTimeInterval(-300)
        if let recent = recentSpendDeltas.last(where: { $0.timestamp >= cutoff && !($0.topProject ?? "").isEmpty }),
           let project = recent.topProject {
            return project
        }
        if let last = lastSpendDelta, !last.isPreview,
           let project = last.topProject, !project.isEmpty {
            return project
        }
        let todayTop = widgetSnapshot.today.topProject
        if !todayTop.isEmpty {
            return todayTop
        }
        return widgetSnapshot.projects.first?.project
    }

    /// Returns up to 2 relevant quotas for the compact Desktop Widget status bar,
    /// prioritizing the dominant / most recently active provider without hiding secondary active providers.
    public func relevantWidgetQuotas(at now: Date = Date()) -> [QuotaItem] {
        let summaries = widgetSnapshot.analytics.providerSummaries
        var lastActiveByProvider: [ProviderKind: String] = [:]
        var costByProvider: [ProviderKind: Double] = [:]
        for summary in summaries {
            if let day = summary.lastActiveDay {
                lastActiveByProvider[summary.provider] = day
            }
            costByProvider[summary.provider] = summary.costUSD
        }

        let relevant = widgetSnapshot.quotas.filter { quota in
            quota.isRelevantForWidget(at: now, providerLastActiveDay: lastActiveByProvider[quota.provider])
        }
        guard !relevant.isEmpty else { return [] }

        func quotaRank(_ q: QuotaItem) -> (Int, Double, Date) {
            let used = q.effectiveUsedFraction(at: now)
            let healthScore: Int = switch q.health(at: now) {
            case .active: used > 0.001 ? 3 : 2
            case .stale: used > 0.001 ? 2 : 1
            case .ready: 1
            case .inactive: 0
            }
            return (healthScore, used, q.fetchedAt ?? .distantPast)
        }

        var grouped: [ProviderKind: [QuotaItem]] = [:]
        for item in relevant {
            grouped[item.provider, default: []].append(item)
        }
        for (provider, items) in grouped {
            grouped[provider] = items.sorted { a, b in
                let ra = quotaRank(a)
                let rb = quotaRank(b)
                if ra.0 != rb.0 { return ra.0 > rb.0 }
                if abs(ra.1 - rb.1) > 0.0001 { return ra.1 > rb.1 }
                if ra.2 != rb.2 { return ra.2 > rb.2 }
                return a.id < b.id
            }
        }

        let dominant = widgetSnapshot.analytics.dominantProvider
        let orderedProviders = grouped.keys.sorted { a, b in
            if a == dominant && b != dominant { return true }
            if b == dominant && a != dominant { return false }
            let dayA = lastActiveByProvider[a] ?? ""
            let dayB = lastActiveByProvider[b] ?? ""
            if dayA != dayB { return dayA > dayB }
            let costA = costByProvider[a] ?? 0
            let costB = costByProvider[b] ?? 0
            if abs(costA - costB) > 1e-9 { return costA > costB }
            let bestA = grouped[a]?.first.map(quotaRank) ?? (0, 0, .distantPast)
            let bestB = grouped[b]?.first.map(quotaRank) ?? (0, 0, .distantPast)
            if bestA.0 != bestB.0 { return bestA.0 > bestB.0 }
            if abs(bestA.1 - bestB.1) > 0.0001 { return bestA.1 > bestB.1 }
            return a.rawValue < b.rawValue
        }

        // First pick top quota per distinct active provider so Antigravity/Codex/Claude never hide one another
        var result: [QuotaItem] = []
        result.reserveCapacity(2)
        for provider in orderedProviders {
            if let first = grouped[provider]?.first {
                result.append(first)
                if result.count == 2 { return result }
            }
        }

        // If only one provider had relevant quotas, fill the second slot from that provider's remaining windows
        for provider in orderedProviders {
            guard let items = grouped[provider], items.count > 1 else { continue }
            for extra in items.dropFirst() {
                result.append(extra)
                if result.count == 2 { return result }
            }
        }
        return result
    }

    public func startEngineIfNeeded() {
        guard !started else { return }
        started = true
        startupTask?.cancel()
        startupTask = Task { [weak self] in
            do {
                // Construct UsageEngine (SQLite open/WAL recovery/migration) off @MainActor
                let eng = try await Task.detached(priority: .userInitiated) {
                    try UsageEngine()
                }.value
                guard !Task.isCancelled, let self else { return }
                self.engine = eng
                self.engineInitError = nil

                self.startMidnightRolloverTask(engine: eng)
                self.observeCalendarAndTimezoneChanges(engine: eng)

                let initialProvider = self.providerFilter
                let initialDays = self.timeRange.dayCount
                let initialGen = self.filterGeneration
                if initialProvider != .all || initialDays != 30 || initialGen > 0 {
                    if let result = await eng.updateQuery(
                        provider: initialProvider,
                        rangeDays: initialDays,
                        generation: initialGen
                    ), !Task.isCancelled, self.filterGeneration == initialGen {
                        self.appliedFilterGeneration = initialGen
                        self.lastDashboardSnapshotSeq = max(self.lastDashboardSnapshotSeq, result.sequence)
                        self.snapshot = result.snapshot
                    }
                }

                await eng.start { [weak self] dashSnap, widSnap, spendDelta, queryGen, snapSeq in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.widgetSnapshot = widSnap

                        // Guard against stale/out-of-order snapshots via monotonic queryGeneration + sequence
                        if queryGen == self.filterGeneration
                            && snapSeq >= self.lastDashboardSnapshotSeq {
                            self.appliedFilterGeneration = queryGen
                            self.lastDashboardSnapshotSeq = snapSeq
                            self.snapshot = dashSnap
                            self.refreshSelectedDayIfOpen(using: dashSnap)
                            self.refreshSelectedProjectIfOpen()
                        }

                        // Real live FSEvents spend delta ONLY (never cold backfill, never silent on first prompt of day)
                        if let delta = spendDelta {
                            let cutoff = Date().addingTimeInterval(-300)
                            self.recentSpendDeltas.removeAll { $0.timestamp < cutoff }
                            self.recentSpendDeltas.append(delta)
                            self.lastSpendDelta = delta
                            self.spendEventID = delta.id
                            self.livePulseCount += 1
                            SoundEngine.shared.play(.liveChime)
                        }
                    }
                }
            } catch {
                guard !Task.isCancelled, let self else { return }
                self.logger.error("Failed to initialize UsageEngine: \(error.localizedDescription)")
                self.engineInitError = error.localizedDescription
            }
        }
    }

    private func startMidnightRolloverTask(engine: UsageEngine) {
        midnightTask?.cancel()
        midnightTask = Task { [weak self, weak engine] in
            while !Task.isCancelled {
                let now = Date()
                var cal = Calendar(identifier: .gregorian)
                cal.timeZone = .autoupdatingCurrent
                let nextMidnight = cal.nextDate(
                    after: now,
                    matching: DateComponents(hour: 0, minute: 0, second: 2),
                    matchingPolicy: .nextTime
                ) ?? cal.startOfDay(for: now).addingTimeInterval(86_402)
                let waitSeconds = max(1.0, nextMidnight.timeIntervalSince(now))
                try? await Task.sleep(for: .seconds(waitSeconds))
                guard !Task.isCancelled, self != nil, let engine else { return }
                await engine.reloadForMidnightRollover()
            }
        }
    }

    private func observeCalendarAndTimezoneChanges(engine: UsageEngine) {
        if let dayChangeObserver {
            NotificationCenter.default.removeObserver(dayChangeObserver)
        }
        if let timeZoneObserver {
            NotificationCenter.default.removeObserver(timeZoneObserver)
        }

        let handleShift: @Sendable () -> Void = { [weak self, weak engine] in
            Task { @MainActor [weak self, weak engine] in
                guard let self, let engine else { return }
                self.startMidnightRolloverTask(engine: engine)
                await engine.reloadForMidnightRollover()
            }
        }

        dayChangeObserver = NotificationCenter.default.addObserver(
            forName: .NSCalendarDayChanged,
            object: nil,
            queue: .main
        ) { _ in
            handleShift()
        }
        timeZoneObserver = NotificationCenter.default.addObserver(
            forName: .NSSystemTimeZoneDidChange,
            object: nil,
            queue: .main
        ) { _ in
            handleShift()
        }
    }

    public func triggerSpendPreview() {
        let dominantProvider = widgetSnapshot.analytics.dominantProvider
            ?? snapshot.analytics.dominantProvider
            ?? .claude
        let topProj = lastActiveProject
            ?? widgetSnapshot.projects.first?.project
            ?? "milkit"
        let preview = SpendDeltaEvent(
            costUSD: 0.18,
            tokens: 24_500,
            cacheSavedUSD: 0.42,
            turns: 1,
            byProvider: [dominantProvider: 0.18],
            byProject: [topProj: 0.18],
            topProvider: dominantProvider,
            topProject: topProj,
            topModel: nil,
            isPreview: true
        )
        self.lastSpendPreview = preview
        self.spendEventID = preview.id
        self.livePulseCount += 1
        SoundEngine.shared.play(.liveChime, bypassRateLimit: true, ignoreMute: false)
    }

    public func cycleMetric() {
        let all = HeatmapMetric.allCases
        if let idx = all.firstIndex(of: heatmapMetric) {
            heatmapMetric = all[(idx + 1) % all.count]
        }
    }

    public func openDashboard(focusing day: DayActivity? = nil) {
        selectedTab = .overview
        if let day {
            // Ensure selected day matches current Dashboard snapshot (filtered if applicable)
            let resolved = snapshot.dailySeries.first(where: { $0.id == day.id }) ?? day
            selectDay(resolved)
        }
        onOpenDashboard?()
    }

    public func selectDay(_ day: DayActivity) {
        guard let engine else { return }
        let prov = providerFilter
        detailTask?.cancel()
        detailTask = Task { [weak self] in
            let detail = await engine.dayBreakdown(for: day, provider: prov)
            guard !Task.isCancelled, let self, self.providerFilter == prov else { return }
            self.selectedDayDetail = detail
        }
    }

    public func clearSelectedDay() {
        detailTask?.cancel()
        detailTask = nil
        selectedDayDetail = nil
    }

    public func selectProject(_ project: String) {
        guard let engine else { return }
        if selectedProjectDetail?.project != project {
            selectedProjectDetail = nil
        }
        selectedProject = project
        isLoadingProjectDetail = true
        let prov = providerFilter
        let days = timeRange.dayCount
        projectDetailTask?.cancel()
        projectDetailTask = Task { [weak self] in
            let detail = await engine.fetchProjectDetail(project: project, rangeDays: days, provider: prov)
            guard !Task.isCancelled,
                  let self,
                  self.selectedProject == project,
                  self.providerFilter == prov,
                  self.timeRange.dayCount == days else { return }
            self.selectedProjectDetail = detail
            self.isLoadingProjectDetail = false
        }
    }

    public func clearSelectedProject() {
        projectDetailTask?.cancel()
        projectDetailTask = nil
        selectedProject = nil
        selectedProjectDetail = nil
        isLoadingProjectDetail = false
    }

    public func refreshNow() {
        guard let engine else { return }
        Task { await engine.refreshNow() }
    }

    internal func attachEngineForTesting(_ engine: UsageEngine) {
        self.engine = engine
        self.started = true
    }

    public func rebuildIndex() {
        guard let engine else { return }
        clearSelectedDay()
        clearSelectedProject()
        Task { await engine.rebuildIndex() }
    }

    private func reloadFilteredSnapshot() {
        filterGeneration &+= 1
        let myGen = filterGeneration
        guard let engine else { return }
        let prov = providerFilter
        let days = timeRange.dayCount
        queryTask?.cancel()
        queryTask = Task { [weak self] in
            guard let result = await engine.updateQuery(
                provider: prov,
                rangeDays: days,
                generation: myGen
            ) else { return }
            guard !Task.isCancelled, let self, self.filterGeneration == myGen else { return }
            guard self.appliedFilterGeneration != myGen || result.sequence >= self.lastDashboardSnapshotSeq else {
                return
            }
            self.appliedFilterGeneration = myGen
            self.lastDashboardSnapshotSeq = max(self.lastDashboardSnapshotSeq, result.sequence)
            self.snapshot = result.snapshot
            self.refreshSelectedDayIfOpen(using: result.snapshot)
            self.refreshSelectedProjectIfOpen()
        }
    }

    /// Keeps an open Day Breakdown synchronized with the latest provider/range snapshot and clears off-grid days.
    private func refreshSelectedDayIfOpen(using snap: UsageSnapshot) {
        guard let currentID = selectedDayDetail?.day.id, let engine else { return }
        let visibleSlots = dashboardHeatmapWeeks * 7
        let visibleDays = snap.dailySeries.suffix(visibleSlots)
        guard let updatedDay = visibleDays.first(where: { $0.id == currentID }) else {
            clearSelectedDay()
            return
        }
        let prov = providerFilter
        detailTask?.cancel()
        detailTask = Task { [weak self] in
            let detail = await engine.dayBreakdown(for: updatedDay, provider: prov)
            guard !Task.isCancelled, let self, self.providerFilter == prov else { return }
            self.selectedDayDetail = detail
        }
    }

    /// Keeps an open Project Detail drawer synchronized with range, provider filter, and live updates.
    private func refreshSelectedProjectIfOpen() {
        guard let project = selectedProject, let engine else { return }
        let prov = providerFilter
        let days = timeRange.dayCount
        projectDetailTask?.cancel()
        projectDetailTask = Task { [weak self] in
            let detail = await engine.fetchProjectDetail(project: project, rangeDays: days, provider: prov)
            guard !Task.isCancelled,
                  let self,
                  self.selectedProject == project,
                  self.providerFilter == prov,
                  self.timeRange.dayCount == days else { return }
            self.selectedProjectDetail = detail
            self.isLoadingProjectDetail = false
        }
    }
}
