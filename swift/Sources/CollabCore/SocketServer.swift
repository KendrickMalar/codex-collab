import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// 待ち手に繋いだ 1 本を指す印（中身に意味はない）。
public struct ConnectionID: Hashable, Sendable, CustomStringConvertible {
    let raw: UInt64
    public var description: String { "conn-\(raw)" }
}

/// ウィンドウ側の待ち手。MCP サーバー（セッションごとに 1 つ）が繋ぎに来て、出来事を 1 行ずつ流す。
///
/// - 起動時、繋がらない古いソケットファイルは消してから待つ。生きている待ち手がいれば `addressInUse` を投げる。
/// - ソケットファイルは 0600。親フォルダが無ければ 0700 で作る。
/// - 壊れた行・知らない種類の出来事は捨てる（N-6）。
/// - `onEvent`・`onDisconnect` は内部の直列の queue で呼ばれる（同じ繋ぎの中では届いた順）。
public final class SocketServer: @unchecked Sendable {
    public let path: String
    private let queue = DispatchQueue(label: "codex-collab.socket-server")
    private let lock = NSLock()
    private var listenSource: DispatchSourceRead?
    private var connections: [ConnectionID: SocketConnection] = [:]
    private var nextId: UInt64 = 0

    public init(path: String) {
        self.path = path
    }

    public func start(onEvent: @escaping @Sendable (WireEvent, ConnectionID) -> Void,
                      onDisconnect: @escaping @Sendable (ConnectionID) -> Void = { _ in }) throws {
        lock.lock()
        let running = listenSource != nil
        lock.unlock()
        guard !running else { return }

        try WindowSocket.ensureParentDirectory(of: path)
        try removeStaleSocket()
        let fd = try UnixSocket.listen(path: path)
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in
            let c = accept(fd, nil, nil)
            guard c >= 0 else { return }
            // 別の利用者からの繋ぎは受けない。
            guard UnixSocket.peerIsSameUser(c) else { Darwin.close(c); return }
            guard let self else { Darwin.close(c); return }
            self.adopt(c, onEvent: onEvent, onDisconnect: onDisconnect)
        }
        source.setCancelHandler { Darwin.close(fd) }
        lock.lock()
        listenSource = source
        lock.unlock()
        source.resume()
    }

    /// 命令を 1 件、その繋ぎへ送る。繋ぎが無い・切れていれば何もしない。
    public func send(_ c: WireCommand, to id: ConnectionID) {
        lock.lock()
        let conn = connections[id]
        lock.unlock()
        guard let conn, let data = try? WireCodec.line(c) else { return }
        conn.write(data)
    }

    /// 待つのをやめ、全部の繋ぎを閉じ、ソケットファイルを消す。何度呼んでもよい。
    public func stop() {
        lock.lock()
        let source = listenSource
        listenSource = nil
        let conns = Array(connections.values)
        lock.unlock()
        guard let source else { return }
        source.cancel()
        for c in conns { c.close() }
        unlink(path)
    }

    public var connectionCount: Int {
        lock.lock(); defer { lock.unlock() }
        return connections.count
    }

    private func adopt(_ fd: Int32,
                       onEvent: @escaping @Sendable (WireEvent, ConnectionID) -> Void,
                       onDisconnect: @escaping @Sendable (ConnectionID) -> Void) {
        lock.lock()
        nextId += 1
        let id = ConnectionID(raw: nextId)
        lock.unlock()
        let conn = SocketConnection(
            fd: fd, queue: queue,
            onLine: { line in
                guard let e = WireCodec.decodeEvent(line), !e.isIgnorable else { return }
                onEvent(e, id)
            },
            onClose: { [weak self] in
                guard let self else { return }
                self.lock.lock()
                self.connections[id] = nil
                self.lock.unlock()
                onDisconnect(id)
            })
        lock.lock()
        connections[id] = conn
        lock.unlock()
        conn.resume()
    }

    /// パスにファイルがあれば、繋いでみる。繋がれば生きている待ち手なので投げる。繋がらないソケットなら消す。
    private func removeStaleSocket() throws {
        var st = stat()
        guard lstat(path, &st) == 0 else { return }
        guard (st.st_mode & S_IFMT) == S_IFSOCK else { throw SocketError.notASocket(path) }
        do {
            let fd = try UnixSocket.connect(path: path)
            Darwin.close(fd)
            throw SocketError.addressInUse(path)
        } catch SocketError.system(_, let e) where e == EAGAIN {
            // 待ち手はいるが列が満ちている。生きているものとして扱う。
            throw SocketError.addressInUse(path)
        } catch SocketError.system {
            // 繋がらない（ECONNREFUSED など）→ 古いファイル
        }
        if unlink(path) != 0 && errno != ENOENT { throw SocketError.system("unlink", errno) }
    }
}
