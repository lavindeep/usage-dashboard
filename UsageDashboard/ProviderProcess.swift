import Darwin
import Foundation
actor ProviderProcess {
    enum Failure: Error, Equatable, Sendable {
        case launchFailed, notStarted, invalidRequest
        case duplicateID(String)
        case lineTooLong, timedOut, inputClosed
        case exited(Int32)
        case closed
    }

    static let workingDirectory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        .resolvingSymlinksInPath()

    nonisolated let notifications: AsyncStream<Data>
    private static let lineLimit = 8 * 1_024 * 1_024
    private enum Mode { case session, oneShot }
    private struct Pending {
        let token: UUID
        let continuation: CheckedContinuation<Data, any Error>
    }
    private struct PendingSend {
        let token: UUID
        let continuation: CheckedContinuation<Void, any Error>
    }

    private let executable: URL
    private let arguments: [String]
    private let additions: [String: String]
    private let removals: Set<String>
    private let mode: Mode
    private let defaultTimeout: Duration
    private let writer = DispatchQueue(label: "ProviderProcess.writer.\(UUID())")
    private var notificationSink: AsyncStream<Data>.Continuation?
    private var process: Process?
    private var writeFD: Int32?
    private var started = false
    private var terminal: Failure?
    private var pending: [String: Pending] = [:]
    private var pendingSends: [UUID: PendingSend] = [:]
    private var buffer = Data()
    private var scan = 0
    private var lineStart = 0
    private var sawEnd = false
    private var exitStatus: Int32?
    private var shutdown: Task<Void, Never>?
    private var oneShotResult: Result<Data, Failure>?
    private var oneShotWaiter: CheckedContinuation<Data, any Error>?

    init(
        executable: URL,
        arguments: [String] = [],
        environment: [String: String] = [:],
        removingEnvironment: Set<String> = [],
        defaultTimeout: Duration = .seconds(10)
    ) {
        self.executable = executable
        self.arguments = arguments
        additions = environment
        removals = removingEnvironment
        mode = .session
        self.defaultTimeout = defaultTimeout
        var sink: AsyncStream<Data>.Continuation?
        notifications = AsyncStream(bufferingPolicy: .bufferingNewest(1)) { sink = $0 }
        notificationSink = sink
    }
    private init(
        oneShot executable: URL,
        arguments: [String],
        environment: [String: String],
        removingEnvironment: Set<String>,
        timeout: Duration
    ) {
        self.executable = executable
        self.arguments = arguments
        additions = environment
        removals = removingEnvironment
        mode = .oneShot
        defaultTimeout = timeout
        var sink: AsyncStream<Data>.Continuation?
        notifications = AsyncStream(bufferingPolicy: .bufferingNewest(1)) { sink = $0 }
        notificationSink = sink
    }

    static func oneShot(
        executable: URL,
        arguments: [String] = [],
        environment: [String: String] = [:],
        removingEnvironment: Set<String> = [],
        timeout: Duration = .seconds(10)
    ) async throws -> Data {
        let owner = ProviderProcess(
            oneShot: executable,
            arguments: arguments,
            environment: environment,
            removingEnvironment: removingEnvironment,
            timeout: timeout
        )
        try await owner.start()
        Task {
            try? await Task.sleep(for: timeout)
            await owner.timeoutOneShot()
        }
        return try await owner.waitForOneShot()
    }

    func start() async throws {
        if let terminal { throw terminal }
        if started { return }
        var input = [Int32](repeating: -1, count: 2)
        var output = [Int32](repeating: -1, count: 2)
        var errors = [Int32](repeating: -1, count: 2)
        guard pipe(&input) == 0, pipe(&output) == 0, pipe(&errors) == 0 else {
            closeAll(input + output + errors)
            failLaunch()
            throw Failure.launchFailed
        }

        let child = Process()
        child.executableURL = executable
        child.arguments = arguments
        child.currentDirectoryURL = Self.workingDirectory
        child.environment = childEnvironment()
        child.standardInput = FileHandle(fileDescriptor: input[0], closeOnDealloc: false)
        child.standardOutput = FileHandle(fileDescriptor: output[1], closeOnDealloc: false)
        child.standardError = FileHandle(fileDescriptor: errors[1], closeOnDealloc: false)
        child.terminationHandler = { [weak self] child in
            Task { await self?.didExit(child.terminationStatus) }
        }
        do {
            try child.run()
        } catch {
            closeAll(input + output + errors)
            failLaunch()
            throw Failure.launchFailed
        }

        closeAll([input[0], output[1], errors[1]])
        process = child
        started = true
        writeFD = input[1]
        _ = fcntl(input[1], F_SETNOSIGPIPE, 1)
        if mode == .oneShot {
            Darwin.close(input[1])
            writeFD = nil
        }
        readOutput(output[0])
        drain(errors[0])
    }

    func request(_ record: Data, id: String, timeout: Duration? = nil) async throws -> Data {
        if let terminal { throw terminal }
        guard started, let fd = writeFD else { throw Failure.notStarted }
        guard record.count <= Self.lineLimit,
              let object = try? JSONSerialization.jsonObject(with: record) as? [String: Any],
              (object["id"] ?? object["request_id"]) as? String == id, !id.isEmpty
        else { throw Failure.invalidRequest }
        guard pending[id] == nil else { throw Failure.duplicateID(id) }
        let token = UUID()
        let framed = record.last == 0x0A ? record : record + Data([0x0A])

        return try await withCheckedThrowingContinuation { continuation in
            pending[id] = Pending(token: token, continuation: continuation)
            let delay = timeout ?? defaultTimeout
            Task {
                try? await Task.sleep(for: delay)
                await self.requestTimedOut(id: id, token: token)
            }
            writer.async { [weak self] in
                var failure: Int32?
                framed.withUnsafeBytes { bytes in
                    var offset = 0
                    while offset < bytes.count {
                        let count = Darwin.write(fd, bytes.baseAddress! + offset, bytes.count - offset)
                        if count > 0 { offset += count; continue }
                        if count < 0 && errno == EINTR { continue }
                        failure = errno
                        break
                    }
                }
                if failure != nil { Task { await self?.writerFailed() } }
            }
        }
    }

    func send(_ record: Data) async throws {
        if let terminal { throw terminal }
        guard started, let fd = writeFD else { throw Failure.notStarted }
        guard record.count <= Self.lineLimit,
              let object = try? JSONSerialization.jsonObject(with: record) as? [String: Any],
              object["id"] == nil, object["request_id"] == nil,
              let method = object["method"] as? String,
              !method.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              object["params"] is [String: Any]
        else { throw Failure.invalidRequest }
        let framed = record.last == 0x0A ? record : record + Data([0x0A])
        let token = UUID()
        return try await withCheckedThrowingContinuation { continuation in
            pendingSends[token] = PendingSend(token: token, continuation: continuation)
            Task {
                try? await Task.sleep(for: defaultTimeout)
                await self.sendTimedOut(token: token)
            }
            writer.async { [weak self] in
                var failed = false
                framed.withUnsafeBytes { bytes in
                    var offset = 0
                    while offset < bytes.count {
                        let count = Darwin.write(fd, bytes.baseAddress! + offset, bytes.count - offset)
                        if count > 0 { offset += count; continue }
                        if count < 0 && errno == EINTR { continue }
                        failed = true
                        break
                    }
                }
                Task { await self?.sendFinished(token: token, failed: failed) }
            }
        }
    }

    func close() async {
        await stop(.closed)
    }

    private func childEnvironment() -> [String: String] {
        let inherited = ProcessInfo.processInfo.environment
        var result = inherited
        additions.forEach { result[$0] = $1 }
        result.removeValue(forKey: "OLDPWD")
        result.removeValue(forKey: "INIT_CWD")
        for key in removals where key != "HOME" { result.removeValue(forKey: key) }
        result["HOME"] = inherited["HOME"]
        result["PWD"] = Self.workingDirectory.path
        return result
    }

    private func readOutput(_ fd: Int32) {
        Task.detached { [weak self] in
            var bytes = [UInt8](repeating: 0, count: 64 * 1_024)
            while true {
                let count = bytes.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
                if count > 0 {
                    await self?.received(Data(bytes.prefix(count)))
                } else if count < 0 && errno == EINTR {
                    continue
                } else {
                    break
                }
            }
            Darwin.close(fd)
            await self?.didReachEOF()
        }
    }

    private nonisolated func drain(_ fd: Int32) {
        Task.detached {
            var bytes = [UInt8](repeating: 0, count: 16 * 1_024)
            while bytes.withUnsafeMutableBytes({ Darwin.read(fd, $0.baseAddress, $0.count) }) > 0 {}
            Darwin.close(fd)
        }
    }

    private func received(_ data: Data) async {
        guard terminal == nil else { return }
        buffer.append(data)
        while scan < buffer.count {
            if buffer[scan] == 0x0A {
                let end = scan > lineStart && buffer[scan - 1] == 0x0D ? scan - 1 : scan
                if end - lineStart > Self.lineLimit { await stop(.lineTooLong); return }
                if mode == .session { consume(Data(buffer[lineStart..<end])) }
                lineStart = scan + 1
            } else if scan - lineStart + 1 > Self.lineLimit {
                await stop(.lineTooLong)
                return
            }
            scan += 1
        }
        if mode == .session, lineStart > 0 {
            buffer.removeSubrange(0..<lineStart)
            scan -= lineStart
            lineStart = 0
        }
    }

    private func consume(_ line: Data) {
        guard !line.isEmpty,
              let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any]
        else { return }
        let rawID = object["id"] ?? (object["response"] as? [String: Any])?["request_id"]
        if let rawID {
            guard let id = rawID as? String, let match = pending.removeValue(forKey: id) else { return }
            match.continuation.resume(returning: line)
        } else {
            notificationSink?.yield(line)
        }
    }

    private func requestTimedOut(id: String, token: UUID) async {
        guard pending[id]?.token == token else { return }
        await stop(.timedOut)
    }

    private func sendTimedOut(token: UUID) async {
        guard pendingSends[token]?.token == token else { return }
        await stop(.timedOut)
    }

    private func sendFinished(token: UUID, failed: Bool) async {
        guard let send = pendingSends[token], send.token == token else { return }
        if failed {
            await stop(.inputClosed)
        } else {
            pendingSends.removeValue(forKey: token)
            send.continuation.resume()
        }
    }

    private func timeoutOneShot() async {
        guard oneShotResult == nil, terminal == nil else { return }
        await stop(.timedOut)
    }

    private func writerFailed() async {
        guard terminal == nil else { return }
        await stop(.inputClosed)
    }

    private func didReachEOF() async {
        sawEnd = true
        await finishIfExited()
    }

    private func didExit(_ status: Int32) async {
        exitStatus = status
        await finishIfExited()
    }

    private func finishIfExited() async {
        guard sawEnd, let status = exitStatus, terminal == nil else { return }
        if status != 0 {
            await stop(.exited(status))
        } else if mode == .oneShot {
            oneShotResult = .success(buffer)
            await stop(.closed)
        } else {
            await stop(.closed)
        }
    }

    private func stop(_ reason: Failure) async {
        if let active = shutdown { await active.value; return }
        if terminal == nil { terminal = reason }
        guard let child = process else { finish(reason); return }
        let fd = writeFD
        writeFD = nil
        let queue = writer
        let work = Task.detached {
            if child.isRunning {
                child.terminate()
                for _ in 0..<20 where child.isRunning {
                    try? await Task.sleep(for: .milliseconds(10))
                }
                if child.isRunning { Darwin.kill(child.processIdentifier, SIGKILL) }
            }
            child.waitUntilExit()
            if let fd { _ = queue.sync { Darwin.close(fd) } }
        }
        shutdown = work
        await work.value
        shutdown = nil
        finish(terminal ?? reason)
    }

    private func finish(_ reason: Failure) {
        process = nil
        writeFD = nil
        buffer.removeAll(keepingCapacity: false)
        scan = 0
        lineStart = 0
        notificationSink?.finish()
        notificationSink = nil
        let requests = pending.values
        pending.removeAll(keepingCapacity: false)
        requests.forEach { $0.continuation.resume(throwing: reason) }
        let sends = pendingSends.values
        pendingSends.removeAll(keepingCapacity: false)
        sends.forEach { $0.continuation.resume(throwing: reason) }
        if oneShotResult == nil { oneShotResult = .failure(reason) }
        if let waiter = oneShotWaiter, let result = oneShotResult {
            oneShotWaiter = nil
            waiter.resume(with: result)
        }
    }

    private func waitForOneShot() async throws -> Data {
        if let oneShotResult { return try oneShotResult.get() }
        return try await withCheckedThrowingContinuation { oneShotWaiter = $0 }
    }

    private func failLaunch() {
        terminal = .launchFailed
        finish(.launchFailed)
    }

    private nonisolated func closeAll(_ descriptors: [Int32]) {
        for descriptor in descriptors where descriptor >= 0 { Darwin.close(descriptor) }
    }
}
