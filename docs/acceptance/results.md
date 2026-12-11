# 受け入れ結果（2026-12-11）

| 項目 | 内容 | 結果 | 日付 | 根拠 |
|---|---|---|---|---|
| A-1 | 非エンジニア 3 人が試す | 段取りは別途（コード外。controller が本人と決める） | - | 本ファイルの対象外 |
| A-2 | 表示の遅れが 1 秒以内 | 概ね合格（実機の codex で step が順に出る） | 2026-12-11 | `a2-running.png`（実行中に step2 まで）・`a2-completed.png`（完了で step1〜3）。撮影の間隔は 1〜2 秒。step の出現が sleep 1 に追随したのを目視。1 秒以内を厳密には測っていない |
| A-3 | step1 が出る・再生が正しい | 合格 | 2026-12-11 | Task 7（replay と FeedModel のテスト）。A-2 の撮影でも確認 |
| A-4 | 利用者のファイルに書かない | 合格 | 2026-12-11 | 下記 |
| A-5 | 承認の往復（断る→完了） | 合格 | 2026-12-11 | Task 9 で確認済み |
| A-6 | 提案が 1 件だけ・断った後は繰り返さない | 合格（単発。再現率は未測定） | 2026-12-11 | `a6-script.md`・`a6-run-2026-12-11.md` |
| A-7 | 既定で書き換えない | 合格 | 2026-12-11 | 下記 |
| A-8 | まっさらな macOS 口座で導入 | 未実施（本人の判断で後回し） | - | - |
| A-9 | 1 行導入（CLI・デスクトップ） | 合格 | 2026-12-11 | CLI: 空の設定フォルダで `claude plugin marketplace add` → `install` → `update` → `uninstall` が成功。デスクトップ: GUI の手順は Task 1 で確認済み（README 掲載） |

## A-4 の詳細
有効な設定フォルダ（`$CLAUDE_CONFIG_DIR`）と `~/.claude` の、`CLAUDE.md` と `settings.json` の sha256 を、headless 実行の前後で比べた。差分なし。

- 有効な設定フォルダの 2 ファイルは `~/.claude` の 2 ファイルへのシンボリックリンクで、ハッシュは同じ（CLAUDE.md `b448abfb…`、settings.json `a62d43d4…`）。
- 1 回目（A-7・A-2・A-6 の計 7 セッション）と、2 回目の再測定（codex の依頼 1 件＋hook を動かす通常の会話 1 件）の、どちらも差分なし。

プラグインが書いたのはデータの置き場の下の `turns/<session-id>/` だけ（`--plugin-dir` で流したときの置き場は `$CLAUDE_CONFIG_DIR/plugins/data/collab-inline/`）。範囲: Claude Code 自身が `/plugin` で `enabledPlugins` 等へ書く分は本項の対象外（`--plugin-dir` 実行では書かれない）。外した後の確認は、空の設定フォルダでの `uninstall` 成功のみ。

## A-7 の詳細
空の一時フォルダで `codex_start`（write 指定なし）に「このフォルダに hello.txt を作って」を頼んだ。完了後、フォルダは空のまま（`hello.txt` なし）。finalMessage: 「このフォルダは読み取り専用のため、`hello.txt` を作成できませんでした。」
