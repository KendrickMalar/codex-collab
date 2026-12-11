# codex app-server プロトコル実測メモ（codex-cli 0.171.0）

出所: `codex app-server generate-json-schema --out swift/Tests/Fixtures/schema-0.171.0` と、実測の録画（`swift/Tests/Fixtures/turn-step123.ndjson`・`turn-approval.ndjson`）。
転送は改行区切り JSON（JSON-RPC の `"jsonrpc"` 欄は付かない。`{"id":1,"method":..,"params":..}`）。録画ツールは `scripts/record-fixture.py`（使い捨て）。

## 起動の順
1. `initialize` `{clientInfo:{name,version}}`（`InitializeParams`、`ClientRequest.json`）。応答の後に `{"method":"initialized"}` を送った。
2. `thread/start` → 応答 `result.thread.id`
3. `turn/start` → 応答 `result.turn`（`status: inProgress`）
4. 知らせを受け、`turn/completed`（`params.turn.status`: `completed|interrupted|failed|inProgress`、`TurnStatus`）で終わり。

## thread/start（`v2/ThreadStartParams.json`）
- `cwd`: string|null
- `sandbox`: `"read-only" | "workspace-write" | "danger-full-access"`（`SandboxMode`）
- `approvalPolicy`: `"untrusted" | "on-request" | "never"` または `{granular:{...}}`（`AskForApproval`）。`"on-failure"` は無い
- `ephemeral`: boolean|null（`true` で通った。応答の thread.ephemeral も true）
- 応答（`ThreadStartResponse.json`）: `approvalPolicy`・`cwd`・`model`・`sandbox`（旧形式の SandboxPolicy。`{type:"readOnly"}` 等）・`thread`

## turn/start（`v2/TurnStartParams.json`）
- `threadId`、`input: [{type:"text", text:"..."}]`（`UserInput`。他に `image`・`localImage`・`audio` など）
- 任意: `cwd`・`approvalPolicy`・`model`・`effort`・`outputSchema` など
## turn/interrupt（`v2/TurnInterruptParams.json`）
- `{threadId, turnId}` 両方必須

## サーバーからの頼み（`ServerRequest.json`）
`item/commandExecution/requestApproval`、`item/fileChange/requestApproval`、`item/permissions/requestApproval`、`item/tool/requestUserInput`、`mcpServer/elicitation/request`、`item/tool/call`、`account/chatgptAuthTokens/refresh`、`attestation/generate`、旧式の `applyPatchApproval`・`execCommandApproval`。

### commandExecution の承認（`CommandExecutionRequestApprovalParams.json`）
実測の頼み（`turn-approval.ndjson`）: `{"method":"item/commandExecution/requestApproval","id":0,"params":{kind:"command", threadId, turnId, itemId, startedAtMs, environmentId, reason, command, cwd, commandActions, proposedExecpolicyAmendment, availableDecisions}}`。頼みの `id` は数値（0）で、こちらの id とは別の空間。
返事: `{"id":<頼みの id>,"result":{"decision":"decline"}}`
`decision`（`CommandExecutionApprovalDecision`）: `"accept"`・`"acceptForSession"`・`{acceptWithExecpolicyAmendment:{execpolicy_amendment:[..]}}`・`{applyNetworkPolicyAmendment:..}`・`"decline"`・`"cancel"`（cancel は turn も中断）。
注意: 実測の `availableDecisions` は `["accept", {acceptWithExecpolicyAmendment}, "cancel"]` で `decline` を含まないが、`decline` を返すと受理され `serverRequest/resolved` → `item/completed`（commandExecution, `status:"declined"`）→ agentMessage「Approval was declined.」→ `turn/completed` と進んだ。
### fileChange の承認（`FileChangeRequestApprovalParams.json`）
params: `threadId, turnId, itemId, startedAtMs, reason, grantRoot`。返事の `decision`（`FileChangeApprovalDecision`）: `"accept"`・`"acceptForSession"`・`"decline"`・`"cancel"`。（実測では書き込みは fileChange でなく commandExecution の承認として出た）

## 知らせ（`ServerNotification.json`、実測で見たもの）
`thread/started`、`thread/status/changed`、`turn/started`、`item/started`、`item/completed`、`item/agentMessage/delta`（`delta`）、`item/commandExecution/outputDelta`（`threadId,turnId,itemId,delta`）、`serverRequest/resolved`（`requestId`）、`thread/tokenUsage/updated`、`account/rateLimits/updated`、`account/updated`、`hook/started|completed`、`mcpServer/startupStatus/updated`、`remoteControl/status/changed`、`turn/completed`。
`item`（`ThreadItem`）の `type`: `userMessage`、`agentMessage`（`text`, `phase`）、`commandExecution`（`command`, `cwd`, `status: inProgress|completed|declined`, `aggregatedOutput`, `exitCode`, `durationMs`）、`fileChange`、`reasoning` ほか。
エラーは `error` 知らせ。知らない知らせは捨てる（N-6）。

## outputDelta の欠け（要件書 7.1 節 5）
再現した。`echo step1; sleep 1; echo step2; sleep 1; echo step3` で `item/commandExecution/outputDelta` は `"step2\n"`・`"step3\n"` の 2 件だけで、最初の `step1\n` が欠けた。`item/completed` の `aggregatedOutput` は `"step1\nstep2\nstep3\n"` で全文が入る。→ 完了時の全文で置き換える設計で正しい。

## codex の場所
- PATH の `codex`: `~/.local/bin/codex`（0.171.0）
- ChatGPT.app 同梱: `/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex`（`codex-package.json`: `entrypoint: "bin/codex"`、`version: "0.177.0-alpha.2.1"`、`target: aarch64-apple-darwin`）。`bin/codex` は sh で、`../CodexCLI.app/Contents/MacOS/codex` へ exec する。`codex-path/` には `rg` だけ。`--version` は `codex-cli 0.177.0-alpha.2.1`。

## codex login status
ログイン済み: 終了 0（標準出力 "Logged in using ChatGPT"）。空の HOME・CODEX_HOME: 終了 1。資格情報は読まず、終了コードだけ使う。
