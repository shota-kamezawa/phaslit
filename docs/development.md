<!--
役割: 開発者・メンテナー向け運用ガイド（環境構築・ビルド・テスト・品質検査・.app 生成・解析 CLI・スクリーンショット生成・セキュリティ運用）。
Non-Goals: アーキテクチャ設計詳細（docs/architecture.md）、リリース手順（docs/release.md）、ガードレール規約本文（AGENTS.md）、時系列の変更履歴は書かない。
メンテナンス原則: 追記ではなく置換（Replace, don't append）。
-->

# 開発・運用ガイド

Phaslit のローカル開発環境構築、ビルド・テスト・静的検査、`.app` バンドル生成、オフライン解析 CLI、スクリーンショット再生成、およびセキュリティ・依存ロック運用をまとめています。

- 設計・ターゲット構成・依存規則・不変条件: [docs/architecture.md](architecture.md)
- リリース・バージョニング手順: [docs/release.md](release.md)
- 開発ガードレール（Apple 規約・著作権・知財・OSS 方針）: [AGENTS.md](../AGENTS.md)

## 開発時の動作要件

- **macOS**: 14.2 以降（ソースからのビルドは Apple Silicon / Intel 両対応）
- **Swift**: 6.0 以降（Xcode 本体は不要、Command Line Tools のみでビルド可能）
- **[mise](https://mise.jdx.dev/)**: 2026.11.0 以降（`mise.toml` で開発ツールを管理）

## 開発環境セットアップ

```bash
# mise でロック済みツール（gitleaks / jactionlint / lefthook / shellcheck）をインストール
mise trust
mise install

# Git フック（pre-commit / pre-push）を登録
mise x -- lefthook install
```

## ビルド・テスト・カバレッジ・品質検査

```bash
# ビルド
swift build

# 単体テスト（macOS Command Line Tools + Swift 6.4 系での TestingMacros 解決回避込み）
./scripts/run-tests.sh

# 単体テスト + カバレッジ計測（Sources/ 配下の全体・ターゲット別・ファイル別を集計出力）
./scripts/run-coverage.sh

# Swift フォーマット & リント検査（Apple 公式 swift format）
swift format lint --strict -r Sources Tests Package.swift

# Swift 自動フォーマット
swift format format --in-place -r Sources Tests Package.swift

# アーキテクチャ検査（ターゲット構成・依存方向・禁止 import・ドキュメント 2 軸バジェット）
./scripts/check-architecture.sh
./scripts/check-architecture.sh --dump-package

# 静的コンプライアンス検査（非公開 API 参照・音声ファイル混入検知）
./scripts/check-compliance.sh

# シェルスクリプト・GitHub Actions 検証
mise x -- shellcheck scripts/*.sh
mise x -- jactionlint
```

> [!NOTE]
> Xcode 未インストール（Command Line Tools のみ）＋ Swift 6.4 系環境では、Swift Build のツールチェーン選択が非決定的に揺れることにより、素の `swift test` が `plugin for module 'TestingMacros' not found` で断続的に失敗することがあります。単体テストの実行には `./scripts/run-tests.sh` を使用してください。

## `.app` バンドルの生成と起動

```bash
# Release 構成で build/Phaslit.app を生成（アドホック署名付き）
./scripts/build-app.sh

# Debug 構成で生成する場合
./scripts/build-app.sh debug

# アプリ起動
open build/Phaslit.app
```

## オフライン DSP 定量解析 CLI（`phaslit-analyze`）

任意のローカル音声ファイル（WAV / MP3 / M4A / AIFF / FLAC 等、`AVAudioFile` 対応形式）に対して `PhaslitDSP` をオフライン実行し、分離性能や 2D スペクトル分布の定量メトリクスを標準出力へ集計表示する開発専用 CLI です（配布用 `.app` バンドルには含まれず、音声ファイルの書き出し・保存も行いません）。

```bash
# デフォルト設定（FFT=2048, Hop=512）で解析
swift run phaslit-analyze /path/to/local-audio.mp3

# FFT サイズを切り替えて比較（--hop-size 未指定時は fftSize/4 を自動適用）
swift run phaslit-analyze /path/to/local-audio.mp3 --fft-size 1024

# 解析区間（秒）やホップサイズを指定して解析
swift run phaslit-analyze /path/to/local-audio.mp3 --fft-size 2048 --hop-size 512 --section 30-60

# オプション一覧を表示
swift run phaslit-analyze --help
```

## README 用スクリーンショットの自動生成

[README.md](../README.md) 掲載用の Retina（2x）スクリーンショットは、実音声ファイルを使わずに合成 2D スペクトルデータとモック状態を `ContentView` に与えてオフスクリーン描画する再現可能なテスト（`ReadmeScreenshotGeneratorTests`）で生成しています。

```bash
# docs/images/ 配下へ 4 枚（ライブ入力 / ファイル再生 × ダーク / ライト）を再生成
./scripts/generate-screenshots.sh

# 出力先を変更して確認したい場合
./scripts/generate-screenshots.sh --output-dir /tmp/phaslit-screenshots
```

通常の `./scripts/run-tests.sh` 実行時（`PHASLIT_SCREENSHOT_OUTPUT_DIR` 未指定時）はメモリ上で PNG 生成・ピクセル検証のみを行い、リポジトリ内の `docs/images/` は書き換えません。

## セキュリティ・依存ロック・Git フック運用

- **開発ガードレール**: [AGENTS.md](../AGENTS.md) および [PR テンプレート](../.github/pull_request_template.md) に加え、`./scripts/check-compliance.sh` で非公開 API 参照（`PrivateFrameworks` / `dlopen` / `dlsym`）および音声ファイル混入、`./scripts/check-architecture.sh` でターゲット境界とドキュメント 2 軸バジェットを機械検証します。
- **ツールバージョン固定**: [mise.toml](../mise.toml)（パッチバージョン固定・`minimum_release_age = "3d"`）と `mise.lock` で管理しています。ツール更新後は `mise lock` で同期してください（CI で `mise lock --check` を検証）。
- **ツール月次自動更新**: [`.github/workflows/update-mise.yml`](../.github/workflows/update-mise.yml) が毎月 1 日 09:00 JST および手動実行で `mise upgrade --bump --no-global` を実行し、署名済み更新 PR を自動作成します。`GITHUB_TOKEN` 作成 PR のため、CI 実行時は PR 画面で **Approve and run** を承認してください。
- **GitHub Actions 依存固定**: [`.github/workflows/actions.lock`](../.github/workflows/actions.lock)（ワークフロー変更後は `gh actions-lock` で更新）および [`.github/dependabot.yml`](../.github/dependabot.yml)（月次・3 日クールダウン）で管理しています。
- **Git フック（[lefthook.yml](../lefthook.yml)）**:
  - `pre-commit`: `./scripts/check-architecture.sh` / `./scripts/check-compliance.sh --staged` / `gitleaks` / `jactionlint` / `shellcheck` / `swift format lint --strict` / `./scripts/run-tests.sh`
  - `pre-push`: `swift build` / `./scripts/build-app.sh debug`
