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
