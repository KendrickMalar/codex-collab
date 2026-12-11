import Foundation

public struct JobRequest: Codable, Sendable, Equatable {
    public var prompt: String
    public var cwd: String
    public var write: Bool
    public init(prompt: String, cwd: String, write: Bool) {
        self.prompt = prompt
        self.cwd = cwd
        self.write = write
    }
}

public enum JobStatus: String, Codable, Sendable {
    case running
    case needsApproval = "needs_approval"
    case completed, failed, interrupted
}

public struct PendingApproval: Codable, Sendable, Equatable {
    public var approvalId: String
    /// `command`（コマンドの実行・通信）か `fileChange`（ファイルの書き換え）。
    public var kind: String
    public var command: String?
    public var cwd: String?
    public var reason: String?
    /// fileChange: 書き換えるファイル（`item/started` の `changes[].path`）。分からなければ nil。
    public var files: [String]?
    /// fileChange: この下への書き込みを（この会話の間）まとめて許すよう求めているフォルダ。
    public var grantRoot: String?
    /// command: 通信の許可を求めている相手（`<protocol>://<host>`。`networkApprovalContext` から）。
    public var network: String?

    public init(approvalId: String, kind: String, command: String? = nil, cwd: String? = nil,
                reason: String? = nil, files: [String]? = nil, grantRoot: String? = nil, network: String? = nil) {
        self.approvalId = approvalId
        self.kind = kind
        self.command = command
        self.cwd = cwd
        self.reason = reason
        self.files = files
        self.grantRoot = grantRoot
        self.network = network
    }

    /// 利用者に見せる短い説明（コマンド → 通信の相手 → ファイル → 理由 → 種類の順に、あるもの）。
    public var summary: String {
        if let c = command, !c.isEmpty { return c }
        if let n = network, !n.isEmpty { return "通信: " + n }
        if let f = files, !f.isEmpty { return "書き換え: " + f.joined(separator: ", ") }
        if let g = grantRoot, !g.isEmpty { return "書き込み: " + g + " の下" }
        if let r = reason, !r.isEmpty { return r }
        return kind
    }
}

public struct JobSnapshot: Codable, Sendable, Equatable {
    public var jobId: String
    public var status: JobStatus
    public var approval: PendingApproval?
    public var finalMessage: String?
    public var error: String?
    public var recentActivity: [String]
}

public enum JobError: Error, Sendable, Equatable {
    /// その approvalId の承認待ちは無い（答え済み・時間切れ・別の依頼のもの）。
    case unknownApproval(String)
}

/// codex への依頼 1 本（thread/start → turn/start → 知らせ → 承認 → 最後の答え）。
///
/// 握手（`initialize` → `initialized`）と `client.start()` は `run()` が行う。
/// 呼ぶ側は起こしていない `AppServerClient` を渡し、`run()` を 1 回呼ぶ。
/// `run()` は依頼が終わり、client を止めてから返る。
public actor Job {
    public nonisolated let id: String
    public nonisolated let session: String
    private let client: AppServerClient
    private let request: JobRequest
    private let clientVersion: String
    private let events: @Sendable (WireEvent) -> Void
    private let approvalTimeout: Duration

    private struct Approval {
        var pending: PendingApproval
        var requestId: JSONValue
        var timeoutTask: Task<Void, Never>?
    }

    private var started = false
    private var terminal: JobStatus?
    private var threadId: String?
    private var turnId: String?
    private var interruptRequested = false
    private var approvals: [Approval] = []
    private var approvalCounter = 0
    private var lastAgentMessage: String?
    private var lastError: String?
    private var errorText: String?
    private var activity: [String] = []
    /// `item/started` の fileChange の書き換え先（itemId → パス）。承認の頼みに添える。
    private var fileChanges: [String: [String]] = [:]
    private var waiters: [UUID: CheckedContinuation<JobSnapshot, Never>] = [:]

    public init(id: String, session: String, client: AppServerClient, request: JobRequest,
                clientVersion: String = "0.0.0",
                events: @escaping @Sendable (WireEvent) -> Void,
                approvalTimeout: Duration = .seconds(1800)) {
        self.id = id
        self.session = session
        self.client = client
        self.request = request
        self.clientVersion = clientVersion
        self.events = events
        self.approvalTimeout = approvalTimeout
    }

    // MARK: - 公開

    public func run() async {
        guard !started else { return }
        started = true
        // run() の前に shutdown された（終わっている）なら、codex を起こさない。
        guard terminal == nil else { return }
        emit(.jobStarted, ["prompt": .string(request.prompt), "cwd": .string(request.cwd), "write": .bool(request.write)])
        do {
            try await client.start()
        } catch {
            await finish(.failed, error: "codex を起こせませんでした: \(error)")
            return
        }
        // start を待つ間に shutdown された。
        if terminal != nil {
            await client.stop()
            return
        }
        let stream = client.inbound
        let consumer = Task {
            for await m in stream { await self.handle(m) }
            await self.inboundEnded()
        }
        do {
            _ = try await client.request("initialize", [
                "clientInfo": ["name": "codex-collab", "version": .string(clientVersion)],
            ])
            try await client.notify("initialized")
            let ts = try await client.request("thread/start", [
                "cwd": .string(request.cwd),
                "sandbox": request.write ? "workspace-write" : "read-only",
                "approvalPolicy": request.write ? "on-request" : "never",
                "ephemeral": true,
            ])
            guard let tid = ts["thread"]?["id"]?.stringValue else {
                throw AppServerError.encoding("thread/start の答えに thread.id がありません")
            }
            threadId = tid
            let tr = try await client.request("turn/start", [
                "threadId": .string(tid),
                "input": [["type": "text", "text": .string(request.prompt)]],
            ])
            if turnId == nil, let u = tr["turn"]?["id"]?.stringValue { turnId = u }
            if interruptRequested && terminal == nil { await sendInterrupt() }
        } catch {
            if terminal == nil { await finish(.failed, error: Self.describe(error)) }
        }
        await consumer.value
    }

    /// 状態が running でなくなるか、timeout（1〜55 秒に丸める）で返す。
    public func wait(timeout: Duration = .seconds(45)) async -> JobSnapshot {
        if status != .running { return snapshot() }
        let secs = min(max(Self.seconds(timeout), 1), 55)
        let key = UUID()
        return await withCheckedContinuation { cont in
            waiters[key] = cont
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(secs))
                await self?.timeoutWaiter(key)
            }
        }
    }

    /// 今の状態を待たずに返す。
    public func peek() -> JobSnapshot { snapshot() }

    public func answer(approvalId: String, accept: Bool) async throws {
        guard approvals.contains(where: { $0.pending.approvalId == approvalId }) else {
            throw JobError.unknownApproval(approvalId)
        }
        await resolve(approvalId, decision: accept ? "accept" : "decline", by: "user")
    }

    /// 承認待ちを断り、turn を止めるよう頼む。終わりは `turn/completed`（interrupted）で来る。
    public func interrupt() async {
        guard terminal == nil else { return }
        await declineAll(by: "interrupt")
        guard turnId != nil else { interruptRequested = true; return }
        await sendInterrupt()
    }

    /// 承認待ちを断り、走っていれば turn を止め、client を止める。何度呼んでもよい。
    public func shutdown() async {
        await declineAll(by: "shutdown")
        if terminal == nil, let tid = threadId, let uid = turnId {
            let c = client
            Task { _ = try? await c.request("turn/interrupt", ["threadId": .string(tid), "turnId": .string(uid)]) }
            // turn/completed を少しだけ待つ（最大 2 秒）。
            for _ in 0..<40 where terminal == nil {
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
        if terminal == nil {
            await finish(.interrupted, error: "依頼を止めました（終了）")
        } else {
            await client.stop()
        }
    }

    // MARK: - 内部

    private var status: JobStatus {
        if let terminal { return terminal }
        return approvals.isEmpty ? .running : .needsApproval
    }

    private func snapshot() -> JobSnapshot {
        JobSnapshot(jobId: id, status: status, approval: approvals.first?.pending,
                    finalMessage: lastAgentMessage, error: errorText, recentActivity: activity)
    }

    private func handle(_ m: RPCInbound) async {
        switch m {
        case .response:
            break
        case .notification(let method, let params):
            emit(.notification, ["method": .string(method), "params": params])
            await handleNotification(method, params)
        case .serverRequest(let rid, let method, let params):
            switch method {
            case "item/commandExecution/requestApproval":
                addApproval(rid, kind: "command", params: params)
            case "item/fileChange/requestApproval":
                addApproval(rid, kind: "fileChange", params: params)
            case "item/permissions/requestApproval":
                // 権限の追加は扱わない。何も許さない答え（断り）を返す。
                note("権限の追加を断りました")
                await client.respond(id: rid, result: ["permissions": [:], "scope": "turn"])
            case "item/tool/requestUserInput":
                // codex から利用者への問いは扱わない。答えなしで返す（断り）。
                note("codex からの問いに答えずに返しました")
                await client.respond(id: rid, result: ["answers": [:]])
            default:
                await client.respondError(id: rid, code: -32601, message: "method not supported: \(method)")
            }
        }
    }

    private func handleNotification(_ method: String, _ params: JSONValue) async {
        // 終わった後の知らせは生のまま流すだけで、状態は変えない。
        guard terminal == nil else { return }
        switch method {
        case "turn/started":
            if turnId == nil, let u = params["turn"]?["id"]?.stringValue { turnId = u }
        case "item/started":
            guard let item = params["item"] else { return }
            switch item["type"]?.stringValue {
            case "commandExecution":
                note("コマンド: " + (item["command"]?.stringValue ?? ""))
            case "fileChange":
                let paths = item["changes"]?.arrayValue?.compactMap { $0["path"]?.stringValue } ?? []
                if let iid = item["id"]?.stringValue { fileChanges[iid] = paths }
                note("ファイル変更" + (paths.isEmpty ? "" : ": " + paths.joined(separator: ", ")))
            default: break
            }
        case "item/completed":
            guard let item = params["item"], item["type"]?.stringValue == "agentMessage",
                  let text = item["text"]?.stringValue else { return }
            lastAgentMessage = text
            note("発言: " + String(text.prefix(60)))
        case "error":
            let msg = params["error"]?["message"]?.stringValue ?? params["message"]?.stringValue ?? "不明なエラー"
            lastError = msg
            note("エラー: " + msg)
        case "turn/completed":
            guard let turn = params["turn"] else { return }
            if let mine = turnId, let theirs = turn["id"]?.stringValue, mine != theirs { return }
            let st: JobStatus
            switch turn["status"]?.stringValue {
            case "interrupted": st = .interrupted
            case "failed": st = .failed
            default: st = .completed
            }
            let err = st == .failed ? (turn["error"]?["message"]?.stringValue ?? lastError ?? "codex の依頼が失敗しました") : nil
            await finish(st, error: err)
        default:
            break // 知らない知らせは捨てる（N-6）
        }
    }

    private func addApproval(_ rid: JSONValue, kind: String, params: JSONValue) {
        approvalCounter += 1
        let aid = "\(id)-a\(approvalCounter)"
        if terminal != nil {
            emit(.approvalResolved, ["approvalId": .string(aid), "decision": "decline", "by": "ended"])
            let c = client
            Task { await c.respond(id: rid, result: ["decision": "decline"]) }
            return
        }
        var network: String?
        if let ctx = params["networkApprovalContext"], let host = ctx["host"]?.stringValue, !host.isEmpty {
            network = ctx["protocol"]?.stringValue.map { "\($0)://\(host)" } ?? host
        }
        let files = params["itemId"]?.stringValue.flatMap { fileChanges[$0] }
        let p = PendingApproval(approvalId: aid, kind: kind,
                                command: params["command"]?.stringValue,
                                cwd: params["cwd"]?.stringValue,
                                reason: params["reason"]?.stringValue,
                                files: kind == "fileChange" ? files.flatMap { $0.isEmpty ? nil : $0 } : nil,
                                grantRoot: params["grantRoot"]?.stringValue,
                                network: network)
        let limit = approvalTimeout
        let t = Task { [weak self] in
            try? await Task.sleep(for: limit)
            if Task.isCancelled { return }
            await self?.resolve(aid, decision: "decline", by: "timeout")
        }
        approvals.append(Approval(pending: p, requestId: rid, timeoutTask: t))
        note("承認待ち: " + p.summary)
        emit(.approvalPending, Self.json(p))
        notifyWaiters()
    }

    private func resolve(_ aid: String, decision: String, by: String) async {
        guard let i = approvals.firstIndex(where: { $0.pending.approvalId == aid }) else { return }
        let a = approvals.remove(at: i)
        a.timeoutTask?.cancel()
        note("承認の答え: \(decision)")
        emit(.approvalResolved, ["approvalId": .string(aid), "decision": .string(decision), "by": .string(by)])
        await client.respond(id: a.requestId, result: ["decision": .string(decision)])
    }

    private func declineAll(by: String) async {
        for aid in approvals.map(\.pending.approvalId) {
            await resolve(aid, decision: "decline", by: by)
        }
    }

    private func sendInterrupt() async {
        guard let tid = threadId, let uid = turnId else { return }
        _ = try? await client.request("turn/interrupt", ["threadId": .string(tid), "turnId": .string(uid)])
    }

    private func inboundEnded() async {
        if terminal == nil {
            await finish(.failed, error: "codex が途中で終わりました")
        }
    }

    /// 終わりにする（1 回だけ効く）。待ち手を起こし、job_ended を出し、client を止める。
    private func finish(_ st: JobStatus, error: String?) async {
        guard terminal == nil else { return }
        terminal = st
        errorText = error
        for a in approvals { a.timeoutTask?.cancel() }
        let leftover = approvals
        approvals = []
        for a in leftover {
            emit(.approvalResolved, ["approvalId": .string(a.pending.approvalId), "decision": "decline", "by": "ended"])
        }
        for a in leftover {
            await client.respond(id: a.requestId, result: ["decision": "decline"])
        }
        notifyWaiters()
        emit(.jobEnded, Self.json(snapshot()))
        await client.stop()
    }

    private func notifyWaiters() {
        guard status != .running else { return }
        let s = snapshot()
        let ws = waiters
        waiters = [:]
        for (_, c) in ws { c.resume(returning: s) }
    }

    private func timeoutWaiter(_ key: UUID) {
        waiters.removeValue(forKey: key)?.resume(returning: snapshot())
    }

    private func note(_ line: String) {
        let one = line.replacingOccurrences(of: "\n", with: " ")
        activity.append(one.count > 120 ? String(one.prefix(120)) + "…" : one)
        if activity.count > 5 { activity.removeFirst(activity.count - 5) }
    }

    private func emit(_ kind: WireEvent.Kind, _ payload: JSONValue?) {
        events(WireEvent(session: session, job: id, kind: kind, payload: payload))
    }

    private static func json<T: Encodable>(_ v: T) -> JSONValue? {
        guard let d = try? JSONEncoder().encode(v) else { return nil }
        return try? JSONDecoder().decode(JSONValue.self, from: d)
    }

    private static func seconds(_ d: Duration) -> Double {
        let c = d.components
        return Double(c.seconds) + Double(c.attoseconds) / 1e18
    }

    private static func describe(_ error: Error) -> String {
        switch error {
        case AppServerError.rpc(let e): return "codex がエラーを返しました: \(e.message)"
        case AppServerError.exited(let status, _): return "codex が途中で終わりました（終了 \(status)）"
        case AppServerError.encoding(let s): return s
        default: return "\(error)"
        }
    }
}
