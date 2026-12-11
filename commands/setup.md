---
description: codex との連携がちゃんと動くか、ウィンドウに作業が流れるかを確かめる
allowed-tools: mcp__plugin_collab_collab__codex_start, mcp__plugin_collab_collab__codex_wait, AskUserQuestion
---

codex との連携の動作確認をします。利用者は非エンジニアなので、平易な日本語で話し、ターミナルの操作は頼まないでください。

1. `mcp__plugin_collab_collab__codex_start` を呼びます（write は付けない）。cwd には、いまのプロジェクト（作業フォルダ）の絶対パスを渡します。prompt は次の文にします。
   「`echo step1; sleep 1; echo step2; sleep 1; echo step3` を流して、結果だけ答えてください」
   - isError で返ったら（codex が使えない状態など）、返ってきた案内を平易な言葉でそのまま伝え、ここで止まります。先へ進みません。
2. 返った jobId で `mcp__plugin_collab_collab__codex_wait` を呼び、running でなくなるまで繰り返します（最大 40 回、約 30 分。超えたら「まだ動いています」と jobId を伝えて止まる）。
   - この間、「codex の作業が小さなウィンドウに流れます」と一言伝えます。
   - needs_approval が返ることは想定していません。返ったら内容を伝えて止まります。
   - failed・interrupted なら error を平易に伝えて止まります。
3. completed になったら、finalMessage を伝えたうえで、AskUserQuestion で聞きます。
   - 質問: 「ウィンドウに codex の作業が流れましたか？」
   - 選択肢: 「はい」／「いいえ・見えなかった」
4. 「はい」なら、「準備できました。`/collab:ask` で codex に作業を頼めます」と伝えて終わります。
5. 「いいえ」なら、次の手順を平易に案内します。
   - いったん Claude Code の会話を新しく始め直して、もう一度 `/collab:setup` を試す。
   - Claude Code の設定で、collab プラグインが有効になっているか確かめる。
   - それでも流れないときは、この会話の内容を開発者に見せる。
