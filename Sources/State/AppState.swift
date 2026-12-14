import AppKit
import os
import ServiceManagement
import SwiftUI

public enum LaunchAtLoginState: Sendable, Equatable {
    case enabled
    case notRegistered
    case requiresApproval
    case notFound
}

@MainActor
public protocol LaunchAtLoginControlling {
    var currentState: LaunchAtLoginState { get }
    func register() throws
    func unregister() throws
    func openSystemSettingsLoginItems()
}

@MainActor
public struct SystemLaunchAtLoginController: LaunchAtLoginControlling {
    private let isTestHost: Bool

    public init() {
        self.isTestHost = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }

    public var currentState: LaunchAtLoginState {
        guard !isTestHost else { return .notRegistered }
        switch SMAppService.mainApp.status {
        case .enabled: return .enabled
        case .notRegistered: return .notRegistered
        case .requiresApproval: return .requiresApproval
        case .notFound: return .notFound
        @unknown default: return .notRegistered
        }
    }

    public func register() throws {
        guard !isTestHost else { return }
        try SMAppService.mainApp.register()
    }

    public func unregister() throws {
        guard !isTestHost else { return }
        try SMAppService.mainApp.unregister()
    }

    public func openSystemSettingsLoginItems() {
        guard !isTestHost else { return }
        SMAppService.openSystemSettingsLoginItems()
    }
}

@MainActor
@Observable
public final class AppState {
    @ObservationIgnored private let logger = Logger(subsystem: "io.github.stankela16.milkit", category: "AppState")
    @ObservationIgnored private let userDefaults: UserDefaults
    @ObservationIgnored private let launchController: any LaunchAtLoginControlling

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
            userDefaults.set(heatmapMetric.rawValue, forKey: Keys.metric)
        }
    }
    public var widgetIs3D: Bool {
        didSet {
            guard oldValue != widgetIs3D else { return }
            userDefaults.set(widgetIs3D, forKey: Keys.widgetIs3D)
        }
    }
    public var widgetWeeks: Int {
        didSet {
            guard oldValue != widgetWeeks else { return }
            userDefaults.set(widgetWeeks, forKey: Keys.widgetWeeks)
        }
    }
    public var showDesktopWidget: Bool {
        didSet {
            guard oldValue != showDesktopWidget else { return }
            userDefaults.set(showDesktopWidget, forKey: Keys.showDesktopWidget)
            onShowDesktopWidgetChanged?(showDesktopWidget)
        }
    }
    public var menuBarReadoutMode: MenuBarReadoutMode {
        didSet {
            guard oldValue != menuBarReadoutMode else { return }
            userDefaults.set(menuBarReadoutMode.rawValue, forKey: Keys.menuBarReadoutMode)
            onMenuBarStateChanged?()
        }
    }
    public var floatOnTop: Bool {
        didSet {
            guard oldValue != floatOnTop else { return }
            userDefaults.set(floatOnTop, forKey: Keys.floatOnTop)
            onFloatOnTopChanged?(floatOnTop)
        }
    }
    public var widgetLockPosition: Bool {
        didSet {
            guard oldValue != widgetLockPosition else { return }
            userDefaults.set(widgetLockPosition, forKey: Keys.lockPosition)
            onLockPositionChanged?(widgetLockPosition)
        }
    }
    public var soundEffectsEnabled: Bool {
        didSet {
            guard oldValue != soundEffectsEnabled else { return }
            userDefaults.set(soundEffectsEnabled, forKey: Keys.soundEnabled)
            SoundEngine.shared.isEnabled = soundEffectsEnabled
        }
    }
    public var soundVolume: Double {
        didSet {
            guard abs(oldValue - soundVolume) > 0.001 else { return }
            userDefaults.set(soundVolume, forKey: Keys.soundVolume)
            SoundEngine.shared.volume = Float(soundVolume)
        }
    }
    public var appearanceOverride: AppearanceOverride {
        didSet {
            guard oldValue != appearanceOverride else { return }
            userDefaults.set(appearanceOverride.rawValue, forKey: Keys.appearance)
            onAppearanceChanged?(appearanceOverride)
        }
    }

    // Launch at Login & Global Hotkey state
    public private(set) var launchAtLoginEnabled: Bool = false
    public private(set) var launchAtLoginRequiresApproval: Bool = false
    public var launchAtLoginError: String? = nil

    public var globalHotKeyEnabled: Bool {
        didSet {
            guard oldValue != globalHotKeyEnabled else { return }
            userDefaults.set(globalHotKeyEnabled, forKey: Keys.globalHotKeyEnabled)
            onGlobalHotKeyChanged?()
        }
    }
    private var storedGlobalHotKeyConfig: GlobalHotKeyConfig
    public var globalHotKeyConfig: GlobalHotKeyConfig {
        get { storedGlobalHotKeyConfig }
        set {
            guard newValue.isValid, newValue != storedGlobalHotKeyConfig else { return }
            storedGlobalHotKeyConfig = newValue
            userDefaults.set(Int(newValue.keyCode), forKey: Keys.globalHotKeyKeyCode)
            userDefaults.set(Int(newValue.carbonModifiers), forKey: Keys.globalHotKeyModifiers)
            onGlobalHotKeyChanged?()
        }
    }
    public var globalHotKeyRegistrationError: String? = nil
    public var isRecordingGlobalHotKey: Bool = false {
        didSet {
            guard oldValue != isRecordingGlobalHotKey else { return }
            onGlobalHotKeyChanged?()
        }
    }

    // Subscription ROI ("Milking Multiplier") monthly plans & extra watch folders
    private var storedSubscriptionPlans: SubscriptionPlanCosts
    public var subscriptionPlans: SubscriptionPlanCosts {
        get { storedSubscriptionPlans }
        set {
            let sanitized = SubscriptionPlanCosts(
                claudeMonthlyUSD: newValue.claudeMonthlyUSD,
                codexMonthlyUSD: newValue.codexMonthlyUSD,
                antigravityMonthlyUSD: newValue.antigravityMonthlyUSD
            )
            guard sanitized != storedSubscriptionPlans else { return }
            storedSubscriptionPlans = sanitized
            userDefaults.set(sanitized.claudeMonthlyUSD, forKey: Keys.subClaudeMonthly)
            userDefaults.set(sanitized.codexMonthlyUSD, forKey: Keys.subCodexMonthly)
            userDefaults.set(sanitized.antigravityMonthlyUSD, forKey: Keys.subAgyMonthly)
        }
    }
    public private(set) var customDataDirectories: [String] = []
    public private(set) var activePricingOverrideCount: Int = PricingCatalog.activeOverrideCount
    @ObservationIgnored public let homeDirectoryPath: String = RealHomeResolver.homeDirectory.standardizedFileURL.path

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
    @ObservationIgnored public var onShowDesktopWidgetChanged: ((Bool) -> Void)?
    @ObservationIgnored public var onMenuBarStateChanged: (() -> Void)?
    @ObservationIgnored public var onGlobalHotKeyChanged: (() -> Void)?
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
        static let showDesktopWidget = "milkit.showDesktopWidget"
        static let menuBarReadoutMode = "milkit.menuBarReadoutMode"
        static let floatOnTop = "milkit.floatOnTop"
        static let lockPosition = "milkit.lockPosition"
        static let soundEnabled = "milkit.soundEnabled"
        static let soundVolume = "milkit.soundVolume"
        static let appearance = "milkit.appearance"
        static let globalHotKeyEnabled = "milkit.globalHotKeyEnabled"
        static let globalHotKeyKeyCode = "milkit.globalHotKeyKeyCode"
        static let globalHotKeyModifiers = "milkit.globalHotKeyModifiers"
        static let subClaudeMonthly = "milkit.sub.claudeMonthlyUSD"
        static let subCodexMonthly = "milkit.sub.codexMonthlyUSD"
        static let subAgyMonthly = "milkit.sub.agyMonthlyUSD"
        static let customDataDirs = "milkit.customDataDirectories"
    }

    public init(
        userDefaults: UserDefaults = .standard,
        launchAtLoginController: (any LaunchAtLoginControlling)? = nil
    ) {
        let ud = userDefaults
        let controller = launchAtLoginController ?? SystemLaunchAtLoginController()
        self.userDefaults = ud
        self.launchController = controller

        self.heatmapMetric = ud.string(forKey: Keys.metric).flatMap(HeatmapMetric.init(rawValue:)) ?? .usd
        self.widgetIs3D = ud.object(forKey: Keys.widgetIs3D) == nil ? true : ud.bool(forKey: Keys.widgetIs3D)
        let savedWeeks = ud.integer(forKey: Keys.widgetWeeks)
        self.widgetWeeks = [8, 10, 12, 14, 16].contains(savedWeeks) ? savedWeeks : 14
        self.showDesktopWidget = ud.object(forKey: Keys.showDesktopWidget) == nil ? true : ud.bool(forKey: Keys.showDesktopWidget)
        self.menuBarReadoutMode = ud.string(forKey: Keys.menuBarReadoutMode).flatMap(MenuBarReadoutMode.init(rawValue:)) ?? .iconOnly
        self.floatOnTop = ud.bool(forKey: Keys.floatOnTop)
        self.widgetLockPosition = ud.bool(forKey: Keys.lockPosition)
        self.soundEffectsEnabled = ud.object(forKey: Keys.soundEnabled) == nil ? true : ud.bool(forKey: Keys.soundEnabled)
        self.soundVolume = ud.object(forKey: Keys.soundVolume) == nil ? 0.65 : ud.double(forKey: Keys.soundVolume)
        self.appearanceOverride = ud.string(forKey: Keys.appearance).flatMap(AppearanceOverride.init(rawValue:)) ?? .system

        self.globalHotKeyEnabled = ud.object(forKey: Keys.globalHotKeyEnabled) == nil ? true : ud.bool(forKey: Keys.globalHotKeyEnabled)
        if ud.object(forKey: Keys.globalHotKeyKeyCode) != nil && ud.object(forKey: Keys.globalHotKeyModifiers) != nil {
            let candidate = GlobalHotKeyConfig(
                keyCode: UInt32(max(0, ud.integer(forKey: Keys.globalHotKeyKeyCode))),
                carbonModifiers: UInt32(max(0, ud.integer(forKey: Keys.globalHotKeyModifiers)))
            )
            self.storedGlobalHotKeyConfig = candidate.isValid ? candidate : .defaultConfig
        } else {
            self.storedGlobalHotKeyConfig = .defaultConfig
        }

        self.storedSubscriptionPlans = SubscriptionPlanCosts(
            claudeMonthlyUSD: ud.double(forKey: Keys.subClaudeMonthly),
            codexMonthlyUSD: ud.double(forKey: Keys.subCodexMonthly),
            antigravityMonthlyUSD: ud.double(forKey: Keys.subAgyMonthly)
        )

        if let rawDirs = ud.stringArray(forKey: Keys.customDataDirs) {
            let urls = rawDirs.map { URL(fileURLWithPath: $0, isDirectory: true) }
            self.customDataDirectories = UsageEngine.sanitizeCustomDataDirectories(urls, home: RealHomeResolver.homeDirectory).map(\.path)
        } else {
            self.customDataDirectories = []
        }

        SoundEngine.shared.isEnabled = self.soundEffectsEnabled
        SoundEngine.shared.volume = Float(self.soundVolume)
        refreshLaunchAtLoginStatus()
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

    public var subscriptionROI: SubscriptionROISummary {
        SubscriptionROISummary.compute(
            snapshot: snapshot,
            rangeDays: timeRange.dayCount,
            providerFilter: providerFilter,
            plans: subscriptionPlans
        )
    }

    public var unfiltered30dSubscriptionROI: SubscriptionROISummary {
        SubscriptionROISummary.compute(
            snapshot: widgetSnapshot,
            rangeDays: 30,
            providerFilter: .all,
            plans: subscriptionPlans
        )
    }

    // MARK: - Launch at Login

    public func refreshLaunchAtLoginStatus() {
        let status = launchController.currentState
        launchAtLoginEnabled = (status == .enabled)
        launchAtLoginRequiresApproval = (status == .requiresApproval)
    }

    public func refreshActivePricingOverrideCount() {
        let count = PricingCatalog.activeOverrideCount
        if activePricingOverrideCount != count {
            activePricingOverrideCount = count
        }
    }

    public func setLaunchAtLogin(_ enabled: Bool) {
        let current = launchController.currentState
        do {
            if enabled {
                switch current {
                case .enabled:
                    launchAtLoginError = nil
                    refreshLaunchAtLoginStatus()
                    return
                case .requiresApproval:
                    // Already registered with backgroundtaskmanagementd awaiting user approval;
                    // calling SMAppService.register() again throws kSMErrorAlreadyRegistered.
                    refreshLaunchAtLoginStatus()
                    launchAtLoginError = "Allow Milkit under System Settings → General → Login Items to finish enabling Launch at Login."
                    return
                case .notRegistered, .notFound:
                    try launchController.register()
                }
            } else {
                if current == .notRegistered {
                    launchAtLoginError = nil
                    refreshLaunchAtLoginStatus()
                    return
                }
                try launchController.unregister()
            }
            launchAtLoginError = nil
            refreshLaunchAtLoginStatus()
            if enabled && launchAtLoginRequiresApproval {
                launchAtLoginError = "Allow Milkit under System Settings → General → Login Items to finish enabling Launch at Login."
            }
        } catch {
            refreshLaunchAtLoginStatus()
            launchAtLoginError = error.localizedDescription
        }
    }

    public func toggleLaunchAtLogin() {
        if launchAtLoginEnabled || launchAtLoginRequiresApproval {
            setLaunchAtLogin(false)
        } else {
            setLaunchAtLogin(true)
        }
    }

    public func openLoginItemsSystemSettings() {
        launchController.openSystemSettingsLoginItems()
    }

    // MARK: - Live Menu Bar Status Readout

    public func menuBarStatusTitle(at now: Date = Date()) -> String {
        switch menuBarReadoutMode {
        case .iconOnly:
            return ""
        case .todayUSD:
            return NumberFormatting.compactUSD(widgetSnapshot.today.costUSD)
        case .topQuota:
            if let top = relevantWidgetQuotas(at: now).first {
                return "\(top.effectiveUsedPercent(at: now))%"
            }
            return "—"
        case .burnAndQuota:
            let burn = NumberFormatting.compactUSD(widgetSnapshot.today.costUSD)
            if let top = relevantWidgetQuotas(at: now).first {
                return "\(burn) · \(top.effectiveUsedPercent(at: now))%"
            }
            return burn
        }
    }

    public func menuBarTooltip(at now: Date = Date()) -> String {
        let burn = NumberFormatting.compactUSD(widgetSnapshot.today.costUSD)
        let tok = NumberFormatting.compactTokens(widgetSnapshot.today.totalTokens)
        if let top = relevantWidgetQuotas(at: now).first {
            return "Milkit — Today \(burn) (\(tok) tok) · \(top.label): \(top.effectiveUsedPercent(at: now))%"
        }
        return "Milkit — Today \(burn) (\(tok) tok)"
    }

    public func nextMenuBarQuotaWakeDate(after now: Date = Date()) -> Date? {
        guard menuBarReadoutMode == .topQuota || menuBarReadoutMode == .burnAndQuota else {
            return nil
        }
        var earliest: Date?
        for q in widgetSnapshot.quotas {
            var candidates: [Date] = []
            if let r = q.resetsAt, r > now { candidates.append(r.addingTimeInterval(1)) }
            if let sr = q.secondaryResetsAt, sr > now { candidates.append(sr.addingTimeInterval(1)) }
            if let fetched = q.fetchedAt {
                for offset in [3_601.0, 172_801.0, 604_801.0] {
                    let wake = fetched.addingTimeInterval(offset)
                    if wake > now { candidates.append(wake) }
                }
            }
            for c in candidates {
                if let cur = earliest {
                    if c < cur { earliest = c }
                } else {
                    earliest = c
                }
            }
        }
        return earliest
    }

    // MARK: - Custom Extra Watch/Data Folders

    @discardableResult
    public func addCustomDataDirectory(_ url: URL, home: URL = RealHomeResolver.homeDirectory) -> Bool {
        guard let valid = UsageEngine.validateCustomDataDirectory(url, home: home) else {
            return false
        }
        guard !customDataDirectories.contains(valid.path) else { return true }
        customDataDirectories.append(valid.path)
        userDefaults.set(customDataDirectories, forKey: Keys.customDataDirs)
        syncCustomDirectoriesToEngine()
        return true
    }

    public func removeCustomDataDirectory(_ path: String) {
        let before = customDataDirectories.count
        customDataDirectories.removeAll { $0 == path }
        guard customDataDirectories.count != before else { return }
        userDefaults.set(customDataDirectories, forKey: Keys.customDataDirs)
        syncCustomDirectoriesToEngine()
    }

    private func syncCustomDirectoriesToEngine() {
        guard let engine else { return }
        let urls = customDataDirectories.map { URL(fileURLWithPath: $0, isDirectory: true) }
        Task { await engine.setCustomDataDirectories(urls) }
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
        let initialCustomDirURLs = customDataDirectories.map { URL(fileURLWithPath: $0, isDirectory: true) }
        startupTask?.cancel()
        startupTask = Task { [weak self] in
            do {
                // Construct UsageEngine (SQLite open/WAL recovery/migration) off @MainActor
                let eng = try await Task.detached(priority: .userInitiated) {
                    try UsageEngine(customDataDirectories: initialCustomDirURLs)
                }.value
                guard !Task.isCancelled, let self else { return }
                self.engine = eng
                self.engineInitError = nil

                // If user changed customDataDirectories while UsageEngine was initializing off-actor, reconcile now
                let latestCustomURLs = self.customDataDirectories.map { URL(fileURLWithPath: $0, isDirectory: true) }
                if Set(latestCustomURLs.map(\.path)) != Set(initialCustomDirURLs.map(\.path)) {
                    await eng.setCustomDataDirectories(latestCustomURLs)
                }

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
                        self.refreshActivePricingOverrideCount()
                        self.widgetSnapshot = widSnap
                        self.onMenuBarStateChanged?()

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
        guard let engine else {
            refreshActivePricingOverrideCount()
            return
        }
        Task { [weak self] in
            await engine.refreshNow()
            self?.refreshActivePricingOverrideCount()
        }
    }

    public func reconcileWatchersIfNeeded() {
        guard let engine else { return }
        Task { await engine.reconcileWatchPathsIfNeeded() }
    }

    internal func attachEngineForTesting(_ engine: UsageEngine) {
        self.engine = engine
        self.started = true
    }

    public func rebuildIndex() {
        guard let engine else { return }
        clearSelectedDay()
        clearSelectedProject()
        Task { [weak self] in
            await engine.rebuildIndex()
            self?.refreshActivePricingOverrideCount()
        }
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
