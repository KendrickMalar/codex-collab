import Foundation
import Observation

/// 窓に出す 1 行。
public enum Entry: Equatable, Sendable {
    /// codex の発言（`item/agentMessage/delta` を itemId ごとに足し、`item/completed` の全文で置き換える）。
    case message(itemId: String, text: String)
    /// codex が流したコマンドと出力（`outputDelta` で足し、`item/completed` の `aggregatedOutput` で全文に置き換える。F-16）。
    case command(itemId: String, command: String, output: String, exitCode: Int?)
    /// 承認待ちの知らせ。
    case approval(text: String)
    /// 区切りの一言（承認の答え・終わりの理由など）。
    case marker(String)

    public var itemId: String? {
        switch self {
        case .message(let id, _), .command(let id, _, _, _): return id
        case .approval, .marker: return nil
        }
    }
}

/// 依頼 1 本の表示。
public struct JobFeed: Identifiable, Equatable, Sendable {
    public var id: String
    public var session: String
    public var startedAt: Date
    public var endedAt: Date?
    /// `running`・`needs_approval`・`completed`・`failed`・`interrupted`（JobStatus の生の値）。
    public var status: String
    public var entries: [Entry]

    public init(id: String, session: String, startedAt: Date, endedAt: Date? = nil,
                status: String = "running", entries: [Entry] = []) {
        self.id = id
        self.session = session
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.status = status
        self.entries = entries
    }

    public var isActive: Bool { status == "running" || status == "needs_approval" }
}

/// ソケットから届いた WireEvent を表示の形に畳む（純粋な reducer）。
///
/// - 1 件あたり O(1)（償却）: 依頼は id、行は itemId で引き、文字列はその場で足す。
/// - job_started を見ていない依頼の出来事（窓が依頼の途中で起きたとき）は、その場で依頼を作る。
/// - 知らない method・知らない item の種類・`unknown` の出来事は捨てる（N-6）。
/// - approval_resolved は approval_pending より先・job_ended の後に来てもよい（答えの区切りは知っている承認だけに出す）。
@MainActor
@Observable
public final class FeedModel {
    /// 同じ起動の間の全部の依頼（始まった順。F-18）。
    public private(set) var jobs: [JobFeed] = []
    /// 表示に効く出来事を 1 件畳むたびに 1 増える（画面の自動送りの合図）。
    public private(set) var revision = 0

    @ObservationIgnored private var jobIndex: [String: Int] = [:]
    @ObservationIgnored private var itemIndex: [String: [String: Int]] = [:]
    @ObservationIgnored private var pendingApprovals: [String: Set<String>] = [:]
    private var currentID: String?

    public init() {}

    /// 今動いている依頼（最後に始まった、終わっていないもの）。無ければ nil。
    public var current: JobFeed? {
        guard let id = currentID, let i = jobIndex[id] else { return nil }
        return jobs[i]
    }

    /// 動いている依頼が無い。
    public var isIdle: Bool { current == nil }

    public func job(_ id: String) -> JobFeed? {
        jobIndex[id].map { jobs[$0] }
    }

    public func apply(_ e: WireEvent) {
        guard e.kind != .unknown else { return }
        revision &+= 1
        switch e.kind {
        case .jobStarted:
            let i = ensureJob(e)
            if jobs[i].endedAt == nil { currentID = e.job }
        case .notification:
            guard let p = e.payload, let method = p["method"]?.stringValue else { return }
            applyNotification(method, p["params"] ?? .null, e)
        case .approvalPending:
            guard let p = e.payload else { return }
            let i = ensureJob(e)
            let aid = p["approvalId"]?.stringValue ?? UUID().uuidString
            pendingApprovals[e.job, default: []].insert(aid)
            var text = "codex が許可を求めています。Claude Code の会話で答えてください"
            if let c = p["command"]?.stringValue, !c.isEmpty { text += "\n" + c }
            else if let r = p["reason"]?.stringValue, !r.isEmpty { text += "\n" + r }
            jobs[i].entries.append(.approval(text: text))
            if jobs[i].endedAt == nil { jobs[i].status = "needs_approval" }
        case .approvalResolved:
            guard let i = jobIndex[e.job], let aid = e.payload?["approvalId"]?.stringValue,
                  pendingApprovals[e.job]?.remove(aid) != nil else { return }
            jobs[i].entries.append(.marker(Self.resolutionText(e.payload)))
            if jobs[i].endedAt == nil, pendingApprovals[e.job]?.isEmpty ?? true {
                jobs[i].status = "running"
            }
        case .jobEnded:
            let i = ensureJob(e)
            let status = e.payload?["status"]?.stringValue ?? "completed"
            jobs[i].status = status
            jobs[i].endedAt = e.at
            if let err = e.payload?["error"]?.stringValue, !err.isEmpty {
                jobs[i].entries.append(.marker(err))
            } else if status == "interrupted" {
                jobs[i].entries.append(.marker("止めました"))
            }
            if currentID == e.job {
                currentID = jobs.last(where: { $0.isActive })?.id
            }
        case .unknown:
            return
        }
    }

    // MARK: - 知らせ

    private func applyNotification(_ method: String, _ params: JSONValue, _ e: WireEvent) {
        switch method {
        case "item/agentMessage/delta":
            guard let item = params["itemId"]?.stringValue, let d = params["delta"]?.stringValue else { return }
            let i = ensureJob(e)
            if let j = itemIndex[e.job]?[item] {
                jobs[i].entries[j].appendText(d)
            } else {
                add(.message(itemId: item, text: d), job: i, e.job)
            }
        case "item/commandExecution/outputDelta":
            guard let item = params["itemId"]?.stringValue, let d = params["delta"]?.stringValue else { return }
            let i = ensureJob(e)
            if let j = itemIndex[e.job]?[item] {
                jobs[i].entries[j].appendText(d)
            } else {
                add(.command(itemId: item, command: "", output: d, exitCode: nil), job: i, e.job)
            }
        case "item/started":
            guard let item = params["item"], let id = item["id"]?.stringValue else { return }
            switch item["type"]?.stringValue {
            case "commandExecution":
                let i = ensureJob(e)
                guard itemIndex[e.job]?[id] == nil else { return }
                add(.command(itemId: id, command: item["command"]?.stringValue ?? "", output: "", exitCode: nil),
                    job: i, e.job)
            default:
                return
            }
        case "item/completed":
            guard let item = params["item"], let id = item["id"]?.stringValue else { return }
            switch item["type"]?.stringValue {
            case "agentMessage":
                let i = ensureJob(e)
                let text = item["text"]?.stringValue
                if let j = itemIndex[e.job]?[id] {
                    if let text { jobs[i].entries[j] = .message(itemId: id, text: text) }
                } else if let text, !text.isEmpty {
                    add(.message(itemId: id, text: text), job: i, e.job)
                }
            case "commandExecution":
                let i = ensureJob(e)
                let exit = item["exitCode"]?.intValue
                let full = item["aggregatedOutput"]?.stringValue
                if let j = itemIndex[e.job]?[id], case .command(_, let cmd, let partial, _) = jobs[i].entries[j] {
                    let command = cmd.isEmpty ? (item["command"]?.stringValue ?? "") : cmd
                    jobs[i].entries[j] = .command(itemId: id, command: command, output: full ?? partial, exitCode: exit)
                } else {
                    add(.command(itemId: id, command: item["command"]?.stringValue ?? "",
                                 output: full ?? "", exitCode: exit), job: i, e.job)
                }
            default:
                return
            }
        default:
            return
        }
    }

    // MARK: - 下回り

    private func ensureJob(_ e: WireEvent) -> Int {
        if let i = jobIndex[e.job] { return i }
        jobs.append(JobFeed(id: e.job, session: e.session, startedAt: e.at))
        let i = jobs.count - 1
        jobIndex[e.job] = i
        if e.kind != .jobEnded { currentID = e.job }
        return i
    }

    private func add(_ entry: Entry, job i: Int, _ jobID: String) {
        jobs[i].entries.append(entry)
        if let item = entry.itemId { itemIndex[jobID, default: [:]][item] = jobs[i].entries.count - 1 }
    }

    private static func resolutionText(_ p: JSONValue?) -> String {
        let decision = p?["decision"]?.stringValue
        switch p?["by"]?.stringValue {
        case "user": return decision == "accept" ? "許可されました" : "断られました"
        case "timeout": return "答えが無いまま時間が過ぎたので断りました"
        default: return decision == "accept" ? "許可されました" : "依頼が終わったので断りました"
        }
    }
}

extension Entry {
    /// 発言・出力の末尾に足す。足す前に自分を一度空にして、文字列の参照を 1 つにする（その場で足せる）。
    mutating func appendText(_ d: String) {
        switch self {
        case .message(let id, var t):
            self = .marker("")
            t += d
            self = .message(itemId: id, text: t)
        case .command(let id, let c, var o, let x):
            self = .marker("")
            o += d
            self = .command(itemId: id, command: c, output: o, exitCode: x)
        case .approval, .marker:
            return
        }
    }
}
