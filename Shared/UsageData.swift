import Foundation

private let appGroupID = "MB8HR3YU7C.UsageDashboard"

enum WidgetKind {
    static let provider = "ProviderUsage.v3"
    static let all = "AllUsage.v2"
}

enum ProviderID: String, Codable, CaseIterable, Identifiable, Sendable {
    case claude, codex, cursor

    var id: Self { self }

    var displayName: String {
        switch self {
        case .claude: "Claude"
        case .codex: "Codex"
        case .cursor: "Cursor"
        }
    }

    var defaultColorHex: String {
        switch self {
        case .claude: "#E7834A"
        case .codex: "#4F7FF5"
        case .cursor: "#9A9EA6"
        }
    }
}

enum ProviderWidgetMode: String, CaseIterable, Identifiable, Sendable {
    case automatic, claude, codex

    var id: Self { self }

    var providerID: ProviderID? {
        switch self {
        case .automatic: nil
        case .claude: .claude
        case .codex: .codex
        }
    }

    var title: String {
        providerID?.displayName ?? "Automatic"
    }
}

struct LimitBucket: Codable, Equatable, Identifiable, Sendable {
    enum Kind: String, Codable, Sendable {
        case fiveHour, weekly, monthly, auto, model, extraUsage, other
    }

    let id: String
    let name: String
    let kind: Kind
    let remaining: Double?
    let resetsAt: Date?

    init(id: String, name: String, kind: Kind, remaining: Double?, resetsAt: Date?) {
        self.id = id
        self.name = name
        self.kind = kind
        self.remaining = remaining?.isFinite == true ? remaining : nil
        self.resetsAt = resetsAt
    }

    var displayedRemaining: Double? {
        remaining.map { min(100, max(0, $0)) }
    }
}

struct ProviderUsage: Codable, Equatable, Identifiable, Sendable {
    enum Status: String, Codable, Sendable {
        case ready, missingCLI, signedOut, unavailable, unsupported
    }

    let id: ProviderID
    let plan: String?
    let status: Status
    let limits: [LimitBucket]
    let updatedAt: Date?
    let staleSince: Date?

    var mainLimit: LimitBucket? {
        let usable = limits.filter { $0.remaining != nil }
        let priority: [LimitBucket.Kind] = id == .cursor
            ? [.auto, .fiveHour, .weekly, .monthly]
            : [.fiveHour, .weekly, .monthly]
        return priority.lazy.compactMap { kind in usable.first { $0.kind == kind } }.first
            ?? usable.first
    }
}

struct UsageSnapshot: Codable, Equatable, Sendable {
    let updatedAt: Date
    let providers: [ProviderUsage]

    var availableProviders: [ProviderUsage] {
        var seen = Set<ProviderID>()
        return providers.filter { seen.insert($0.id).inserted }
            .filter { $0.status == .ready && $0.mainLimit != nil }
    }
}

enum ProviderActivity {
    static func latest(previous: UsageSnapshot, current: UsageSnapshot) -> ProviderID? {
        let prior = Dictionary(uniqueKeysWithValues: previous.availableProviders.map { ($0.id, $0) })
        return current.availableProviders.compactMap { provider -> (id: ProviderID, drop: Double)? in
            guard provider.id == .claude || provider.id == .codex,
                  let old = prior[provider.id],
                  let before = old.mainLimit,
                  let after = provider.mainLimit,
                  before.id == after.id,
                  let oldRemaining = before.displayedRemaining,
                  let newRemaining = after.displayedRemaining,
                  newRemaining < oldRemaining
            else { return nil }
            return (provider.id, oldRemaining - newRemaining)
        }
        .max { $0.drop < $1.drop }?.id
    }
}

enum WidgetProviderLayout: Equatable, Sendable {
    case skeleton
    case single(ProviderID)
    case multiple([ProviderID])
}

enum WidgetPresentation {
    static func suggestionIDs(in snapshot: UsageSnapshot?) -> [ProviderID] {
        snapshot?.availableProviders.map(\.id) ?? []
    }

    static func configuredProvider(_ id: ProviderID?, in snapshot: UsageSnapshot?) -> ProviderUsage? {
        guard let id else { return nil }
        return snapshot?.availableProviders.first { $0.id == id }
    }

    static func provider(
        mode: ProviderWidgetMode,
        lastActive: ProviderID?,
        in snapshot: UsageSnapshot?
    ) -> ProviderUsage? {
        let available = snapshot?.availableProviders.filter { $0.id == .claude || $0.id == .codex } ?? []
        guard available.count > 1 else { return available.first }
        if let pinned = mode.providerID,
           let provider = available.first(where: { $0.id == pinned }) {
            return provider
        }
        if let lastActive,
           let provider = available.first(where: { $0.id == lastActive }) {
            return provider
        }
        return available.first
    }

    static func layout(in snapshot: UsageSnapshot?) -> WidgetProviderLayout {
        let ids = suggestionIDs(in: snapshot)
        switch ids.count {
        case 0: return .skeleton
        case 1: return .single(ids[0])
        default: return .multiple(ids)
        }
    }
}

struct WidgetTimelinePlan: Equatable, Sendable {
    let boundaryDate: Date?
    let refreshDate: Date
}

enum WidgetTimeline {
    static func plan(startingAt date: Date, resetDates: [Date]) -> WidgetTimelinePlan {
        let regularRefresh = date.addingTimeInterval(15 * 60)
        guard let reset = resetDates.filter({ $0 > date }).min(), reset < regularRefresh else {
            return WidgetTimelinePlan(boundaryDate: nil, refreshDate: regularRefresh)
        }
        return WidgetTimelinePlan(
            boundaryDate: reset,
            refreshDate: min(regularRefresh, reset.addingTimeInterval(30))
        )
    }
}

struct UsageStore: Sendable {
    private let fileURL: URL

    init(directory: URL) {
        fileURL = directory.appendingPathComponent("snapshot.json", isDirectory: false)
    }

    static var live: UsageStore? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID)
            .map(UsageStore.init(directory:))
    }

    func load() throws -> UsageSnapshot? {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
        return try Self.decoder.decode(UsageSnapshot.self, from: Data(contentsOf: fileURL))
    }

    @discardableResult
    func save(_ snapshot: UsageSnapshot) throws -> Bool {
        let data = try Self.encoder.encode(snapshot)
        if (try? Data(contentsOf: fileURL)) == data { return false }
        try data.write(to: fileURL, options: .atomic)
        return true
    }

    private static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = .sortedKeys
        return encoder
    }

    private static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }
}

struct UsagePreferences {
    private let defaults: UserDefaults

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    static var live: UsagePreferences? {
        UserDefaults(suiteName: appGroupID).map(UsagePreferences.init(defaults:))
    }

    var providerWidgetMode: ProviderWidgetMode {
        ProviderWidgetMode(rawValue: defaults.string(forKey: "providerWidgetMode") ?? "") ?? .automatic
    }

    @discardableResult
    func setProviderWidgetMode(_ mode: ProviderWidgetMode) -> Bool {
        guard providerWidgetMode != mode else { return false }
        defaults.set(mode.rawValue, forKey: "providerWidgetMode")
        return true
    }

    var lastActiveProvider: ProviderID? {
        guard let value = defaults.string(forKey: "lastActiveProvider"),
              let provider = ProviderID(rawValue: value),
              provider == .claude || provider == .codex
        else { return nil }
        return provider
    }

    @discardableResult
    func setLastActiveProvider(_ provider: ProviderID?) -> Bool {
        let provider = provider.flatMap { $0 == .claude || $0 == .codex ? $0 : nil }
        guard lastActiveProvider != provider else { return false }
        if let provider {
            defaults.set(provider.rawValue, forKey: "lastActiveProvider")
        } else {
            defaults.removeObject(forKey: "lastActiveProvider")
        }
        return true
    }

    func colorHex(for provider: ProviderID) -> String {
        guard let value = defaults.string(forKey: "color.\(provider.rawValue)"),
              value.count == 7,
              value.first == "#",
              value.dropFirst().allSatisfy(\.isHexDigit)
        else { return provider.defaultColorHex }
        return value.uppercased()
    }

    func setColorHex(_ value: String?, for provider: ProviderID) {
        defaults.set(value, forKey: "color.\(provider.rawValue)")
    }

    func isWidgetVisible(_ bucket: LimitBucket, provider: ProviderUsage) -> Bool {
        isMain(bucket, provider: provider)
            || !hiddenIDs(prefix: "hiddenLimitIDs", provider: provider.id).contains(bucket.id)
    }

    func isAppVisible(_ bucket: LimitBucket, provider: ProviderUsage) -> Bool {
        isMain(bucket, provider: provider)
            || isWidgetVisible(bucket, provider: provider)
            || !hiddenIDs(prefix: "appHiddenLimitIDs", provider: provider.id).contains(bucket.id)
    }

    func setWidgetVisible(_ visible: Bool, bucket: LimitBucket, provider: ProviderUsage) {
        guard !isMain(bucket, provider: provider) else { return }
        updateHiddenIDs(prefix: "hiddenLimitIDs", provider: provider.id, bucketID: bucket.id, hidden: !visible)
        if visible {
            updateHiddenIDs(prefix: "appHiddenLimitIDs", provider: provider.id, bucketID: bucket.id, hidden: false)
        }
    }

    func setAppVisible(_ visible: Bool, bucket: LimitBucket, provider: ProviderUsage) {
        guard !isMain(bucket, provider: provider) else { return }
        let canHide = hiddenIDs(prefix: "hiddenLimitIDs", provider: provider.id).contains(bucket.id)
        updateHiddenIDs(
            prefix: "appHiddenLimitIDs",
            provider: provider.id,
            bucketID: bucket.id,
            hidden: !visible && canHide
        )
    }

    private func isMain(_ bucket: LimitBucket, provider: ProviderUsage) -> Bool {
        provider.mainLimit?.id == bucket.id
    }

    private func hiddenIDs(prefix: String, provider: ProviderID) -> Set<String> {
        guard let values = defaults.object(forKey: "\(prefix).\(provider.rawValue)") as? [String]
        else { return [] }
        return Set(values)
    }

    private func updateHiddenIDs(prefix: String, provider: ProviderID, bucketID: String, hidden: Bool) {
        let key = "\(prefix).\(provider.rawValue)"
        var values = hiddenIDs(prefix: prefix, provider: provider)
        if hidden {
            values.insert(bucketID)
        } else {
            values.remove(bucketID)
        }
        defaults.set(values.sorted(), forKey: key)
    }
}
