import Foundation

public struct RPCError: Error, Sendable, Equatable {
    public let code: Int
    public let message: String
    public let data: JSONValue?
}

public enum AppServerError: Error, Sendable {
    case notStarted
    case exited(status: Int32, stderr: String)
    case rpc(RPCError)
    case encoding(String)
}

public enum RPCInbound: Sendable {
    case response(id: Int, result: JSONValue?, error: RPCError?)
    case notification(method: String, params: JSONValue)
    case serverRequest(id: JSONValue, method: String, params: JSONValue)
}

/// 標準エラーの末尾 64 KiB だけを持つ。
private final class StderrTail: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    static let limit = 64 * 1024
    func append(_ d: Data) {
        lock.lock(); defer { lock.unlock() }
        data.append(d)
        if data.count > Self.limit { data = data.suffix(Self.limit) }
    }
    var text: String {
        lock.lock(); defer { lock.unlock() }
        return String(decoding: data, as: UTF8.self)
    }
}

public actor AppServerClient {
    public nonisolated let inbound: AsyncStream<RPCInbound>
    private let inboundContinuation: AsyncStream<RPCInbound>.Continuation

    private let executable: URL
    private let arguments: [String]
    private let environment: [String: String]

    private var process: Process?
    private var stdin: FileHandle?
    private let stderrTail = StderrTail()
    private var nextId = 1
    private var pending: [Int: CheckedContinuation<JSONValue, Error>] = [:]
    private var exitError: AppServerError?
    private var readTask: Task<Void, Never>?
    private var stderrTask: Task<Void, Never>?
    private var statusTask: Task<Int32, Never>?
    private var graceTask: Task<Void, Never>?

    public init(executable: URL, arguments: [String] = ["app-server"], environment: [String: String]) {
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        var cont: AsyncStream<RPCInbound>.Continuation!
        self.inbound = AsyncStream(bufferingPolicy: .unbounded) { cont = $0 }
        self.inboundContinuation = cont
    }

    public func start() async throws {
        signal(SIGPIPE, SIG_IGN)
        let p = Process()
        p.executableURL = executable
        p.arguments = arguments
        p.environment = environment
        let inPipe = Pipe(), outPipe = Pipe(), errPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        p.standardError = errPipe

        let tail = stderrTail
        let (errChunks, errCont) = AsyncStream<Data>.makeStream(bufferingPolicy: .unbounded)
        errPipe.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; errCont.finish() } else { errCont.yield(d) }
        }
        let (chunks, chunkCont) = AsyncStream<Data>.makeStream(bufferingPolicy: .unbounded)
        outPipe.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; chunkCont.finish() } else { chunkCont.yield(d) }
        }
        let (exits, exitCont) = AsyncStream<Int32>.makeStream(bufferingPolicy: .unbounded)
        p.terminationHandler = { proc in
            exitCont.yield(proc.terminationStatus)
            exitCont.finish()
        }
        do { try p.run() } catch {
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            p.terminationHandler = nil
            chunkCont.finish(); errCont.finish(); exitCont.finish()
            inboundContinuation.finish()
            throw error
        }
        process = p
        stdin = inPipe.fileHandleForWriting
        let st = Task<Int32, Never> {
            for await c in exits { return c }
            return -1
        }
        statusTask = st
        // 子が終わってから 1 秒たっても標準出力・標準エラーが閉じない（孫が握っている）ときは、読むのをやめる。
        let outH = outPipe.fileHandleForReading, errH = errPipe.fileHandleForReading
        graceTask = Task.detached {
            _ = await st.value
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            if Task.isCancelled { return }
            outH.readabilityHandler = nil
            errH.readabilityHandler = nil
            chunkCont.finish()
            errCont.finish()
            try? outH.close()
            try? errH.close()
        }
        stderrTask = Task {
            for await d in errChunks { tail.append(d) }
        }

        readTask = Task { [weak self] in
            var reader = JSONLineReader()
            for await chunk in chunks {
                for line in reader.feed(chunk) {
                    await self?.handle(line)
                }
            }
            await self?.processEnded()
        }
    }

    public func request(_ method: String, _ params: JSONValue) async throws -> JSONValue {
        if let e = exitError { throw e }
        guard let stdin else { throw AppServerError.notStarted }
        let id = nextId
        nextId += 1
        let msg: JSONValue = ["id": .int(id), "method": .string(method), "params": params]
        let line = try encodeLine(msg)
        return try await withCheckedThrowingContinuation { cont in
            pending[id] = cont
            do { try stdin.write(contentsOf: line) } catch {
                pending[id] = nil
                cont.resume(throwing: exitError ?? AppServerError.exited(status: -1, stderr: stderrTail.text))
            }
        }
    }

    /// 返事を要らない送り（`initialized` など）。
    public func notify(_ method: String, _ params: JSONValue? = nil) async throws {
        guard let stdin else { throw AppServerError.notStarted }
        var msg: [String: JSONValue] = ["method": .string(method)]
        if let params { msg["params"] = params }
        try stdin.write(contentsOf: try encodeLine(.object(msg)))
    }

    /// サーバーからの頼みへの返事。
    public func respond(id: JSONValue, result: JSONValue) async {
        guard let stdin, let line = try? encodeLine(["id": id, "result": result]) else { return }
        try? stdin.write(contentsOf: line)
    }

    /// サーバーからの頼みへの誤りの返事（扱えない頼みなど。-32601 は method not supported）。
    public func respondError(id: JSONValue, code: Int, message: String) async {
        let msg: JSONValue = ["id": id, "error": ["code": .int(code), "message": .string(message)]]
        guard let stdin, let line = try? encodeLine(msg) else { return }
        try? stdin.write(contentsOf: line)
    }

    public func stop() async {
        try? stdin?.close()
        stdin = nil
        var killer: Task<Void, Never>?
        if let p = process, p.isRunning {
            p.terminate()
            let pid = p.processIdentifier
            killer = Task.detached {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                if !Task.isCancelled { kill(pid, SIGKILL) }
            }
        }
        _ = await readTask?.value
        killer?.cancel()
    }

    // MARK: - 内部

    private func encodeLine(_ v: JSONValue) throws -> Data {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var d = try enc.encode(v)
        d.append(0x0A)
        return d
    }

    private func handle(_ line: Data) {
        guard let v = try? JSONDecoder().decode(JSONValue.self, from: line), case .object(let o) = v else { return }
        let params = o["params"] ?? .null
        if let method = o["method"]?.stringValue {
            if let id = o["id"] {
                inboundContinuation.yield(.serverRequest(id: id, method: method, params: params))
            } else {
                inboundContinuation.yield(.notification(method: method, params: params))
            }
        } else if let id = o["id"]?.intValue {
            var err: RPCError?
            if let e = o["error"], case .object(let eo) = e {
                err = RPCError(code: eo["code"]?.intValue ?? 0, message: eo["message"]?.stringValue ?? "", data: eo["data"])
            }
            let result = o["result"]
            inboundContinuation.yield(.response(id: id, result: result, error: err))
            if let cont = pending.removeValue(forKey: id) {
                if let err { cont.resume(throwing: AppServerError.rpc(err)) }
                else { cont.resume(returning: result ?? .null) }
            }
        }
    }

    private func processEnded() async {
        let status = await statusTask?.value ?? -1
        _ = await stderrTask?.value
        graceTask?.cancel()
        let e = AppServerError.exited(status: status, stderr: stderrTail.text)
        exitError = e
        let waiting = pending
        pending = [:]
        for (_, c) in waiting { c.resume(throwing: e) }
        inboundContinuation.finish()
    }
}
