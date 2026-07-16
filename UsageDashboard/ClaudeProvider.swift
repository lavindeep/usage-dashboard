import Foundation

struct ClaudeProvider: Sendable {
    enum Failure: Error, Equatable, Sendable { case invalidEnvelope }

    static let candidateExecutables = [
        FileManager.default.homeDirectoryForCurrentUser.appending(path: ".local/bin/claude"),
        URL(fileURLWithPath: "/opt/homebrew/bin/claude"),
        URL(fileURLWithPath: "/usr/local/bin/claude")
    ]
    private static let initializeID = "00000000-0000-0000-0000-000000000001"
    private static let usageID = "00000000-0000-0000-0000-000000000002"
    private static let arguments = [
        "--output-format", "stream-json", "--verbose", "--input-format", "stream-json",
        "--tools", "", "--setting-sources=", "--permission-mode", "plan", "--no-session-persistence"
    ]
    private let injectedExecutable: URL?

    init(executable: URL? = nil) { injectedExecutable = executable }

    var executable: URL? {
        injectedExecutable ?? Self.candidateExecutables.first {
            FileManager.default.isExecutableFile(atPath: $0.path)
        }
    }

    func fetch(at now: Date = .now) async -> ProviderUsage {
        guard let executable,
              FileManager.default.isExecutableFile(atPath: executable.path)
        else { return Self.result(.missingCLI) }
        do {
            let output = try await ProviderProcess.oneShot(
                executable: executable,
                arguments: ["auth", "status", "--json"],
                removingEnvironment: ["CLAUDE_CODE_ENTRYPOINT"]
            )
            let auth = try JSONDecoder().decode(Auth.self, from: output)
            guard auth.loggedIn, Self.nonempty(auth.subscriptionType) != nil else {
                return Self.result(.unavailable)
            }
        } catch ProviderProcess.Failure.exited(1) {
            return Self.result(.signedOut)
        } catch {
            return Self.result(.unavailable)
        }

        let process = ProviderProcess(
            executable: executable,
            arguments: Self.arguments,
            removingEnvironment: ["CLAUDE_CODE_ENTRYPOINT"],
            defaultTimeout: .seconds(15)
        )
        do {
            try await process.start()
            let initialized = try await process.request(
                Self.request(Self.initializeID, subtype: "initialize"), id: Self.initializeID
            )
            _ = try Self.payload(in: initialized, requestID: Self.initializeID)
            let response = try await process.request(
                Self.request(Self.usageID, subtype: "get_usage"), id: Self.usageID
            )
            let usage = try Self.decodeUsageResponse(response, requestID: Self.usageID, at: now)
            await process.close()
            return usage
        } catch {
            await process.close()
            return Self.result(.unavailable)
        }
    }

    static func decodeUsageResponse(_ data: Data, requestID: String, at now: Date) throws -> ProviderUsage {
        let object = try payload(in: data, requestID: requestID)
        guard JSONSerialization.isValidJSONObject(object),
              let payload = try? JSONDecoder().decode(
                UsagePayload.self, from: JSONSerialization.data(withJSONObject: object)
              )
        else { throw Failure.invalidEnvelope }
        let plan = nonempty(payload.subscriptionType)
        guard let plan, payload.rateLimitsAvailable == true, let rates = payload.rateLimits else {
            return result(.unsupported, plan: plan)
        }

        var limits: [LimitBucket] = []
        if let window = rates.fiveHour { limits.append(bucket("five-hour", "5-hour", .fiveHour, window)) }
        if let window = rates.sevenDay { limits.append(bucket("seven-day", "7-day", .weekly, window)) }
        var used = Set(limits.map(\.id))
        if rates.extraUsage?.isEnabled == true { used.insert("extra-usage") }
        for model in rates.modelScoped ?? [] {
            guard let name = nonempty(model.displayName) else { continue }
            let base = slug(nonempty(model.id) ?? nonempty(model.model) ?? nonempty(model.modelID) ?? name)
            var id = base
            var suffix = 2
            while !used.insert(id).inserted { id = "\(base)-\(suffix)"; suffix += 1 }
            limits.append(bucket(id, name, .model, model.window))
        }
        if let extra = rates.extraUsage, extra.isEnabled == true {
            limits.append(bucket("extra-usage", "Extra usage", .extraUsage, extra.window))
        }
        guard !limits.isEmpty else { return result(.unsupported, plan: plan) }
        return ProviderUsage(
            id: .claude, plan: plan, status: .ready, limits: limits,
            updatedAt: now, staleSince: nil
        )
    }

    private static func request(_ id: String, subtype: String) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "request_id": id, "type": "control_request", "request": ["subtype": subtype]
        ])
    }

    private static func payload(in data: Data, requestID: String) throws -> [String: Any] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              root["type"] as? String == "control_response",
              let response = root["response"] as? [String: Any],
              response["subtype"] as? String == "success",
              response["request_id"] as? String == requestID,
              let payload = response["response"] as? [String: Any]
        else { throw Failure.invalidEnvelope }
        return payload
    }

    private static func result(_ status: ProviderUsage.Status, plan: String? = nil) -> ProviderUsage {
        ProviderUsage(id: .claude, plan: plan, status: status, limits: [], updatedAt: nil, staleSince: nil)
    }

    private static func bucket(_ id: String, _ name: String, _ kind: LimitBucket.Kind, _ window: Window) -> LimitBucket {
        LimitBucket(
            id: id, name: name, kind: kind,
            remaining: window.utilization.map { 100 - $0 },
            resetsAt: window.resetsAt.flatMap(date)
        )
    }

    private static func date(_ value: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: value) ?? ISO8601DateFormatter().date(from: value)
    }

    private static func nonempty(_ value: String?) -> String? {
        let value = value?.trimmingCharacters(in: .whitespacesAndNewlines)
        return value?.isEmpty == false ? value : nil
    }

    private static func slug(_ value: String) -> String {
        let parts = value.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted)
        let value = parts.filter { !$0.isEmpty }.joined(separator: "-")
        return value.isEmpty ? "model" : value
    }

    private struct Auth: Decodable { let loggedIn: Bool; let subscriptionType: String? }
    private struct UsagePayload: Decodable {
        let subscriptionType: String?; let rateLimitsAvailable: Bool?; let rateLimits: RateLimits?
        enum CodingKeys: String, CodingKey {
            case subscriptionType = "subscription_type", rateLimitsAvailable = "rate_limits_available"
            case rateLimits = "rate_limits"
        }
    }
    private struct RateLimits: Decodable {
        let fiveHour: Window?; let sevenDay: Window?; let modelScoped: [Model]?; let extraUsage: Extra?
        enum CodingKeys: String, CodingKey {
            case fiveHour = "five_hour", sevenDay = "seven_day", modelScoped = "model_scoped"
            case extraUsage = "extra_usage"
        }
    }
    private struct Window: Decodable {
        let utilization: Double?; let resetsAt: String?
        enum CodingKeys: String, CodingKey { case utilization, resetsAt = "resets_at" }
    }
    private struct Model: Decodable {
        let id: String?; let model: String?; let modelID: String?; let displayName: String?
        let utilization: Double?; let resetsAt: String?
        var window: Window { Window(utilization: utilization, resetsAt: resetsAt) }
        enum CodingKeys: String, CodingKey {
            case id, model, modelID = "model_id", displayName = "display_name", utilization
            case resetsAt = "resets_at"
        }
    }
    private struct Extra: Decodable {
        let isEnabled: Bool?; let utilization: Double?; let resetsAt: String?
        var window: Window { Window(utilization: utilization, resetsAt: resetsAt) }
        enum CodingKeys: String, CodingKey {
            case isEnabled = "is_enabled", utilization, resetsAt = "resets_at"
        }
    }
}
