import CollabCore
import Foundation

/// MCP サーバーからウィンドウ（`CodexCollab.app`。ソケットの待ち手）への道。
///
/// - 送り（`send`・`enqueue`）は待たない。繋ぎは actor の裏の作業で試す。
/// - 繋がらなければ、依頼の始まり（job_started）でアプリを 1 度だけ起こし、`retryWindow`（既定 5 秒）の間試し直す。
///   だめなら黙って諦める（依頼は続く。N-5）。繋がるまではアプリを起こし直さない。
///   繋がった後に窓が閉じられたら、次の job_started で 1 度だけ起こし直す。
/// - 送れない間の出来事は最大 `bufferLimit`（既定 2,000）件まで持ち（古いものから捨てる）、繋がったら順に流す。
/// - 窓からの命令（interrupt）は `commands` に流れる。
public actor WindowLink {
    public typealias Launcher = @Sendable (URL, [String]) throws -> Void

    public nonisolated let socketPath: String
    public nonisolated let commands: AsyncStream<WireCommand>
    private nonisolated let commandSink: AsyncStream<WireCommand>.Continuation
    private nonisolated let input: AsyncStream<WireEvent>.Continuation
    private nonisolated let pump = TaskHolder()

    private let appURL: URL?
    private let launcher: Launcher
    private let retryWindow: Duration
    private let retryInterval: Duration
    private let bufferLimit: Int
    private let queue = DispatchQueue(label: "codex-collab.window-link")

    private var connection: SocketConnection?
    private var generation = 0
    private var buffer: [WireEvent] = []
    private var connecting = false
    private var launched = false
    private var wantLaunch = false
    private var closed = false

    public init(socketPath: String, appURL: URL?, launcher: @escaping Launcher = WindowLink.openLauncher,
                retryWindow: Duration = .seconds(5), retryInterval: Duration = .milliseconds(100),
                bufferLimit: Int = 2000) {
        self.socketPath = socketPath
        self.appURL = appURL
        self.launcher = launcher
        self.retryWindow = retryWindow
        self.retryInterval = retryInterval
        self.bufferLimit = max(1, bufferLimit)
        (commands, commandSink) = AsyncStream.makeStream(of: WireCommand.self)
        let (events, input) = AsyncStream.makeStream(of: WireEvent.self)
        self.input = input
        pump.task = Task { [weak self] in
            for await e in events {
                guard let self else { return }
                await self.send(e)
            }
        }
    }

    /// 環境から作る（ソケットは `WindowSocket.path`、アプリは `appURL(environment:)`）。
    public init(environment: [String: String]) {
        self.init(socketPath: WindowSocket.path(environment: environment),
                  appURL: Self.appURL(environment: environment))
    }

    /// `${CLAUDE_PLUGIN_ROOT}/dist/CodexCollab.app`。無ければ nil（起こさない）。
    public static func appURL(environment: [String: String]) -> URL? {
        guard let root = environment["CLAUDE_PLUGIN_ROOT"], !root.isEmpty else { return nil }
        let url = URL(fileURLWithPath: root).appendingPathComponent("dist/CodexCollab.app")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// `/usr/bin/open -g -a <app> --args <args…>`。標準入出力は MCP の道なので子へ渡さない。
    public static let openLauncher: Launcher = { app, args in
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = ["-g", "-a", app.path, "--args"] + args
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
    }

    /// 待たずに送りの列へ入れる（入れた順に流れる）。Job の events からはこちらを使う。
    public nonisolated func enqueue(_ e: WireEvent) {
        input.yield(e)
    }

    /// 1 件送る。繋がっていなければ持っておき、裏で繋ぎを試す。投げない・待たない。
    public func send(_ e: WireEvent) {
        guard !closed else { return }
        if e.kind == .jobStarted && !launched { wantLaunch = true }
        if let c = connection {
            if let data = try? WireCodec.line(e), c.write(data) { return }
            drop(c)
        }
        hold(e)
        startConnecting()
    }

    /// 列に残った分を流し（最大 `timeout`）、繋ぎを閉じる。以後の送りは捨てる。
    public func shutdown(timeout: Duration = .seconds(1)) async {
        input.finish()
        if let task = pump.task {
            await withCheckedContinuation { (k: CheckedContinuation<Void, Never>) in
                let once = Once(k)
                Task { await task.value; once.resume() }
                Task { try? await Task.sleep(for: timeout); once.resume() }
            }
        }
        closed = true
        connection?.close()
        connection = nil
        buffer.removeAll()
        commandSink.finish()
    }

    // MARK: - 内部

    private func hold(_ e: WireEvent) {
        buffer.append(e)
        if buffer.count > bufferLimit { buffer.removeFirst(buffer.count - bufferLimit) }
    }

    private func drop(_ c: SocketConnection) {
        c.close()
        if connection === c { connection = nil }
    }

    private func startConnecting() {
        guard !connecting, connection == nil, !closed else { return }
        connecting = true
        Task { await connectLoop() }
    }

    private func connectLoop() async {
        defer { connecting = false }
        let clock = ContinuousClock()
        let deadline = clock.now + retryWindow
        while !closed, connection == nil {
            if tryConnect() { return }
            if wantLaunch, !launched, let app = appURL {
                launched = true
                wantLaunch = false
                try? launcher(app, ["--socket", socketPath])
            }
            if clock.now >= deadline { return }
            try? await Task.sleep(for: retryInterval)
        }
    }

    /// 繋げたら持っていた分を順に流す（actor の中で一気に流すので、後の送りに追い越されない）。
    private func tryConnect() -> Bool {
        guard let fd = try? UnixSocket.connect(path: socketPath) else { return false }
        generation += 1
        let gen = generation
        let sink = commandSink
        let conn = SocketConnection(
            fd: fd, queue: queue,
            onLine: { line in
                if let c = WireCodec.decodeCommand(line) { sink.yield(c) }
            },
            onClose: { [weak self] in
                Task { await self?.connectionClosed(gen) }
            })
        connection = conn
        launched = false
        wantLaunch = false
        conn.resume()
        var sent = 0
        for e in buffer {
            guard let data = try? WireCodec.line(e) else { sent += 1; continue }
            guard conn.write(data) else { break }
            sent += 1
        }
        buffer.removeFirst(sent)
        if conn.isClosed {
            drop(conn)
            return false
        }
        return true
    }

    private func connectionClosed(_ gen: Int) {
        guard gen == generation else { return }
        connection = nil
    }
}

/// actor の init から Task を持たせるための箱。
final class TaskHolder: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Task<Void, Never>?
    var task: Task<Void, Never>? {
        get { lock.lock(); defer { lock.unlock() }; return value }
        set { lock.lock(); value = newValue; lock.unlock() }
    }
}

/// 1 度だけ resume する。
private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var k: CheckedContinuation<Void, Never>?
    init(_ k: CheckedContinuation<Void, Never>) { self.k = k }
    func resume() {
        lock.lock()
        let k = self.k
        self.k = nil
        lock.unlock()
        k?.resume()
    }
}
