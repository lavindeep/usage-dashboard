import AppKit
import Foundation
import Network
import Observation
import WidgetKit

@MainActor
enum WidgetMigration {
    static let currentVersion = 3
    static let storageKey = "widgetSchemaVersion"

    static func run(defaults: UserDefaults = .standard, reload: () -> Void) {
        guard defaults.integer(forKey: storageKey) < currentVersion else { return }
        reload()
        defaults.set(currentVersion, forKey: storageKey)
    }
}

@MainActor
@Observable
final class UsageController {
    typealias Fetch = @Sendable (Date) async throws -> ProviderUsage

    private(set) var snapshot: UsageSnapshot
    private(set) var isRefreshing = false

    @ObservationIgnored private let store: UsageStore?
    @ObservationIgnored private let preferences: UsagePreferences?
    @ObservationIgnored private let clock: @MainActor @Sendable () -> Date
    @ObservationIgnored private let claudeFetch: Fetch
    @ObservationIgnored private let codexFetch: Fetch
    @ObservationIgnored private let cursorFetch: Fetch
    @ObservationIgnored private let reload: @MainActor @Sendable (String) -> Void
    @ObservationIgnored private let shutdown: @Sendable () async -> Void
    @ObservationIgnored private let codexUpdates: AsyncStream<Void>
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var refreshToken: UUID?
    @ObservationIgnored private var refreshIsAutomatic = false
    @ObservationIgnored private var manualFollowUp = false
    @ObservationIgnored private var running = false
    @ObservationIgnored private var stopped = false
    @ObservationIgnored private var dashboardVisible = false
    @ObservationIgnored private var appTimer: Timer?
    @ObservationIgnored private var dashboardTimer: Timer?
    @ObservationIgnored private var wakeObserver: NSObjectProtocol?
    @ObservationIgnored private var pathMonitor: NWPathMonitor?
    @ObservationIgnored private var priorPathStatus: NWPath.Status?
    @ObservationIgnored private var codexUpdateTask: Task<Void, Never>?

    init() {
        let store = UsageStore.live
        let initial = (try? store?.load()) ?? UsageSnapshot(updatedAt: .now, providers: [])
        let claude = ClaudeProvider()
        let codex = CodexProvider()
        let cursor = CursorStatusProvider()
        self.snapshot = initial
        self.store = store
        self.preferences = .live
        self.clock = { .now }
        self.claudeFetch = { await claude.fetch(at: $0) }
        self.codexFetch = { await codex.fetch(at: $0) }
        self.cursorFetch = { await cursor.fetch(at: $0) }
        self.reload = { WidgetCenter.shared.reloadTimelines(ofKind: $0) }
        self.shutdown = { await codex.close() }
        self.codexUpdates = codex.updates
        WidgetMigration.run { WidgetCenter.shared.reloadAllTimelines() }
    }

    internal init(
        initialSnapshot: UsageSnapshot,
        store: UsageStore?,
        preferences: UsagePreferences?,
        clock: @escaping @MainActor @Sendable () -> Date,
        claudeFetch: @escaping Fetch,
        codexFetch: @escaping Fetch,
        cursorFetch: @escaping Fetch,
        reload: @escaping @MainActor @Sendable (String) -> Void,
        shutdown: @escaping @Sendable () async -> Void,
        codexUpdates: AsyncStream<Void>
    ) {
        snapshot = initialSnapshot
        self.store = store
        self.preferences = preferences
        self.clock = clock
        self.claudeFetch = claudeFetch
        self.codexFetch = codexFetch
        self.cursorFetch = cursorFetch
        self.reload = reload
        self.shutdown = shutdown
        self.codexUpdates = codexUpdates
    }

    func refresh(manual: Bool = true) async {
        guard !stopped else { return }
        if refreshTask != nil {
            guard manual, refreshIsAutomatic else { return }
            manualFollowUp = true
            return
        }

        isRefreshing = true
        refreshIsAutomatic = !manual
        let token = UUID()
        refreshToken = token
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.runRefreshLoop()
        }
        refreshTask = task
        await task.value
        if refreshToken == token {
            refreshTask = nil
            refreshToken = nil
            isRefreshing = false
        }
    }

    func start() {
        guard !running, !stopped else { return }
        running = true
        scheduleAppTimer()
        if dashboardVisible { scheduleDashboardTimer() }

        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            Task { @MainActor in await self?.refresh(manual: false) }
        }

        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            Task { @MainActor in self?.pathChanged(to: path.status) }
        }
        monitor.start(queue: DispatchQueue(label: "UsageDashboard.NetworkPath"))
        pathMonitor = monitor

        codexUpdateTask = Task { @MainActor [weak self, codexUpdates] in
            for await _ in codexUpdates {
                guard let self, !Task.isCancelled else { return }
                await self.refresh(manual: false)
            }
        }
        Task { @MainActor [weak self] in await self?.refresh(manual: false) }
    }

    func setDashboardVisible(_ visible: Bool) {
        guard dashboardVisible != visible else { return }
        dashboardVisible = visible
        guard running else { return }
        if visible {
            scheduleDashboardTimer()
        } else {
            dashboardTimer?.invalidate()
            dashboardTimer = nil
        }
    }

    func stop() async {
        guard !stopped else { return }
        running = false
        stopped = true
        appTimer?.invalidate()
        appTimer = nil
        dashboardTimer?.invalidate()
        dashboardTimer = nil
        let activeRefresh = refreshTask
        activeRefresh?.cancel()
        manualFollowUp = false
        codexUpdateTask?.cancel()
        codexUpdateTask = nil
        pathMonitor?.pathUpdateHandler = nil
        pathMonitor?.cancel()
        pathMonitor = nil
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
        await shutdown()
        _ = await activeRefresh?.value
        refreshTask = nil
        refreshToken = nil
        isRefreshing = false
    }

    internal static var cursorCandidateExecutables: [URL] {
        CursorStatusProvider.candidateExecutables
    }

    internal static func fetchCursor(at date: Date, executable: URL?) async -> ProviderUsage {
        await CursorStatusProvider(executable: executable).fetch(at: date)
    }

    private func runRefreshLoop() async {
        while true {
            await refreshGeneration()
            guard !Task.isCancelled, manualFollowUp else { return }
            manualFollowUp = false
            refreshIsAutomatic = false
        }
    }

    private func refreshGeneration() async {
        let now = clock()
        async let claude = Self.fetch(.claude, at: now, with: claudeFetch)
        async let codex = Self.fetch(.codex, at: now, with: codexFetch)
        async let cursor = Self.fetch(.cursor, at: now, with: cursorFetch)
        let fetched = await [claude, codex, cursor]
        guard !Task.isCancelled else { return }

        let previousByID = Dictionary(snapshot.providers.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let providers = fetched.map { fresh -> ProviderUsage in
            let previous = previousByID[fresh.id]
            let merged = Self.merge(fresh, previous: previous, failedAt: now)
            return previous.map { Self.sameMeaning($0, merged) ? $0 : merged } ?? merged
        }
        let next = providers == snapshot.providers
            ? snapshot
            : UsageSnapshot(updatedAt: now, providers: providers)
        var selectionChanged = false
        if let active = ProviderActivity.latest(previous: snapshot, current: next) {
            selectionChanged = preferences?.setLastActiveProvider(active) == true
        }
        if let pinned = preferences?.providerWidgetMode.providerID,
           !next.availableProviders.contains(where: { $0.id == pinned }) {
            selectionChanged = preferences?.setProviderWidgetMode(.automatic) == true || selectionChanged
        }
        snapshot = next

        let snapshotChanged = if let store { (try? store.save(next)) == true } else { false }
        guard snapshotChanged || selectionChanged else { return }
        reload(WidgetKind.provider)
        if snapshotChanged { reload(WidgetKind.all) }
    }

    private nonisolated static func fetch(
        _ expected: ProviderID,
        at date: Date,
        with operation: Fetch
    ) async -> ProviderUsage {
        do {
            let result = try await operation(date)
            guard result.id == expected else { return unavailable(expected) }
            if result.status == .ready, result.staleSince != nil {
                return ProviderUsage(
                    id: result.id, plan: result.plan, status: result.status, limits: result.limits,
                    updatedAt: result.updatedAt, staleSince: nil
                )
            }
            return result
        } catch {
            return unavailable(expected)
        }
    }

    private nonisolated static func merge(
        _ fresh: ProviderUsage,
        previous: ProviderUsage?,
        failedAt date: Date
    ) -> ProviderUsage {
        guard fresh.status == .unavailable,
              let previous,
              previous.status == .ready,
              previous.mainLimit != nil
        else { return fresh }
        return ProviderUsage(
            id: fresh.id,
            plan: previous.plan,
            status: .ready,
            limits: previous.limits,
            updatedAt: previous.updatedAt,
            staleSince: previous.staleSince ?? date
        )
    }

    private nonisolated static func sameMeaning(_ lhs: ProviderUsage, _ rhs: ProviderUsage) -> Bool {
        lhs.id == rhs.id
            && lhs.plan == rhs.plan
            && lhs.status == rhs.status
            && lhs.limits == rhs.limits
            && lhs.staleSince == rhs.staleSince
    }

    private nonisolated static func unavailable(_ id: ProviderID) -> ProviderUsage {
        ProviderUsage(id: id, plan: nil, status: .unavailable, limits: [], updatedAt: nil, staleSince: nil)
    }

    private func scheduleAppTimer() {
        appTimer?.invalidate()
        appTimer = timer(every: 15 * 60)
    }

    private func scheduleDashboardTimer() {
        dashboardTimer?.invalidate()
        dashboardTimer = timer(every: 5 * 60)
    }

    private func timer(every interval: TimeInterval) -> Timer {
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.refresh(manual: false) }
        }
        RunLoop.main.add(timer, forMode: .common)
        return timer
    }

    private func pathChanged(to status: NWPath.Status) {
        let previous = priorPathStatus
        priorPathStatus = status
        guard previous == .unsatisfied, status == .satisfied else { return }
        Task { @MainActor [weak self] in await self?.refresh(manual: false) }
    }
}

private struct CursorStatusProvider: Sendable {
    static let candidateExecutables = [
        FileManager.default.homeDirectoryForCurrentUser.appending(path: ".local/bin/cursor-agent"),
        URL(fileURLWithPath: "/opt/homebrew/bin/cursor-agent"),
        URL(fileURLWithPath: "/usr/local/bin/cursor-agent")
    ]

    private let injectedExecutable: URL?

    init(executable: URL? = nil) { injectedExecutable = executable }

    private var executable: URL? {
        injectedExecutable ?? Self.candidateExecutables.first {
            FileManager.default.isExecutableFile(atPath: $0.path)
        }
    }

    func fetch(at date: Date) async -> ProviderUsage {
        guard let executable, FileManager.default.isExecutableFile(atPath: executable.path) else {
            return result(.missingCLI)
        }
        do {
            let statusData = try await ProviderProcess.oneShot(
                executable: executable,
                arguments: ["status", "--format", "json"],
                timeout: .seconds(10)
            )
            let status = try JSONDecoder().decode(Status.self, from: statusData)
            guard status.isAuthenticated else { return result(.signedOut) }
            let aboutData = try await ProviderProcess.oneShot(
                executable: executable,
                arguments: ["about", "--format", "json"],
                timeout: .seconds(10)
            )
            let about = try JSONDecoder().decode(About.self, from: aboutData)
            let plan = about.subscriptionTier?.trimmingCharacters(in: .whitespacesAndNewlines)
            return ProviderUsage(
                id: .cursor,
                plan: plan?.isEmpty == false ? plan : nil,
                status: .ready,
                limits: [],
                updatedAt: date,
                staleSince: nil
            )
        } catch {
            return result(.unavailable)
        }
    }

    private func result(_ status: ProviderUsage.Status) -> ProviderUsage {
        ProviderUsage(id: .cursor, plan: nil, status: status, limits: [], updatedAt: nil, staleSince: nil)
    }

    private struct Status: Decodable { let isAuthenticated: Bool }

    private struct About: Decodable {
        let subscriptionTier: String?

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            guard values.contains(.subscriptionTier) else {
                throw DecodingError.keyNotFound(
                    CodingKeys.subscriptionTier,
                    .init(codingPath: decoder.codingPath, debugDescription: "Missing subscriptionTier")
                )
            }
            subscriptionTier = try values.decodeIfPresent(String.self, forKey: .subscriptionTier)
        }

        private enum CodingKeys: String, CodingKey { case subscriptionTier }
    }
}
