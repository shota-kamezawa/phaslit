<!--
役割: 開発者・メンテナー向け運用ガイド（環境構築・コマンドの使い分け・.app 生成・解析 CLI・スクリーンショット生成・ロック/フック運用方針）。
Non-Goals: AGENTS.md の検証コマンド一覧の単純重複、設定ファイル（mise.toml / lefthook.yml / dependabot.yml）の内容転記、時系列の変更履歴は書かない。
メンテナンス原則: 追記ではなく置換（Replace, don't append）。
-->

# 開発・運用ガイド

Phaslit のローカル開発環境構築、検証スクリプトの使い分け、`.app` バンドル生成、オフライン解析 CLI、スクリーンショット再生成、および依存ロック・Git フックの運用方針をまとめています。

- ローカル検証コマンド一覧・開発ガードレール: [AGENTS.md](../AGENTS.md)
- 設計・ターゲット構成・依存規則・不変条件: [docs/architecture.md](architecture.md)
- リリース・バージョニングガイド: [docs/release.md](release.md)

## 開発環境セットアップ

- **対応環境**: macOS 14.2 以降（Apple Silicon / Intel）、Swift 6.0 以降（Xcode 本体不要、Command Line Tools でビルド可能）
- **開発ツール管理**: [mise](https://mise.jdx.dev/) を使用します（管理対象ツールとバージョン定義は [`mise.toml`](../mise.toml) を参照）。

```bash
# ロック済み開発ツールをインストール
mise trust
mise install

# Git フック（lefthook.yml）を登録
mise x -- lefthook install
```

## ビルド・テスト・検証コマンドの使い分け

標準のローカル検証コマンド一式は [AGENTS.md](../AGENTS.md) を参照してください。ここでは背景や目的に応じた使い分けを補足します。

- **ビルド確認**: `swift build`
- **単体テスト（`./scripts/run-tests.sh`）**: Xcode 未インストール（Command Line Tools のみ）＋ Swift 6.4 系環境では Swift Build のツールチェーン選択が非決定的に揺れ、素の `swift test` が `plugin for module 'TestingMacros' not found` で断続的に失敗することがあります。テスト実行時は解決パスを明示する `./scripts/run-tests.sh` を使用してください。
- **カバレッジ計測**: `./scripts/run-coverage.sh` で `Sources/` 配下の全体・ターゲット別・ファイル別カバレッジを集計出力できます。
- **自動フォーマット**: 検査（`swift format lint --strict`）で指摘が出た場合は `swift format format --in-place -r Sources Tests Package.swift` で整形します。
- **厳密なアーキテクチャ検証**: 通常は静的パーサで高速に検証する `./scripts/check-architecture.sh` を使用し、`Package.swift` 変更時など SwiftPM マニフェストを実解決して照合したい場合は `./scripts/check-architecture.sh --dump-package` を実行します。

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

任意のローカル音声ファイル（`AVAudioFile` 対応形式）に対して `PhaslitDSP` をオフライン実行し、分離性能や 2D スペクトル分布の定量メトリクスを標準出力へ集計表示する開発専用 CLI です（配布用 `.app` バンドルには含まれず、音声ファイルの書き出し・保存も行いません）。

```bash
# デフォルト設定で解析
swift run phaslit-analyze /path/to/local-audio.mp3

# FFT サイズ・ホップサイズ・解析区間を指定して比較
swift run phaslit-analyze /path/to/local-audio.mp3 --fft-size 1024 --section 30-60

# オプション一覧を表示
swift run phaslit-analyze --help
```

## README 用スクリーンショットの自動生成

[README.md](../README.md) 掲載用の Retina（2x）スクリーンショットは、実音声ファイルを使わずに合成 2D スペクトルデータとモック状態を `ContentView` に与えてオフスクリーン描画するテスト（`ReadmeScreenshotGeneratorTests`）で生成しています。

```bash
# docs/images/ 配下へ再生成
./scripts/generate-screenshots.sh

# 出力先を変更して確認したい場合
./scripts/generate-screenshots.sh --output-dir /tmp/phaslit-screenshots
```

通常の `./scripts/run-tests.sh` 実行時（`PHASLIT_SCREENSHOT_OUTPUT_DIR` 未指定時）はメモリ上で PNG 生成・ピクセル検証のみを行い、`docs/images/` は書き換えません。

## 依存ロック・自動更新・Git フック運用

- **依存ロック同期（手作業時の注意）**:
  - [`mise.toml`](../mise.toml) を更新した後は `mise lock` を実行して `mise.lock` を同期してください（CI で `mise lock --check` を検証）。
  - GitHub Actions ワークフローを変更した後は `gh actions-lock` を実行して [`.github/workflows/actions.lock`](../.github/workflows/actions.lock) を同期してください（Dependabot 設定は [`.github/dependabot.yml`](../.github/dependabot.yml) を参照）。
- **ツール自動更新ワークフローの承認**: [`.github/workflows/update-mise.yml`](../.github/workflows/update-mise.yml) が作成する PR は `GITHUB_TOKEN` 起因のため、CI が自動実行されません。内容を確認のうえ、PR 画面の **Approve and run** を承認して CI を実行してください。
- **Git フック（[`lefthook.yml`](../lefthook.yml)）**:
  - `pre-commit`: ステージ済み差分に対する高速な静的検査・規約チェック・単体テストを実行し、コミット時点で不備を検出します。
  - `pre-push`: 全体ビルドおよび `.app` バンドル生成のスモーク確認を実行し、実行可能成果物が壊れていないことを push 前に確認します。
  - 具体的なフック定義・対象ファイルフィルタは [`lefthook.yml`](../lefthook.yml) を参照してください。
