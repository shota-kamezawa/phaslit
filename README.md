# Phaslit

**Phaslit**（/ˈfeɪzlɪt/、フェイズリット）は、macOS で再生中のステレオ音声から特定の定位（パン位置）の成分をリアルタイムに抽出・除去するデスクトップアプリです。  
機械学習を使わず、純粋な音声信号処理（STFT＋ステレオ定位・位相解析）のみで動作します。

名称は **Phase**（位相）と **Slit**（スリット）を組み合わせた造語で、位相処理によって指定した定位の細い幅だけを通すイメージに由来しています。

## 動作要件

- macOS 14.2 以降（Apple Silicon / Intel）
- Swift 6.0 以降（Xcode 本体不要、Command Line Tools でビルド可能）
- [mise](https://mise.jdx.dev/) 2026.11.0 以降（開発ツール管理）

## 開発環境セットアップ

```bash
# mise でロック済みツール（lefthook / jactionlint / gitleaks）をインストール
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

## セキュリティ・ワークフロー検証

- **ツールバージョン固定**: `mise.toml`（パッチバージョン固定・`minimum_release_age = "3d"`）+ `mise.lock`（ツール更新後は `mise lock` で同期、CI で `mise lock --check` を検証）
- **ツール月次自動更新**: `.github/workflows/update-mise.yml`（毎月1日 09:00 JST および手動実行で `mise upgrade --bump --no-global` を実行し、署名済み更新 PR を自動作成。`GITHUB_TOKEN` 作成のため CI は PR 画面で **Approve and run** を承認して実行）
- **GitHub Actions 依存固定**: `.github/workflows/actions.lock`（ワークフロー変更後は `gh actions-lock` を実行）
- **Git フック（`lefthook.yml`）**:
  - `pre-commit`: `gitleaks` / `jactionlint` / `swift format lint` / `./scripts/run-tests.sh`
  - `pre-push`: `swift build` / `./scripts/build-app.sh debug`

## モジュール構成

- `PhaslitApp`: SwiftUI エントリポイント・UI
- `PhaslitAudio`: Core Audio Process Tap による音声キャプチャ・出力制御
- `PhaslitDSP`: リアルタイム DSP（STFT / ISTFT・定位ベース抽出／除去）
- `PhaslitAppTests`: `PhaslitApp`（ViewModel・UI ロジック）の単体テスト
- `PhaslitAudioTests`: `PhaslitAudio` の単体テスト
- `PhaslitDSPTests`: `PhaslitDSP` の単体テスト

## ライセンス

[MIT License](LICENSE) の下で公開しています。詳細は [LICENSE](LICENSE) を参照してください。
