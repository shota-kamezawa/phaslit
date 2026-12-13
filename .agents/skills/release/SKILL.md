---
name: release
description: >-
  Phaslit のバージョン更新 PR 作成から GitHub Actions (.github/workflows/release.yml) による
  GitHub Release・タグ発行までの一連のリリース手順を実行するスキル。
  ユーザーが「バージョンを切りたい」「リリースしたい」「vX.Y.Z をリリースして」などと依頼したときに使用する。
---

# Phaslit リリース手順

`Resources/Info.plist` をバージョンの正（SSOT）とし、ローカルからタグを push せず GitHub Actions（`.github/workflows/release.yml` の `workflow_dispatch`）で検証・ビルド・タグおよび GitHub Release の同時作成を行う手順です。

## ルール・ガード

- **ローカルから `git tag` / タグ push は行わない**。タグと GitHub Release は必ず `release.yml` 経由で作成する。
- **`main` への直接 push は行わない**。`Resources/Info.plist` の更新は必ず PR を経由して `main` にマージする。
- **本番リリース（`dry_run=false`）のワークフロー実行前は、必ずユーザーの明示的な確認を取る**。

## ステップ 1: 現状確認

以下を確認し、ユーザーに現在の状態を簡潔に共有する。

1. `Resources/Info.plist` の現在値を確認する:
   ```bash
   /usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Resources/Info.plist
   /usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' Resources/Info.plist
   ```
2. 最新のタグ・GitHub Release と、前回リリース以降の `main` の変更履歴を確認する:
   ```bash
   git fetch origin main --tags
   gh release list --limit 5
   git log --oneline origin/main -n 20
   ```
   （直近タグがある場合は `git log --oneline <latest-tag>..origin/main` で差分を確認する。）

## ステップ 2: リリースバージョンの合意

- 変更内容をもとに次の SemVer（`X.Y.Z`、`v` なし）とビルド番号（`CFBundleVersion + 1`）を提案し、ユーザーと合意する。
- `origin/main` の `Resources/Info.plist` が既に対象バージョン `X.Y.Z` と一致しており、かつタグ `vX.Y.Z` が未存在（例: 初回 `0.1.0`）であれば、ステップ 3（バージョン更新 PR）をスキップしてステップ 4 へ進む。

## ステップ 3: バージョン更新 PR の作成・マージ（更新が必要な場合）

1. 作業ツリーがクリーンであることを確認し、`origin/main` からブランチを作成する:
   ```bash
   git checkout -b release/vX.Y.Z origin/main
   ```
2. `Resources/Info.plist` を更新する:
   ```bash
   /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString X.Y.Z" Resources/Info.plist
   /usr/libexec/PlistBuddy -c "Set :CFBundleVersion <NEW_BUILD_NUMBER>" Resources/Info.plist
   ```
3. 整合性を検証する:
   ```bash
   mise run check:release-version X.Y.Z
   ```
4. 差分を確認し、署名付きコミットを作成して push し、Draft PR を作成する:
   - コミットメッセージ例: `chore: vX.Y.Z リリースに向けてバージョンを更新`
   - PR 作成後、CI 通過と `main` へのマージをユーザーに依頼し、マージ完了まで待機する。

## ステップ 4: Release ワークフローの実行

1. `origin/main` を最新化し、対象バージョンの `Resources/Info.plist` が `origin/main` に反映済みであること、およびタグ `vX.Y.Z` / Release `vX.Y.Z` が未存在であることを確認する:
   ```bash
   git fetch origin main --tags
   git show origin/main:Resources/Info.plist | grep -A1 -E 'CFBundleShortVersionString|CFBundleVersion'
   git rev-parse -q --verify refs/tags/vX.Y.Z || echo "tag not found (OK)"
   gh release view vX.Y.Z 2>/dev/null || echo "release not found (OK)"
   ```
2. ユーザーの最終承認を得てから、本番リリースを実行する（事前検証のみ行いたい場合は `-f dry_run=true` を指定する）:
   ```bash
   gh workflow run release.yml --ref main -f version=X.Y.Z
   ```

## ステップ 5: 実行監視と公開結果の確認

1. 起動したワークフローの Run ID を確認し、完了まで監視する:
   ```bash
   gh run list --workflow release.yml --limit 3
   gh run watch <RUN_ID>
   ```
2. 成功したら、作成された GitHub Release の URL・タグ・アセット（`Phaslit-vX.Y.Z-macos-arm64.zip` と `.sha256`）・リリースノートを確認し、ユーザーに報告する:
   ```bash
   gh release view vX.Y.Z
   ```
3. 失敗した場合はログを確認して原因を報告する:
   ```bash
   gh run view <RUN_ID> --log-failed
   ```
   （`verify-and-build` または `attest` 段階で失敗した場合、タグおよび GitHub Release は作成されないため、原因修正後に再実行できる。）
