<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/phaslit-app-icon-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="docs/images/phaslit-app-icon-light.png">
    <img alt="Phaslit アプリアイコン" src="docs/images/phaslit-app-icon-light.png" width="128" height="128">
  </picture>
</p>

<h1 align="center">Phaslit</h1>

<p align="center">
  <strong>機械学習モデル不要。純粋な音声信号処理（DSP）でステレオ定位をリアルタイムに抽出・除去する macOS アプリ。</strong>
</p>

**Phaslit**（/ˈfeɪzlɪt/、フェイズリット）は、**Phase**（位相）と **Slit**（スリット）を組み合わせた造語に由来し、STFT とステレオ位相・共分散解析によって再生中の音声やローカルファイルから特定のパン位置と周波数帯域の成分を抽出・除去します。外部通信やモデルのダウンロードは不要でローカル完結で動作し、ライブ入力音声の録音やファイル書き出しは行わないリアルタイム聴取・モニタリングに特化しています。

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/phaslit-main-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="docs/images/phaslit-main-light.png">
    <img alt="Phaslit メインウィンドウ（ライブ入力・Vocal Isolate）" src="docs/images/phaslit-main-light.png" width="860">
  </picture>
</p>

## 主な特徴・機能

### 1. リアルタイム定位抽出・除去（Isolate / Cut）＋ 周波数帯域フィルタ

- **Isolate / Cut モード**: 指定した定位（`Pan`）と幅（`Width`）の成分だけを抽出（`Isolate`）または減衰（`Cut`）し、`Depth` で効きの強さを連続調整できます。
- **24 dB/oct ゼロ位相帯域フィルタ（HPF / LPF）**: 可聴帯域全体に対して定位マスクを適用する周波数範囲を制限でき、低域のリズム隊を残したまま中〜高域の特定パートだけを扱うといった調整が可能です。
- **比較・モニター支援**: 処理後出力をモノラル合算して両耳から確認する `Mono Monitor` と、原音スルー比較用の `Bypass` を備えています。

### 2. 2D 空間スペクトル可視化

- **リアルタイム 2D マップ**: 横軸（定位 `L`〜`R`）× 縦軸（対数周波数）のヒートマップ上に、現在のマスク領域と HPF / LPF ラインを重ねて表示します。
- **直感操作**: マップ上のドラッグによる `Pan` 調整やダブルクリックでのリセットに対応し、1D ゲインカーブ表示への切り替えも可能です。

### 3. ライブ入力 & ローカルファイル再生

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/phaslit-file-playback-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="docs/images/phaslit-file-playback-light.png">
    <img alt="Phaslit ファイル再生モード（再生速度調整・トランスポーズ・A-B ループ・定位抽出）" src="docs/images/phaslit-file-playback-light.png" width="860">
  </picture>
</p>

- **ライブ入力（Core Audio Process Tap）**: macOS のシステム全体の音声、または再生中の特定アプリの音声をキャプチャしてリアルタイム処理し、±12 半音（1 半音刻み）のリアルタイムトランスポーズや出力デバイスの切り替え自動追従にも対応します。
- **ローカルファイル再生**: 主要な音声フォーマットのファイル選択・ドラッグ＆ドロップ読み込みに対応し、再生速度の調整、独立した ±12 半音（1 半音刻み）のトランスポーズ、任意区間を繰り返す A-B ループ再生が行えます。

### 4. 低遅延ハードウェア入力モニター

- マイクやオーディオインターフェースからの入力音声を、STFT DSP を通さない独立した低遅延パスで再生音声と同時にモニターできます。
- 入力デバイス・チャンネル選択、バッファサイズ切り替えによるレイテンシー調整、音量・ミュート操作、レベルメーター／クリッピング検知、ハウリング注意表示を備えています。

### 5. プリセット・メニューバー常駐・FFT 設定

- **プリセット管理**: ボーカル・ギター・ベースなど用途別の組み込みプリセットに加え、ユーザープリセットの保存・リネーム・更新・削除に対応しています。
- **メニューバー常駐**: ウィンドウを閉じても動作を継続するメニューバー常駐（ウィンドウクローズ時の Dock アイコン非表示オプション付き）に対応し、メニューバーから主要操作を行えます。
- **FFT プリセットとレイテンシー表示**: 周波数分解能重視／低遅延重視の FFT サイズ切り替えや、現在の付加レイテンシー／出力遅延の内訳確認が行えます。

## 想定ユースケース

- **楽器の耳コピ・特定パートの聴き取り**: プリセットや定位・帯域フィルタで目的のパートを際立たせ、ファイル再生の速度変更・トランスポーズや A-B ループでフレーズを繰り返し確認できます。
- **マイナスワン演奏・歌唱練習**: ボーカルや特定楽器を `Cut` して伴奏を流しながら、自分の声域やチューニングに合わせたトランスポーズと低遅延ハードウェア入力モニターで演奏・歌唱を重ねて練習できます。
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

| ドキュメント                                 | 内容                                                                                                                                   |
| -------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------- |
| [docs/architecture.md](docs/architecture.md) | 4 層・9 ターゲット構成、境界規則、機能スライス索引、リアルタイム不変条件・DSP 概要                                                     |
| [docs/development.md](docs/development.md)   | 開発環境セットアップ、検証コマンドの使い分け、`.app` バンドル生成、`phaslit-analyze` CLI、スクリーンショット再生成、ロック／フック運用 |
| [docs/release.md](docs/release.md)           | バージョニング規約および GitHub Actions を用いたリリースフロー概要                                                                     |
| [AGENTS.md](AGENTS.md)                       | Apple 規約・著作権・知財・OSS ライセンス・検証コマンドの開発ガードレール                                                               |

## ライセンス

[MIT License](LICENSE) の下で公開しています。詳細は [LICENSE](LICENSE) を参照してください。
