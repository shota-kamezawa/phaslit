<!--
役割: Phaslit の構造地図（レイヤー・ターゲット依存・機能スライス索引・重要不変条件）。
Non-Goals: 個別関数カタログ、細かい実装手続き、時系列の変更履歴は書かない。
メンテナンス原則: 追記ではなく置換（Replace, don't append）。2 軸バジェット上限 200 行 / 8,000 文字以内を維持する（mise run check:arch で機械検証）。
-->

# Phaslit アーキテクチャ

Phaslit は、依存方向を機械強制するレイヤードアーキテクチャ（`Core` / `Audio` / `Application` / `Presentation`）をベースとし、`Audio` 層を機能スライス（`LiveCapture` / `FilePlayback` / `InputMonitor`）と共通 HAL に垂直分割した構成（上位層から `PhaslitDSP` の純粋な値型ドメインモデルへの参照のみ許容する実務的な Relaxed 規則）を採用しています。

## レイヤー・9 ターゲット依存図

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
        CPhaslitAtomics["CPhaslitAtomics (C11)"]
    end

    PhaslitApp --> PhaslitApplication
    PhaslitApp --> PhaslitDSP
    PhaslitBenchmark --> PhaslitDSP

    PhaslitApplication --> PhaslitLiveCapture
    PhaslitApplication --> PhaslitFilePlayback
    PhaslitApplication --> PhaslitInputMonitor
    PhaslitApplication --> PhaslitCoreAudioHAL
    PhaslitApplication --> PhaslitDSP

    PhaslitLiveCapture --> PhaslitCoreAudioHAL
    PhaslitLiveCapture --> PhaslitDSP
    PhaslitLiveCapture --> CPhaslitAtomics

    PhaslitFilePlayback --> PhaslitCoreAudioHAL
    PhaslitFilePlayback --> PhaslitDSP
    PhaslitFilePlayback --> CPhaslitAtomics

    PhaslitInputMonitor --> PhaslitCoreAudioHAL
    PhaslitInputMonitor --> CPhaslitAtomics
    PhaslitInputMonitor -.-> PhaslitDSP

    PhaslitCoreAudioHAL --> CPhaslitAtomics
    PhaslitDSP --> CPhaslitAtomics
```

> 実線は `Package.swift` の現行依存、破線は `scripts/check-architecture.py` 上で許可される依存（`PhaslitInputMonitor` は低遅延ダイレクトパス構成のため現行未使用）。

### 機械強制される境界規則（`mise run check:arch` / `scripts/check-architecture.py`）

- **ディレクトリ規約**: 本番ターゲットはすべて `Sources/<Layer>/<Target>` に配置し、`Package.swift` 定義と完全一致させる（全 9 ターゲット、Swift 6 `package` 修飾子で境界を強制）。
- **禁止依存**: 下位層→上位層への逆依存、`Audio` 機能スライス間の横参照、`PhaslitCoreAudioHAL`→`Audio` スライスへの逆依存、`Presentation`→`Audio` / `CPhaslitAtomics` および `Application`→`CPhaslitAtomics` の直依存を禁止。
- **禁止 `import`**: `Sources/Core`・`Sources/Audio` での `SwiftUI` / `AppKit`、および `Sources/Core/PhaslitDSP` での `CoreAudio` / `AVFAudio` / `AudioToolbox` / `AVFoundation` を禁止。
- **ドキュメント 2 軸バジェット**: `AGENTS.md`（80 行 / 3,500 文字）、`docs/architecture.md`（200 行 / 8,000 文字）。

## 機能スライス索引

| 機能領域               | 主ターゲット                    | エントリ型                                                                                                                                | 対応テスト                                            |
| ---------------------- | ------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------- | ----------------------------------------------------- |
| ライブキャプチャ       | `PhaslitLiveCapture`            | `ProcessTapAudioEngine`, `CoreAudioPassthroughBackend`, `RealtimePitchShiftStage`, `AudioProcessCatalog`（調整: `LiveCaptureController`） | `PhaslitLiveCaptureTests`                             |
| ファイル再生           | `PhaslitFilePlayback`           | `AudioFilePlaybackEngine`, `AVAudioFilePlaybackBackend`, `SpatialIsolationAudioUnit`（調整: `FilePlaybackController`）                    | `PhaslitFilePlaybackTests`                            |
| 入力モニター           | `PhaslitInputMonitor`           | `InputMonitorAudioEngine`, `CoreAudioInputMonitorBackend`, `InputMonitorControlStore`（調整: `InputMonitorViewModel`）                    | `PhaslitInputMonitorTests`, `PhaslitApplicationTests` |
| 共通 HAL               | `PhaslitCoreAudioHAL`           | `CoreAudioHAL`, `AggregateDeviceConfiguration`, `AudioLatencyMetrics`                                                                     | `PhaslitCoreAudioHALTests`                            |
| DSP・2D スペクトル解析 | `PhaslitDSP`, `CPhaslitAtomics` | `StereoSTFTPipeline`, `SpatialIsolationProcessor`, `SpatialSpectrumAnalyzer`, `SpatialParameterStore`, `SpatialSpectrumBuffer`            | `PhaslitDSPTests`                                     |
| プリセット・設定永続化 | `PhaslitApplication`            | `PhaslitViewModel`, `AudioInputCoordinator`, `SpatialPresetController`, `UserDefaultsSettingsStore`, `PersistedAppSettings`               | `PhaslitApplicationTests`                             |
| UI・メニューバー       | `PhaslitApp`                    | `PhaslitApp`, `AppDelegate`, `ContentView`, `MenuBarMenuContentView`（常駐制御: `AppLifecycleController`）                                | `PhaslitAppTests`, `PhaslitApplicationTests`          |
| オフライン解析 CLI     | `PhaslitBenchmark`              | `PhaslitAnalyzeCommand`, `OfflineDSPAnalyzer`, `CLIOptions`（製品名: `phaslit-analyze`）                                                  | `PhaslitBenchmarkTests`                               |

## 重要不変条件（Invariants）

### 1. リアルタイム音声スレッド境界

- Core Audio IOProc、`SpatialIsolationAudioUnit` のレンダーブロック、`StereoSTFTPipeline.process`、`SpatialIsolationProcessor.processSpectrum`、`RealtimePitchShiftStage.process` は **ゼロアロケーション・ゼロロック・ゼロ Swift ARC トラフィック** で実行する。作業バッファ・FFT セットアップ・共分散状態・ピッチシフト AU はすべて初期化時に事前確保する。
- UI / 制御スレッドと音声スレッド間の受け渡しは `CPhaslitAtomics` の C11 アトミックプリミティブ経由の wait-free 経路のみを使用する。
  - Seqlock: `SpatialParameterStore`（DSP パラメータ）、`PitchShiftControlStore`（ライブピッチシフト制御）、`InputMonitorControlStore`（モニター制御）、`LivePipelineSwapBox`（ライブ STFT パイプライン差し替え）、遅延・入力レベルスナップショット
  - SPSC トリプルバッファ: `SpatialSpectrumBuffer`（2D スペクトルフレーム）
  - 単調増加世代カウンタ: `PipelineResetHandle`（DSP リセット・デクリック要求）

### 2. 設定永続化スキーマの後方互換性

- `PersistedAppSettings`（`UserDefaultsSettingsStore`、`schemaVersion = 1`、キー `io.github.shota-kamezawa.phaslit.settings.v1`）は全フィールドを `decodeIfPresent` と安全なデフォルト値で復号し、欠損キー・不正値・破損した個別のユーザープリセット要素（lossy decode）があっても起動を失敗させない。
- 主キー未存在時は旧ドメイン・キー（`dev.phaslit.app`）からの一方向自動移行を維持する。
- ハードウェア入力モニターの ON/OFF 状態は予期しないハウリングを防ぐため永続化対象から除外し、起動時は常に OFF とする。

### 3. モード切替時の排他制御（`AudioInputCoordinator`）

- `ProcessTapAudioEngine`（ライブキャプチャ）と `AudioFilePlaybackEngine`（ファイル再生）は同時に音声 I/O を所有しない。モード切替時は **必ず旧モードのリソース解放を完了してから新モードを開始** する。
  - ライブ → ファイル: `liveEngine.stop()` で IOProc・Aggregate Device・Process Tap の破棄および対象アプリのミュート解除を完了させてから開始する。
  - ファイル → ライブ: `fileEngine.releasePlaybackResources()` で `AVAudioEngine` 側 I/O を解放してから開始する。
- `InputMonitorAudioEngine` は STFT DSP を経由しない独立した低遅延パスであり、上記 2 モードと並列動作できる。

### 4. DSP アルゴリズム概要（公開学術手法・外部依存ゼロ・非 AI）

- **STFT / ISTFT**: `vDSP` ベースの周期 Hann 分析窓＋COLA 正規化 Hann 合成窓（デフォルト FFT 2048 / Hop 512、75% オーバーラップ、ブロック長非依存の定遅延 `fftSize` サンプル）。
- **ステレオ共分散推定とコヒーレンス分解**: 各周波数ビンで時間（EMA）＋周波数（隣接 3 ビン）平滑化したステレオ共分散 `(phiLL, phiRR, Re(phiLR))` から同相コヒーレンス `gamma` を算出し、定電力パン推定位置の相関成分と硬 L/R（`-1.0` / `+1.0`）の無相関成分へ分解する。
- **MMSE Wiener ゲインと空間ソフトマスク**: ガウス型空間ソフトマスク（Isolate / Cut・Width・Depth）と per-hop 1-pole パラメータ平滑化によりチャネル独立の MMSE Wiener ゲイン `(gL, gR)` を適用し、ミュージカルノイズやジッパーノイズを抑制する。
- **ゼロ位相帯域フィルタ**: 4 次 Butterworth（24 dB/oct）の周波数領域ゼロ位相マグニチュード応答（HPF / LPF）をマスクへ乗算する。
