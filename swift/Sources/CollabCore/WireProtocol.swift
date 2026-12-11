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

/// ウィンドウのソケットの置き場。
public enum WindowSocket {
    /// sockaddr_un の sun_path（104 バイト、終端の NUL を含む）に収まる長さの上限（これ未満）。
    public static let maxPathBytes = 104

    /// `${CLAUDE_PLUGIN_DATA}/window.sock`。長すぎる・無いときは `${TMPDIR:-/tmp}/codex-collab-<uid>.sock`、
    /// それも長すぎれば `/tmp/codex-collab-<uid>.sock`。
    public static func path(environment: [String: String] = ProcessInfo.processInfo.environment,
                            uid: uid_t = getuid()) -> String {
        if let data = environment["CLAUDE_PLUGIN_DATA"], !data.isEmpty {
            let p = (data as NSString).appendingPathComponent("window.sock")
            if p.utf8.count < maxPathBytes { return p }
        }
        let name = "codex-collab-\(uid).sock"
        if let tmp = environment["TMPDIR"], !tmp.isEmpty {
            let p = (tmp as NSString).appendingPathComponent(name)
            if p.utf8.count < maxPathBytes { return p }
        }
        return "/tmp/\(name)"
    }

    /// ソケットの親フォルダが無ければ 0700 で作る（途中のフォルダも）。
    public static func ensureParentDirectory(of path: String) throws {
        let dir = (path as NSString).deletingLastPathComponent
        guard !dir.isEmpty, !FileManager.default.fileExists(atPath: dir) else { return }
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }
}
