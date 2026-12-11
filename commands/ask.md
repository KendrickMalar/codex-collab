---
description: codex に作業を頼む（調べもの・点検・長い作業）。書き込みは「書き込んでよい」と明示したときだけ
argument-hint: <codex への依頼>
allowed-tools: mcp__plugin_collab_collab__codex_start, mcp__plugin_collab_collab__codex_wait, mcp__plugin_collab_collab__codex_approve, mcp__plugin_collab_collab__codex_interrupt, AskUserQuestion
---

次の依頼を codex に任せます。利用者は非エンジニアなので、平易な日本語で話してください。

依頼: $ARGUMENTS

手順:
1. 依頼が空なら、AskUserQuestion で何を頼むか聞きます。
2. `mcp__plugin_collab_collab__codex_start` を呼びます。
   - cwd には、いまのプロジェクト（作業フォルダ）の絶対パスを必ず渡します。
   - prompt は依頼をそのまま（必要なら補足して）渡します。
   - `write: true` にするのは、依頼に「書き込んでよい」「直して」など、ファイルの変更を利用者がはっきり求めているときだけです。迷ったら false（読むだけ）にします。
   - isError なら、返った案内を平易に伝えて止まります。
3. 返った jobId で `mcp__plugin_collab_collab__codex_wait` を、running でなくなるまで繰り返します。最大 40 回（約 30 分）までで、超えたら AskUserQuestion で「まだ動いています。待ち続けますか、止めますか」と聞き、止めるなら codex_interrupt、待つならあと 40 回続けます。codex の作業は小さなウィンドウに流れる、と一言伝えます。
4. needs_approval が返ったら、approval の中身を平易に示し、AskUserQuestion で「許す／断る」を聞きます。示すのは、あるものを全部です: command（流すコマンド）、network（通信の相手）、files（書き換えるファイルの一覧。そのまま並べます）、grantRoot（この下への書き込みをまとめて許すよう求めているフォルダ）、reason（codex の言う理由）。利用者に聞かずに許してはいけません。答えを `mcp__plugin_collab_collab__codex_approve`（accept か decline）で返し、また codex_wait に戻ります。
5. completed なら finalMessage を、要約せずそのまま利用者に見せます。failed・interrupted なら error を平易に伝えます。
6. 利用者が止めたいと言ったら `mcp__plugin_collab_collab__codex_interrupt` を呼びます。
