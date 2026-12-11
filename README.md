# codex-collab（collab プラグイン）

Claude Code から codex に作業を頼めるプラグインです。
codex が何をしているかは、小さなウィンドウにリアルタイムで流れます。
許可が必要なときは、Claude との会話の中で聞かれます。

## 必要なもの

- Apple Silicon の Mac（macOS 14 以上）
- Claude Code（デスクトップアプリでもターミナル版でも可）
- codex と、そのログイン。ChatGPT のアプリに入っている codex でも使えます。入れ方・ログインは公式の案内を見てください: https://developers.openai.com/codex

## 入れ方（デスクトップアプリ）

1. 設定 → プラグイン → 追加 → マーケットプレイスを追加 → リポジトリから追加
2. `KendrickMalar/codex-collab` と入力して、同期します
3. 「codex」で検索し、Collab の「このコンピューターに追加」を押します
4. 確認の画面で「続ける」を押します

会話欄に `/plugin install` と打っても入りません（設定画面が開くだけです）。

## 入れ方（ターミナル版の Claude Code）

ターミナルで、次の 1 行を流します。

```
claude plugin install collab --marketplace KendrickMalar/codex-collab
```

2 段に分けるときは、次の 2 行です。

```
claude plugin marketplace add KendrickMalar/codex-collab
claude plugin install collab@codex-collab
```

## はじめの確かめ

新しい会話を始めて、次を送ります。

```
/collab:setup
```

codex が動き、ウィンドウに作業が流れれば準備完了です。

## 使い方

- `/collab:ask <頼みたいこと>` で codex に頼みます。例: `/collab:ask このフォルダの README を点検して`
- ふだんの会話の中で、Claude が「これは codex に頼もう」と判断して頼むこともあります。
- codex が許可を求めると、Claude が会話で「許しますか」と聞きます。答えるまで codex は待ちます。
- ファイルの書き換えは、はっきり頼んだときだけです（「直して」「書き込んでよい」など）。何も言わなければ、codex は読むだけです。
- 止めたいときは、ウィンドウの「止める」を押します。

## 更新・外し方

更新（自動では更新されません）:

- デスクトップ: 設定 → プラグイン から、マーケットプレイスを更新し、Collab を更新します。
- ターミナル: `claude plugin marketplace update codex-collab` のあと `claude plugin update collab@codex-collab`。更新後は Claude Code を開き直します。

外す:

- デスクトップ: 設定 → プラグイン から Collab を外します。
- ターミナル: `claude plugin uninstall collab@codex-collab`

## 困ったとき

- 「codex が見つからない」「ログインしていない」と会話に出たとき: 表示される案内に沿って、codex を入れるかログインしてください（上の公式の案内も参照）。
- ウィンドウが出ないとき: 新しい会話を始めて、もう一度 `/collab:setup` を試してください。
