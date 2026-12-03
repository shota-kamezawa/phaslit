# Phaslit

**Phaslit**（/ˈfeɪzlɪt/、フェイズリット）は、macOS で再生中のステレオ音声から特定の定位（パン位置）の成分をリアルタイムに抽出・除去するデスクトップアプリです。  
機械学習を使わず、純粋な音声信号処理（STFT＋ステレオ定位・位相解析）のみで動作します。

名称は **Phase**（位相）と **Slit**（スリット）を組み合わせた造語で、位相処理によって指定した定位の細い幅だけを通すイメージに由来しています。

## 動作要件

- macOS 14.2 以降
  - ソースからのビルド: Apple Silicon / Intel
  - GitHub Releases の配布バイナリ: 当面 **Apple Silicon（arm64）向け単体ビルド**
- Swift 6.0 以降（ソースビルド時。Xcode 本体不要、Command Line Tools でビルド可能）
- [mise](https://mise.jdx.dev/) 2026.11.0 以降（開発ツール管理）

## インストール（配布バイナリ）

[GitHub Releases](https://github.com/shota-kamezawa/phaslit/releases) から対象バージョンの `Phaslit-vX.Y.Z-macos-arm64.zip`（および検証用 `Phaslit-vX.Y.Z-macos-arm64.zip.sha256`）をダウンロードします。

```bash
# チェックサム検証（任意）
shasum -a 256 -c Phaslit-vX.Y.Z-macos-arm64.zip.sha256

# 展開して /Applications へ配置
ditto -x -k Phaslit-vX.Y.Z-macos-arm64.zip /Applications
```

> [!NOTE]
> 配布アプリは **アドホック署名（Apple Notarization なし）** のため、初回起動時に macOS の Gatekeeper 警告が表示されることがあります。起動できない場合は、`/Applications` へ配置後に以下のコマンドを実行するか、システム設定「プライバシーとセキュリティ」から「このまま開く」を選択してください。
>
> ```bash
> xattr -dr com.apple.quarantine /Applications/Phaslit.app
> ```

### v0.3.0 以前からのアップデート時の注意

Bundle Identifier を `dev.phaslit.app` から `io.github.shota-kamezawa.phaslit` へ変更しているため、アップデート後は macOS のシステム設定「プライバシーとセキュリティ」＞「画面収録とシステムオーディオ録音」で Phaslit の権限を再許可してください。保存済みのパラメータ設定やユーザープリセットは初回起動時に旧ドメインから自動で移行されます。

## 開発環境セットアップ

```bash
# mise でロック済みツール（gitleaks / jactionlint / lefthook / shellcheck）をインストール
mise trust
mise install

# Git フック（pre-commit / pre-push）を登録
mise x -- lefthook install
```

## ビルド・テスト・フォーマット

```bash
# ビルド
swift build

# 単体テスト（macOS Command Line Tools + Swift 6.4 系での TestingMacros 解決回避込み）
./scripts/run-tests.sh

# 単体テスト + カバレッジ計測（Sources/ 配下の全体・ターゲット別・ファイル別を集計出力）
./scripts/run-coverage.sh

# フォーマット & リント検査（Apple 公式 swift format）
swift format lint --strict -r Sources Tests Package.swift

# 自動フォーマット
swift format format --in-place -r Sources Tests Package.swift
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

## オフライン DSP 定量解析 CLI（開発用）

任意のローカル音声ファイル（MP3 / WAV / AIFF / FLAC / M4A 等、`AVAudioFile` 対応形式）に対して `PhaslitDSP` をオフライン実行し、分離性能や 2D スペクトル分布の定量メトリクスを標準出力へ集計表示する開発専用 CLI（`phaslit-analyze`、配布用 `.app` バンドルには含まれません）を利用できます。音声ファイルの書き出し・保存は行いません。

```bash
# デフォルト設定（FFT=2048, Hop=512）で解析
swift run phaslit-analyze /path/to/local-audio.mp3

# FFT サイズを切り替えて比較（--hop-size 未指定時は fftSize/4 を自動適用）
swift run phaslit-analyze /path/to/local-audio.mp3 --fft-size 1024

# 解析区間（秒）やホップサイズを指定して解析
swift run phaslit-analyze /path/to/local-audio.mp3 --fft-size 2048 --hop-size 512 --section 30-60
```

## バージョニング・リリース運用

- **バージョンの正（Single Source of Truth）**: `Resources/Info.plist`
  - `CFBundleShortVersionString`: 3 桁 SemVer（`X.Y.Z`、例: `0.1.0`）
  - `CFBundleVersion`: 単調増加する正の整数ビルド番号（`1`, `2`, `3`, ...）
- **Git タグ形式**: `vX.Y.Z`（例: `v0.1.0`）
- **リリース手順（GitHub Actions 完結・ローカルからのタグ push 不要）**:
  1. **バージョン更新 PR の作成・マージ**（`Info.plist` が未更新の場合）:
     - `Resources/Info.plist` の `CFBundleShortVersionString` を次バージョンに更新し、`CFBundleVersion` を `+1` する。
     - `./scripts/verify-release-version.sh X.Y.Z` で整合性を確認し、PR を作成して CI 通過後に `main` へマージする。
  2. **`Release` ワークフローの実行**:
     - GitHub Actions の **Release**（`.github/workflows/release.yml`）を `main` ブランチから手動実行（`workflow_dispatch`）し、`version` に `X.Y.Z` を入力する（CLI の場合: `gh workflow run release.yml --ref main -f version=X.Y.Z`）。
     - ワークフロー内で `main` ブランチ検証・`Info.plist` との一致検証・既存タグ重複チェック・`swift format lint`・`./scripts/run-tests.sh`・`./scripts/build-app.sh release`・`.zip` / `.sha256` 生成を実行する。
     - すべて成功した後に `gh release create` でタグ `vX.Y.Z` と GitHub Release（自動生成リリースノート＋アセット付き）を同時作成・公開する。
     - ※`dry_run=true` を指定すると、タグと GitHub Release を作成せずに検証・ビルド・成果物生成のみ実行できる。
- **エージェント向け手順（Skill）**: リリース作業をエージェントと進めるための手順書を `.agents/skills/release/SKILL.md` に配置しています。

## セキュリティ・ワークフロー検証

- **開発ガードレール**: `AGENTS.md`（Apple 規約・著作権・知財・OSS ライセンス方針）および `.github/pull_request_template.md`（PR チェックリスト）に加え、`./scripts/check-compliance.sh` で非公開 API 参照（`PrivateFrameworks` / `dlopen` / `dlsym`）および音声ファイル混入を検知
- **ツールバージョン固定**: `mise.toml`（パッチバージョン固定・`minimum_release_age = "3d"`）+ `mise.lock`（ツール更新後は `mise lock` で同期、CI で `mise lock --check` を検証）
- **ツール月次自動更新**: `.github/workflows/update-mise.yml`（毎月1日 09:00 JST および手動実行で `mise upgrade --bump --no-global` を実行し、署名済み更新 PR を自動作成。`GITHUB_TOKEN` 作成のため CI は PR 画面で **Approve and run** を承認して実行）
- **GitHub Actions 依存固定**: `.github/workflows/actions.lock`（ワークフロー変更後は `gh actions-lock` を実行）+ `.github/dependabot.yml`（月次・3 日クールダウン）
- **Git フック（`lefthook.yml`）**:
  - `pre-commit`: `./scripts/check-compliance.sh --staged` / `gitleaks` / `jactionlint` / `shellcheck` / `swift format lint` / `./scripts/run-tests.sh`
  - `pre-push`: `swift build` / `./scripts/build-app.sh debug`

## モジュール構成

- `PhaslitApp`: SwiftUI エントリポイント・UI
- `PhaslitAudio`: Core Audio Process Tap による音声キャプチャ・出力制御
- `PhaslitDSP`: リアルタイム DSP（STFT / ISTFT・定位ベース抽出／除去）
- `PhaslitBenchmark`: 開発用オフライン DSP 定量解析 CLI（`phaslit-analyze`、配布バンドル外）
- `PhaslitAppTests`: `PhaslitApp`（ViewModel・UI ロジック）の単体テスト
- `PhaslitAudioTests`: `PhaslitAudio` の単体テスト
- `PhaslitDSPTests`: `PhaslitDSP` の単体テスト
- `PhaslitBenchmarkTests`: `PhaslitBenchmark` の単体テスト

## ライセンス

[MIT License](LICENSE) の下で公開しています。詳細は [LICENSE](LICENSE) を参照してください。
