<!--
役割: Phaslit のバージョニング規約・リリースフロー概要・入口コマンド。
Non-Goals: release.yml 内部の個別ステップ列挙、対話的な詳細手順・確認ガード・Run 監視（.agents/skills/release/SKILL.md へ委ねる）、時系列のリリース履歴は書かない。
メンテナンス原則: 追記ではなく置換（Replace, don't append）。
-->

# リリース・バージョニングガイド

Phaslit のバージョニング規約と、GitHub Actions（[`.github/workflows/release.yml`](../.github/workflows/release.yml)）を入口としたリリースフローの概要を定めています。

- 対話的な詳細手順・確認ガード・Run 監視: [`.agents/skills/release/SKILL.md`](../.agents/skills/release/SKILL.md)
- 開発・テスト・ビルド手順: [docs/development.md](development.md)
- 配布ガードレール・将来の署名方針: [AGENTS.md](../AGENTS.md)

## バージョニング規約

- **バージョンの正（Single Source of Truth）**: [`Resources/Info.plist`](../Resources/Info.plist)
  - `CFBundleShortVersionString`: 3 桁 SemVer（`X.Y.Z`、例: `0.5.0`）
  - `CFBundleVersion`: 単調増加する正の整数ビルド番号（`1`, `2`, `3`, ...）
- **Git タグ形式**: `vX.Y.Z`（例: `v0.5.0`）
- **禁止事項**:
  - ローカルから `git tag` やタグ push は行いません。タグと GitHub Release は必ず `release.yml` 経由で作成します。
  - `main` への直接 push は行いません。`Resources/Info.plist` の更新は必ず PR を経由して `main` へマージします。

## リリースフロー概要と入口コマンド

リリースは **バージョン更新 PR のマージ** と **`Release` ワークフロー実行** の 2 段階で進めます（`origin/main` の `Resources/Info.plist` が既に対象バージョンと一致し、タグ `vX.Y.Z` が未存在であれば段階 1 は不要です）。

1. **バージョン更新 PR の作成・マージ**: [`Resources/Info.plist`](../Resources/Info.plist) を更新し、PR 経由で `main` へマージします（形式検証は `mise run check` および CI で自動実行されます）。
2. **`Release` ワークフローの実行**: `main` ブランチから [`.github/workflows/release.yml`](../.github/workflows/release.yml) を `workflow_dispatch` で実行します。公開バージョンは対象コミットの [`Resources/Info.plist`](../Resources/Info.plist) から自動決定されます。
   ```bash
   # 本番リリース実行（タグ・GitHub Release を同時作成）
   gh workflow run release.yml --ref main

   # 事前検証のみ（タグ・GitHub Release を作成しない）
   gh workflow run release.yml --ref main -f dry_run=true
   ```

本番リリース（`dry_run=false`）時の `release.yml` は、事前検証（`preflight`）で [`Resources/Info.plist`](../Resources/Info.plist) のバージョン検証、リモートに同一タグおよび GitHub Release が存在しないことの確認、最新リリースからのビルド番号（`CFBundleVersion`）単調増加確認、および対象コミットに対する `main` ブランチの必須 CI（[`.github/arbitre.yaml`](../.github/arbitre.yaml) の `required-checks` で定義）の完了・成功を通過したうえで、リリースビルド・DMG パッケージング・ジョブ間ダイジェスト検証・Artifact Attestation 付与がすべて通った場合のみタグと GitHub Release を同時作成する設計となっており、途中失敗時にはタグを作成しません（`dry_run=true` の事前検証実行時は必須 CI チェックをスキップします）。

## 配布バイナリ仕様と署名方針

- 配布バイナリは当面 **Apple Silicon（`arm64`）向け単体ビルド** です（Intel Mac 環境ではソースからのビルドを案内します）。
- 現行の配布アプリは **アドホック署名（Apple Notarization なし）** としています（将来の Developer ID 署名・Notarization 要件や Mac App Store 展開時の確認事項は [AGENTS.md](../AGENTS.md) を参照してください）。
- 配布物は初回導入向けのドラッグ＆ドロップ型 **`.dmg`** 単体とし、GitHub Artifact Attestations（SLSA Build Provenance）を付与しています（`gh attestation verify` でビルド来歴を検証できます）。
- 読み取り専用ボリューム（`.dmg` 内）や App Translocation の一時領域から直接起動した場合は、起動時に `Applications` フォルダへの移動を案内して終了します。
