# リリース手順

配るもの（`dist/collab-mcp`・`dist/CodexCollab.app`・`dist/BUILD_INFO`）は ad-hoc 署名済みの arm64 バイナリで、main にコミットして配る。利用者は Xcode を持たない。マーケットプレイスの source は `./`（main）。

## 流し方
1. 変更を main に入れる（PR の `test` ワークフローが `swift test` を流す）。
2. GitHub の Actions で `release` を `workflow_dispatch` で流し、`version`（X.Y.Z）を入れる。
3. ワークフローは、テスト → `scripts/build-dist.sh` → `plugin.json` の version 更新 → `dist/` と一緒に `release: v<version>` を github-actions[bot] として main へ commit → タグ `v<version>` を push する。

CI がリリース成果物を main へ直接 commit するのは意図どおり（人の直コミットではなく bot）。main に保護を掛けるときは bot の push を許す。

## 利用者への更新の届き方
第三者のマーケットプレイスの自動更新は既定で切れている。利用者は `/plugin marketplace update codex-collab` を流し、続けて `/plugin` から collab プラグインを更新する（デスクトップ版は 設定 → プラグイン）。版は `plugin.json` の version で判断される。

## ローカルで試す
`sh scripts/build-dist.sh`（Apple Silicon の Mac のみ）。`dist/BUILD_INFO` に commit・swift の版・日時が入る。commit はリリース commit の一つ前（ビルドした時点）のもの。
