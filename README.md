# Phaslit

**機械学習・AI モデル不要。純粋な音声信号処理（DSP）のみでステレオ定位をリアルタイムに抽出・除去する macOS アプリ。**

**Phaslit**（/ˈfeɪzlɪt/、フェイズリット）は、macOS で再生中の音声やローカル音声ファイルから、特定の定位（パン位置）と周波数帯域の成分をリアルタイムに抽出・除去できるデスクトップアプリです。  
名称は **Phase**（位相）と **Slit**（スリット）を組み合わせた造語で、位相・共分散解析によって狙った定位の細い幅だけを通すイメージに由来しています。

- **純粋 DSP によるローカル完結処理**: STFT＋ステレオ定位・位相解析のみで動作し、外部通信や機械学習モデルのダウンロードは不要です。
- **録音・ファイル書き出しなし**: ライブ入力音声の録音やオーディオファイルの保存・書き出しは行わず、リアルタイムの聴取・モニタリング用途に特化しています。

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/phaslit-main-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="docs/images/phaslit-main-light.png">
    <img alt="Phaslit メインウィンドウ（ライブ入力・Vocal Isolate）" src="docs/images/phaslit-main-light.png" width="860">
  </picture>
</p>

## 主な特徴・機能

### 1. リアルタイム定位抽出・除去（Isolate / Cut）＋ 周波数帯域フィルタ

- **Isolate / Cut モード**: 指定した定位（`Pan`）と幅（`Width`）の成分だけを抽出（`Isolate`）、または減衰（`Cut`）し、`Depth` で効きの強さを連続調整できます。
- **24 dB/oct ゼロ位相帯域フィルタ（HPF / LPF）**: `20 Hz`〜`20 kHz` の範囲で定位マスクを適用する周波数帯域を制限できます（例: 低域のキック／ベースを残したまま中央のボーカル帯域だけを扱う）。
- **比較・モニター支援**: 処理後出力をモノラル合算して両耳から確認する `Mono Monitor` と、原音スルー比較用の `Bypass`（`⌘B`）を備えています。

### 2. 2D 空間スペクトル可視化

- **リアルタイム 2D マップ**: 横軸（定位 `L`〜`C`〜`R`）× 縦軸（対数周波数 `20 Hz`〜`20 kHz`）のヒートマップ上に、現在のマスク領域と HPF / LPF ラインを重ねて表示します。
- **直感操作**: 2D マップ上を左右にドラッグして `Pan` を調整でき、ダブルクリックで中央（`0.00`）へリセットできます。1D のゲインカーブ表示（`カーブ`）への切り替えにも対応しています。

### 3. ライブ入力 & ローカルファイル再生

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/phaslit-file-playback-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="docs/images/phaslit-file-playback-light.png">
    <img alt="Phaslit ファイル再生モード（再生速度 0.75x・A-B ループ・Left Guitar）" src="docs/images/phaslit-file-playback-light.png" width="860">
  </picture>
</p>

- **ライブ入力（Core Audio Process Tap）**: macOS のシステム全体の音声、または再生中の特定アプリの音声をキャプチャしてリアルタイム処理します。再生・出力デバイスの切り替えにも自動で追従します。
- **ローカルファイル再生**: WAV / MP3 / M4A / AIFF / FLAC などのローカル音声ファイルをウィンドウへドラッグ＆ドロップ（またはファイル選択）して再生できます。
  - **ピッチ維持の再生速度変更**: `0.5x`〜`1.5x` の範囲で音程を変えずに速度を調整できます（`0.5x` / `0.75x` / `1.0x` / `1.25x` / `1.5x` プリセット、`⌘-` / `⌘=` / `⌘0` 対応）。
  - **A-B ループ**: 任意区間の繰り返し再生に対応し、A/B 点の設定（`⌘[` / `⌘]`）・ループ切替（`⌘L`）・クリア（`⇧⌘L`）・`0.1 秒`単位の微調整が行えます。

### 4. 低遅延ハードウェア入力モニター

- マイクやオーディオインターフェースからの入力音声を、STFT DSP を通さない独立した低遅延パスで再生音声と同時にモニターできます。
- バッファサイズ切替（`64` / `128` / `256` / `512 samples`）、入力チャンネル選択、モニター音量・ミュート、RMS / Peak レベルメーター（`CLIP` 検知）、内蔵マイク×内蔵出力使用時のハウリング注意表示を備えています。

### 5. プリセット・メニューバー常駐・FFT 設定

- **プリセット**: 6 種類の組み込みプリセット（`Vocal Isolate` / `Vocal Cut` / `Left Guitar` / `Right Guitar` / `Bass Focus` / `Flat`）に加え、ユーザープリセットの保存・リネーム・更新・削除ができます。
- **メニューバー常駐**: ウィンドウを閉じても動作を継続するメニューバー常駐モード（ウィンドウクローズ時の Dock アイコン非表示オプション付き）に対応し、メニューバーから開始／停止・`Bypass`・プリセット・入力モニターを素早く操作できます。
- **FFT サイズ切替とレイテンシー表示**: 周波数分解能重視の `標準 (2048)` と応答性重視の `低遅延 (1024)` を切り替えられ、現在の付加レイテンシー／出力遅延の内訳をバッジから確認できます。

## 想定ユースケース

- **楽器の耳コピ・特定パートの聴き取り**: `Left Guitar` や `Vocal Isolate` などのプリセットと HPF / LPF で目的のパートを際立たせ、ファイル再生の速度変更（`0.75x` 等）や A-B ループでフレーズを繰り返し確認できます。
- **マイナスワン演奏・歌唱練習**: ボーカルや特定楽器を `Cut` して伴奏を流しながら、低遅延のハードウェア入力モニターで自分の演奏・歌唱を重ねて練習できます。
- **楽曲ミックスの定位・帯域バランス確認**: 2D 空間スペクトル分布や `Mono Monitor`・`Bypass` 比較により、各帯域が左右どの位置に配置されているかを視覚・聴覚の両面から確認できます。

## 動作要件

- **OS**: macOS 14.2 以降
- **配布バイナリ**: 当面 **Apple Silicon（`arm64`）向け単体ビルド**
  - Intel Mac 環境ではソースからのビルドに対応しています（[開発・運用ガイド](docs/development.md) を参照）。

## インストール（GitHub Releases）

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

### 必要な macOS 権限

- **ライブ入力**: 初回利用時にシステム設定「プライバシーとセキュリティ」＞「画面収録とシステムオーディオ録音」で **Phaslit** の許可が必要です（アプリ内の案内カードからも設定画面を開けます）。
- **ハードウェア入力モニター**: 入力モニターを有効化する際、「プライバシーとセキュリティ」＞「マイク」の許可が必要です。

### `v0.3.0` 以前からのアップデート時の注意

Bundle Identifier を `dev.phaslit.app` から `io.github.shota-kamezawa.phaslit` へ変更しているため、アップデート後はシステム設定「プライバシーとセキュリティ」＞「画面収録とシステムオーディオ録音」で Phaslit の権限を再許可してください。保存済みのパラメータ設定やユーザープリセットは初回起動時に旧ドメインから自動で移行されます。

## ドキュメント（開発者・メンテナー向け）

| ドキュメント | 内容 |
| --- | --- |
| [docs/architecture.md](docs/architecture.md) | 4 層・9 ターゲット構成、境界規則、機能スライス索引、リアルタイム不変条件・DSP 概要 |
| [docs/development.md](docs/development.md) | 開発環境セットアップ、ビルド・テスト・カバレッジ、`build-app.sh`、`phaslit-analyze` CLI、スクリーンショット再生成、セキュリティ運用 |
| [docs/release.md](docs/release.md) | バージョニング規約および GitHub Actions 完結のリリース手順 |
| [AGENTS.md](AGENTS.md) | Apple 規約・著作権・知財・OSS ライセンス・検証コマンドの開発ガードレール |

## ライセンス

[MIT License](LICENSE) の下で公開しています。詳細は [LICENSE](LICENSE) を参照してください。
