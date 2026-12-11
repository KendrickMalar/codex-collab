import Foundation

/// MCP サーバーからウィンドウへ流す 1 件の出来事（1 行の JSON）。
public struct WireEvent: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable, Equatable {
        case jobStarted = "job_started"
        case notification
        case approvalPending = "approval_pending"
        case approvalResolved = "approval_resolved"
        case jobEnded = "job_ended"
        /// 知らない種類（新しい版から来たもの）。読み手は捨てる（N-6）。
        case unknown

        public init(from decoder: Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = Kind(rawValue: raw) ?? .unknown
        }
    }

    public var v = 1
    public var session: String
    public var job: String
    public var kind: Kind
    public var at: Date
    public var payload: JSONValue?

    public init(v: Int = 1, session: String, job: String, kind: Kind, at: Date = Date(), payload: JSONValue? = nil) {
        self.v = v
        self.session = session
        self.job = job
        self.kind = kind
        self.at = at
        self.payload = payload
    }
}

extension WireEvent {
    /// 読み手が捨てる出来事（知らない種類。N-6）。
    public var isIgnorable: Bool { kind == .unknown }
}

/// ウィンドウから MCP サーバーへ送る命令（1 行の JSON）。今は `interrupt` だけ。
public struct WireCommand: Codable, Sendable, Equatable {
    public var v = 1
    public var kind: String
    public var job: String

    public init(v: Int = 1, kind: String, job: String) {
        self.v = v
        self.kind = kind
        self.job = job
    }
}

/// ソケットの上の改行区切り JSON の書き方・読み方。時刻は ISO 8601（小数 3 桁）。
public enum WireCodec {
    /// 1 件を JSON にし、末尾に改行を付ける。
    public static func line<T: Encodable>(_ value: T) throws -> Data {
        var d = try makeEncoder().encode(value)
        d.append(0x0A)
        return d
    }

    /// 1 行を出来事として読む。壊れた行・欄の欠けた行は nil。知らない種類は `.unknown` で返す。
    public static func decodeEvent(_ line: Data) -> WireEvent? {
        try? makeDecoder().decode(WireEvent.self, from: trimmed(line))
    }

    /// 1 行を命令として読む。壊れた行は nil。
    public static func decodeCommand(_ line: Data) -> WireCommand? {
        try? makeDecoder().decode(WireCommand.self, from: trimmed(line))
    }

    private static func trimmed(_ line: Data) -> Data {
        line.last == 0x0A ? line.dropLast() : line
    }

    private static func makeEncoder() -> JSONEncoder {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        enc.dateEncodingStrategy = .custom { date, encoder in
            var c = encoder.singleValueContainer()
            try c.encode(date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
        }
        return enc
    }

    private static func makeDecoder() -> JSONDecoder {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .custom { decoder in
            let c = try decoder.singleValueContainer()
            if let secs = try? c.decode(Double.self) { return Date(timeIntervalSince1970: secs) }
            let s = try c.decode(String.self)
            if let d = try? Date(s, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)) {
                return d
            }
            if let d = try? Date(s, strategy: .iso8601) { return d }
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "ISO 8601 の時刻ではありません: \(s)")
        }
        return dec
    }
}

/// ウィンドウのソケットの置き場。環境変数に頼らない、利用者ごとに決まった 1 つのパス。
///
/// MCP サーバー（Claude Code が起こす）と窓（Dock・Finder から起こすこともある）で同じ値になるよう、
/// `CLAUDE_PLUGIN_DATA`・`TMPDIR` は読まない。
public enum WindowSocket {
    /// sockaddr_un の sun_path（104 バイト、終端の NUL を含む）に収まる長さの上限（これ未満）。
    public static let maxPathBytes = 104
    public static let fileName = "codex-collab.sock"

    /// `confstr(_CS_DARWIN_USER_TEMP_DIR)`（利用者ごとの 0700 のフォルダ）＋ `codex-collab.sock`。
    /// 取れない・長すぎるときは `/tmp/codex-collab-<uid>/codex-collab.sock`（フォルダは 0700 で作り、持ち主を確かめる）。
    public static func path(userTempDir: String? = darwinUserTempDir(), uid: uid_t = getuid()) -> String {
        if let dir = userTempDir, !dir.isEmpty {
            let p = (dir as NSString).appendingPathComponent(fileName)
            if p.utf8.count < maxPathBytes { return p }
        }
        return fallbackDirectory(uid: uid) + "/" + fileName
    }

    /// confstr が失敗したときの置き場のフォルダ。
    public static func fallbackDirectory(uid: uid_t = getuid()) -> String {
        "/tmp/codex-collab-\(uid)"
    }

    /// `confstr(_CS_DARWIN_USER_TEMP_DIR)`。取れなければ nil。
    public static func darwinUserTempDir() -> String? {
        let n = confstr(_CS_DARWIN_USER_TEMP_DIR, nil, 0)
        guard n > 0 else { return nil }
        var buf = [CChar](repeating: 0, count: n)
        guard confstr(_CS_DARWIN_USER_TEMP_DIR, &buf, n) > 0 else { return nil }
        let s = String(cString: buf)
        return s.isEmpty ? nil : s
    }

    /// ソケットの親フォルダが無ければ 0700 で作る（途中のフォルダも）。
    /// あれば持ち主を確かめる。自分（`uid`）のもの、または root の sticky なフォルダ（`/tmp` など）だけを使い、
    /// ほかは投げる（他人が先に作った `/tmp/codex-collab-<uid>` を使わない）。
    public static func ensureParentDirectory(of path: String, uid: uid_t = getuid()) throws {
        let dir = (path as NSString).deletingLastPathComponent
        guard !dir.isEmpty else { return }
        if !FileManager.default.fileExists(atPath: dir) {
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        }
        var st = stat()
        guard stat(dir, &st) == 0 else { throw SocketError.system("stat", errno) }
        let sharedSticky = st.st_uid == 0 && (st.st_mode & S_ISVTX) != 0
        guard (st.st_mode & S_IFMT) == S_IFDIR, st.st_uid == uid || sharedSticky else {
            throw SocketError.notOwned(dir)
        }
    }
}
