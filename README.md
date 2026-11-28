# Phaslit

Phaslit は、macOS で再生中のステレオ音声から特定の定位（パン位置）の成分をリアルタイムに抽出・除去するデスクトップアプリです。  
機械学習を使わず、純粋な音声信号処理（STFT＋ステレオ定位・位相解析）のみで動作します。

## 動作要件

- macOS 14.2 以降（Apple Silicon / Intel）
- Swift 6.0 以降（Xcode 本体不要、Command Line Tools でビルド可能）

## ビルド・テスト

```bash
# ビルド
swift build

# 単体テスト
swift test
```

## `.app` バンドルの生成と起動

```bash
# Release 構成で build/Phaslit.app を生成（アドホック署名付き）
./scripts/build-app.sh

# Debug 構成で生成する場合
./scripts/build-app.sh debug

# アプリ起動
open build/Phaslit.app
```

## モジュール構成

- `PhaslitApp`: SwiftUI エントリポイント・UI
- `PhaslitAudio`: Core Audio Process Tap による音声キャプチャ・出力制御
- `PhaslitDSP`: リアルタイム DSP（STFT / ISTFT・定位ベース抽出／除去）
- `PhaslitDSPTests`: `PhaslitDSP` の単体テスト
