import Foundation
import Testing

@MainActor
@Suite("UsageControllerTests", .serialized)
struct UsageControllerTests {
    private let base = Date(timeIntervalSince1970: 1_900_000_000)

    @Test
    func overlapsThreeFetchesAndDropsAutomaticRefreshWhileActive() async {
        let gate = OverlapGate()
        let controller = makeController(
            claude: { await gate.fetch(self.usage(.claude, at: $0)) },
            codex: { await gate.fetch(self.usage(.codex, at: $0)) },
            cursor: { await gate.fetch(self.usage(.cursor, at: $0, limits: [])) }
        )

        let refresh = Task { await controller.refresh(manual: false) }
        await gate.waitForCalls(3)
        #expect(await gate.maximumActive == 3)

        await controller.refresh(manual: false)
        #expect(await gate.callCount == 3)

        await gate.releaseAll()
        await refresh.value
        #expect(controller.snapshot.providers.map(\.id) == [.claude, .codex, .cursor])
        #expect(!controller.isRefreshing)
    }

    @Test
    func preservesReadyUsageOnlyForTransientUnavailableAndClearsStaleOnRecovery() async {
        let firstStale = base.addingTimeInterval(60)
        let previous = usage(.claude, at: base, remaining: 72)
        let sequence = UsageSequence([
            unavailable(.claude), unavailable(.claude), state(.claude, .missingCLI),
            unavailable(.claude), state(.claude, .signedOut), state(.claude, .unsupported),
            usage(.claude, at: base.addingTimeInterval(600), remaining: 64)
        ])
        let clock = ClockSequence([
            firstStale, firstStale.addingTimeInterval(60), firstStale.addingTimeInterval(120),
            firstStale.addingTimeInterval(180), firstStale.addingTimeInterval(240),
            firstStale.addingTimeInterval(300), firstStale.addingTimeInterval(360)
        ])
        let controller = makeController(
            initial: UsageSnapshot(updatedAt: base, providers: [previous]),
            clock: { clock.next() },
            claude: { _ in try await sequence.next() }
        )

        await controller.refresh()
        let first = try! #require(controller.snapshot.providers.first)
        #expect(first.status == .ready && first.plan == previous.plan && first.limits == previous.limits)
        #expect(first.updatedAt == previous.updatedAt && first.staleSince == firstStale)

        await controller.refresh()
        #expect(controller.snapshot.providers[0].staleSince == firstStale)

        await controller.refresh()
        #expect(controller.snapshot.providers[0].status == .missingCLI)
        await controller.refresh()
        #expect(controller.snapshot.providers[0].status == .unavailable)
        await controller.refresh()
        #expect(controller.snapshot.providers[0].status == .signedOut)
        await controller.refresh()
        #expect(controller.snapshot.providers[0].status == .unsupported)

        await controller.refresh()
        let recovered = controller.snapshot.providers[0]
        #expect(recovered.status == .ready && recovered.limits[0].remaining == 64)
        #expect(recovered.staleSince == nil)
    }

    @Test
    func isolatesThrownAndWrongIDResultsAndKeepsFixedProviderOrder() async {
        let controller = makeController(
            claude: { _ in throw TestFailure.expected },
            codex: { date in Self.makeUsage(.cursor, at: date) },
            cursor: { date in Self.makeUsage(.cursor, at: date, limits: []) }
        )

        await controller.refresh()

        #expect(controller.snapshot.providers.map(\.id) == [.claude, .codex, .cursor])
        #expect(controller.snapshot.providers.map(\.status) == [.unavailable, .unavailable, .ready])
        #expect(controller.snapshot.providers[2].updatedAt == base)
    }

    @Test
    func storesStableBytesAndReloadsOnlyForSemanticLimitStatusStaleAndRecoveryChanges() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = UsageStore(directory: directory)
        let initialClaude = usage(.claude, at: base, remaining: 50)
        let initial = UsageSnapshot(updatedAt: base, providers: [
            initialClaude, usage(.codex, at: base), usage(.cursor, at: base, limits: [])
        ])
        #expect(try store.save(initial))
        let file = directory.appending(path: "snapshot.json")
        let originalBytes = try Data(contentsOf: file)
        let clock = ClockSequence((1...7).map { base.addingTimeInterval(Double($0 * 60)) })
        let claude = UsageSequence([
            ProviderUsage(
                id: .claude, plan: initialClaude.plan, status: .ready, limits: initialClaude.limits,
                updatedAt: base.addingTimeInterval(1), staleSince: nil
            ),
            usage(.claude, at: base, remaining: 40),
            unavailable(.claude), unavailable(.claude), usage(.claude, at: base, remaining: 40),
            state(.claude, .signedOut), usage(.claude, at: base, remaining: 40)
        ])
        let reloads = ReloadProbe()
        let controller = makeController(
            initial: initial, store: store, clock: { clock.next() },
            claude: { _ in try await claude.next() },
            codex: { date in ProviderUsage(
                id: .codex, plan: "Plan", status: .ready, limits: initial.providers[1].limits,
                updatedAt: date, staleSince: nil
            ) },
            cursor: { date in ProviderUsage(
                id: .cursor, plan: "Plan", status: .ready, limits: [], updatedAt: date, staleSince: nil
            ) },
            reload: { reloads.record($0) }
        )

        await controller.refresh()
        #expect(controller.snapshot == initial)
        #expect(try Data(contentsOf: file) == originalBytes)
        #expect(reloads.kinds.isEmpty)

        for expectedKinds in [
            ["ProviderUsage.v3", "AllUsage.v2"],
            ["ProviderUsage.v3", "AllUsage.v2", "ProviderUsage.v3", "AllUsage.v2"],
            ["ProviderUsage.v3", "AllUsage.v2", "ProviderUsage.v3", "AllUsage.v2"],
            ["ProviderUsage.v3", "AllUsage.v2", "ProviderUsage.v3", "AllUsage.v2",
             "ProviderUsage.v3", "AllUsage.v2"],
            ["ProviderUsage.v3", "AllUsage.v2", "ProviderUsage.v3", "AllUsage.v2",
             "ProviderUsage.v3", "AllUsage.v2", "ProviderUsage.v3", "AllUsage.v2"],
            ["ProviderUsage.v3", "AllUsage.v2", "ProviderUsage.v3", "AllUsage.v2",
             "ProviderUsage.v3", "AllUsage.v2", "ProviderUsage.v3", "AllUsage.v2",
             "ProviderUsage.v3", "AllUsage.v2"]
        ] {
            await controller.refresh()
            #expect(reloads.kinds == expectedKinds)
        }
        #expect(controller.snapshot.providers[0].status == .ready)
        #expect(controller.snapshot.providers[0].staleSince == nil)
        #expect(try store.load() == controller.snapshot)
    }

    @Test
    func widgetMigrationReloadsOnlyOnceForCurrentSchema() throws {
        let suite = "UsageControllerTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var reloadCount = 0

        WidgetMigration.run(defaults: defaults) { reloadCount += 1 }
        WidgetMigration.run(defaults: defaults) { reloadCount += 1 }

        #expect(WidgetMigration.currentVersion == 3)
        #expect(reloadCount == 1)
        #expect(defaults.integer(forKey: WidgetMigration.storageKey) == WidgetMigration.currentVersion)
    }

    @Test
    func refreshRecordsTheProviderWhoseMainLimitDecreased() async throws {
        let suite = "UsageControllerTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = UsagePreferences(defaults: defaults)
        let initial = UsageSnapshot(updatedAt: base, providers: [
            usage(.claude, at: base, remaining: 70),
            usage(.codex, at: base, remaining: 80),
            usage(.cursor, at: base, limits: [])
        ])
        let controller = makeController(
            initial: initial,
            preferences: preferences,
            claude: { date in Self.makeUsage(.claude, at: date, remaining: 60) },
            codex: { date in Self.makeUsage(.codex, at: date, remaining: 80) }
        )

        await controller.refresh()

        #expect(preferences.lastActiveProvider == .claude)
    }

    @Test
    func refreshReturnsDisconnectedManualChoiceToAutomaticAndReloadsProvider() async throws {
        let suite = "UsageControllerTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = UsagePreferences(defaults: defaults)
        preferences.setProviderWidgetMode(.codex)
        let initial = UsageSnapshot(updatedAt: base, providers: [
            usage(.claude, at: base),
            state(.codex, .signedOut),
            usage(.cursor, at: base, limits: [])
        ])
        let reloads = ReloadProbe()
        let controller = makeController(
            initial: initial,
            preferences: preferences,
            claude: { date in Self.makeUsage(.claude, at: date) },
            codex: { _ in ProviderUsage(
                id: .codex, plan: nil, status: .signedOut, limits: [], updatedAt: nil, staleSince: nil
            ) },
            reload: { reloads.record($0) }
        )

        await controller.refresh()

        #expect(preferences.providerWidgetMode == .automatic)
        #expect(reloads.kinds == [WidgetKind.provider])
    }

    @Test
    func coalescesManualFollowUpDuringAutomaticAndIgnoresManualDuringFollowUp() async {
        let gate = GenerationGate()
        let controller = makeController(
            claude: { await gate.fetch(self.usage(.claude, at: $0)) },
            codex: { await gate.fetch(self.usage(.codex, at: $0)) },
            cursor: { await gate.fetch(self.usage(.cursor, at: $0, limits: [])) }
        )
        let automatic = Task { await controller.refresh(manual: false) }
        await gate.waitForCalls(3)

        await controller.refresh(manual: true)
        await controller.refresh(manual: true)
        await controller.refresh(manual: true)
        await gate.releaseGeneration(1)
        await gate.waitForCalls(6)

        await controller.refresh(manual: true)
        #expect(await gate.callCount == 6)
        await gate.releaseGeneration(2)
        await automatic.value
        #expect(await gate.callCount == 6)
        #expect(!controller.isRefreshing)
    }

    @Test
    func stopBeforeStartCancelsAndDrainsManualRefreshBeforeReturning() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = UsageStore(directory: directory)
        let initial = UsageSnapshot(updatedAt: base, providers: [
            usage(.claude, at: base), usage(.codex, at: base), usage(.cursor, at: base, limits: [])
        ])
        #expect(try store.save(initial))
        let file = directory.appending(path: "snapshot.json")
        let bytes = try Data(contentsOf: file)
        let lifecycle = LifecycleGate()
        let reloads = ReloadProbe()
        let controller = makeController(
            initial: initial,
            store: store,
            claude: { date in await lifecycle.fetch(Self.makeUsage(.claude, at: date, remaining: 10)) },
            codex: { date in await lifecycle.fetch(Self.makeUsage(.codex, at: date, remaining: 20)) },
            cursor: { date in await lifecycle.fetch(Self.makeUsage(.cursor, at: date, limits: [])) },
            reload: { reloads.record($0) },
            shutdown: { await lifecycle.recordShutdown() }
        )
        let refresh = Task { await controller.refresh() }
        await lifecycle.waitForCalls(3)
        let stopping = Task {
            await controller.stop()
            await lifecycle.recordStopReturned()
        }

        let firstEvent = await lifecycle.nextEvent()
        #expect(firstEvent == .cancelled)
        if firstEvent == .cancelled {
            await lifecycle.waitForCancellations(3)
            let returnedEarly = await lifecycle.didStopReturn
            #expect(!returnedEarly)
        }
        await lifecycle.releaseAll()
        await stopping.value
        await refresh.value

        #expect(await lifecycle.shutdownCount == 1)
        #expect(controller.snapshot == initial)
        #expect(try Data(contentsOf: file) == bytes)
        #expect(reloads.kinds.isEmpty)
        await controller.refresh()
        #expect(await lifecycle.callCount == 3)
    }

    @Test
    func cursorUsesOrderedDiscoveryExactCommandsStrictSchemasAndPrivacyAllowlist() async throws {
        let home = FileManager.default.homeDirectoryForCurrentUser
        #expect(UsageController.cursorCandidateExecutables == [
            home.appending(path: ".local/bin/cursor-agent"),
            URL(fileURLWithPath: "/opt/homebrew/bin/cursor-agent"),
            URL(fileURLWithPath: "/usr/local/bin/cursor-agent")
        ])
        let missing = await UsageController.fetchCursor(
            at: base, executable: URL(fileURLWithPath: "/definitely/missing/cursor-agent")
        )
        #expect(missing.status == .missingCLI)

        let signedOutFixture = try cursorFixture(
            status: #"{"isAuthenticated":false,"email":"private@example.com","token":"secret"}"#,
            about: #"{"subscriptionTier":"Secret"}"#
        )
        defer { try? FileManager.default.removeItem(at: signedOutFixture.executable.deletingLastPathComponent()) }
        let signedOut = await UsageController.fetchCursor(at: base, executable: signedOutFixture.executable)
        #expect(signedOut.status == .signedOut)
        #expect(try signedOutFixture.arguments() == [["status", "--format", "json"]])

        let invalidCases: [(String, String, Int32, Int32)] = [
            ("not-json", #"{"subscriptionTier":"Pro"}"#, 0, 0),
            (#"{"authenticated":true}"#, #"{"subscriptionTier":"Pro"}"#, 0, 0),
            (#"{"isAuthenticated":1}"#, #"{"subscriptionTier":"Pro"}"#, 0, 0),
            (#"{"isAuthenticated":true}"#, "not-json", 0, 0),
            (#"{"isAuthenticated":true}"#, #"{"tier":"Pro"}"#, 0, 0),
            (#"{"isAuthenticated":true}"#, #"{"subscriptionTier":7}"#, 0, 0),
            (#"{"isAuthenticated":true}"#, #"{"subscriptionTier":"Pro"}"#, 9, 0),
            (#"{"isAuthenticated":true}"#, #"{"subscriptionTier":"Pro"}"#, 0, 9)
        ]
        for (status, about, statusExit, aboutExit) in invalidCases {
            let fixture = try cursorFixture(
                status: status, about: about, statusExit: statusExit, aboutExit: aboutExit
            )
            let result = await UsageController.fetchCursor(at: base, executable: fixture.executable)
            #expect(result.status == .unavailable)
            try? FileManager.default.removeItem(at: fixture.executable.deletingLastPathComponent())
        }

        let readyFixture = try cursorFixture(
            status: #"{"isAuthenticated":true,"email":"private@example.com","token":"status-secret"}"#,
            about: #"{"subscriptionTier":"  Business  ","token":"about-secret","nested":{"private":true}}"#
        )
        defer { try? FileManager.default.removeItem(at: readyFixture.executable.deletingLastPathComponent()) }
        let ready = await UsageController.fetchCursor(at: base, executable: readyFixture.executable)
        #expect(ready == ProviderUsage(
            id: .cursor, plan: "Business", status: .ready, limits: [], updatedAt: base, staleSince: nil
        ))
        #expect(try readyFixture.arguments() == [
            ["status", "--format", "json"], ["about", "--format", "json"]
        ])
        let encoded = String(decoding: try JSONEncoder().encode(ready), as: UTF8.self)
        #expect(!encoded.contains("private@example.com"))
        #expect(!encoded.contains("status-secret") && !encoded.contains("about-secret"))
        let keys = Set(try #require(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(ready)) as? [String: Any]
        ).keys)
        #expect(keys.isSubset(of: ["id", "plan", "status", "limits", "updatedAt", "staleSince"]))
    }

    private func makeController(
        initial: UsageSnapshot? = nil,
        store: UsageStore? = nil,
        preferences: UsagePreferences? = nil,
        clock: @escaping @MainActor @Sendable () -> Date = { Date(timeIntervalSince1970: 1_900_000_000) },
        claude: @escaping @Sendable (Date) async throws -> ProviderUsage = { date in
            Self.makeUsage(.claude, at: date)
        },
        codex: @escaping @Sendable (Date) async throws -> ProviderUsage = { date in
            Self.makeUsage(.codex, at: date)
        },
        cursor: @escaping @Sendable (Date) async throws -> ProviderUsage = { date in
            Self.makeUsage(.cursor, at: date, limits: [])
        },
        reload: @escaping @MainActor @Sendable (String) -> Void = { _ in },
        shutdown: @escaping @Sendable () async -> Void = {}
    ) -> UsageController {
        UsageController(
            initialSnapshot: initial ?? UsageSnapshot(updatedAt: base, providers: []),
            store: store,
            preferences: preferences,
            clock: clock,
            claudeFetch: claude,
            codexFetch: codex,
            cursorFetch: cursor,
            reload: reload,
            shutdown: shutdown,
            codexUpdates: AsyncStream { $0.finish() }
        )
    }

    private nonisolated static func makeUsage(
        _ id: ProviderID,
        at date: Date,
        remaining: Double = 50,
        limits: [LimitBucket]? = nil
    ) -> ProviderUsage {
        ProviderUsage(
            id: id, plan: "Plan", status: .ready,
            limits: limits ?? [LimitBucket(
                id: "main", name: "Main", kind: .fiveHour, remaining: remaining,
                resetsAt: date.addingTimeInterval(300)
            )],
            updatedAt: date, staleSince: nil
        )
    }

    private func usage(
        _ id: ProviderID,
        at date: Date,
        remaining: Double = 50,
        limits: [LimitBucket]? = nil
    ) -> ProviderUsage {
        Self.makeUsage(id, at: date, remaining: remaining, limits: limits)
    }

    private func unavailable(_ id: ProviderID) -> ProviderUsage { state(id, .unavailable) }

    private func state(_ id: ProviderID, _ status: ProviderUsage.Status) -> ProviderUsage {
        ProviderUsage(id: id, plan: nil, status: status, limits: [], updatedAt: nil, staleSince: nil)
    }

    private func cursorFixture(
        status: String,
        about: String,
        statusExit: Int32 = 0,
        aboutExit: Int32 = 0
    ) throws -> CursorFixture {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let executable = directory.appending(path: "cursor-agent")
        let log = directory.appending(path: "argv.jsonl")
        let script = """
        #!/bin/zsh
        /usr/bin/python3 -c 'import json,sys; print(json.dumps(sys.argv[1:]))' "$@" >> "\(log.path)"
        if [[ "$1" == status ]]; then
          print -r -- '\(status)'
          exit \(statusExit)
        fi
        print -r -- '\(about)'
        exit \(aboutExit)
        """
        try Data(script.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        return CursorFixture(executable: executable, log: log)
    }
}

private enum TestFailure: Error { case expected }

private actor OverlapGate {
    private var calls = 0
    private var active = 0
    private var maximum = 0
    private var releases: [CheckedContinuation<Void, Never>] = []
    private var waiters: [(Int, CheckedContinuation<Void, Never>)] = []

    var callCount: Int { calls }
    var maximumActive: Int { maximum }

    func fetch(_ result: ProviderUsage) async -> ProviderUsage {
        calls += 1
        active += 1
        maximum = max(maximum, active)
        resumeWaiters()
        await withCheckedContinuation { releases.append($0) }
        active -= 1
        return result
    }

    func waitForCalls(_ count: Int) async {
        guard calls < count else { return }
        await withCheckedContinuation { waiters.append((count, $0)) }
    }

    func releaseAll() {
        let current = releases
        releases.removeAll()
        current.forEach { $0.resume() }
    }

    private func resumeWaiters() {
        let ready = waiters.filter { calls >= $0.0 }
        waiters.removeAll { calls >= $0.0 }
        ready.forEach { $0.1.resume() }
    }
}

private actor GenerationGate {
    private var calls = 0
    private var releases: [Int: [CheckedContinuation<Void, Never>]] = [:]
    private var waiters: [(Int, CheckedContinuation<Void, Never>)] = []

    var callCount: Int { calls }

    func fetch(_ result: ProviderUsage) async -> ProviderUsage {
        calls += 1
        let generation = ((calls - 1) / 3) + 1
        resumeWaiters()
        await withCheckedContinuation { releases[generation, default: []].append($0) }
        return result
    }

    func waitForCalls(_ count: Int) async {
        guard calls < count else { return }
        await withCheckedContinuation { waiters.append((count, $0)) }
    }

    func releaseGeneration(_ generation: Int) {
        releases.removeValue(forKey: generation)?.forEach { $0.resume() }
    }

    private func resumeWaiters() {
        let ready = waiters.filter { calls >= $0.0 }
        waiters.removeAll { calls >= $0.0 }
        ready.forEach { $0.1.resume() }
    }
}

private actor LifecycleGate {
    enum Event: Equatable, Sendable { case cancelled, stopped }

    private var calls = 0
    private var cancellations = 0
    private var stopReturned = false
    private var shutdowns = 0
    private var released = false
    private var releases: [(CheckedContinuation<ProviderUsage, Never>, ProviderUsage)] = []
    private var callWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private var cancellationWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private var events: [Event] = []
    private var eventWaiters: [CheckedContinuation<Event, Never>] = []

    var callCount: Int { calls }
    var didStopReturn: Bool { stopReturned }
    var shutdownCount: Int { shutdowns }

    func fetch(_ result: ProviderUsage) async -> ProviderUsage {
        calls += 1
        resume(&callWaiters, value: calls)
        if released { return result }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { releases.append(($0, result)) }
        } onCancel: {
            Task { await self.recordCancellation() }
        }
    }

    func waitForCalls(_ count: Int) async {
        guard calls < count else { return }
        await withCheckedContinuation { callWaiters.append((count, $0)) }
    }

    func waitForCancellations(_ count: Int) async {
        guard cancellations < count else { return }
        await withCheckedContinuation { cancellationWaiters.append((count, $0)) }
    }

    func nextEvent() async -> Event {
        if !events.isEmpty { return events.removeFirst() }
        return await withCheckedContinuation { eventWaiters.append($0) }
    }

    func releaseAll() {
        released = true
        let current = releases
        releases.removeAll()
        current.forEach { $0.0.resume(returning: $0.1) }
    }

    func recordStopReturned() {
        stopReturned = true
        emit(.stopped)
    }

    func recordShutdown() { shutdowns += 1 }

    private func recordCancellation() {
        cancellations += 1
        resume(&cancellationWaiters, value: cancellations)
        emit(.cancelled)
    }

    private func emit(_ event: Event) {
        if eventWaiters.isEmpty {
            events.append(event)
        } else {
            eventWaiters.removeFirst().resume(returning: event)
        }
    }

    private func resume(
        _ waiters: inout [(Int, CheckedContinuation<Void, Never>)],
        value: Int
    ) {
        let ready = waiters.filter { value >= $0.0 }
        waiters.removeAll { value >= $0.0 }
        ready.forEach { $0.1.resume() }
    }
}

private actor UsageSequence {
    private var values: [ProviderUsage]

    init(_ values: [ProviderUsage]) { self.values = values }

    func next() throws -> ProviderUsage {
        guard !values.isEmpty else { throw TestFailure.expected }
        return values.removeFirst()
    }
}

@MainActor
private final class ClockSequence {
    private var values: [Date]

    init(_ values: [Date]) { self.values = values }

    func next() -> Date { values.removeFirst() }
}

@MainActor
private final class ReloadProbe {
    private(set) var kinds: [String] = []
    func record(_ kind: String) { kinds.append(kind) }
}

private struct CursorFixture {
    let executable: URL
    let log: URL

    func arguments() throws -> [[String]] {
        let data = try Data(contentsOf: log)
        return try String(decoding: data, as: UTF8.self).split(separator: "\n").map {
            try JSONDecoder().decode([String].self, from: Data($0.utf8))
        }
    }
}
