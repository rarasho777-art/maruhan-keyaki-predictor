# マルハン水戸けやき台店 狙い台予想ダッシュボード (`maruhan-keyaki-predictor`)

**マルハン水戸けやき台店**の「機種名に **ハナハナ** または **ジャグラー** を含む全設置機種」を自動抽出し、みんレポ実測データ・参考Xアカウント（`@bugten_maruhan` ナスノ店長 / `@nasp_kyk` ナスP考察）・公式LINE・店休日情報から**勝負日判定（GO / PLAY / CAUTION / SKIP）**および**台番号ランキング**を毎日自動生成するプライベートWebアプリです。

## 主な特徴

- **部分一致による対象機種の自動抽出**（`config.json` の `focus_machine_patterns: ["ハナハナ", "ジャグラー"]`）
  - 固定の機種リストに依存しないため、新台導入や入替があっても次回取得時に自動で拾います。
- **機種ごとの小役逆算モデル自動割当**（`data/custom_rules.json`）
  - 9枚ベル（キングハナハナ / ドラゴンハナハナ閃光）、8枚ベル（ニューキングハナハナV / スターハナハナ）、8枚ブドウ（マイジャグラーV・VI / ハッピージャグラーVIII / ファンキージャグラー2KT / ゴーゴージャグラー3 / ジャグラーガールズSS 他）を機種別に自動適用します。
  - 未登録の新台が導入された場合でも、汎用フォールバックモデル（`hanahana_default` / `juggler_default`）で計算しつつ、ダッシュボード上に通知します。
- **参考Xアカウント連携**（`scripts/x_hints.rb`, `scripts/cloud_fetch_minrepo.mjs`）
  - `@bugten_maruhan`（ナスノ店長）および `@nasp_kyk`（ナスP考察）の示唆ワード（`全身全霊`, `白軍手`, `ﾄﾞｽｺｲ`, `周年月間`, `円島`, `並び`, `末尾` など）や機種愛称を自動抽出します。
- **ウォークフォワード学習＆検証アーカイブ**
  - `web/index.html`（本日予想・機種別勝負判定・7日間予報・台番ヒートマップ・全台一覧・日別差枚マトリクス・AI作戦会議）
  - `web/history.html`（過去予想の答え合わせ・累積エッジ推移グラフ）
- **Cloudflare Pages + GitHub Actions 完全自動運用**
  - 毎日朝 7:15 / 8:15 JST に GitHub Actions が最新データを取得・再学習・ビルド・Push → Cloudflare Pages へ自動デプロイ。
  - パスコード保護（`functions/_middleware.ts`）、スマホからの手動更新・X/LINE投稿反映・AI作戦会議（Gemini API）に対応。

## ディレクトリ構成

```text
.
├── config.json                        # 店舗設定・部分一致対象ルール・参考Xアカウント
├── data/
│   ├── custom_rules.json              # 機種別小役逆算モデル・REG基準・設定ルール
│   ├── closed_days.json               # 店休日リスト
│   ├── history.sqlite3                # SQLite DB（新規作成・店舗専用）
│   ├── line_history.txt               # 公式LINE配信ログ
│   └── user_notes.txt                 # ユーザー考察・現場メモ
├── scripts/
│   ├── machine_helper.rb              # 機種名正規化・部分一致抽出・小役モデル解決
│   ├── cloud_fetch_minrepo.mjs        # Playwright によるみんレポ＆公開X取得
│   ├── cloud_fetch_minrepo.rb         # Ruby HTTP フォールバック取得
│   ├── fetch_minrepo.rb               # ホール日別実績パーサー
│   ├── import_units.rb                # 台番データ取込＆機種別小役逆算
│   ├── x_hints.rb                     # @bugten_maruhan / @nasp_kyk ヒント抽出
│   ├── import_line.rb                 # 公式LINE取込
│   ├── analyze_predict.rb             # 店舗・機種・末尾スコアリング
│   ├── day_expectation.rb             # GO/PLAY/CAUTION/SKIP ＆ 7日間予報
│   ├── unit_learn_predict.rb          # ウォークフォワード学習＆台番予想
│   ├── build_dashboard.rb             # web/index.html & web/ai_context.json 生成
│   ├── build_history_page.rb          # web/history.html 生成
│   └── prepare_sheets_batch.rb        # Google Sheets 同期用バッチ生成
├── functions/                         # Cloudflare Pages Functions
│   ├── _middleware.ts                 # パスコード認証 (mk_auth)
│   └── api/                           # trigger-update / update-status / discuss / line-webhook
├── lib/ai-advisor.ts                  # Gemini AI作戦会議エンジン
├── web/                               # Cloudflare Pages 公開ディレクトリ
│   ├── _headers
│   ├── index.html
│   ├── history.html
│   └── ai_context.json
└── .github/workflows/daily-predict.yml
```

## ローカル実行・テスト手順

```bash
# 1. みんレポ＆参考X取得（Playwright使用時）
PLAYWRIGHT_MODULE=/tmp/pw/node_modules/playwright node scripts/cloud_fetch_minrepo.mjs

# 2. 分析・学習・Webビルド一括実行
TARGET_DATE=$(TZ=Asia/Tokyo date +%Y-%m-%d)
ruby scripts/import_line.rb data/line_history.txt
ruby scripts/analyze_predict.rb "$TARGET_DATE"
ruby scripts/day_expectation.rb "$TARGET_DATE"
ruby scripts/unit_learn_predict.rb "$TARGET_DATE"
ruby scripts/build_dashboard.rb
ruby scripts/build_history_page.rb
ruby scripts/prepare_sheets_batch.rb
```

## Cloudflare Pages 環境変数（Production）

| 変数名 | 必須 | 説明 |
|---|---|---|
| `DASHBOARD_PASSCODE` | 必須 | ダッシュボード閲覧用パスコード |
| `AUTH_SIGNING_SECRET` | 推奨 | Cookie署名用ランダム秘密鍵（未設定時はパスコードを使用） |
| `GITHUB_TOKEN` | 推奨 | `actions:write` / `contents:read` 権限付き Fine-grained PAT（スマホ更新・AIメモ保存用） |
| `GITHUB_REPO` | 推奨 | `rarasho777-art/maruhan-keyaki-predictor` |
| `GITHUB_BRANCH` | 任意 | `main`（デフォルト） |
| `GEMINI_API_KEY` | 任意 | AI作戦会議チャット・LINE画像OCR用 Gemini APIキー |
| `GEMINI_MODEL` | 任意 | 使用モデル上書き（デフォルト: `gemini-3.5-flash-lite` → `gemini-2.5-flash`） |
| `LINE_CHANNEL_SECRET` | 任意 | 専用LINE Bot連携時のみ |
| `LINE_CHANNEL_ACCESS_TOKEN` | 任意 | 専用LINE Bot連携時のみ |