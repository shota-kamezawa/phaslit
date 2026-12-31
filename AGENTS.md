# Phaslit 開発ガードレール (AGENTS.md)

このファイルは、Phaslit リポジトリでの開発・設計・レビュー時に常時適用される規約・知財・配布方針のガードレールです。新規セッションを含むすべての開発作業で以下を遵守してください。

> 構造探索・設計時は広範囲のソースを読み込む前に [`docs/architecture.md`](docs/architecture.md)（10 ターゲット構成・依存規則・機能スライス索引・不変条件）を、UI 開発時は [`docs/design.md`](docs/design.md)（情報設計・レイアウト不変条件・デザイン規約）を参照してください。

## 1. Apple 規約・配布方針

- **公開 API のみを使用する**: `PrivateFrameworks` / `dlopen` / `dlsym` などの非公開 API や動的シンボル解決を使用しない。
- **Audio Unit 識別子の維持**: Audio Unit の `componentManufacturer` は大文字を含む 4 文字コード（`PHSL`）を維持する。
- **権限・エンタイトルメント要件の明記**: 権限を要する API を追加・変更する際は、対応する `Resources/Info.plist` の `UsageDescription` と、将来の Hardened Runtime / Notarization 時に必要なエンタイトルメント要件（例: `com.apple.security.device.audio-input` 等）を Issue および設計に明記する。
- **配布前提と Mac App Store 展開時の確認**: 配布は GitHub Releases（将来的に Developer ID 署名・Notarization）を前提とする。Mac App Store 展開を検討する場合は、`x-apple.systempreferences:` URL スキームの利用可否および App Sandbox 制約を事前に確認する。
- **Bundle ID・内部識別子プレフィックス**: Bundle ID および内部識別子プレフィックスは `io.github.shota-kamezawa.phaslit` を使用する。

## 2. 著作権・サードパーティ規約

- **ライブ入力の録音・書き出し禁止**: ライブ入力（他アプリ／システム音声）の録音・ファイル書き出し・保存機能は追加しない。将来エクスポート機能を検討する場合もローカルファイル入力のみに限定し、事前に方針確認を行う。
- **DRM 回避の禁止**: DRM 回避・保護コンテンツの迂回処理は実装しない。
- **商用サービス名での訴求禁止**: README・リリースノート・UI 文言で特定の商用ストリーミングサービス名（例: Apple Music / Spotify / YouTube 等）を挙げて音源抽出を訴求しない。
- **実音声ファイルのコミット禁止**: 検証用の実音声ファイル（`.mp3` / `.wav` / `.m4a` / `.flac` / `.aiff` / `.aac` 等）はリポジトリへコミットしない。自動テストにはコード生成の合成信号を使用する。

## 3. 特許・知財

- **確立された公開学術手法の採用**: DSP アルゴリズムは確立された公開学術手法を基本とし、特定商用製品の独自手法・UI を模倣しない。
- **高リスク拡張時の先行特許確認**: 2D スペクトルマップ上の自由領域囲み（ラッソ／複数領域マスク）による個別リミックス等へ拡張する場合は、実装前に先行特許リスクを確認する。

## 4. OSS ライセンス・依存管理

- **外部依存ゼロの維持**: 外部パッケージ依存ゼロの方針を維持する。やむを得ず追加する場合は、本リポジトリの MIT ライセンスとの両立性（コピーレフト・商用制限の有無等）を事前に確認する。

## 5. ドキュメント運用・肥大化防止

- **追記ではなく置換（Replace, don't append）**: 設計・規約ドキュメントの更新時は古い記述を置き換え、重複説明や暫定メモを積み上げない。
- **変更経緯を書かない**: 時系列の変更履歴はドキュメントへ残さず、Git 履歴・Issue / PR・GitHub Releases へ委ねる。
- **2 軸バジェットの遵守**: `AGENTS.md` と `docs/architecture.md` は `mise run check:arch` が検証する行数・本文文字数（HTML コメント・Mermaid 図を除く）の上限を超過させない。

## 6. テスト品質ガードレール

`mise run check:tests` で以下を機械検証する（`Tests/` 配下が対象）。

- **形骸化テストの禁止**: アサーション（`#expect` / `#require` / `Issue.record`）を持たない `@Test`、`#expect(true)` / `#expect(false)`（失敗経路は `Issue.record`）、および埋め込み値・差異検証を伴わない `errorDescription?.isEmpty == false` 単独チェックを追加しない。
- **対象モジュール・実行条件の明示**: `@Test` を含むファイルは対応する本番モジュールを `import` し、`ProcessInfo.processInfo.environment[...]` を参照するテストは `.enabled(if:)` / `.disabled(if:)` で通常テストから分離する。
- **並行テストのスレッド管理**: テスト内で生の `Thread`・`DispatchQueue.global().async` を直接起動せず、`PhaslitConcurrencyTestSupport` の `ManagedTestThreadGroup` 経由でクロージャ解放と終了同期を行う。

## 7. 形式検証ガードレール（Quint）

- **対象範囲**: 音声↔制御スレッド間のロックフリー共有状態・ライフサイクル管理、および複数リソース間の排他制御・ティアダウン・ハンドオフ／リトライ状態遷移を対象とする（単一スレッドの純粋計算や UI レイアウトは対象外）。
- **運用・品質基準**: 設計先行（Spec-First）で `specs/quint/` の仕様を検証し、既モデル化領域のバグは先に仕様と再現テストを追加してから修正する。各仕様では正常不変条件の通過に加え、意図的バグ注入による反例検知を必須とする（詳細: [`docs/development.md`](docs/development.md)）。

## 8. 言語方針

`mise run check:lang` で英語原則領域への日本語混入・`.strings` 整合性・`README.md` / `README.en.md` の同期を機械検証する（詳細は [`docs/development.md`](docs/development.md)）。

- **多言語（`en` ベース＋`ja`）**: macOS アプリ UI 文言・`LocalizedError`・権限説明は `PhaslitLocalization`（`<lang>.lproj/Localizable.strings`）と `Resources/<lang>.lproj/InfoPlist.strings` で管理し、`Sources/` の Swift 文字列リテラルへ日本語を直書きしない。
- **日本語**: `README.md`（原本）・`AGENTS.md`・`docs/*.md`、Quint 仕様コメント（`specs/quint/*.qnt`）、GitHub 向け自動生成本文（リリースノート・依存更新 PR 本文）。
- **英語**: `README.en.md`（`README.md` と行単位・`docs/images/{ja,en}/` 対応で同期）、`Sources/`・`Tests/`・`mise-tasks/` のコメント（`# MISE` / `# USAGE` 含む）・Doc コメント・docstring・`# noqa` 理由・`@Test` / `@Suite` 表示名、`PhaslitDSP` / `PhaslitBenchmark`（`phaslit-analyze`）のエラー・CLI 出力、`mise-tasks/`（`_tests/` 除く）の CLI 出力・例外・違反メッセージ（バッククォート内の UI 引用はコメント等で許容）。

## 9. ローカル検証コマンド

変更後は以下で規約・品質チェックを確認してください。ここには日常検証コマンドのみ記載します（スポット・CI 向けの重い検証は [`docs/development.md`](docs/development.md) を参照）。

```bash
# 静的検証・タスクテストの一括実行（compliance / arch / tests / lang / formal / actions / shell / swift / python / dprint / tasks）
mise run check

# 単体テスト（カバレッジ計測・閾値検証付きで確認する場合は mise run coverage）
mise run test

# 個別実行の例（全タスク一覧は mise tasks ls、オプションは mise run <task> --help）
mise run check:realtime
mise run test --sanitizer asan
mise run test --sanitizer tsan
mise run check:formal
mise run test:formal-traces
mise run check:arch --dump-package
mise run check:secrets
```
