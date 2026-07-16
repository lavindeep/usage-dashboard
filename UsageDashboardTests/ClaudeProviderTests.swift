import Darwin
import Foundation
import Testing

@Suite("ClaudeProviderTests", .serialized)
struct ClaudeProviderTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test
    func discoversOnlyOrderedDefaultPathsAndHonorsInjectedExecutable() async throws {
        let home = FileManager.default.homeDirectoryForCurrentUser
        #expect(ClaudeProvider.candidateExecutables == [
            home.appending(path: ".local/bin/claude"),
            URL(fileURLWithPath: "/opt/homebrew/bin/claude"),
            URL(fileURLWithPath: "/usr/local/bin/claude")
        ])
        let expected = ClaudeProvider.candidateExecutables.first {
            FileManager.default.isExecutableFile(atPath: $0.path)
        }
        #expect(ClaudeProvider().executable == expected)

        let injected = URL(fileURLWithPath: "/no/such/injected-claude")
        #expect(ClaudeProvider(executable: injected).executable == injected)
        #expect(await ClaudeProvider(executable: injected).fetch(at: now).status == .missingCLI)
    }

    @Test
    func classifiesAuthExitAndStrictExitZeroPayloads() async throws {
        let cases: [(Int32, String, ProviderUsage.Status)] = [
            (1, #"{"loggedIn":true,"subscriptionType":"Pro"}"#, .signedOut),
            (7, #"{"loggedIn":true,"subscriptionType":"Pro"}"#, .unavailable),
            (0, "not-json", .unavailable),
            (0, #"{"loggedIn":false,"subscriptionType":"Pro"}"#, .unavailable),
            (0, #"{"loggedIn":true}"#, .unavailable),
            (0, #"{"loggedIn":true,"subscriptionType":"  "}"#, .unavailable)
        ]
        for (exit, json, status) in cases {
            let fixture = try makeFixture(authJSON: json, authExit: exit)
            defer { try? FileManager.default.removeItem(at: fixture.deletingLastPathComponent()) }
            #expect(await ClaudeProvider(executable: fixture).fetch(at: now).status == status)
        }
    }

    @Test
    func runsExactFlowSanitizesEnvironmentAndClosesSession() async throws {
        let marker = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let fixture = try makeFixture(marker: marker, enforceFlow: true)
        let previous = getenv("CLAUDE_CODE_ENTRYPOINT").map { String(cString: $0) }
        setenv("CLAUDE_CODE_ENTRYPOINT", "must-be-removed", 1)
        defer {
            if let previous { setenv("CLAUDE_CODE_ENTRYPOINT", previous, 1) } else { unsetenv("CLAUDE_CODE_ENTRYPOINT") }
            try? FileManager.default.removeItem(at: fixture.deletingLastPathComponent())
            try? FileManager.default.removeItem(at: marker)
        }

        let usage = await ClaudeProvider(executable: fixture).fetch(at: now)

        #expect(usage.status == .ready && usage.plan == "Max")
        #expect(usage.limits.map(\.id) == ["five-hour"])
        #expect(usage.limits.first?.remaining == 88)
        #expect(FileManager.default.fileExists(atPath: marker.path))
    }

    @Test
    func normalizesDynamicLimitsWithGlobalCollisionAllocationAndPrivacy() throws {
        let data = try envelope([
            "subscription_type": " Max ",
            "rate_limits_available": true,
            "rate_limits": [
                "five_hour": ["utilization": 22, "resets_at": "2026-07-15T20:00:00Z"],
                "seven_day": ["utilization": NSNull(), "resets_at": "2026-07-20T20:00:00.125Z"],
                "model_scoped": [
                    ["model": "shared", "display_name": "Server", "utilization": 15],
                    ["display_name": "Shared", "utilization": 25],
                    ["model_id": "shared-2", "display_name": "Real suffix", "utilization": 35],
                    ["id": "five-hour", "display_name": "Fixed collision", "utilization": 45],
                    ["display_name": "  ", "utilization": 55]
                ],
                "extra_usage": ["is_enabled": true, "utilization": 20, "resets_at": NSNull()]
            ],
            "session": ["token": "session-secret"],
            "behaviors": ["private": "behavior-secret"]
        ])

        let usage = try ClaudeProvider.decodeUsageResponse(data, requestID: "usage", at: now)

        #expect(usage.status == .ready && usage.plan == "Max")
        #expect(usage.updatedAt == now && usage.staleSince == nil)
        #expect(usage.limits.map(\.id) == [
            "five-hour", "seven-day", "shared", "shared-2", "shared-2-2", "five-hour-2", "extra-usage"
        ])
        #expect(usage.limits.map(\.remaining) == [78, nil, 85, 75, 65, 55, 80])
        #expect(usage.limits[0].resetsAt == isoDate("2026-07-15T20:00:00Z"))
        #expect(usage.limits[1].resetsAt == isoDate("2026-07-20T20:00:00.125Z"))
        let encoded = String(decoding: try JSONEncoder().encode(usage), as: UTF8.self)
        #expect(!encoded.contains("session-secret") && !encoded.contains("behavior-secret"))
        #expect(!encoded.contains("request_id") && !encoded.contains("private@example.com"))
    }

    @Test
    func rejectsNonSuccessEnvelopesAndTreatsEmptyUsageAsUnsupported() throws {
        let validPayload: [String: Any] = [
            "subscription_type": "Pro", "rate_limits_available": true,
            "rate_limits": ["five_hour": ["utilization": 1]]
        ]
        let invalid: [[String: Any]] = [
            validPayload,
            ["type": "result", "response": ["subtype": "success", "request_id": "usage", "response": validPayload]],
            ["type": "control_response", "response": ["subtype": "error", "request_id": "usage", "response": validPayload]],
            ["type": "control_response", "response": ["subtype": "success", "request_id": "other", "response": validPayload]]
        ]
        for object in invalid {
            expect(.invalidEnvelope) {
                _ = try ClaudeProvider.decodeUsageResponse(
                    JSONSerialization.data(withJSONObject: object), requestID: "usage", at: now
                )
            }
        }

        let variants: [[String: Any]] = [
            ["rate_limits_available": true, "rate_limits": ["five_hour": [:]]],
            ["subscription_type": " ", "rate_limits_available": true, "rate_limits": ["five_hour": [:]]],
            ["subscription_type": "Pro", "rate_limits_available": false, "rate_limits": ["five_hour": [:]]],
            ["subscription_type": "Pro", "rate_limits_available": NSNull(), "rate_limits": ["five_hour": [:]]],
            ["subscription_type": "Pro", "rate_limits": ["five_hour": [:]]],
            ["subscription_type": "Pro", "rate_limits_available": true, "rate_limits": NSNull()],
            ["subscription_type": "Pro", "rate_limits_available": true, "rate_limits": [:]],
            ["subscription_type": "Pro", "rate_limits_available": true,
             "rate_limits": ["model_scoped": [["display_name": " "]]]]
        ]
        for payload in variants {
            let usage = try ClaudeProvider.decodeUsageResponse(try envelope(payload), requestID: "usage", at: now)
            #expect(usage.status == .unsupported && usage.limits.isEmpty && usage.updatedAt == nil)
        }

        let disabled = try ClaudeProvider.decodeUsageResponse(try envelope([
            "subscription_type": "Pro", "rate_limits_available": true,
            "rate_limits": ["five_hour": ["utilization": NSNull(), "resets_at": NSNull()],
                            "extra_usage": ["is_enabled": false, "utilization": 10]]
        ]), requestID: "usage", at: now)
        #expect(disabled.status == .ready && disabled.limits.map(\.id) == ["five-hour"])
    }

    private func makeFixture(
        authJSON: String = #"{"loggedIn":true,"subscriptionType":"Max","email":"private@example.com"}"#,
        authExit: Int32 = 0,
        marker: URL? = nil,
        enforceFlow: Bool = false
    ) throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appending(path: "claude")
        let markerCommand = marker.map { "trap 'print closed > \($0.path)' TERM" } ?? ":"
        let flow = enforceFlow ? """
        [[ "$#" == 3 && "$1" == auth && "$2" == status && "$3" == --json ]] || exit 80
        [[ -z "$CLAUDE_CODE_ENTRYPOINT" ]] || exit 81
        """ : ""
        let sessionChecks = enforceFlow ? """
        [[ "$#" == 11 && "$1" == --output-format && "$2" == stream-json && "$3" == --verbose ]] || exit 82
        [[ "$4" == --input-format && "$5" == stream-json && "$6" == --tools && -z "$7" ]] || exit 83
        [[ "$8" == --setting-sources= && "$9" == --permission-mode && "${10}" == plan ]] || exit 84
        [[ "${11}" == --no-session-persistence && -z "$CLAUDE_CODE_ENTRYPOINT" ]] || exit 85
        """ : ""
        let script = """
        #!/bin/zsh
        if [[ "$1" == auth ]]; then
        \(flow)
        print -r -- '\(authJSON)'
        exit \(authExit)
        fi
        \(sessionChecks)
        IFS= read -r initialize
        [[ "$initialize" == *'"request_id":"00000000-0000-0000-0000-000000000001"'* ]] || exit 86
        [[ "$initialize" == *'"subtype":"initialize"'* && "$initialize" != *'"id"'* ]] || exit 87
        print -r -- '{"type":"control_response","response":{"subtype":"success","request_id":"00000000-0000-0000-0000-000000000001","response":{}}}'
        IFS= read -r usage
        [[ "$usage" == *'"request_id":"00000000-0000-0000-0000-000000000002"'* ]] || exit 88
        [[ "$usage" == *'"subtype":"get_usage"'* && "$usage" != *'"id"'* ]] || exit 89
        \(markerCommand)
        print -r -- '{"type":"control_response","response":{"subtype":"success","request_id":"00000000-0000-0000-0000-000000000002","response":{"subscription_type":"Max","rate_limits_available":true,"rate_limits":{"five_hour":{"utilization":12,"resets_at":null}}}}}'
        while IFS= read -r ignored; do :; done
        """
        try Data(script.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    private func envelope(_ payload: [String: Any], id: String = "usage") throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "type": "control_response",
            "response": ["subtype": "success", "request_id": id, "response": payload]
        ])
    }

    private func isoDate(_ value: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: value) ?? ISO8601DateFormatter().date(from: value)
    }

    private func expect(_ failure: ClaudeProvider.Failure, operation: () throws -> Void) {
        do { try operation(); Issue.record("Expected \(failure)") }
        catch let error as ClaudeProvider.Failure { #expect(error == failure) }
        catch { Issue.record("Unexpected error: \(error)") }
    }
}
