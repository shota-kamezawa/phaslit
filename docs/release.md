<!--
役割: Phaslit のバージョニング規約と GitHub Actions 完結のリリース運用ガイド。
Non-Goals: ローカル開発環境構築（docs/development.md）、アーキテクチャ設計（docs/architecture.md）、時系列のリリース履歴は書かない。
メンテナンス原則: 追記ではなく置換（Replace, don't append）。
-->

# リリース・バージョニングガイド

Phaslit のバージョン管理および GitHub Actions（[`.github/workflows/release.yml`](../.github/workflows/release.yml)）を用いたリリース手順を定めています。

- 開発・テスト・ビルド手順: [docs/development.md](development.md)
- アーキテクチャ設計: [docs/architecture.md](architecture.md)
- 開発・配布ガードレール: [AGENTS.md](../AGENTS.md)

## バージョニング規約

- **バージョンの正（Single Source of Truth）**: [`Resources/Info.plist`](../Resources/Info.plist)
  - `CFBundleShortVersionString`: 3 桁 SemVer（`X.Y.Z`、例: `0.5.0`）
  - `CFBundleVersion`: 単調増加する正の整数ビルド番号（`1`, `2`, `3`, ...）
- **Git タグ形式**: `vX.Y.Z`（例: `v0.5.0`）
- **運用ルール**:
  - ローカルから `git tag` やタグ push は行いません。タグと GitHub Release は必ず `release.yml` 経由で作成します。
  - `main` への直接 push は行いません。`Resources/Info.plist` の更新は必ず PR を経由して `main` へマージします。

## リリース手順（GitHub Actions 完結）

### 1. バージョン更新 PR の作成・マージ（`Info.plist` 未更新の場合）

`origin/main` の `Resources/Info.plist` がすでにリリース対象バージョン `X.Y.Z` と一致し、かつタグ `vX.Y.Z` が未存在であれば本手順はスキップできます。

1. `origin/main` からリリース準備ブランチ（例: `release/vX.Y.Z`）を作成し、`Resources/Info.plist` を更新します。
   ```bash
   /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString X.Y.Z" Resources/Info.plist
   /usr/libexec/PlistBuddy -c "Set :CFBundleVersion <NEW_BUILD_NUMBER>" Resources/Info.plist
   ```
2. 整合性を検証します。
   ```bash
   ./scripts/verify-release-version.sh X.Y.Z
   ```
3. Draft PR を作成し、CI 通過後に `main` へマージします。

### 2. `Release` ワークフローの実行

GitHub Actions の **Release**（[`.github/workflows/release.yml`](../.github/workflows/release.yml)）を `main` ブランチから手動実行（`workflow_dispatch`）し、`version` に `X.Y.Z`（`v` なし）を入力します。

```bash
# 本番リリース実行（タグ・GitHub Release 作成あり）
gh workflow run release.yml --ref main -f version=X.Y.Z

# 事前検証のみ（タグ・GitHub Release を作成せずビルドと成果物生成まで実行）
gh workflow run release.yml --ref main -f version=X.Y.Z -f dry_run=true
```

ワークフロー内では以下が自動実行されます。

1. **`verify-and-build`（`macos-latest` / Apple Silicon `arm64`）**:
   - `main` ブランチ検証（`dry_run=false` 時）・`Resources/Info.plist` とのバージョン一致検証・既存タグ重複チェック
   - `swift format lint --strict -r Sources Tests Package.swift`
   - `./scripts/run-tests.sh`
   - `./scripts/build-app.sh release`
   - `Phaslit-vX.Y.Z-macos-arm64.zip` と `Phaslit-vX.Y.Z-macos-arm64.zip.sha256` の生成および Artifact アップロード
2. **`publish`（`dry_run=false` かつ `main` 時）**:
   - SHA-256 チェックサム検証
   - `gh release create` によるタグ `vX.Y.Z` と GitHub Release（自動生成リリースノート＋`.zip` / `.sha256` アセット付き）の同時公開

## 配布バイナリ仕様と署名方針

- 配布バイナリは当面 **Apple Silicon（`arm64`）向け単体ビルド** です（Intel Mac 環境ではソースからのビルドを案内します）。
- 現行の配布アプリは **アドホック署名（Apple Notarization なし）** としています（将来の Developer ID 署名・Notarization 要件や Mac App Store 検討時の確認事項は [AGENTS.md](../AGENTS.md) を参照してください）。

## エージェント向けリリース手順（Skill）

AI エージェントと協働してリリース作業を進めるための詳細手順書を [`.agents/skills/release/SKILL.md`](../.agents/skills/release/SKILL.md) に配置しています（本番リリース実行前のユーザー確認ガード等を含む）。
