---
name: release
description: >-
  Phaslit のバージョン更新・README アセット更新 PR の作成から GitHub Actions (.github/workflows/release.yml) による
  GitHub Release・タグ発行までの一連のリリース手順を実行するスキル。
  ユーザーが「バージョンを切りたい」「リリースしたい」「vX.Y.Z をリリースして」などと依頼したときに使用する。
---

# Phaslit リリース手順

バージョニング規約・禁止事項・リリースフローの前提は [`docs/release.md`](../../../docs/release.md)、README 用スクリーンショットおよびアプリアイコン派生アセット再生成の詳細は [`docs/development.md`](../../../docs/development.md) を正（SSOT）とし、本スキルでは対話的な実行手順と確認ガードのみを定義する。

## 対話ガード

- [`docs/release.md`](../../../docs/release.md) の禁止事項（ローカルでのタグ作成・push 禁止、`main` への直接 push 禁止）を遵守する。
- **本番リリース（`dry_run=false`）のワークフロー実行前は、必ずユーザーの明示的な確認を取る**。

## 1. 現状確認とバージョン合意

1. `Resources/Info.plist` の現在値・最新 Release・前回タグ以降の差分を確認し、ユーザーへ簡潔に共有する:
   ```bash
   /usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Resources/Info.plist
   /usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' Resources/Info.plist
   git fetch origin main --tags
   gh release list --limit 5
   git log --oneline <latest-tag>..origin/main
   ```
   （初回リリース時は `git log --oneline origin/main -n 20` を確認する。）
2. 次の SemVer（`X.Y.Z`、`v` なし）とビルド番号（`CFBundleVersion + 1`）を提案し、ユーザーと合意する。
3. `origin/main` の `Resources/Info.plist` が既に `X.Y.Z` と一致し、タグ `vX.Y.Z` が未存在であれば手順 2 をスキップして手順 3 へ進む。

## 2. リリース準備 PR の作成・マージ

1. クリーンな作業ツリーで `origin/main` からブランチを作成する:
   ```bash
   git switch --no-track -c release/vX.Y.Z origin/main
   ```
2. `Resources/Info.plist` を更新して整形する（形式検証は後続の `mise run check` で実行される）:
   ```bash
   /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString X.Y.Z" Resources/Info.plist
   /usr/libexec/PlistBuddy -c "Set :CFBundleVersion <NEW_BUILD_NUMBER>" Resources/Info.plist
   mise run format:dprint
   ```
3. [`docs/development.md`](../../../docs/development.md) に沿って README 用サムネイル（スクリーンショット）とアイコン派生アセットを最新化する:
   - スクリーンショット再生成: `mise run generate:screenshots` を実行し、`docs/images/ja/`・`docs/images/en/` の差分を確認・反映する。
   - アイコン派生アセット再生成: `Resources/AppIcon.icon` に変更がある場合（または再生成可能な Xcode 環境での同期確認として）`mise run generate:icons` を実行し、`docs/images/phaslit-app-icon-{light,dark}.png` と `Resources/AppIcon.icns` の差分を確認・反映する（`Resources/AppIcon.icon` 未変更かつ `ictool` 不在環境ではスキップ可。変更があるのに `ictool` 不在の場合はユーザーへ報告する）。
4. `mise run check`（および必要に応じて `mise run test`）で検証し、意味のある単位で署名付きコミットを作成して push し、Draft PR を作成する。
   - バージョン更新コミット例: `chore: vX.Y.Z リリースに向けてバージョンを更新`
5. CI 通過と `main` へのマージをユーザーに依頼し、マージ完了まで待機する。

## 3. Release ワークフローの実行

1. `origin/main` の反映、必須 CI の完了・成功、およびタグ・Release の未存在を確認する:
   ```bash
   git fetch origin main --tags
   git show origin/main:Resources/Info.plist | grep -A1 -E 'CFBundleShortVersionString|CFBundleVersion'
   gh api --paginate "repos/{owner}/{repo}/commits/$(git rev-parse origin/main)/check-runs?per_page=100" \
     --jq '.check_runs[] | "\(.id)\t\(.name)\t\(.status)\t\(.conclusion)"'
   git rev-parse -q --verify refs/tags/vX.Y.Z || echo "tag not found (OK)"
   gh release view vX.Y.Z 2>/dev/null || echo "release not found (OK)"
   ```
   本番リリースを実行する前に、[`.github/arbitre.yaml`](../../../.github/arbitre.yaml) の `required-checks` に定義された必須チェックの最新実行（最大 ID）がすべて `completed` かつ `success` であることを確認する。
2. ユーザーの最終承認を得てから、[`docs/release.md`](../../../docs/release.md) の入口コマンドでワークフローを実行する:
   ```bash
   gh workflow run release.yml --ref main
   ```
   （公開バージョンは `origin/main` の `Resources/Info.plist` から自動解決される。事前検証のみの場合は `-f dry_run=true` を付与する。）

## 4. 実行監視と公開結果の確認

1. Run ID を確認して完了まで監視する:
   ```bash
   gh run list --workflow release.yml --limit 3
   gh run watch <RUN_ID>
   ```
2. 成功時は `gh release view vX.Y.Z` で URL・タグ・アセット（`.zip` / `.sha256`）・リリースノートを確認して報告する。失敗時は `gh run view <RUN_ID> --log-failed` で原因を確認して報告する。
