# Phaslit 開発ガードレール (AGENTS.md)

このファイルは、Phaslit リポジトリでの開発・設計・レビュー時に常時適用される規約・知財・配布方針のガードレールです。新規セッションを含むすべての開発作業で以下を遵守してください。

> 構造探索・設計時は広範囲のソースを読み込む前に [`docs/architecture.md`](docs/architecture.md)（9 ターゲット構成・依存規則・機能スライス索引・不変条件）を参照してください。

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
- **2 軸バジェットの遵守**: `./scripts/check-architecture.sh` が検証する行数・総文字数上限（`AGENTS.md`: 80 行 / 3,500 文字、`docs/architecture.md`: 200 行 / 8,000 文字）を超過させない。

## 6. ローカル検証コマンド

変更後は以下で規約・品質チェックを確認してください（`lefthook` の `pre-commit` および CI の `lint` / `build-and-test` でも検証されます）。

```bash
# アーキテクチャ検査（ターゲット依存方向・禁止 import・ドキュメント 2 軸バジェット）
./scripts/check-architecture.sh

# 静的規約チェック（非公開 API 参照・音声ファイル混入検知）
./scripts/check-compliance.sh

# Swift フォーマット & リント
swift format lint --strict -r Sources Tests Package.swift

# 単体テスト（カバレッジ計測付きで確認する場合は ./scripts/run-coverage.sh）
./scripts/run-tests.sh

# シェルスクリプト・GitHub Actions 検証
mise x -- shellcheck scripts/*.sh
mise x -- jactionlint
```
