import Foundation

actor CodexProvider {
    enum Failure: Error, Equatable, Sendable { case invalidEnvelope }
    enum AccountState: Equatable, Sendable {
        case signedOut
        case chatGPT(plan: String?)
        case unsupported
    }

    static let candidateExecutables = [
        FileManager.default.homeDirectoryForCurrentUser.appending(path: ".local/bin/codex"),
        URL(fileURLWithPath: "/opt/homebrew/bin/codex"),
        URL(fileURLWithPath: "/usr/local/bin/codex")
    ]
    nonisolated let updates: AsyncStream<Void>

    private struct InFlightFetch {
        let token: UUID
        let task: Task<ProviderUsage, Never>
    }

    private let injectedExecutable: URL?
    private var updateSink: AsyncStream<Void>.Continuation?
    private var process: ProviderProcess?
    private var connectingProcess: ProviderProcess?
    private var notificationTask: Task<Void, Never>?
    private var inFlightFetch: InFlightFetch?
    private var closeWaiters: [CheckedContinuation<Void, Never>] = []
    private var closed = false

    init(executable: URL? = nil) {
        injectedExecutable = executable
        var sink: AsyncStream<Void>.Continuation?
        updates = AsyncStream(bufferingPolicy: .bufferingNewest(1)) { sink = $0 }
        updateSink = sink
    }

    deinit {
        inFlightFetch?.task.cancel()
        notificationTask?.cancel()
        updateSink?.finish()
        if let process { Task { await process.close() } }
        if let connectingProcess { Task { await connectingProcess.close() } }
    }

    var executable: URL? {
        injectedExecutable ?? Self.candidateExecutables.first {
            FileManager.default.isExecutableFile(atPath: $0.path)
        }
    }

    var hasActiveSession: Bool { process != nil }

    func fetch(at now: Date = .now) async -> ProviderUsage {
        guard !closed else { return Self.result(.unavailable) }
        if let inFlightFetch { return await inFlightFetch.task.value }
        guard let executable, FileManager.default.isExecutableFile(atPath: executable.path) else {
            return Self.result(.missingCLI)
        }
        let token = UUID()
        let task = Task { [weak self] in
            guard let self else { return Self.result(.unavailable) }
            return await self.performFetch(executable: executable, at: now)
        }
        inFlightFetch = InFlightFetch(token: token, task: task)
        let result = await task.value
        if inFlightFetch?.token == token { inFlightFetch = nil }
        return result
    }

    private func performFetch(executable: URL, at now: Date) async -> ProviderUsage {
        do {
            let process = try await connection(executable: executable)
            let accountData = try await process.request(
                try Self.request(id: "2", method: "account/read", params: ["refreshToken": false]),
                id: "2"
            )
            switch try Self.decodeAccountResponse(accountData, id: "2") {
            case .signedOut:
                return Self.result(.signedOut)
            case .unsupported:
                return Self.result(.unsupported)
            case let .chatGPT(plan):
                let rates = try await process.request(
                    try Self.request(id: "3", method: "account/rateLimits/read"), id: "3"
                )
                return try Self.decodeRateLimitsResponse(rates, id: "3", plan: plan, at: now)
            }
        } catch {
            await resetSession()
            return Self.result(.unavailable)
        }
    }

    func close() async {
        if closed {
            guard updateSink != nil else { return }
            await withCheckedContinuation { closeWaiters.append($0) }
            return
        }
        closed = true
        let fetch = inFlightFetch
        fetch?.task.cancel()
        let active = process
        process = nil
        let connecting = connectingProcess
        connectingProcess = nil
        notificationTask?.cancel()
        notificationTask = nil
        await connecting?.close()
        await active?.close()
        _ = await fetch?.task.value
        if let fetch, inFlightFetch?.token == fetch.token { inFlightFetch = nil }
        updateSink?.finish()
        updateSink = nil
        let waiters = closeWaiters
        closeWaiters.removeAll(keepingCapacity: false)
        waiters.forEach { $0.resume() }
    }

    static func decodeAccountResponse(_ data: Data, id: String) throws -> AccountState {
        let result = try payload(in: data, id: id)
        guard let requiresOpenaiAuth = boolean(result["requiresOpenaiAuth"]) else {
            throw Failure.invalidEnvelope
        }
        guard let account = result["account"], !(account is NSNull) else {
            return requiresOpenaiAuth ? .signedOut : .unsupported
        }
        guard let account = account as? [String: Any], let type = account["type"] as? String else {
            throw Failure.invalidEnvelope
        }
        guard type == "chatgpt" else { return .unsupported }
        return .chatGPT(plan: nonempty(account["planType"] as? String))
    }

    static func decodeRateLimitsResponse(
        _ data: Data, id: String, plan: String?, at now: Date
    ) throws -> ProviderUsage {
        let result = try payload(in: data, id: id)
        let dynamic = result["rateLimitsByLimitId"] as? [String: Any]
        let records: [(mapKey: String?, record: [String: Any])]
        if let dynamic, !dynamic.isEmpty {
            records = dynamic.keys.sorted().compactMap { key in
                (dynamic[key] as? [String: Any]).map { (key, $0) }
            }
        } else if let legacy = result["rateLimits"] as? [String: Any] {
            records = [(nil, legacy)]
        } else {
            return Self.result(.unsupported, plan: nonempty(plan))
        }

        var selectedPlan = nonempty(plan)
        var limits: [LimitBucket] = []
        var identifiers = Set<String>()
        for entry in records {
            let record = entry.record
            let limitID = entry.mapKey.map { boundedNonempty($0) }
                ?? boundedNonempty(record["limitId"] as? String)
            guard let limitID else { continue }
            if selectedPlan == nil { selectedPlan = nonempty(record["planType"] as? String) }
            let limitName = boundedNonempty(record["limitName"] as? String)
                ?? (limitID.lowercased() == "codex" ? "Codex" : limitID)
            for (key, label) in [("primary", "Primary"), ("secondary", "Secondary")] {
                guard let window = record[key] as? [String: Any],
                      let used = integer(window["usedPercent"], as: Int32.self),
                      let duration = optionalInteger(window["windowDurationMins"], as: Int64.self),
                      let resetsAt = optionalInteger(window["resetsAt"], as: Int64.self)
                else { continue }
                let identifier = "codex-\(hex(limitID))-\(key)"
                guard identifiers.insert(identifier).inserted else { continue }
                let kind = kind(duration)
                limits.append(LimitBucket(
                    id: identifier,
                    name: "\(limitName) — \(label) (\(windowName(duration, kind: kind)))",
                    kind: kind,
                    remaining: 100 - Double(used),
                    resetsAt: resetsAt.map { Date(timeIntervalSince1970: Double($0)) }
                ))
            }
        }
        guard !limits.isEmpty else { return Self.result(.unsupported, plan: selectedPlan) }
        return ProviderUsage(
            id: .codex, plan: selectedPlan, status: .ready, limits: limits,
            updatedAt: now, staleSince: nil
        )
    }

    static func isUpdateNotification(_ data: Data) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["id"] == nil, object["request_id"] == nil,
              object["params"] is [String: Any], let method = object["method"] as? String
        else { return false }
        return method == "account/updated" || method == "account/rateLimits/updated"
    }

    private func connection(executable: URL) async throws -> ProviderProcess {
        if let process { return process }
        let candidate = ProviderProcess(
            executable: executable, arguments: ["app-server", "--listen", "stdio://"]
        )
        connectingProcess = candidate
        do {
            try await candidate.start()
            try requireCurrent(candidate)
            let initialized = try await candidate.request(
                try Self.request(id: "1", method: "initialize", params: [
                    "clientInfo": [
                        "name": "usage_dashboard", "title": "Usage Dashboard", "version": "1.0"
                    ]
                ]),
                id: "1"
            )
            try requireCurrent(candidate)
            _ = try Self.payload(in: initialized, id: "1")
            try await candidate.send(try Self.notification(method: "initialized", params: [:]))
            try requireCurrent(candidate)
        } catch {
            if connectingProcess === candidate { connectingProcess = nil }
            await candidate.close()
            throw error
        }
        connectingProcess = nil
        process = candidate
        let stream = candidate.notifications
        notificationTask = Task { [weak self] in
            for await data in stream {
                guard !Task.isCancelled else { break }
                await self?.receivedNotification(data)
            }
            await self?.notificationStreamEnded(for: candidate)
        }
        return candidate
    }

    private func requireCurrent(_ candidate: ProviderProcess) throws {
        guard !Task.isCancelled, !closed, connectingProcess === candidate else {
            throw CancellationError()
        }
    }

    private func receivedNotification(_ data: Data) {
        guard !closed, Self.isUpdateNotification(data) else { return }
        updateSink?.yield(())
    }

    private func notificationStreamEnded(for candidate: ProviderProcess) {
        guard process === candidate else { return }
        process = nil
        notificationTask = nil
    }

    private func resetSession() async {
        let active = process
        process = nil
        notificationTask?.cancel()
        notificationTask = nil
        await active?.close()
    }

    private static func request(
        id: String, method: String, params: [String: Any]? = nil
    ) throws -> Data {
        var object: [String: Any] = ["id": id, "method": method]
        if let params { object["params"] = params }
        return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    private static func notification(method: String, params: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "method": method, "params": params
        ], options: [.sortedKeys])
    }

    private static func payload(in data: Data, id: String) throws -> [String: Any] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              root["id"] as? String == id, root["error"] == nil,
              let result = root["result"] as? [String: Any]
        else { throw Failure.invalidEnvelope }
        return result
    }

    private static func result(
        _ status: ProviderUsage.Status, plan: String? = nil
    ) -> ProviderUsage {
        ProviderUsage(
            id: .codex, plan: plan, status: status, limits: [], updatedAt: nil, staleSince: nil
        )
    }

    private static func nonempty(_ value: String?) -> String? {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed?.isEmpty == false ? trimmed : nil
    }

    private static func boundedNonempty(_ value: String?) -> String? {
        guard let value = nonempty(value), value.utf8.count <= 256 else { return nil }
        return value
    }

    private static func boolean(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) == CFBooleanGetTypeID()
        else { return nil }
        return number.boolValue
    }

    private static func integer(_ value: Any?, as type: Int32.Type) -> Int32? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID()
        else { return nil }
        return Int32(exactly: number)
    }

    private static func integer(_ value: Any?, as type: Int64.Type) -> Int64? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID()
        else { return nil }
        return Int64(exactly: number)
    }

    private static func optionalInteger(_ value: Any?, as type: Int64.Type) -> Int64?? {
        guard let value, !(value is NSNull) else { return .some(nil) }
        guard let integer = integer(value, as: type) else { return nil }
        return .some(integer)
    }

    private static func kind(_ duration: Int64?) -> LimitBucket.Kind {
        guard let duration else { return .other }
        switch duration {
        case 300: return .fiveHour
        case 10_080: return .weekly
        case 40_320...44_640: return .monthly
        default: return .other
        }
    }

    private static func windowName(_ duration: Int64?, kind: LimitBucket.Kind) -> String {
        switch kind {
        case .fiveHour: "5-hour"
        case .weekly: "Weekly"
        case .monthly: "Monthly"
        default: duration.map { "\($0)-minute" } ?? "Other window"
        }
    }

    private static func hex(_ value: String) -> String {
        value.utf8.map { String(format: "%02x", $0) }.joined()
    }
}
