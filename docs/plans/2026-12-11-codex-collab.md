# codex-collab（Claude Code × codex 協調プラグイン）実装計画

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

## Context

非エンジニアの経営者に、Claude Code の会話の 1 行（`/plugin install KendrickMalar/codex-collab`）で「codex への依頼」「codex の作業をリアルタイムで見る SwiftUI ウィンドウ」「スキル化・サブエージェント化の提案」を配りたい。要件は grill-me で決め切った（2026-12-11）。この計画はその要件を、公開リポジトリ上のプラグインとして作る手順。最初に配り方の前提（1 行導入・署名なしで動く）を試作で確かめ、崩れたら止まる。

**Goal:** `/plugin install KendrickMalar/codex-collab` だけで、codex への依頼・承認の会話での確認・ウィンドウでの実況・提案の促しが動くプラグインを公開する。

**Architecture:** プラグインに Swift 製の stdio MCP サーバー `collab-mcp` を同梱。`collab-mcp` が `codex app-server` を子プロセスで起こし JSON-RPC（改行区切り）で依頼。知らせは UNIX ソケットで SwiftUI の `CodexCollab.app`（ソケットの待ち手）へ流す。hook も同じバイナリの副コマンドで実装（Node・Python 不要）。

**Tech Stack:** Swift 6（SwiftPM、`swift-tools-version:6.1`）、`modelcontextprotocol/swift-sdk` 0.12.1（`StdioTransport`）、SwiftUI＋Observation（macOS 14）、swift-testing、GitHub Actions（macOS runner）、ad-hoc 署名。

**Spec:** KunoEnvCore `docs/spec/codex-collab/requirements.md`（ブランチ `docs/codex-collab-grill`、未コミット）。

## Global Constraints

- macOS 14 以上・Apple Silicon（arm64 のみ）。codex-cli 0.171.0 以上。
- 利用者の Mac に Node・Python・Xcode を求めない（N-7）。同梱物はビルド済み・ad-hoc 署名（`codesign -s -`）。
- 利用者のファイル（`~/.claude/CLAUDE.md`・`~/.claude/settings.json`）を書かない（F-2・A-4）。状態は `${CLAUDE_PLUGIN_DATA}` だけに書く。
- codex のログイン情報・API キーを読まない・書かない・記録しない（N-3）。ログインの確かめは `codex login status` の終了コードだけ。
- 外へ通信しない（N-4）。ウィンドウはソケットだけ。
- codex の権限の既定は `sandbox: "read-only"` ＋ `approvalPolicy: "never"`。書き込みは `write: true` のときだけ `"workspace-write"` ＋ `"on-request"`（F-10・F-11）。
- `ephemeral: true` 固定（F-12）。同時の依頼は 1 本（F-13）。
- 知らない知らせ・知らない欄は捨てて続ける（N-6）。
- 名前: リポジトリ `KendrickMalar/codex-collab`、プラグイン `collab`、コマンド `/collab:setup`・`/collab:ask`、エージェント `codex-worker`、MCP の道具は `codex_start`・`codex_wait`・`codex_approve`・`codex_interrupt`。
- 利用者に見える文は日本語・平易（N-1）。
- コミットに AI 帰属行を付けない。main 直コミット禁止（feature branch → `--no-ff`）。

## Review Focus

1. **GUI から起きた Claude Code の PATH に codex が無い**（デスクトップアプリは `~/.local/bin` 等を持たないことがある）→ 既知の置き場を順に探して見つける。見つからなければ会話で平易に案内。Task 3 に試験。
2. **承認の問いに答えないまま会話が閉じる／放置**→ MCP サーバー終了時と 30 分経過で `decline` を返し、codex を止める。Task 4 に試験。
3. **ウィンドウが無い・落ちた・ソケットが古い**→ 依頼は続く（N-5）。古いソケットファイルは消して待ち直す。Task 6 に試験。
4. **Claude Code のセッションが 2 つ同時**→ MCP サーバーが 2 つ。ウィンドウは両方の依頼をまとめて表示、止める操作は持ち主へ返る。Task 6 に試験。
5. **`outputDelta` の欠け**（7.1 節 5）→ `item/completed` の全文で置き換える。Task 7 に試験。

---

## 置き場とファイル構成

公開リポジトリ `KendrickMalar/codex-collab`（ローカル `~/Code/codex-collab`）。

```
.claude-plugin/plugin.json          name: collab, version
.claude-plugin/marketplace.json     Task 1 で要否を確かめる（単一プラグインの直接導入）
.mcp.json                           collab → ${CLAUDE_PLUGIN_ROOT}/dist/collab-mcp serve
hooks/hooks.json                    SessionStart / UserPromptSubmit → dist/collab-mcp hook <名>
commands/setup.md, commands/ask.md
agents/codex-worker.md
prompts/session-start.md            提案の指示（日本語。hook が読み込んで差し込む）
prompts/nudge.md                    念押しの一言
dist/collab-mcp                     同梱物（CI が入れる）
dist/CodexCollab.app
swift/Package.swift
swift/Sources/CollabCore/           純粋な部品（試験の中心）
  JSONLine.swift                    改行区切り JSON の読み書き
  CodexLocator.swift                codex の場所と版
  AppServerClient.swift             JSON-RPC の相関・知らせ・サーバーからの頼み
  Job.swift                         依頼 1 本の状態機械
  WireProtocol.swift                MCP サーバー ⇄ ウィンドウの封筒
  Hooks.swift                       hook の判定と出力
swift/Sources/collab-mcp/           main.swift（serve / hook の振り分け）、Tools.swift、WindowLink.swift
swift/Sources/CodexCollab/          SwiftUI アプリ（App, FeedModel, Views, SocketServer）
swift/Tests/CollabCoreTests/, swift/Tests/CodexCollabTests/
swift/Tests/Fixtures/               実測の知らせ（Task 1 で録る）、fake-app-server.sh
scripts/build-dist.sh               release ビルド → .app 組み立て → ad-hoc 署名 → dist/
.github/workflows/release.yml
docs/plans/2026-12-11-codex-collab.md   この計画の写し
README.md                           日本語。導入 1 行と GUI 手順
```

---

### Task 0: 要件書の確定

**Files:** KunoEnvCore `docs/spec/codex-collab/requirements.md`（worktree `codex-collab-grill`）

- [ ] **Step 1:** 要件書の差分をコミット（`docs(codex-collab): grill-me の決定を要件書へ反映`）。
- [ ] **Step 2:** main worktree で `git merge --no-ff docs/codex-collab-grill`。push は本人に確かめてから。

### Task 1: 配り方の試作（関門。A-8・A-9）

崩れたら Task 2 以降に進まず報告する。

**Files:** Create: リポジトリ一式の最小形（`plugin.json`、`.mcp.json`、`swift/Package.swift`、`swift/Sources/collab-mcp/main.swift` に道具 `ping` 1 つ、`scripts/build-dist.sh`、`dist/`）、`swift/Tests/Fixtures/*`

- [ ] **Step 1:** 本人の確認を得て `gh repo create KendrickMalar/codex-collab --public`、clone、feature branch `feat/spike-distribution`。
- [ ] **Step 2:** `codex app-server generate-json-schema --out swift/Tests/Fixtures/schema-0.171.0` を流し、次の名前と形を確かめて `docs/protocol-notes.md` に書く: `thread/start` の `cwd`・`sandbox`・`approvalPolicy`・`ephemeral`、`turn/start` の `input`、承認のサーバーからの頼み（見込み `item/commandExecution/requestApproval`・`item/fileChange/requestApproval`）と返事の `decision` の値、`turn/interrupt`、`codex login status` の終了コード。
- [ ] **Step 3:** 要件書 7.1 節 4・5 と同じ作業を app server へ流し、知らせ全部を `swift/Tests/Fixtures/turn-step123.ndjson` に、書き込みを許して承認が出る作業を `turn-approval.ndjson` に録る（ログイン情報が入っていないことを grep で確かめる）。
- [ ] **Step 4:** `ping` だけの MCP サーバーを swift-sdk 0.12.1 で作り、`scripts/build-dist.sh` で `dist/collab-mcp` を作る（`swift build -c release --arch arm64` → `codesign -s - --force`）。`dist/` を commit、main へ `--no-ff`、push。
- [ ] **Step 5（A-9 CLI）:** 別の端末の Claude Code CLI で `/plugin install KendrickMalar/codex-collab` → 新セッションで `ping` が呼べる。`marketplace.json` が要るかをここで決め、要れば足して作り直す。
- [ ] **Step 6（A-9 デスクトップ）:** デスクトップアプリの会話欄で同じ 1 行を試す（本人に打ってもらう）。通らなければ GUI（+ → Add plugins）で入れられるかを見る。結果を README の導入手順へ。
- [ ] **Step 7（A-8）:** まっさらな macOS の利用者口座（本人に作ってもらう）で導入し、`ping` が動く・`xattr -l dist/collab-mcp` に `com.apple.quarantine` が無いことを見る。デスクトップアプリから見た PATH（`ping` に `ProcessInfo.environment["PATH"]` を返させる）も記録。
- [ ] **Step 8:** 合否を本人に報告。どれかが崩れたら止まる。

### Task 2: 改行区切り JSON と JSON-RPC の相手（CollabCore）

**Files:** Create: `swift/Sources/CollabCore/JSONLine.swift`, `AppServerClient.swift`; Test: `swift/Tests/CollabCoreTests/AppServerClientTests.swift`, `swift/Tests/Fixtures/fake-app-server.sh`

**Interfaces — Produces:**
- `struct JSONLineReader { mutating func feed(_ data: Data) -> [Data] }`（行の途中で切れた塊を持ち越す）
- `enum RPCInbound { case response(id: Int, result: JSONValue?, error: RPCError?); case notification(method: String, params: JSONValue); case serverRequest(id: JSONValue, method: String, params: JSONValue) }`
- `actor AppServerClient { init(executable: URL, arguments: [String] = ["app-server"], environment: [String:String]); func start() async throws; func request(_ method: String, _ params: JSONValue) async throws -> JSONValue; func respond(id: JSONValue, result: JSONValue) async; var inbound: AsyncStream<RPCInbound> { get }; func stop() async }`
- `JSONValue`（Codable な任意 JSON）

- [ ] **Step 1: 失敗する試験**: `feedSplitsAcrossChunks`（`{"a":1}\n{"b"` と `:2}\n` で 2 行）、`requestMatchesResponseById`（fake が id を逆順で返しても対応する）、`notificationsStreamInOrder`（`turn-step123.ndjson` を流して件数一致）、`unknownMethodPassesThroughAsNotification`、`processExitFailsPendingRequests`（fake が途中で終わると待ちが `AppServerError.exited` で失敗）。
- [ ] **Step 2:** `swift test --filter AppServerClientTests` → FAIL。
- [ ] **Step 3:** 実装。`Process`＋`Pipe`、標準エラーは捨てずに末尾 64 KiB だけ保持（失敗の報告用）。fake は `fake-app-server.sh <fixture>` で、要求を読んだら fixture を流す。
- [ ] **Step 4:** PASS を確かめる。
- [ ] **Step 5:** commit `feat(core): app server の JSON-RPC 相手`。

### Task 3: codex の場所と版、ログインの確かめ

**Files:** Create: `swift/Sources/CollabCore/CodexLocator.swift`; Test: `CodexLocatorTests.swift`

**Interfaces — Produces:**
- `struct CodexLocator { init(environment: [String:String], fileExists: (String)->Bool, home: String); func candidates() -> [String]; func locate() -> URL? }`
- 探す順: `CODEX_COLLAB_CODEX` → `PATH` の各要素 → `/opt/homebrew/bin/codex` → `/usr/local/bin/codex` → `~/.local/bin/codex` → `~/.codex/packages/standalone/current/bin/codex` → ChatGPT.app 同梱（Task 1 Step 7 で確かめた実パス）
- `func codexVersion(_ url: URL) async throws -> SemVer`（`codex --version` の `codex-cli X.Y.Z` を読む）、`let minimumCodex = SemVer(0,171,0)`
- `enum CodexHealth { case ok(URL, SemVer); case notFound; case tooOld(SemVer); case notLoggedIn }`、`func checkHealth() async -> CodexHealth`（`codex login status` は終了コードだけ。出力は捨てる。5 秒で打ち切り）
- `func userMessage(_ h: CodexHealth) -> String?`（日本語の案内。ok は nil）

- [ ] **Step 1: 失敗する試験**: `emptyPathFindsHomebrew`（PATH 空・`/opt/homebrew/bin/codex` だけ存在 → それ）、`envOverrideWins`、`parsesVersion`（`"codex-cli 0.171.0\n"` → 0.171.0）、`rejectsOldVersion`（0.170.9 → tooOld）、`notFoundMessageIsPlainJapanese`（文に「ターミナル」を含まない）。
- [ ] **Step 2〜4:** FAIL → 実装 → PASS。
- [ ] **Step 5:** commit。

### Task 4: 依頼 1 本の状態機械（Job）

**Files:** Create: `swift/Sources/CollabCore/Job.swift`; Test: `JobTests.swift`

**Interfaces — Consumes:** `AppServerClient`。**Produces:**
- `struct JobRequest { var prompt: String; var cwd: String; var write: Bool }`
- `enum JobStatus: String, Codable { case running, needsApproval = "needs_approval", completed, failed, interrupted }`
- `struct PendingApproval: Codable { var approvalId: String; var kind: String; var command: String?; var cwd: String?; var reason: String? }`
- `struct JobSnapshot: Codable { var jobId: String; var status: JobStatus; var approval: PendingApproval?; var finalMessage: String?; var error: String?; var recentActivity: [String] }`（recentActivity は直近 5 件の一行要約）
- `actor Job { init(id: String, client: AppServerClient, request: JobRequest, events: @Sendable (WireEvent) -> Void, approvalTimeout: Duration = .seconds(1800)); func run() async; func wait(timeout: Duration) async -> JobSnapshot; func answer(approvalId: String, accept: Bool) async throws; func interrupt() async; func shutdown() async }`
- `thread/start` に `{cwd, sandbox, approvalPolicy, ephemeral: true}`（値は Global Constraints）、`turn/start` に `{threadId, input:[{type:"text", text: prompt}]}`（形は Task 1 の protocol-notes に合わせる）
- 最終の答え = `turn/completed` までに `item/completed` で来た最後の agentMessage の全文
- `wait` は状態が running 以外になるか、`timeout`（既定 45 秒、1〜55 に丸める）で返す

- [ ] **Step 1: 失敗する試験**: `readOnlyUsesNeverPolicy`（fake が受けた thread/start の params を検める）、`writeUsesWorkspaceWriteOnRequest`、`completesWithFinalMessage`（`turn-step123.ndjson`）、`approvalSurfacesInWait`（`turn-approval.ndjson` → status needs_approval・command 入り）、`answerAcceptSendsDecision`、`approvalTimeoutDeclines`（timeout を 0.1 秒にして decline が送られる）、`shutdownDeclinesPendingAndStops`、`waitReturnsRunningOnTimeout`、`unknownNotificationIgnored`。
- [ ] **Step 2〜4:** FAIL → 実装 → PASS。
- [ ] **Step 5:** commit。

### Task 5: MCP サーバー（道具 4 つ）

**Files:** Modify: `swift/Sources/collab-mcp/main.swift`; Create: `Tools.swift`; Test: `swift/Tests/CollabCoreTests/MCPToolsTests.swift`（swift-sdk の Client と InMemory の transport で直に繋ぐ）

**Interfaces — Consumes:** `Job`, `CodexLocator`。**Produces（道具の形。説明文は日本語）:**
- `codex_start {prompt: string, cwd?: string（既定は MCP サーバーの cwd）, write?: boolean（既定 false）}` → `{jobId}`。走っている依頼があれば `isError` で「いま別の依頼が動いています」。codex が健全でなければ `userMessage` を返す。
- `codex_wait {jobId, timeoutSeconds?: number}` → `JobSnapshot` の JSON
- `codex_approve {jobId, approvalId, decision: "accept"|"decline"}` → `JobSnapshot`
- `codex_interrupt {jobId}` → `JobSnapshot`
- 道具の説明に「needs_approval が返ったら、command と reason を利用者に平易に示して AskUserQuestion で聞き、codex_approve で返す。利用者に聞かずに accept しない」を書く。
- `main.swift`: `collab-mcp serve` → MCP、`collab-mcp hook <name>` → Task 8、`collab-mcp --version`。
- SIGTERM・標準入力の終わりで `Job.shutdown()`。

- [ ] **Step 1: 失敗する試験**: `listsFourTools`、`startThenWaitCompletes`（`CODEX_COLLAB_CODEX` を fake に向ける）、`secondStartRejectedWhileRunning`、`approveRoundTrip`、`codexMissingReturnsFriendlyError`。
- [ ] **Step 2〜4:** FAIL → 実装 → PASS。
- [ ] **Step 5:** 手で: `.mcp.json` を置いた状態でローカルのプラグインとして `claude --plugin-dir ~/Code/codex-collab` を起こし、本物の codex に `codex_start` → `codex_wait` が通る。
- [ ] **Step 6:** commit。

### Task 6: MCP サーバー ⇄ ウィンドウの道（ソケット）

**Files:** Create: `swift/Sources/CollabCore/WireProtocol.swift`, `swift/Sources/collab-mcp/WindowLink.swift`, `swift/Sources/CodexCollab/SocketServer.swift`; Test: `WireProtocolTests.swift`, `WindowLinkTests.swift`

**Interfaces — Produces:**
- ソケット: `${CLAUDE_PLUGIN_DATA}/window.sock`（104 バイトを超えるなら `$TMPDIR/codex-collab-<uid>.sock`）。**待ち手はウィンドウ**、MCP サーバーは繋ぎに行く側（セッションが複数でも 1 つの窓に集まる）。
- 封筒（改行区切り JSON）: `struct WireEvent: Codable { var v = 1; var session: String; var job: String; var kind: Kind; var at: Date; var payload: JSONValue? }`、`enum Kind: String { case jobStarted = "job_started", notification, approvalPending = "approval_pending", approvalResolved = "approval_resolved", jobEnded = "job_ended" }`。`notification` の payload は codex の知らせそのまま。
- 窓 → MCP: `struct WireCommand: Codable { var v = 1; var kind: String /* "interrupt" */; var job: String }`
- `actor WindowLink { init(socketPath: String, appURL: URL, launcher: (URL, [String]) throws -> Void); func send(_ e: WireEvent) async; var commands: AsyncStream<WireCommand> }` — 繋がらなければ `open -g -a <app> --args --socket <path>` で起こし、最大 5 秒再試行。だめなら捨てて黙る（依頼は続く。N-5）。送れない間の知らせは最大 2,000 件まで持ち、繋がったら流す。
- `final class SocketServer { init(path: String); func start(onEvent: (WireEvent, ConnectionID) -> Void) throws; func send(_ c: WireCommand, to: ConnectionID) }` — 起動時、繋がらない古いソケットファイルは消してから待つ。

- [ ] **Step 1: 失敗する試験**: `envelopeRoundTrip`、`unknownKindDecodesAsIgnorable`、`linkSurvivesMissingWindow`（launcher が何もしない → send が 5 秒以内に返り例外なし）、`linkBuffersThenFlushes`、`staleSocketFileReplaced`、`twoClientsBothDelivered`、`interruptRoutedToOwner`。
- [ ] **Step 2〜4:** FAIL → 実装 → PASS。
- [ ] **Step 5:** `Job` の `events` を `WindowLink.send` に繋ぎ、窓からの interrupt を `Job.interrupt()` へ繋ぐ。commit。

### Task 7: SwiftUI ウィンドウ（A-2・A-3）

**Files:** Create: `swift/Sources/CodexCollab/{CodexCollabApp.swift, FeedModel.swift, FeedView.swift, Settings.swift}`; Test: `swift/Tests/CodexCollabTests/FeedModelTests.swift`

**Interfaces — Consumes:** `WireEvent`, `SocketServer`。**Produces:**
- `@Observable final class FeedModel { var jobs: [JobFeed]; var current: JobFeed?; var isIdle: Bool; func apply(_ e: WireEvent) }`（純粋な reducer。試験の中心）
- `struct JobFeed { var id, session: String; var startedAt: Date; var endedAt: Date?; var status: String; var entries: [Entry] }`、`enum Entry { case message(itemId: String, text: String); case command(itemId: String, command: String, output: String, exitCode: Int?); case approval(text: String); case marker(String) }`
- 規則: `item/agentMessage/delta` は itemId ごとに足す。`item/started`（commandExecution）で command 行を作り、`outputDelta` で足し、`item/completed` で output を全文に置き換えて exitCode を入れる（F-16）。知らない method は捨てる。
- 画面: 上に今の作業（流れる発言・コマンドと出力は等幅）、横に同じ起動の間の履歴（F-18）、「止める」ボタン（`WireCommand interrupt` を持ち主へ。F-19）、作業が無ければ「待機中」（F-17）。承認の行は「Claude Code の会話で答えてください」。
- 設定: 「作業が始まったら前に出す」（`UserDefaults` 既定 ON）。前に出すのは `NSApp.activate`＋窓の `orderFrontRegardless`。
- `Info.plist`: `LSUIElement` は false、最小 macOS 14、識別子 `jp.kendrickmalar.codexcollab`（Task 1 で確定）。

- [ ] **Step 1: 失敗する試験**: `deltasConcatenate`、`completedReplacesPartialOutput`（`turn-step123.ndjson` を流し、step1 を含む全文になる）、`unknownMethodIgnored`、`idleWhenNoJob`、`historyKeepsEndedJobs`、`approvalEntryShown`。
- [ ] **Step 2〜4:** FAIL → 実装 → PASS。
- [ ] **Step 5:** 手で: 本物の codex で 7.1 節 4 の作業を流し、表示の遅れが 1 秒以内に見える（A-2）・step1 が出る（A-3）。画面を撮って PR に添える。
- [ ] **Step 6:** commit。

### Task 8: hook（点検・指示の差し込み・念押し）

**Files:** Create: `swift/Sources/CollabCore/Hooks.swift`, `hooks/hooks.json`, `prompts/session-start.md`, `prompts/nudge.md`; Test: `HooksTests.swift`

**Interfaces — Produces:**
- `collab-mcp hook session-start`: 標準入力（hook の JSON）を読み捨て、`checkHealth()` を 3 秒で打ち切り、`{"hookSpecificOutput":{"hookEventName":"SessionStart","additionalContext": <session-start.md ＋ 健全でなければ userMessage>}}` を出す。終了は常に 0。
- `collab-mcp hook user-prompt-submit`: 標準入力の `session_id` ごとの回数を `${CLAUDE_PLUGIN_DATA}/turns/<session_id>` に数え、4 回に 1 回だけ `additionalContext` に `nudge.md` を出す。それ以外は何も出さない。7 日より古い数えのファイルは消す。終了は常に 0。
- `func nudgeDue(count: Int, every: Int = 4) -> Bool`
- `session-start.md` の中身: F-3〜F-5 の指示（1 応答 1 件まで、断られたら同じ会話で繰り返さない、了承されたらスキル／サブエージェントを `~/.claude/skills`・`~/.claude/agents` に作り置き場と使い方を一言）、codex に頼む場面の目安（重い調査・別視点の点検）と `codex-worker` の使い方。
- `hooks.json` の timeout: session-start 5 秒、user-prompt-submit 2 秒。

- [ ] **Step 1: 失敗する試験**: `nudgeEveryFourth`（1〜8 回目で 4・8 だけ true）、`sessionStartOutputsValidJSON`、`sessionStartIncludesHealthWarning`、`hookNeverExitsNonZeroOnBadStdin`。
- [ ] **Step 2〜4:** FAIL → 実装 → PASS。
- [ ] **Step 5:** commit。

### Task 9: コマンドとエージェント

**Files:** Create: `commands/setup.md`, `commands/ask.md`, `agents/codex-worker.md`

- `/collab:setup`: `codex_start` に「`echo step1; sleep 1; echo step2; sleep 1; echo step3` を流して結果だけ答えて」（read-only で走る作業）を頼み、`codex_wait` で終わりまで待ち、「ウィンドウに流れましたか」を AskUserQuestion で確かめる。codex が健全でなければ案内して止まる。
- `/collab:ask <依頼>`: `codex-worker` に渡す。書き込みは利用者が明示したときだけ `write: true`。
- `codex-worker`（tools: mcp の 4 道具だけ ＋ AskUserQuestion は親が持つので、承認が来たら問いをそのまま親へ返して終わる設計にする）: start → wait を繰り返し、needs_approval なら command・reason を返して親が利用者に聞く。最終の答えを要約せず返す。
- [ ] **Step 1:** 3 ファイルを書く。
- [ ] **Step 2:** `claude --plugin-dir` で `/collab:setup` と `/collab:ask` を手で通す。承認の往復（A-5）を `write: true` の依頼で確かめる。
- [ ] **Step 3:** commit。

### Task 10: ビルドと配布（CI）

**Files:** Modify: `scripts/build-dist.sh`; Create: `.github/workflows/release.yml`, `.github/workflows/test.yml`

- `build-dist.sh`: `swift build -c release --arch arm64 --product collab-mcp` と `--product CodexCollab` → `dist/CodexCollab.app/Contents/{MacOS,Info.plist}` を組む → 両方 `codesign -s - --force --options runtime`（runtime が ad-hoc で問題なければ。Task 1 で確かめる）→ `dist/BUILD_INFO`（commit・swift の版）。
- `test.yml`: PR ごとに `swift test`（macOS runner）。
- `release.yml`: `workflow_dispatch(version)` → build-dist → `plugin.json` の version を上げ dist と一緒に main へ commit → tag `v<version>`。
- [ ] **Step 1:** 書く。
- [ ] **Step 2:** release を 1 回流し、別の端末で `/plugin install` → 版が上がって動く。
- [ ] **Step 3:** commit。

### Task 11: 受け入れ（A-2〜A-9）と README

- [ ] **Step 1:** README（日本語）: 1 行の導入、デスクトップの GUI 手順（Task 1 の結果）、codex の入れ方とログインの案内、外し方。
- [ ] **Step 2:** A-4: 導入前・使った後・外した後で `~/.claude/CLAUDE.md`・`~/.claude/settings.json` の差分が空（`/plugin` による `enabledPlugins` 等の書き込みは Claude Code 自身のものとして別に記録）。
- [ ] **Step 3:** A-6 の台本（同じ手順を 3 回繰り返す会話）を `docs/acceptance/a6-script.md` に書いて流し、提案が 1 件だけ出る。
- [ ] **Step 4:** A-7: 既定で「ファイルを作って」と頼み、書き換わらない。
- [ ] **Step 5:** 結果の表を KunoEnvCore の要件書 9 節に反映（別 branch）。
- [ ] **Step 6:** A-1: 非エンジニア 3 人に試してもらう段取りを本人と決める（コード外）。

---

## 検証（全体）

- 単体: `cd swift && swift test`（`DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`。この Mac は CLT が既定で xcodebuild が使えないため）。
- 結合: `claude --plugin-dir ~/Code/codex-collab` で本物の codex に依頼 → ウィンドウ表示 → 承認の往復 → 止める。
- 配布: release 後、まっさらな利用者口座で 1 行導入（A-8・A-9）。

## 未解決の問い

- Task 1 の A-8・A-9 で使う「まっさらな macOS の利用者口座」と「デスクトップアプリでの 1 行の試し」は本人の操作が要る。どの Mac で行うか（この MacBook Pro か、altai など）。
- ad-hoc 署名に `--options runtime` を付けて問題が出るか（Task 1 で確かめ、だめなら外す）。
- 第三者のマーケットプレイスは自動更新が既定 OFF。利用者への更新の届け方（README で `/plugin update` を案内するか、SessionStart で新版を知らせるか）は Task 10 の後に決める。
