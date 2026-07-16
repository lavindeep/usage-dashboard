import Darwin
import Foundation
import Testing

@Suite("ProviderTests", .serialized)
struct ProviderTests {
    @Test
    func validatesAndSerializesAwaitedNotificationsAlongsideRequests() async throws {
        let process = ProviderProcess(
            executable: URL(fileURLWithPath: "/usr/bin/perl"),
            arguments: ["-e", "$|=1; $a=<>; $b=<>; print $b,$a"]
        )
        var notifications = process.notifications.makeAsyncIterator()
        try await process.start()
        await expect(.invalidRequest) {
            try await process.send(try JSONSerialization.data(withJSONObject: [
                "id": "not-idless", "method": "initialized", "params": [:]
            ]))
        }
        await expect(.invalidRequest) {
            try await process.send(try JSONSerialization.data(withJSONObject: [
                "method": " ", "params": []
            ]))
        }

        let notification = try JSONSerialization.data(withJSONObject: [
            "method": "initialized",
            "params": ["value": String(repeating: "n", count: 262_144)]
        ])
        async let sent: Void = process.send(notification)
        async let response = process.request(
            try record(id: "request", value: String(repeating: "r", count: 262_144)),
            id: "request",
            timeout: .seconds(2)
        )
        let result = try await response
        try await sent

        #expect(try string("id", in: result) == "request")
        let echoed = try #require(await notifications.next())
        #expect(try string("method", in: echoed) == "initialized")
        await process.close()
    }

    @Test
    func correlatesReorderedLargeConcurrentRecordsWithoutInterleaving() async throws {
        let process = ProviderProcess(
            executable: URL(fileURLWithPath: "/usr/bin/perl"),
            arguments: ["-e", "$|=1; $a=<>; $b=<>; print $b,$a"]
        )
        try await process.start()
        let a = try record(id: "a", value: String(repeating: "a", count: 262_144))
        let b = try record(id: "b", value: String(repeating: "b", count: 262_144))

        async let first = process.request(a, id: "a", timeout: .seconds(2))
        async let second = process.request(b, id: "b", timeout: .seconds(2))
        let (firstResult, secondResult) = try await (first, second)

        #expect(try string("value", in: firstResult).count == 262_144)
        #expect(try string("value", in: secondResult).count == 262_144)
        #expect(try string("id", in: firstResult) == "a")
        #expect(try string("id", in: secondResult) == "b")
    }

    @Test
    func rejectsLiveDuplicateIDWithoutReplacingItsRequest() async throws {
        let process = shell("IFS= read -r line; sleep 0.15; print -r -- $line")
        try await process.start()
        let request = try record(id: "same", value: "first")
        let original = Task { try await process.request(request, id: "same", timeout: .seconds(1)) }
        try await Task.sleep(for: .milliseconds(20))

        await expect(.duplicateID("same")) {
            try await process.request(try record(id: "same", value: "second"), id: "same")
        }
        let originalValue = try await original.value
        #expect(try string("value", in: originalValue) == "first")
    }

    @Test
    func reusedIDIsNotCancelledByCompletedRequestsOldTimer() async throws {
        let process = shell("IFS= read -r one; print -r -- $one; IFS= read -r two; sleep 0.16; print -r -- $two")
        try await process.start()
        _ = try await process.request(try record(id: "id", value: 1), id: "id", timeout: .milliseconds(90))
        let response = try await process.request(
            try record(id: "id", value: 2), id: "id", timeout: .milliseconds(400)
        )
        #expect(try int("value", in: response) == 2)
    }

    @Test
    func correlatesOfficialClaudeRequestIDWithoutBreakingTopLevelIDs() async throws {
        let process = shell("IFS= read -r line; print -r -- '{\"response\":{\"request_id\":\"claude\"}}'")
        try await process.start()
        let request = try JSONSerialization.data(withJSONObject: ["request_id": "claude"])

        let response = try await process.request(request, id: "claude")

        #expect(try dictionary(response)["response"] != nil)
    }

    @Test
    func usesSafeDirectoryEnvironmentAndCallerRemovals() async throws {
        let output = try await ProviderProcess.oneShot(
            executable: URL(fileURLWithPath: "/usr/bin/env"),
            environment: ["PWD": "/unsafe", "OLDPWD": "/old", "INIT_CWD": "/project",
                          "REMOVE_ME": "secret", "KEEP_ME": "yes"],
            removingEnvironment: ["REMOVE_ME"]
        )
        let entries = String(decoding: output, as: UTF8.self).split(separator: "\n")
        let environment = Dictionary(uniqueKeysWithValues: entries.compactMap { line in
            line.firstIndex(of: "=").map { (String(line[..<$0]), String(line[line.index(after: $0)...])) }
        })
        #expect(environment["PWD"] == ProviderProcess.workingDirectory.path)
        #expect(environment["HOME"] == ProcessInfo.processInfo.environment["HOME"])
        #expect(environment["OLDPWD"] == nil && environment["INIT_CWD"] == nil)
        #expect(environment["REMOVE_ME"] == nil && environment["KEEP_ME"] == "yes")
    }

    @Test
    func oneShotClosesInputAndDeliversOrderedChunksBeforeImmediateEOF() async throws {
        let output = try await ProviderProcess.oneShot(
            executable: URL(fileURLWithPath: "/bin/zsh"),
            arguments: ["-c", "IFS= read -r ignored || /usr/bin/printf 'a'; /usr/bin/printf 'b'"]
        )
        #expect(output == Data("ab".utf8))
        await expect(.exited(13)) {
            try await ProviderProcess.oneShot(
                executable: URL(fileURLWithPath: "/bin/zsh"), arguments: ["-c", "exit 13"]
            )
        }
    }

    @Test
    func oneShotPartialLineScanningScalesAndOversizeFails() async throws {
        let small = try await measuredOneShot(bytes: 1_048_576)
        let large = try await measuredOneShot(bytes: 4_194_304)
        #expect(large.data.count == 4_194_304)
        #expect(seconds(large.elapsed) < seconds(small.elapsed) * 8 + 0.5)

        await expect(.lineTooLong) {
            try await ProviderProcess.oneShot(
                executable: URL(fileURLWithPath: "/bin/zsh"),
                arguments: ["-c", "/usr/bin/yes x | /usr/bin/tr -d '\\n' | /usr/bin/head -c 8388609"]
            )
        }
    }

    @Test
    func sessionPartialLineScanningScalesAndStillCorrelates() async throws {
        let small = try await measuredSession(noiseBytes: 1_048_576)
        let large = try await measuredSession(noiseBytes: 4_194_304)
        #expect(try string("id", in: large.data) == "ok")
        #expect(seconds(large.elapsed) < seconds(small.elapsed) * 8 + 0.5)
    }

    @Test
    func timeoutUnblocksFullPipeAndPersistsAfterReap() async throws {
        let process = shell("exec sleep 5")
        try await process.start()
        let large = try record(id: "blocked", value: String(repeating: "x", count: 2_000_000))
        let start = ContinuousClock.now
        await expect(.timedOut) {
            try await process.request(large, id: "blocked", timeout: .milliseconds(80))
        }
        #expect(start.duration(to: .now) < .seconds(2))
        await expect(.timedOut) {
            try await process.request(Data(), id: "later")
        }
    }

    @Test
    func notificationSendTimesOutWhenChildNeverReadsInput() async throws {
        let process = ProviderProcess(
            executable: URL(fileURLWithPath: "/bin/zsh"),
            arguments: ["-c", "exec sleep 5"],
            defaultTimeout: .milliseconds(100)
        )
        try await process.start()
        let notification = try JSONSerialization.data(withJSONObject: [
            "method": "initialized",
            "params": ["value": String(repeating: "x", count: 1_048_576)]
        ])
        let fallback = Task {
            try? await Task.sleep(for: .seconds(1))
            await process.close()
        }
        let start = ContinuousClock.now

        await expect(.timedOut) { try await process.send(notification) }

        #expect(start.duration(to: .now) < .seconds(1))
        fallback.cancel()
        await process.close()
    }

    @Test
    func closeRacingBlockedNotificationSendResolvesItOnce() async throws {
        let process = ProviderProcess(
            executable: URL(fileURLWithPath: "/bin/zsh"),
            arguments: ["-c", "exec sleep 5"],
            defaultTimeout: .seconds(2)
        )
        try await process.start()
        let notification = try JSONSerialization.data(withJSONObject: [
            "method": "initialized",
            "params": ["value": String(repeating: "x", count: 1_048_576)]
        ])
        let send = Task { try await process.send(notification) }
        try await Task.sleep(for: .milliseconds(20))

        async let closed: Void = process.close()
        await expectTask(.closed, send)
        await closed
    }

    @Test
    func brokenInputPipeIsTerminalWithoutSignalOrFileHandleException() async throws {
        let process = shell("exec 0<&-; print -r -- '{\"ready\":true}'; exec sleep 5")
        var iterator = process.notifications.makeAsyncIterator()
        try await process.start()
        #expect(await iterator.next() != nil)
        await expect(.inputClosed) {
            try await process.request(try record(id: "epipe", value: "x"), id: "epipe")
        }
        await expect(.inputClosed) {
            try await process.request(try record(id: "again", value: "x"), id: "again")
        }
        #expect(await iterator.next() == nil)
    }

    @Test
    func notificationStreamKeepsOnlyNewestValidIdlessObjectAndDiscardsOthers() async throws {
        let script = """
        /usr/bin/printf '%s\\n' 'not-json' '{"id":"unknown","value":0}' \
            '{"value":1}' '{"value":2}' '{"value":3}'
        sleep 0.2
        """
        let process = shell(script)
        var iterator = process.notifications.makeAsyncIterator()
        try await process.start()
        try await Task.sleep(for: .milliseconds(100))
        let newest = try #require(await iterator.next())
        #expect(try int("value", in: newest) == 3)
        #expect(await iterator.next() == nil)
        await expect(.closed) {
            try await process.request(try record(id: "later", value: 0), id: "later")
        }
    }

    @Test
    func nonzeroExitWinsAfterMalformedNoiseAndPersistsBeforeValidation() async throws {
        let process = shell("/usr/bin/printf '%s\\n' 'bad' '{\"id\":17}' '{\"id\":\"missing\"}'; exit 7")
        var iterator = process.notifications.makeAsyncIterator()
        try await process.start()
        #expect(await iterator.next() == nil)
        await expect(.exited(7)) {
            try await process.request(Data(repeating: 0, count: 8_388_609), id: "")
        }
    }

    @Test
    func launchFailureFinishesStreamAndPersists() async throws {
        let process = ProviderProcess(executable: URL(fileURLWithPath: "/no/such/provider-(UUID())"))
        var iterator = process.notifications.makeAsyncIterator()
        await expect(.launchFailed) { try await process.start() }
        #expect(await iterator.next() == nil)
        await expect(.launchFailed) { try await process.start() }
        await expect(.launchFailed) {
            try await process.request(try record(id: "id", value: 1), id: "id")
        }
    }

    @Test
    func concurrentCloseIsSingleFlightAndResolvesEveryPendingRequestOnce() async throws {
        let process = shell("while IFS= read -r line; do :; done")
        try await process.start()
        let requests = (0..<20).map { index in
            Task { try await process.request(try record(id: "\(index)", value: index), id: "\(index)") }
        }
        try await Task.sleep(for: .milliseconds(30))
        async let first: Void = process.close()
        async let second: Void = process.close()
        _ = await (first, second)
        for request in requests {
            await expectTask(.closed, request)
        }
        await expect(.closed) {
            try await process.request(try record(id: "new", value: 1), id: "new")
        }
    }

    @Test
    func repeatedTerminalCleanupDoesNotLeakDescriptors() async throws {
        let before = descriptorCount()
        for _ in 0..<20 {
            let process = shell("exec sleep 5")
            try await process.start()
            await process.close()
        }
        try await Task.sleep(for: .milliseconds(100))
        #expect(descriptorCount() <= before + 3)
    }

    private func shell(_ script: String) -> ProviderProcess {
        ProviderProcess(executable: URL(fileURLWithPath: "/bin/zsh"), arguments: ["-c", script])
    }

    private func record(id: String, value: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["id": id, "value": value])
    }

    private func dictionary(_ data: Data) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func string(_ key: String, in data: Data) throws -> String {
        try #require(dictionary(data)[key] as? String)
    }

    private func int(_ key: String, in data: Data) throws -> Int {
        try #require(dictionary(data)[key] as? Int)
    }

    private func expect(
        _ expected: ProviderProcess.Failure,
        _ operation: () async throws -> some Any
    ) async {
        do {
            _ = try await operation()
            Issue.record("Expected \(expected)")
        } catch let error as ProviderProcess.Failure {
            #expect(error == expected)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    private func expectTask<Value>(
        _ expected: ProviderProcess.Failure,
        _ task: Task<Value, any Error>
    ) async {
        await expect(expected) { try await task.value }
    }

    private func measuredOneShot(bytes: Int) async throws -> (data: Data, elapsed: Duration) {
        let start = ContinuousClock.now
        let data = try await ProviderProcess.oneShot(
            executable: URL(fileURLWithPath: "/bin/zsh"),
            arguments: ["-c", "/usr/bin/yes a | /usr/bin/tr -d '\\n' | /usr/bin/head -c \(bytes)"]
        )
        return (data, start.duration(to: .now))
    }

    private func measuredSession(noiseBytes: Int) async throws -> (data: Data, elapsed: Duration) {
        let script = """
        IFS= read -r line
        /usr/bin/yes n | /usr/bin/tr -d '\\n' | /usr/bin/head -c \(noiseBytes)
        /usr/bin/printf '\\n%s\\n' "$line"
        """
        let process = shell(script)
        try await process.start()
        let start = ContinuousClock.now
        let data = try await process.request(try record(id: "ok", value: 1), id: "ok", timeout: .seconds(4))
        return (data, start.duration(to: .now))
    }

    private func seconds(_ duration: Duration) -> Double {
        let parts = duration.components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }

    private func descriptorCount() -> Int {
        (0..<256).count { fcntl(Int32($0), F_GETFD) != -1 || errno != EBADF }
    }
}
