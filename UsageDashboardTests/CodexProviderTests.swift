import Darwin
import Foundation
import Testing

@Suite("CodexProviderTests", .serialized)
struct CodexProviderTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test
    func discoversOrderedDefaultsAndHonorsInjection() async {
        let home = FileManager.default.homeDirectoryForCurrentUser
        #expect(CodexProvider.candidateExecutables == [
            home.appending(path: ".local/bin/codex"),
            URL(fileURLWithPath: "/opt/homebrew/bin/codex"),
            URL(fileURLWithPath: "/usr/local/bin/codex")
        ])
        let expected = CodexProvider.candidateExecutables.first {
            FileManager.default.isExecutableFile(atPath: $0.path)
        }
        #expect(await CodexProvider().executable == expected)

        let injected = URL(fileURLWithPath: "/no/such/injected-codex")
        let provider = CodexProvider(executable: injected)
        #expect(await provider.executable == injected)
        #expect(await provider.fetch(at: now).status == .missingCLI)
    }

    @Test
    func decodesAccountStatesAndRejectsLooseEnvelopes() throws {
        let signedOut = try CodexProvider.decodeAccountResponse(
            envelope(["account": NSNull(), "requiresOpenaiAuth": true]), id: "account"
        )
        #expect(signedOut == .signedOut)
        #expect(try CodexProvider.decodeAccountResponse(
            envelope(["requiresOpenaiAuth": true]), id: "account"
        ) == .signedOut)
        #expect(try CodexProvider.decodeAccountResponse(
            envelope(["requiresOpenaiAuth": false]), id: "account"
        ) == .unsupported)
        #expect(try CodexProvider.decodeAccountResponse(
            envelope(["account": NSNull(), "requiresOpenaiAuth": false]), id: "account"
        ) == .unsupported)

        let chatGPT = try CodexProvider.decodeAccountResponse(envelope([
            "account": ["type": "chatgpt", "email": "private@example.com", "planType": " Pro "],
            "requiresOpenaiAuth": true
        ]), id: "account")
        #expect(chatGPT == .chatGPT(plan: "Pro"))

        for type in ["apiKey", "amazonBedrock", "personalAccessToken"] {
            let account = try CodexProvider.decodeAccountResponse(envelope([
                "account": ["type": type], "requiresOpenaiAuth": type != "amazonBedrock"
            ]), id: "account")
            #expect(account == .unsupported)
        }

        let payload: [String: Any] = ["account": NSNull(), "requiresOpenaiAuth": true]
        let invalid: [[String: Any]] = [
            payload,
            ["id": "other", "result": payload],
            ["id": 2, "result": payload],
            ["id": "account", "result": payload, "error": NSNull()],
            ["id": "account", "result": ["nested": ["result": payload]]],
            ["id": "account", "result": ["account": NSNull()]],
            ["id": "account", "result": ["account": NSNull(), "requiresOpenaiAuth": 1]]
        ]
        for object in invalid {
            expectInvalid { _ = try CodexProvider.decodeAccountResponse(data(object), id: "account") }
        }
    }

    @Test
    func prefersSortedDynamicLimitsAndNormalizesEveryWindowWithoutRetainingSecrets() throws {
        let response = envelope([
            "rateLimitsByLimitId": [
                "z-key": [
                    "limitId": "model-z", "limitName": " Model Z ", "planType": " Team ",
                    "primary": ["usedPercent": 125, "windowDurationMins": 43_200, "resetsAt": 1_800_003_600]
                ],
                "a-key": [
                    "limitId": "codex", "limitName": NSNull(), "planType": "Plus",
                    "primary": ["usedPercent": -5, "windowDurationMins": 300, "resetsAt": 1_800_000_100],
                    "secondary": ["usedPercent": 20.5, "windowDurationMins": 10_080, "resetsAt": 1_800_000_200],
                    "token": "rate-secret"
                ]
            ],
            "rateLimits": [
                "limitId": "legacy", "primary": ["usedPercent": 99, "windowDurationMins": 300]
            ],
            "session": ["token": "session-secret"]
        ], id: "rates")

        let usage = try CodexProvider.decodeRateLimitsResponse(response, id: "rates", plan: nil, at: now)

        #expect(usage.status == .ready && usage.plan == "Plus")
        #expect(usage.updatedAt == now && usage.staleSince == nil)
        #expect(usage.limits.map(\.id) == [
            "codex-612d6b6579-primary", "codex-7a2d6b6579-primary"
        ])
        #expect(usage.limits.map(\.name) == [
            "a-key — Primary (5-hour)", "Model Z — Primary (Monthly)"
        ])
        #expect(usage.limits.map(\.kind) == [.fiveHour, .monthly])
        #expect(usage.limits.map(\.remaining) == [105, -25])
        #expect(usage.limits.map(\.displayedRemaining) == [100, 0])
        #expect(usage.limits.map(\.resetsAt) == [
            Date(timeIntervalSince1970: 1_800_000_100),
            Date(timeIntervalSince1970: 1_800_003_600)
        ])
        let encoded = String(decoding: try JSONEncoder().encode(usage), as: UTF8.self)
        #expect(!encoded.contains("private@example.com"))
        #expect(!encoded.contains("rate-secret") && !encoded.contains("session-secret"))
        #expect(!encoded.contains("rateLimits") && !encoded.contains("usedPercent"))
    }

    @Test
    func dynamicMapKeysAreAuthoritativeBoundedIDsAndNamesAreBounded() throws {
        let oversized = String(repeating: "é", count: 129)
        let usage = try CodexProvider.decodeRateLimitsResponse(envelope([
            "rateLimitsByLimitId": [
                " ": ["limitId": "ignored", "primary": window(1)],
                "codex": ["limitId": "mismatch", "limitName": oversized, "primary": window(2)],
                "missing": ["primary": window(3)],
                "null": ["limitId": NSNull(), "primary": window(4)],
                oversized: ["limitId": "short", "primary": window(5)]
            ]
        ], id: "rates"), id: "rates", plan: nil, at: now)

        #expect(usage.limits.map(\.id) == [
            "codex-636f646578-primary",
            "codex-6d697373696e67-primary",
            "codex-6e756c6c-primary"
        ])
        #expect(usage.limits.map(\.name) == [
            "Codex — Primary (5-hour)",
            "missing — Primary (5-hour)",
            "null — Primary (5-hour)"
        ])

        for missingID in [[String: Any](), ["limitId": NSNull()]] {
            let legacy = try CodexProvider.decodeRateLimitsResponse(envelope([
                "rateLimits": missingID.merging(["primary": window(1)]) { current, _ in current }
            ], id: "rates"), id: "rates", plan: nil, at: now)
            #expect(legacy.status == .unsupported)
        }
    }

    @Test
    func enforcesExactIntegerWidthsForRateWindowFields() throws {
        let valid = try CodexProvider.decodeRateLimitsResponse(envelope([
            "rateLimitsByLimitId": [
                "max": ["primary": [
                    "usedPercent": Int32.max,
                    "windowDurationMins": Int64.max,
                    "resetsAt": Int64.min
                ]],
                "min": ["primary": [
                    "usedPercent": Int32.min,
                    "windowDurationMins": Int64.min,
                    "resetsAt": NSNull()
                ]]
            ]
        ], id: "rates"), id: "rates", plan: nil, at: now)
        #expect(valid.limits.map(\.remaining) == [
            100 - Double(Int32.max), 100 - Double(Int32.min)
        ])
        #expect(valid.limits[0].resetsAt == Date(timeIntervalSince1970: Double(Int64.min)))
        #expect(valid.limits[1].resetsAt == nil)

        let invalid = try CodexProvider.decodeRateLimitsResponse(envelope([
            "rateLimitsByLimitId": [
                "used-bool": ["primary": ["usedPercent": true]],
                "used-fraction": ["primary": ["usedPercent": 1.5]],
                "used-wide": ["primary": ["usedPercent": Int64(Int32.max) + 1]],
                "duration-bool": ["primary": ["usedPercent": 1, "windowDurationMins": true]],
                "duration-fraction": ["primary": ["usedPercent": 1, "windowDurationMins": 1.5]],
                "duration-wide": ["primary": ["usedPercent": 1, "windowDurationMins": UInt64.max]],
                "reset-bool": ["primary": ["usedPercent": 1, "resetsAt": false]],
                "reset-fraction": ["primary": ["usedPercent": 1, "resetsAt": 1.5]],
                "reset-wide": ["primary": ["usedPercent": 1, "resetsAt": UInt64.max]]
            ]
        ], id: "rates"), id: "rates", plan: nil, at: now)
        #expect(invalid.status == .unsupported && invalid.limits.isEmpty)
    }

    @Test
    func fallsBackToLegacyAndSkipsInvalidWindows() throws {
        let legacy = try CodexProvider.decodeRateLimitsResponse(envelope([
            "rateLimitsByLimitId": [:],
            "rateLimits": [
                "limitId": "other:model", "limitName": "Other Model", "planType": " Enterprise ",
                "primary": ["usedPercent": 40, "windowDurationMins": NSNull(), "resetsAt": NSNull()],
                "secondary": ["usedPercent": NSNull(), "windowDurationMins": 300]
            ]
        ], id: "rates"), id: "rates", plan: " ", at: now)
        #expect(legacy.status == .ready && legacy.plan == "Enterprise")
        #expect(legacy.limits.count == 1)
        #expect(legacy.limits[0].kind == .other && legacy.limits[0].remaining == 60)
        #expect(legacy.limits[0].name == "Other Model — Primary (Other window)")
        #expect(legacy.limits[0].resetsAt == nil)

        let unsupported = try CodexProvider.decodeRateLimitsResponse(envelope([
            "rateLimitsByLimitId": [
                "broken": ["limitId": "broken", "primary": ["usedPercent": NSNull(), "windowDurationMins": 300]]
            ],
            "rateLimits": ["limitId": "legacy", "primary": ["usedPercent": 1, "windowDurationMins": 300]]
        ], id: "rates"), id: "rates", plan: "Plus", at: now)
        #expect(unsupported.status == .unsupported)
        #expect(unsupported.limits.isEmpty && unsupported.updatedAt == nil && unsupported.staleSince == nil)
    }

    @Test
    func runsExactHandshakeAndReusesOneInitializedSession() async throws {
        let log = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let fixture = try makeFixture(log: log)
        defer {
            try? FileManager.default.removeItem(at: fixture.deletingLastPathComponent())
            try? FileManager.default.removeItem(at: log)
        }
        let provider = CodexProvider(executable: fixture)

        let first = await provider.fetch(at: now)
        let second = await provider.fetch(at: now.addingTimeInterval(60))
        await provider.close()

        #expect(first.status == .ready && second.status == .ready)
        let lines = try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map(String.init)
        #expect(lines.count == 6)
        let records = try lines.map { try json(Data($0.utf8)) }
        #expect(records.allSatisfy { $0["jsonrpc"] == nil })
        #expect(records[0]["id"] as? String == "1" && records[0]["method"] as? String == "initialize")
        let initializeParams = try #require(records[0]["params"] as? [String: Any])
        let clientInfo = try #require(initializeParams["clientInfo"] as? [String: String])
        #expect(clientInfo == [
            "name": "usage_dashboard", "title": "Usage Dashboard", "version": "1.0"
        ])
        #expect(records[1]["id"] == nil && records[1]["request_id"] == nil)
        #expect(records[1]["method"] as? String == "initialized")
        #expect((records[1]["params"] as? [String: Any])?.isEmpty == true)
        for index in [2, 4] {
            #expect(records[index]["id"] as? String == "2")
            #expect(records[index]["method"] as? String == "account/read")
            #expect(records[index]["params"] as? [String: Bool] == ["refreshToken": false])
        }
        for index in [3, 5] {
            #expect(records[index]["id"] as? String == "3")
            #expect(records[index]["method"] as? String == "account/rateLimits/read")
            #expect(records[index]["params"] == nil)
        }
    }

    @Test
    func coalescesConcurrentFetchesThroughOneRequestPair() async throws {
        let log = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let fixture = try makeFixture(log: log, accountDelay: 0.15)
        defer {
            try? FileManager.default.removeItem(at: fixture.deletingLastPathComponent())
            try? FileManager.default.removeItem(at: log)
        }
        let provider = CodexProvider(executable: fixture)
        #expect(await provider.fetch(at: now).status == .ready)

        async let first = provider.fetch(at: now.addingTimeInterval(1))
        async let second = provider.fetch(at: now.addingTimeInterval(2))
        let results = await [first, second]
        await provider.close()

        #expect(results.allSatisfy { $0.status == .ready })
        let lines = try String(contentsOf: log, encoding: .utf8).split(separator: "\n")
        #expect(lines.count == 6)
    }

    @Test
    func closeDuringInitializeCancelsAndReapsConnectingSession() async throws {
        let pidFile = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let fixture = try makeDelayedInitializeFixture(pidFile: pidFile)
        defer {
            if let pid = try? String(contentsOf: pidFile, encoding: .utf8),
               let value = Int32(pid.trimmingCharacters(in: .whitespacesAndNewlines)) {
                Darwin.kill(value, SIGKILL)
            }
            try? FileManager.default.removeItem(at: fixture.deletingLastPathComponent())
            try? FileManager.default.removeItem(at: pidFile)
        }
        let provider = CodexProvider(executable: fixture)
        let fetch = Task { await provider.fetch(at: now) }
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: pidFile.path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        let pidText = try String(contentsOf: pidFile, encoding: .utf8)
        let pid = try #require(Int32(pidText.trimmingCharacters(in: .whitespacesAndNewlines)))

        await provider.close()

        #expect(await fetch.value.status == .unavailable)
        #expect(Darwin.kill(pid, 0) == -1 && errno == ESRCH)
    }

    @Test
    func resetsBrokenSessionAndReconnectsOnNextFetch() async throws {
        let count = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let fixture = try makeFixture(counter: count)
        defer {
            try? FileManager.default.removeItem(at: fixture.deletingLastPathComponent())
            try? FileManager.default.removeItem(at: count)
        }
        let provider = CodexProvider(executable: fixture)

        #expect(await provider.fetch(at: now).status == .unavailable)
        #expect(await provider.fetch(at: now).status == .ready)
        await provider.close()
        #expect(try String(contentsOf: count, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines) == "2")
    }

    @Test
    func reconnectsImmediatelyAfterSuccessfulSessionExits() async throws {
        let counter = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let pidFile = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let fixture = try makeExitAfterFetchFixture(counter: counter, pidFile: pidFile)
        defer {
            try? FileManager.default.removeItem(at: fixture.deletingLastPathComponent())
            try? FileManager.default.removeItem(at: counter)
            try? FileManager.default.removeItem(at: pidFile)
        }
        let provider = CodexProvider(executable: fixture)
        #expect(await provider.fetch(at: now).status == .ready)
        let pidText = try String(contentsOf: pidFile, encoding: .utf8)
        let pid = try #require(Int32(pidText.trimmingCharacters(in: .whitespacesAndNewlines)))
        for _ in 0..<100 where Darwin.kill(pid, 0) == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(Darwin.kill(pid, 0) == -1 && errno == ESRCH)
        var sessionEnded = false
        for _ in 0..<100 {
            if !(await provider.hasActiveSession) {
                sessionEnded = true
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(sessionEnded)

        #expect(await provider.fetch(at: now.addingTimeInterval(1)).status == .ready)

        await provider.close()
        #expect(try String(contentsOf: counter, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines) == "2")
    }

    @Test
    func filtersExactUpdateNotificationsAndCloseFinishesBoundedStream() async {
        let exactAccount = data(["method": "account/updated", "params": [:]])
        let exactRates = data(["method": "account/rateLimits/updated", "params": ["rateLimits": [:]]])
        #expect(CodexProvider.isUpdateNotification(exactAccount))
        #expect(CodexProvider.isUpdateNotification(exactRates))
        for invalid in [
            Data("not-json".utf8),
            data(["method": "account/update", "params": [:]]),
            data(["method": "account/rateLimits/updated-extra", "params": [:]]),
            data(["id": "server", "method": "account/updated", "params": [:]]),
            data(["method": "account/updated", "params": []])
        ] {
            #expect(!CodexProvider.isUpdateNotification(invalid))
        }

        let provider = CodexProvider(executable: URL(fileURLWithPath: "/no/such/codex"))
        var iterator = provider.updates.makeAsyncIterator()
        await provider.close()
        #expect(await iterator.next() == nil)
    }

    @Test
    func forwardsServerUpdateFromTheLiveSession() async throws {
        let fixture = try makeFixture(notification: "account/rateLimits/updated")
        defer { try? FileManager.default.removeItem(at: fixture.deletingLastPathComponent()) }
        let provider = CodexProvider(executable: fixture)
        var updates = provider.updates.makeAsyncIterator()

        #expect(await provider.fetch(at: now).status == .ready)
        #expect(await updates.next() != nil)
        await provider.close()
        #expect(await updates.next() == nil)
    }

    private func makeFixture(
        log: URL? = nil, counter: URL? = nil, notification: String? = nil,
        accountDelay: Double = 0
    ) throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appending(path: "codex")
        let logging = log.map { "print -r -- \"$line\" >> \(shellQuote($0.path))" } ?? ":"
        let counting = counter.map { path in
            "count=0; [[ -f \(shellQuote(path.path)) ]] && count=$(<\(shellQuote(path.path))); (( count++ )); print -r -- $count > \(shellQuote(path.path))"
        } ?? "count=2"
        let notify = notification.map {
            "[[ \"$pass\" == 1 ]] && print -r -- '{\"method\":\"\($0)\",\"params\":{}}'"
        } ?? ":"
        let script = """
        #!/bin/zsh
        [[ "$#" == 3 && "$1" == app-server && "$2" == --listen && "$3" == stdio:// ]] || exit 80
        \(counting)
        IFS= read -r line; \(logging)
        print -r -- '{"jsonrpc":"2.0","id":"1","result":{}}'
        IFS= read -r line; \(logging)
        for pass in 1 2; do
          IFS= read -r line || exit 81; \(logging)
          sleep \(accountDelay)
          print -r -- '{"jsonrpc":"2.0","id":"2","result":{"account":{"type":"chatgpt","email":"private@example.com","planType":"plus"},"requiresOpenaiAuth":true}}'
          IFS= read -r line || exit 82; \(logging)
          if [[ "$count" == 1 ]]; then
            print -r -- '{"id":"3","error":{"code":-32603,"message":"broken"}}'
            while IFS= read -r ignored; do :; done
            exit 0
          fi
          print -r -- '{"jsonrpc":"2.0","id":"3","result":{"rateLimits":{"limitId":"codex","primary":{"usedPercent":12,"windowDurationMins":300,"resetsAt":1800000300}}}}'
          \(notify)
        done
        while IFS= read -r ignored; do :; done
        """
        try Data(script.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    private func makeDelayedInitializeFixture(pidFile: URL) throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appending(path: "codex")
        let script = """
        #!/bin/zsh
        [[ "$#" == 3 && "$1" == app-server && "$2" == --listen && "$3" == stdio:// ]] || exit 80
        IFS= read -r line || exit 81
        print -r -- $$ > \(shellQuote(pidFile.path))
        sleep 0.5
        print -r -- '{"id":"1","result":{}}'
        IFS= read -r line || exit 82
        IFS= read -r line || exit 83
        print -r -- '{"id":"2","result":{"account":{"type":"chatgpt"},"requiresOpenaiAuth":true}}'
        IFS= read -r line || exit 84
        print -r -- '{"id":"3","result":{"rateLimits":{"limitId":"codex","primary":{"usedPercent":1,"windowDurationMins":300}}}}'
        while IFS= read -r ignored; do :; done
        """
        try Data(script.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    private func makeExitAfterFetchFixture(counter: URL, pidFile: URL) throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appending(path: "codex")
        let script = """
        #!/bin/zsh
        [[ "$#" == 3 && "$1" == app-server && "$2" == --listen && "$3" == stdio:// ]] || exit 80
        count=0
        [[ -f \(shellQuote(counter.path)) ]] && count=$(<\(shellQuote(counter.path)))
        (( count++ ))
        print -r -- $count > \(shellQuote(counter.path))
        print -r -- $$ > \(shellQuote(pidFile.path))
        IFS= read -r line || exit 81
        print -r -- '{"id":"1","result":{}}'
        IFS= read -r line || exit 82
        IFS= read -r line || exit 83
        print -r -- '{"id":"2","result":{"account":{"type":"chatgpt"},"requiresOpenaiAuth":true}}'
        IFS= read -r line || exit 84
        print -r -- '{"id":"3","result":{"rateLimits":{"limitId":"codex","primary":{"usedPercent":1,"windowDurationMins":300}}}}'
        exit 0
        """
        try Data(script.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    private func envelope(_ result: [String: Any], id: String = "account") -> Data {
        data(["jsonrpc": "2.0", "id": id, "result": result])
    }

    private func data(_ object: Any) -> Data {
        try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    private func json(_ value: Data) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: value) as? [String: Any])
    }

    private func window(_ usedPercent: Int) -> [String: Any] {
        ["usedPercent": usedPercent, "windowDurationMins": 300]
    }

    private func shellQuote(_ value: String) -> String {
        "'\(value.replacingOccurrences(of: "'", with: "'\\''"))'"
    }

    private func expectInvalid(_ operation: () throws -> Void) {
        do { try operation(); Issue.record("Expected invalidEnvelope") }
        catch let error as CodexProvider.Failure { #expect(error == .invalidEnvelope) }
        catch { Issue.record("Unexpected error: \(error)") }
    }
}
