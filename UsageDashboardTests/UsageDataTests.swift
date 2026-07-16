import Foundation
import Testing

@Suite("UsageDataTests", .serialized)
struct UsageDataTests {
    private let date = Date(timeIntervalSince1970: 1_750_000_000)

    @Test
    func mainLimitPriorityNormalizesUnknownAndClampsDisplayValues() {
        for provider in [ProviderID.claude, .codex] {
            let usage = providerUsage(provider, limits: [
                limit("other", .other, nil),
                limit("month", .monthly, 90),
                limit("week", .weekly, 80),
                limit("five", .fiveHour, 70)
            ])
            #expect(usage.mainLimit?.id == "five")
        }

        let cursor = providerUsage(.cursor, limits: [
            limit("five", .fiveHour, 70),
            limit("auto", .auto, 60)
        ])
        #expect(cursor.mainLimit?.id == "auto")

        let fallback = providerUsage(.claude, limits: [
            limit("unknown", .other, .nan),
            limit("first", .other, 125),
            limit("second", .model, 50)
        ])
        #expect(fallback.limits[0].remaining == nil)
        #expect(fallback.mainLimit?.id == "first")
        #expect(fallback.mainLimit?.displayedRemaining == 100)
        #expect(limit("negative", .other, -10).displayedRemaining == 0)
        #expect(limit("infinite", .other, .infinity).displayedRemaining == nil)
    }

    @Test
    func availableProvidersDeduplicateByFirstProviderID() {
        let firstClaude = providerUsage(.claude, limits: [limit("first", .fiveHour, 70)])
        let snapshot = UsageSnapshot(updatedAt: date, providers: [
            providerUsage(.codex, status: .signedOut, limits: [limit("ignored", .fiveHour, 90)]),
            firstClaude,
            providerUsage(.claude, limits: [limit("duplicate", .fiveHour, 80)]),
            providerUsage(.cursor, limits: [limit("unknown", .auto, nil)]),
            providerUsage(.codex, limits: [limit("weekly", .weekly, 60)])
        ])

        #expect(snapshot.availableProviders.map(\.id) == [.claude])
        #expect(snapshot.availableProviders.first?.mainLimit?.id == "first")
    }

    @Test
    func activityUsesOnlyDecreasedMatchingMainLimitsAndChoosesLargestDrop() {
        let previous = snapshot([
            providerUsage(.claude, limits: [limit("claude-main", .fiveHour, 70)]),
            providerUsage(.codex, limits: [limit("codex-main", .fiveHour, 80)])
        ])
        let claudeChanged = snapshot([
            providerUsage(.claude, limits: [limit("claude-main", .fiveHour, 60)]),
            providerUsage(.codex, limits: [limit("codex-main", .fiveHour, 80)])
        ])
        let resetOnly = snapshot([
            providerUsage(.claude, limits: [limit("claude-main", .fiveHour, 100)]),
            providerUsage(.codex, limits: [limit("codex-main", .fiveHour, 80)])
        ])
        let changedLimitID = snapshot([
            providerUsage(.claude, limits: [limit("new-main", .fiveHour, 60)]),
            providerUsage(.codex, limits: [limit("codex-main", .fiveHour, 80)])
        ])
        let bothChanged = snapshot([
            providerUsage(.claude, limits: [limit("claude-main", .fiveHour, 65)]),
            providerUsage(.codex, limits: [limit("codex-main", .fiveHour, 60)])
        ])

        #expect(ProviderActivity.latest(previous: previous, current: claudeChanged) == .claude)
        #expect(ProviderActivity.latest(previous: previous, current: resetOnly) == nil)
        #expect(ProviderActivity.latest(previous: previous, current: changedLimitID) == nil)
        #expect(ProviderActivity.latest(previous: previous, current: bothChanged) == .codex)
    }

    @Test
    func providerWidgetPreferencesDefaultRejectMalformedValuesAndReportChanges() throws {
        let suite = "UsageDataTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = UsagePreferences(defaults: defaults)

        #expect(preferences.providerWidgetMode == .automatic)
        #expect(preferences.lastActiveProvider == nil)
        #expect(preferences.setProviderWidgetMode(.codex))
        #expect(!preferences.setProviderWidgetMode(.codex))
        #expect(preferences.providerWidgetMode == .codex)
        #expect(preferences.setLastActiveProvider(.claude))
        #expect(!preferences.setLastActiveProvider(.claude))
        #expect(preferences.lastActiveProvider == .claude)

        defaults.set("broken", forKey: "providerWidgetMode")
        defaults.set(ProviderID.cursor.rawValue, forKey: "lastActiveProvider")
        #expect(preferences.providerWidgetMode == .automatic)
        #expect(preferences.lastActiveProvider == nil)
    }

    @Test
    func storeRoundTripsUnixDatesDetectsChangesAndSerializesOnlyAllowedKeys() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let snapshot = UsageSnapshot(updatedAt: date, providers: [
            ProviderUsage(
                id: .claude,
                plan: "Pro",
                status: .ready,
                limits: [limit("five", .fiveHour, 42, resetsAt: date.addingTimeInterval(300))],
                updatedAt: date,
                staleSince: date.addingTimeInterval(-60)
            )
        ])
        let store = UsageStore(directory: directory)

        #expect(try store.save(snapshot))
        #expect(try !store.save(snapshot))
        #expect(try store.load() == snapshot)

        let data = try Data(contentsOf: directory.appendingPathComponent("snapshot.json"))
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(object.keys) == ["updatedAt", "providers"])
        #expect(object["updatedAt"] as? Double == date.timeIntervalSince1970)

        let providers = try #require(object["providers"] as? [[String: Any]])
        let provider = try #require(providers.first)
        #expect(Set(provider.keys) == ["id", "plan", "status", "limits", "updatedAt", "staleSince"])
        let limits = try #require(provider["limits"] as? [[String: Any]])
        #expect(Set(try #require(limits.first).keys) == ["id", "name", "kind", "remaining", "resetsAt"])
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: directory.path)) == ["snapshot.json"])
    }

    @Test
    func visibilityPreservesDependencyMainImmunityMalformedFallbackAndProviderIsolation() throws {
        let suite = "UsageDataTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var preferences = UsagePreferences(defaults: defaults)
        let main = limit("main", .fiveHour, 50)
        let secondary = limit("secondary", .weekly, 40)
        let claude = providerUsage(.claude, limits: [main, secondary])
        let codex = providerUsage(.codex, limits: [main, secondary])

        preferences.setWidgetVisible(false, bucket: main, provider: claude)
        #expect(preferences.isWidgetVisible(main, provider: claude))

        preferences.setAppVisible(false, bucket: secondary, provider: claude)
        #expect(preferences.isAppVisible(secondary, provider: claude))

        preferences.setWidgetVisible(false, bucket: secondary, provider: claude)
        preferences.setAppVisible(false, bucket: secondary, provider: claude)
        #expect(!preferences.isWidgetVisible(secondary, provider: claude))
        #expect(!preferences.isAppVisible(secondary, provider: claude))
        #expect(preferences.isWidgetVisible(secondary, provider: codex))

        preferences.setWidgetVisible(true, bucket: secondary, provider: claude)
        #expect(preferences.isWidgetVisible(secondary, provider: claude))
        #expect(preferences.isAppVisible(secondary, provider: claude))

        defaults.set(["not": "an ID list"], forKey: "hiddenLimitIDs.claude")
        defaults.set(17, forKey: "appHiddenLimitIDs.claude")
        preferences = UsagePreferences(defaults: defaults)
        #expect(preferences.isWidgetVisible(secondary, provider: claude))
        #expect(preferences.isAppVisible(secondary, provider: claude))
    }

    private func limit(
        _ id: String,
        _ kind: LimitBucket.Kind,
        _ remaining: Double?,
        resetsAt: Date? = nil
    ) -> LimitBucket {
        LimitBucket(id: id, name: id, kind: kind, remaining: remaining, resetsAt: resetsAt)
    }

    private func providerUsage(
        _ id: ProviderID,
        status: ProviderUsage.Status = .ready,
        limits: [LimitBucket]
    ) -> ProviderUsage {
        ProviderUsage(
            id: id,
            plan: nil,
            status: status,
            limits: limits,
            updatedAt: date,
            staleSince: nil
        )
    }

    private func snapshot(_ providers: [ProviderUsage]) -> UsageSnapshot {
        UsageSnapshot(updatedAt: date, providers: providers)
    }
}
