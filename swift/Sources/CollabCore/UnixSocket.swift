import Foundation
#if canImport(Darwin)
import Darwin
#endif

public enum SocketError: Error, Equatable, Sendable {
    /// パスが sun_path（104 バイト）に収まらない。
    case pathTooLong(String)
    /// 生きている待ち手が既にそのパスで待っている（2 つ目の窓は終わる）。
    case addressInUse(String)
    /// ソケットでないファイルがそのパスにある（消さない）。
    case notASocket(String)
    /// ソケットの置き場のフォルダの持ち主が自分でない（使わない）。
    case notOwned(String)
    /// 繋いだ相手が別の利用者（閉じる）。
    case peerNotSameUser
    /// システムコールの失敗（名前と errno）。
    case system(String, Int32)
}

/// UNIX ドメインソケットの低い層の手続き。
public enum UnixSocket {
    /// `path` へ繋ぐ。待ち手がいなければすぐ投げる（待たない）。返す fd は blocking。
    public static func connect(path: String) throws -> Int32 {
        let fd = try makeSocket()
        let flags = fcntl(fd, F_GETFL)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        let r = try withAddress(path) { Darwin.connect(fd, $0, $1) }
        if r != 0 {
            let e = errno
            Darwin.close(fd)
            throw SocketError.system("connect", e)
        }
        _ = fcntl(fd, F_SETFL, flags & ~O_NONBLOCK)
        return fd
    }

    /// `path` で待つ（bind・0600・listen）。ファイルが既にあれば bind が EADDRINUSE で失敗する。
    public static func listen(path: String, backlog: Int32 = 16) throws -> Int32 {
        let fd = try makeSocket()
        do {
            let r = try withAddress(path) { Darwin.bind(fd, $0, $1) }
            if r != 0 { throw SocketError.system("bind", errno) }
            if chmod(path, 0o600) != 0 { throw SocketError.system("chmod", errno) }
            if Darwin.listen(fd, backlog) != 0 { throw SocketError.system("listen", errno) }
        } catch {
            Darwin.close(fd)
            throw error
        }
        return fd
    }

    /// 繋いだ相手の uid（`getpeereid`）。取れなければ nil。
    public static func peerUID(_ fd: Int32) -> uid_t? {
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard getpeereid(fd, &uid, &gid) == 0 else { return nil }
        return uid
    }

    /// 繋いだ相手が `uid`（既定は自分）と同じ利用者か。
    public static func peerIsSameUser(_ fd: Int32, uid: uid_t = getuid()) -> Bool {
        peerUID(fd) == uid
    }

    /// 繋いだ fd の共通の設定（SIGPIPE を出さない・書き込みは最大 2 秒で諦める）。
    public static func configure(_ fd: Int32) {
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 2, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    private static func makeSocket() throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SocketError.system("socket", errno) }
        configure(fd)
        return fd
    }

    private static func withAddress<R>(_ path: String,
                                       _ body: (UnsafePointer<sockaddr>, socklen_t) throws -> R) throws -> R {
        var addr = sockaddr_un()
        let bytes = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: addr.sun_path)
        guard !bytes.isEmpty, bytes.count < capacity else { throw SocketError.pathTooLong(path) }
        addr.sun_family = sa_family_t(AF_UNIX)
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        return try withUnsafePointer(to: &addr) {
            try $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                try body($0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
    }
}

/// 繋がった 1 本のソケット。読んだ分を改行ごとに `onLine` へ渡し、切れたら 1 度だけ `onClose` を呼ぶ。
/// `onLine`・`onClose` は渡した queue の上で呼ばれる。`write` はどのスレッドからでもよい。
public final class SocketConnection: @unchecked Sendable {
    private let fd: Int32
    private let source: DispatchSourceRead
    private let lock = NSLock()
    private var closed = false
    private var reader = JSONLineReader() // queue の上だけで触る

    public init(fd: Int32, queue: DispatchQueue,
                onLine: @escaping @Sendable (Data) -> Void,
                onClose: @escaping @Sendable () -> Void) {
        self.fd = fd
        UnixSocket.configure(fd)
        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        // self を強く持つ（cancel で手放す）。閉じるまで繋ぎは生きている。
        source.setEventHandler { self.readAvailable(onLine) }
        source.setCancelHandler {
            Darwin.close(fd)
            onClose()
        }
    }

    /// 読み始める（1 度だけ呼ぶ）。
    public func resume() { source.resume() }

    /// 全部を書く。切れている・書けなければ false（このとき繋ぎは閉じる）。
    @discardableResult
    public func write(_ data: Data) -> Bool {
        lock.lock()
        guard !closed else { lock.unlock(); return false }
        let ok = data.withUnsafeBytes { raw -> Bool in
            guard var p = raw.baseAddress else { return true }
            var left = raw.count
            while left > 0 {
                let n = Darwin.write(fd, p, left)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                p += n
                left -= n
            }
            return true
        }
        lock.unlock()
        if !ok { close() }
        return ok
    }

    /// 閉じる。何度呼んでもよい。
    public func close() {
        lock.lock()
        guard !closed else { lock.unlock(); return }
        closed = true
        lock.unlock()
        source.cancel()
    }

    public var isClosed: Bool {
        lock.lock(); defer { lock.unlock() }
        return closed
    }

    private func readAvailable(_ onLine: (Data) -> Void) {
        var buf = [UInt8](repeating: 0, count: 65536)
        let n = buf.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
        if n > 0 {
            for line in reader.feed(Data(buf[0..<n])) { onLine(line) }
        } else if n == 0 || (errno != EINTR && errno != EAGAIN) {
            close()
        }
    }
}
