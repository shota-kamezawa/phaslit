<!--
役割: Phaslit の構造地図（レイヤー・ターゲット依存・機能スライス索引・重要不変条件）。
Non-Goals: 個別関数カタログ、細かい実装手続き、時系列の変更履歴は書かない。
メンテナンス原則: 追記ではなく置換（Replace, don't append）。行数・本文文字数の 2 軸バジェット上限以内を維持する（機械検証あり）。
-->

# Phaslit アーキテクチャ

Phaslit は、依存方向を機械強制するレイヤードアーキテクチャ（`Core` / `Audio` / `Application` / `Presentation`）をベースとし、`Audio` 層を機能スライス（`LiveCapture` / `FilePlayback` / `InputMonitor`）と共通 HAL に垂直分割した構成（上位層から `PhaslitDSP` の純粋な値型ドメインモデルへの参照のみ許容する実務的な Relaxed 規則）を採用しています。

## レイヤー・10 ターゲット依存図

```mermaid
flowchart TB
    subgraph Presentation["Presentation Layer (Sources/Presentation/)"]
        PhaslitApp["PhaslitApp (macOS App)"]
        PhaslitBenchmark["PhaslitBenchmark (phaslit-analyze CLI)"]
    end

    subgraph Application["Application Layer (Sources/Application/)"]
        PhaslitApplication["PhaslitApplication"]
    end

    subgraph Audio["Audio Layer (Sources/Audio/)"]
        PhaslitLiveCapture["PhaslitLiveCapture"]
        PhaslitFilePlayback["PhaslitFilePlayback"]
        PhaslitInputMonitor["PhaslitInputMonitor"]
        PhaslitCoreAudioHAL["PhaslitCoreAudioHAL"]
    end

    subgraph Core["Core Layer (Sources/Core/)"]
        PhaslitDSP["PhaslitDSP"]
        PhaslitLocalization["PhaslitLocalization"]
        CPhaslitAtomics["CPhaslitAtomics (C11)"]
    end

    PhaslitApp --> PhaslitApplication
    PhaslitApp --> PhaslitDSP
    PhaslitApp --> PhaslitLocalization
    PhaslitBenchmark --> PhaslitDSP

    PhaslitApplication --> PhaslitLiveCapture
    PhaslitApplication --> PhaslitFilePlayback
    PhaslitApplication --> PhaslitInputMonitor
    PhaslitApplication --> PhaslitCoreAudioHAL
    PhaslitApplication --> PhaslitDSP
    PhaslitApplication -.-> PhaslitLocalization

    PhaslitLiveCapture --> PhaslitCoreAudioHAL
    PhaslitLiveCapture --> PhaslitDSP
    PhaslitLiveCapture --> CPhaslitAtomics
    PhaslitLiveCapture -.-> PhaslitLocalization

    PhaslitFilePlayback --> PhaslitCoreAudioHAL
    PhaslitFilePlayback --> PhaslitDSP
    PhaslitFilePlayback --> CPhaslitAtomics
    PhaslitFilePlayback -.-> PhaslitLocalization

    PhaslitInputMonitor --> PhaslitCoreAudioHAL
    PhaslitInputMonitor --> CPhaslitAtomics
    PhaslitInputMonitor -.-> PhaslitDSP
    PhaslitInputMonitor -.-> PhaslitLocalization

    PhaslitCoreAudioHAL --> CPhaslitAtomics
    PhaslitCoreAudioHAL -.-> PhaslitLocalization
    PhaslitDSP --> CPhaslitAtomics
```

> 実線は現行依存、破線は検査上許可される依存（`PhaslitDSP`・`PhaslitBenchmark` は `PhaslitLocalization` 非依存を維持）。

### 機械強制される境界規則

- **ディレクトリと依存境界**: 全本番ターゲットを `Sources/<Layer>/<Target>` に配置し、`Package.swift` と一致させます（Swift 6 `package` 修飾子で境界を強制）。逆依存、`Audio` スライス間横参照、`PhaslitCoreAudioHAL` / `Presentation` / `Application` の禁止依存、および層ごとの禁止 `import` を機械検証で禁止します。
- **2 軸バジェット**: `AGENTS.md` と `docs/architecture.md` の行数・本文文字数（HTML コメント・Mermaid 図を除く）に上限を設け、機械検証で肥大化を防ぎます。

## 機能スライス索引

| 機能領域 | 主ターゲット | 主要エントリ型 | 対応テスト |
| - | - | - | - |
| ライブキャプチャ | `PhaslitLiveCapture` | `ProcessTapAudioEngine`, `CoreAudioPassthroughBackend`, `AudioProcessCatalog`（調整: `LiveCaptureController`） | `PhaslitLiveCaptureTests` |
| ファイル再生 | `PhaslitFilePlayback` | `AudioFilePlaybackEngine`, `SpatialIsolationAudioUnit`（調整: `FilePlaybackController`） | `PhaslitFilePlaybackTests` |
| 入力モニター | `PhaslitInputMonitor` | `InputMonitorAudioEngine`, `CoreAudioInputMonitorBackend`（調整: `InputMonitorViewModel`） | `PhaslitInputMonitorTests`, `PhaslitApplicationTests` |
| 共通 HAL | `PhaslitCoreAudioHAL` | `CoreAudioHAL`, `AggregateDeviceConfiguration`, `AudioLatencyMetrics` | `PhaslitCoreAudioHALTests` |
| DSP・2D スペクトル解析 | `PhaslitDSP`, `CPhaslitAtomics` | `StereoSTFTPipeline`, `SpatialIsolationProcessor`, `MotionAxisEstimator`, `SpatialSpectrumBuffer` | `PhaslitDSPTests` |
| ローカライズ | `PhaslitLocalization` | `PhaslitL10n`, `PhaslitLanguage` | `PhaslitLocalizationTests` |
| プリセット・設定永続化・更新確認 | `PhaslitApplication` | `PhaslitViewModel`, `AudioInputCoordinator`, `UserDefaultsSettingsStore`, `GitHubReleaseUpdateChecker` | `PhaslitApplicationTests` |
| UI・メニューバー | `PhaslitApp` | `PhaslitApp`, `ContentView`, `MenuBarMenuContentView`（常駐制御: `AppLifecycleController`） | `PhaslitAppTests`, `PhaslitApplicationTests` |
| オフライン解析 CLI | `PhaslitBenchmark` | `PhaslitAnalyzeCommand`, `OfflineDSPAnalyzer`（製品名: `phaslit-analyze`） | `PhaslitBenchmarkTests` |

## 重要不変条件（Invariants）

### 1. リアルタイム音声スレッド境界

- Core Audio IOProc、`SpatialIsolationAudioUnit` のレンダーブロック、および DSP / 遷移制御の音声経路は **ゼロアロケーション・ゼロロック・ゼロ Swift ARC トラフィック** で実行します。作業バッファや FFT セットアップ、共分散状態、ピッチシフト AU はすべて初期化時に事前確保します。
- UI / 制御スレッドと音声スレッド間の受け渡しには、`CPhaslitAtomics` の C11 アトミックプリミティブ経由の wait-free 経路のみを使用します。
  - Seqlock: `SpatialParameterStore`、`PitchShiftControlStore`、`InputMonitorControlStore`、`LivePipelineSwapBox`、遅延・入力レベルスナップショット
  - SPSC トリプルバッファ: `SpatialSpectrumBuffer`（2D スペクトルフレーム）
  - 単調増加世代カウンタ: `PipelineResetHandle`（DSP リセット要求）、`AtomicHandoffMuteFlag`（無音化ハンドオフ要求・完了通知）
- **`LivePipelineSwapBox` の遅延回収**: 世代の acknowledge 後に非音声スレッドで解放し、音声スレッドの ARC 解放ゼロを維持します。状態遷移・安全不変条件の詳細は [`specs/quint/LivePipelineSwapBox.qnt`](../specs/quint/LivePipelineSwapBox.qnt) を正とします。
- **デクリック遷移**: 起動時やパイプライン切替時は `LivePipelineDeclickState` を武装し、コールドスタート遅延区間の無音化と raised-cosine フェードによって滑らかに接続します（フェード長などの定数は `LivePipelineSwapSlot.swift` を参照）。

### 2. 設定永続化スキーマの後方互換性

- `PersistedAppSettings`（`UserDefaultsSettingsStore`、`schemaVersion = 1`、キー `io.github.shota-kamezawa.phaslit.settings.v1`）は全フィールドを `decodeIfPresent` と安全なデフォルト値で復号し、欠損キー・不正値・破損した個別のユーザープリセット要素（lossy decode）があっても起動を失敗させません。
- 主キーが存在しない場合は、旧ドメイン・キー（`dev.phaslit.app`）からの一方向自動移行を維持します。
- ハードウェア入力モニターの ON/OFF 状態は予期しないハウリングを防ぐため永続化対象から除外し、起動時は常に OFF とします。

### 3. モード切替時の排他制御（`AudioInputCoordinator`）

- 呼び出しは `@MainActor` で直列化し、`ProcessTapAudioEngine` と `AudioFilePlaybackEngine` による音声 I/O の同時所有を禁止します。切替時は **必ず旧モードの解放を完了してから新モードを開始** し、一時停止中のファイル再生グラフの解放および `updateDSPConfiguration` 失敗時のロールバックを含めて整合性を保ちます。
- 状態遷移・解放順序・安全不変条件の詳細は [`specs/quint/AudioInputCoordinator.qnt`](../specs/quint/AudioInputCoordinator.qnt) を正とします。
- `InputMonitorAudioEngine` は独立した低遅延パスのため、上記 2 モードと並列動作できます。

### 4. ライブ入力の Process Tap 再利用・無音化ハンドオフ・デバイス列挙

- **Process Tap 再利用と無音化ハンドオフ**: `CATapMuteBehavior.muted` と `CoreAudioProcessTap`（`ReusableProcessTap`）で対象アプリの直接出力を抑止します。出力切替・抜去リトライ時は `AtomicHandoffMuteFlag` で無音化ハンドオフを行ったうえで Aggregate Device を破棄し Tap を再利用し、停止・ソース切替・リトライ終了・`deinit` 時に破棄してミュートを解除します。
- タイムアウト・抜去即時破棄・再アタッチ失敗時のフォールバック・`passthroughIOProc` の通知順序など詳細な状態遷移は [`specs/quint/LiveHandoffMute.qnt`](../specs/quint/LiveHandoffMute.qnt) を正とします。
- **内部 Aggregate 除外・出力調停**: `AudioInputDeviceCatalog` と `AudioOutputDeviceCatalog` は `isHidden` と内部プレフィックス（`io.github.shota-kamezawa.phaslit.` / `CADefaultDeviceAggregate-`）を除外します。`AudioOutputDeviceSelection` を 3 エンジンで一元調停し、同一実効デバイス間の切替では再構成をスキップします。

### 5. DSP アルゴリズム概要（公開学術手法・外部依存ゼロ・非 AI）

- **STFT / ISTFT**: `vDSP` ベースの周期 Hann 分析窓と COLA 正規化 Hann 合成窓（デフォルト FFT 2048 / Hop 512、75% オーバーラップ、定遅延 `fftSize` サンプル）で処理します。
- **ステレオ共分散推定とコヒーレンス分解**: 各周波数ビンで時間（EMA）と周波数（隣接 3 ビン）に平滑化したステレオ共分散から同相コヒーレンスを算出し、定電力パン推定位置の相関成分と硬 L/R の無相関成分へ分解します。
- **MMSE Wiener ゲインと空間ソフトマスク**: ガウス型空間ソフトマスク（Isolate / Cut・Width・Depth）と per-hop 1-pole パラメータ平滑化を用いてチャネル独立の MMSE Wiener ゲインを適用し、ミュージカルノイズやジッパーノイズを抑制します。
- **Motion 軸（時間対比スリット）**: `MotionAxisEstimator` が各ビンの合計パワー $|L|^2 + |R|^2$ から短時間 EMA（約 35 ms）と因果的 Dual-Window 50% メディアン背景（約 400 ms / 約 1.2 s、Running Insertion Median で事前確保バッファ上に厳密保持）および隣接 3 ビン平滑化を算出し、`tanh(ratioDb / 5.5)` で `[-1, +1]` へ写像します。`SpatialSlitAxis.motion` 選択時は L/R へ同一ゲインを適用してステレオ音像を保ち、軸座標バッファを `SpatialSpectrumAnalyzer` と共有します。`Space` ↔ `Motion` 切替は per-hop 1-pole クロスフェードで行います。
- **ゼロ位相帯域フィルタ**: ゼロパディングなし STFT 上で 4 次 Butterworth（24 dB/oct）の周波数領域ゼロ位相応答（HPF / LPF）を乗算します。二重 Hann 窓と 75% オーバーラップにより時間領域エイリアシングを実用上抑制しており、`.lowLatency`（1024 点）における極低域の遷移幅制約は仕様として許容します。
- **メイクアップゲイン・クリップ保護**: Wet 側（`Bypass` 内側）へ per-hop 平滑化メイクアップゲインを乗算し、出力段のゼロ遅延ステレオリンク型ピークリミッター（`StereoClipProtector`、`0 dBFS` 以下はビット完全透過）で超過ピークを抑制します。
