## 概要

<!-- 変更の目的と概要を記載してください -->

Closes #

## 主な変更内容

-

## 検証結果

- [ ] `./scripts/check-compliance.sh`
- [ ] `swift format lint --strict -r Sources Tests Package.swift`
- [ ] `./scripts/run-tests.sh`

## 規約・権利・ライセンス チェックリスト

- [ ] 公開 API のみを使用しており、非公開 API（`PrivateFrameworks` / `dlopen` / `dlsym` 等）を含まない
- [ ] 権限を要する API を追加・変更する場合、`Info.plist` の `UsageDescription` と将来の Hardened Runtime / Notarization エンタイトルメント要件を明記した（該当なしの場合はチェック）
- [ ] ライブ入力音声の録音・書き出し・DRM 迂回・特定商用サービス名での訴求を行っていない
- [ ] 検証用の実音声ファイル（`.mp3` / `.wav` / `.m4a` / `.flac` / `.aiff` / `.aac`）が混入していない
- [ ] 外部パッケージ依存を追加していない（やむを得ず追加する場合は MIT ライセンスとの両立性を確認済み）
