import CollabCore
import Foundation
import MCP

/// MCP の道具 4 つ（codex_start・codex_wait・codex_approve・codex_interrupt）の本体。
///
/// 依頼は同時に 1 本だけ。終わった依頼も jobId で読める（プロセスの間だけ）。
/// codex の健全さは codex_start のたびに確かめる（結果は覚えない。入れ替え・ログアウトに追従するため）。
public actor ToolHost {
    public nonisolated let session: String
    private let environment: [String: String]
    private let locator: CodexLocator
    private let defaultCwd: String
    private let approvalTimeout: Duration
    private let events: @Sendable (WireEvent) -> Void
    private var jobs: [String: Job] = [:]
    private var activeId: String?
    /// codex_start が枠を確保して確かめている間 true。
    private var starting = false

    public init(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        locator: CodexLocator? = nil,
        defaultCwd: String = FileManager.default.currentDirectoryPath,
        session: String = ToolHost.shortId("s-"),
        approvalTimeout: Duration = .seconds(1800),
        events: @escaping @Sendable (WireEvent) -> Void = { _ in }
    ) {
        self.environment = environment
        self.locator = locator ?? CodexLocator(
            environment: environment,
            fileExists: { FileManager.default.isExecutableFile(atPath: $0) },
            home: environment["HOME"] ?? NSHomeDirectory())
        self.defaultCwd = defaultCwd
        self.session = session
        self.approvalTimeout = approvalTimeout
        self.events = events
    }

    public static func shortId(_ prefix: String) -> String {
        prefix + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8).lowercased()
    }

    // MARK: - 道具の定義

    public static let tools: [Tool] = [
        Tool(
            name: "codex_start",
            description: """
            codex に依頼を 1 本始め、jobId を返す。結果は codex_wait で受け取る。依頼は同時に 1 本だけ。\
            write は利用者が書き込みを明示したときだけ true（既定 false＝読むだけ）。\
            cwd を省くと MCP サーバーの作業フォルダで動く。
            """,
            inputSchema: schema([
                "prompt": ["type": "string", "description": "codex への依頼文"],
                "cwd": ["type": "string", "description": "作業フォルダの絶対パス（省略可）"],
                "write": ["type": "boolean", "description": "書き込みを許すか（既定 false）"],
            ], required: ["prompt"])),
        Tool(
            name: "codex_wait",
            description: """
            依頼の状態を待って返す（running でなくなるか timeoutSeconds で返る。既定 45 秒、1〜55 秒）。\
            running が返ったら、もう一度 codex_wait を呼ぶ。\
            needs_approval が返ったら、approval の中身を利用者に平易に示して AskUserQuestion で聞き、codex_approve で返す。\
            示すもの: command（流すコマンド）、network（通信の相手）、files（書き換えるファイル。kind が fileChange のとき）、\
            grantRoot（この下への書き込みをまとめて許すよう求めているフォルダ）、reason（codex の言う理由）。あるものを全部、そのまま見せる。\
            利用者に聞かずに accept しない。\
            completed なら finalMessage が codex の答え。failed・interrupted なら error を見る。
            """,
            inputSchema: schema([
                "jobId": ["type": "string"],
                "timeoutSeconds": ["type": "number", "description": "待つ秒数（1〜55、既定 45）"],
            ], required: ["jobId"])),
        Tool(
            name: "codex_approve",
            description: """
            codex の承認待ちに、利用者の答えを返す。必ず AskUserQuestion で利用者に聞いてから呼ぶ。\
            聞くときは、何を許すのか（command・network・files・grantRoot のうちあるもの）と reason を平易に示す。\
            decision は accept（許す）か decline（断る）。返事の後は codex_wait で続きを待つ。
            """,
            inputSchema: schema([
                "jobId": ["type": "string"],
                "approvalId": ["type": "string"],
                "decision": ["type": "string", "enum": ["accept", "decline"]],
            ], required: ["jobId", "approvalId", "decision"])),
        Tool(
            name: "codex_interrupt",
            description: "依頼を止める。承認待ちは断られる。止まったかは codex_wait で確かめる。",
            inputSchema: schema(["jobId": ["type": "string"]], required: ["jobId"])),
    ]

    private static func schema(_ props: [String: Value], required: [String]) -> Value {
        .object([
            "type": "object",
            "properties": .object(props),
            "required": .array(required.map { .string($0) }),
        ])
    }

    // MARK: - 呼び出し

    /// 道具を 1 つ呼ぶ。知らない道具なら nil（呼ぶ側が扱う）。誤りは isError の結果で返す。
    public func call(name: String, arguments: [String: Value]?) async -> CallTool.Result? {
        let args = arguments ?? [:]
        switch name {
        case "codex_start": return await start(args)
        case "codex_wait": return await wait(args)
        case "codex_approve": return await approve(args)
        case "codex_interrupt": return await interrupt(args)
        default: return nil
        }
    }

    /// 走っている依頼を全部止める（SIGTERM・標準入力の終わりで呼ぶ）。何度呼んでもよい。
    public func shutdownAll() async {
        let all = Array(jobs.values)
        for job in all { await job.shutdown() }
        activeId = nil
    }

    /// 依頼を止める（ウィンドウの「止める」から）。知らない jobId なら false。
    @discardableResult
    public func interrupt(jobId: String) async -> Bool {
        guard let job = jobs[jobId] else { return false }
        await job.interrupt()
        return true
    }

    private func start(_ args: [String: Value]) async -> CallTool.Result {
        guard let prompt = args["prompt"]?.stringValue,
              !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return Self.error("prompt（依頼文）を文字列で渡してください。")
        }
        if let c = args["cwd"], c.stringValue == nil {
            return Self.error("cwd は作業フォルダの絶対パスを文字列で渡してください。")
        }
        let cwd = args["cwd"]?.stringValue ?? defaultCwd
        guard cwd.hasPrefix("/") else {
            return Self.error("作業フォルダは絶対パスで渡してください: \(cwd)")
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: cwd, isDirectory: &isDir), isDir.boolValue else {
            return Self.error("作業フォルダが見つかりません: \(cwd)")
        }
        if let w = args["write"], w.boolValue == nil {
            return Self.error("write は true か false で渡してください。")
        }
        let write = args["write"]?.boolValue ?? false
        if write, Self.isTooBroadForWrite(cwd, home: environment["HOME"] ?? NSHomeDirectory()) {
            return Self.error("この場所では書き換えを頼めません。作業用のフォルダを指定してください")
        }
        // 枠の確保は await の前に同期で行う（actor の再入で 2 本が通らないように）。
        // 確保中の別の start は、確かめ終わるまで「動いています」で断る。
        guard !starting else { return Self.busy(nil) }
        starting = true
        defer { starting = false }
        if await hasActiveJob() { return Self.busy(activeId) }
        let health = await locator.checkHealth()
        guard case .ok(let url, _) = health else {
            return Self.error(locator.userMessage(health) ?? "Codex を使えません。")
        }
        let id = Self.shortId("job-")
        let client = AppServerClient(executable: url, environment: environment)
        let job = Job(id: id, session: session, client: client,
                      request: JobRequest(prompt: prompt, cwd: cwd, write: write),
                      clientVersion: collabVersion, events: events,
                      approvalTimeout: approvalTimeout)
        jobs[id] = job
        activeId = id
        Task { await job.run() }
        return Self.ok(["jobId": id])
    }

    private func wait(_ args: [String: Value]) async -> CallTool.Result {
        let job: Job
        switch lookup(args) { case .success(let j): job = j; case .failure(let e): return e.result }
        var timeout = Duration.seconds(45)
        if let t = args["timeoutSeconds"] {
            guard let secs = t.doubleValue ?? t.intValue.map(Double.init), secs.isFinite else {
                return Self.error("timeoutSeconds は数で渡してください。")
            }
            timeout = .milliseconds(Int64(min(max(secs, 1), 55) * 1000))
        }
        return Self.snapshot(await job.wait(timeout: timeout))
    }

    private func approve(_ args: [String: Value]) async -> CallTool.Result {
        let job: Job
        switch lookup(args) { case .success(let j): job = j; case .failure(let e): return e.result }
        guard let aid = args["approvalId"]?.stringValue else {
            return Self.error("approvalId を文字列で渡してください。")
        }
        let accept: Bool
        switch args["decision"]?.stringValue {
        case "accept": accept = true
        case "decline": accept = false
        default: return Self.error("decision は accept か decline で渡してください。")
        }
        do {
            try await job.answer(approvalId: aid, accept: accept)
        } catch {
            return Self.error("承認待ち \(aid) はありません（答え済み・時間切れ・別の依頼のもの）。codex_wait で今の状態を確かめてください。")
        }
        return Self.snapshot(await job.peek())
    }

    private func interrupt(_ args: [String: Value]) async -> CallTool.Result {
        let job: Job
        switch lookup(args) { case .success(let j): job = j; case .failure(let e): return e.result }
        await job.interrupt()
        return Self.snapshot(await job.peek())
    }

    // MARK: - 内部

    private struct ToolError: Error { let result: CallTool.Result }

    private func lookup(_ args: [String: Value]) -> Result<Job, ToolError> {
        guard let id = args["jobId"]?.stringValue else {
            return .failure(ToolError(result: Self.error("jobId を文字列で渡してください。")))
        }
        guard let job = jobs[id] else {
            return .failure(ToolError(result: Self.error("依頼 \(id) はありません。codex_start が返した jobId を渡してください。")))
        }
        return .success(job)
    }

    private func hasActiveJob() async -> Bool {
        guard let id = activeId, let job = jobs[id] else { return false }
        switch await job.peek().status {
        case .running, .needsApproval: return true
        default:
            if activeId == id { activeId = nil }
            return false
        }
    }

    /// 書き込みを頼むには広すぎる場所（`/` と利用者のホーム。シンボリックリンクを解き、整えてから比べる）。
    static func isTooBroadForWrite(_ cwd: String, home: String) -> Bool {
        func norm(_ p: String) -> String {
            let s = URL(fileURLWithPath: p).standardizedFileURL.resolvingSymlinksInPath().path
            return s.count > 1 && s.hasSuffix("/") ? String(s.dropLast()) : s
        }
        let c = norm(cwd)
        return c == "/" || (!home.isEmpty && c == norm(home))
    }

    private static func busy(_ id: String?) -> CallTool.Result {
        error("いま別の依頼が動いています\(id.map { "（\($0)）" } ?? "")。codex_wait で終わりを待つか、codex_interrupt で止めてから始めてください。")
    }

    private static func error(_ text: String) -> CallTool.Result {
        .init(content: [.text(text: text, annotations: nil, _meta: nil)], isError: true)
    }

    private static func ok(_ object: [String: String]) -> CallTool.Result {
        let d = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
        return .init(content: [.text(text: String(decoding: d, as: UTF8.self), annotations: nil, _meta: nil)], isError: false)
    }

    static func snapshot(_ s: JobSnapshot) -> CallTool.Result {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let d = (try? enc.encode(s)) ?? Data("{}".utf8)
        return .init(content: [.text(text: String(decoding: d, as: UTF8.self), annotations: nil, _meta: nil)], isError: false)
    }
}
