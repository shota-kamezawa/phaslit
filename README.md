<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/phaslit-app-icon-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="docs/images/phaslit-app-icon-light.png">
    <img alt="Phaslit アプリアイコン" src="docs/images/phaslit-app-icon-light.png" width="128" height="128">
  </picture>
</p>

<h1 align="center">Phaslit</h1>

<p align="center">
  <strong>聴きたい音だけ際立たせる。消したい音だけ引く。</strong>
</p>

<p align="center">
  日本語 | <a href="README.en.md">English</a>
</p>

**Phaslit**（/ˈfeɪzlɪt/、フェイズリット）は、Mac で流れている音声やローカルの音声ファイルから、ボーカル・ギター・ベースといった特定のパートをその場で際立たせたり小さくしたりできる macOS アプリです。クラウド処理やネット接続は不要で、オフラインのまま手元の Mac だけで軽快に動きます。

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/ja/phaslit-main-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="docs/images/ja/phaslit-main-light.png">
    <img alt="Phaslit メインウィンドウ" src="docs/images/ja/phaslit-main-light.png" width="860">
  </picture>
</p>

## こんなときに

- **耳コピ・フレーズの聴き取り**: 目的のパートだけを浮かび上がらせ、再生速度の変更・キー変更・A-B ループで難しいフレーズを繰り返し確認できます。
- **演奏・歌唱のマイナスワン練習**: ボーカルや自分の担当パートを小さくして伴奏を流し、声域やチューニングに合わせてキーを変えながら、マイクや楽器の音を遅延なく重ねて練習できます。
- **ミックスのバランス確認**: 低音から高音まで左右のどこに音が集まっているかをマップで見ながら、原音との比較やモノラル確認でバランスをチェックできます。

## 主な機能

- **直感的な音の抽出・除去（Isolate / Cut）**: 左右の位置・幅・周波数帯域を指定して、狙ったパートだけを抽出または減衰できます。2D マップ上のドラッグ操作や、用途別プリセットからすぐに調整を始められます。
- **ライブ入力**: Mac で再生中のシステム全体、または特定アプリの音声をそのままリアルタイム処理し、キー変更（±12 半音）も行えます。※リアルタイム聴取専用のため、録音やファイル書き出しには対応していません。
- **ファイル再生**: 手元の音声ファイルをドラッグ＆ドロップで読み込み、再生速度の調整、キー変更（±12 半音）、A-B ループ再生ができます。
- **低遅延の入力モニター**: マイクやオーディオインターフェースからの入力を、エフェクト処理の遅延を挟まずに再生音声と重ねてモニターできます。
- **メニューバー常駐**: ウィンドウを閉じても動作を続け、メニューバーからすばやく操作できます。

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/ja/phaslit-file-playback-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="docs/images/ja/phaslit-file-playback-light.png">
    <img alt="Phaslit ファイル再生モード" src="docs/images/ja/phaslit-file-playback-light.png" width="860">
  </picture>
</p>

## インストール

**動作環境**: macOS 14.2 以降（配布バイナリは Apple Silicon 向けです。Intel Mac では[ソースからビルド](docs/development.md)できます）

1. [GitHub Releases](https://github.com/shota-kamezawa/phaslit/releases) から最新の `Phaslit-vX.Y.Z-macos-arm64.dmg` をダウンロードします。
2. ダウンロードした `.dmg` ファイルをダブルクリックして開き、`Phaslit.app` を `Applications` フォルダへドラッグ＆ドロップします。

> [!NOTE]
> 本アプリは Apple の公証（Notarization）を取得していないため、初回起動時に警告が表示されることがあります。その場合は、システム設定の「プライバシーとセキュリティ」から「このまま開く」を選択してください。
> コマンドでの解除方法やビルド来歴の検証手順は、各リリースページに記載しています。

### 初回利用時に必要な権限

- **ライブ入力を使う場合**: システム設定「プライバシーとセキュリティ」＞「画面収録とシステムオーディオ録音」で Phaslit を許可してください。
- **入力モニターを使う場合**: システム設定「プライバシーとセキュリティ」＞「マイク」で Phaslit を許可してください。

## 開発者向けドキュメント

ビルド手順や設計仕様の詳細は以下を参照してください。

- [docs/architecture.md](docs/architecture.md) — システム構成・DSP 概要
- [docs/design.md](docs/design.md) — UI/UX 設計・キーボードショートカット一覧
- [docs/development.md](docs/development.md) — 開発環境セットアップ・ビルド・検証手順
- [docs/release.md](docs/release.md) — リリースフロー・バージョニング規約
- [AGENTS.md](AGENTS.md) — 開発・配布・知財に関するガードレール

## ライセンス

[MIT License](LICENSE)
