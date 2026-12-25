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

> 実線は現行依存、破線は検査上許可される依存（`PhaslitInputMonitor` は低遅延ダイレクトパス構成のため現行未使用）。

### 機械強制される境界規則（`mise run check:arch` / `scripts/check-architecture.py`）

- **ディレクトリ規約**: 全本番ターゲットを `Sources/<Layer>/<Target>` に配置し、`Package.swift` と一致させる（9 ターゲット、Swift 6 `package` 修飾子で境界強制）。
- **禁止依存**: 下位→上位の逆依存、`Audio` スライス間の横参照、`PhaslitCoreAudioHAL`→`Audio` スライスへの逆依存、`Presentation`→`Audio` / `CPhaslitAtomics`、`Application`→`CPhaslitAtomics` の直依存。
- **禁止 `import`**: `Sources/Core`・`Sources/Audio` での `SwiftUI` / `AppKit`、`Sources/Core/PhaslitDSP` での `CoreAudio` / `AVFAudio` / `AudioToolbox` / `AVFoundation`。
- **2 軸バジェット**: `AGENTS.md`（80 行 / 3,500 文字）、`docs/architecture.md`（200 行 / 8,000 文字）。

## 機能スライス索引

| 機能領域 | 主ターゲット | エントリ型 | 対応テスト |
| - | - | - | - |
| ライブキャプチャ | `PhaslitLiveCapture` | `ProcessTapAudioEngine`, `CoreAudioPassthroughBackend`, `RealtimePitchShiftStage`, `AudioProcessCatalog`（調整: `LiveCaptureController`） | `PhaslitLiveCaptureTests` |
| ファイル再生 | `PhaslitFilePlayback` | `AudioFilePlaybackEngine`, `AVAudioFilePlaybackBackend`, `SpatialIsolationAudioUnit`（調整: `FilePlaybackController`） | `PhaslitFilePlaybackTests` |
| 入力モニター | `PhaslitInputMonitor` | `InputMonitorAudioEngine`, `CoreAudioInputMonitorBackend`, `InputMonitorControlStore`（調整: `InputMonitorViewModel`） | `PhaslitInputMonitorTests`, `PhaslitApplicationTests` |
| 共通 HAL | `PhaslitCoreAudioHAL` | `CoreAudioHAL`, `AggregateDeviceConfiguration`, `AudioOutputDeviceCatalog`, `AudioLatencyMetrics` | `PhaslitCoreAudioHALTests` |
| DSP・2D スペクトル解析 | `PhaslitDSP`, `CPhaslitAtomics` | `StereoSTFTPipeline`, `SpatialIsolationProcessor`, `StereoClipProtector`, `SpatialSpectrumAnalyzer`, `SpatialParameterStore`, `SpatialSpectrumBuffer` | `PhaslitDSPTests` |
| プリセット・設定永続化 | `PhaslitApplication` | `PhaslitViewModel`, `AudioInputCoordinator`, `SpatialPresetController`, `UserDefaultsSettingsStore`, `PersistedAppSettings` | `PhaslitApplicationTests` |
| UI・メニューバー | `PhaslitApp` | `PhaslitApp`, `AppDelegate`, `ContentView`, `MenuBarMenuContentView`（常駐制御: `AppLifecycleController`） | `PhaslitAppTests`, `PhaslitApplicationTests` |
| オフライン解析 CLI | `PhaslitBenchmark` | `PhaslitAnalyzeCommand`, `OfflineDSPAnalyzer`, `CLIOptions`（製品名: `phaslit-analyze`） | `PhaslitBenchmarkTests` |

## 重要不変条件（Invariants）

### 1. リアルタイム音声スレッド境界

- Core Audio IOProc、`SpatialIsolationAudioUnit` のレンダーブロック、`StereoSTFTPipeline.process`、`StereoClipProtector.process`、`SpatialIsolationProcessor.processSpectrum`、`RealtimePitchShiftStage.process`、`LivePipelineDeclickState`、`LiveHandoffMuteState` は **ゼロアロケーション・ゼロロック・ゼロ Swift ARC トラフィック** で実行する。作業バッファ・FFT セットアップ・共分散状態・ピッチシフト AU はすべて初期化時に事前確保する。
- UI / 制御スレッドと音声スレッド間の受け渡しは `CPhaslitAtomics` の C11 アトミックプリミティブ経由の wait-free 経路のみを使用する。
  - Seqlock: `SpatialParameterStore`（DSP パラメータ）、`PitchShiftControlStore`（ライブピッチシフト制御）、`InputMonitorControlStore`（モニター制御）、`LivePipelineSwapBox`（ライブ STFT パイプライン差し替え）、遅延・入力レベルスナップショット
  - SPSC トリプルバッファ: `SpatialSpectrumBuffer`（2D スペクトルフレーム）
  - 単調増加世代カウンタ: `PipelineResetHandle`（DSP リセット要求）、`AtomicHandoffMuteFlag`（無音化ハンドオフ要求・完了通知）
- **`LivePipelineSwapBox` 遅延回収**: 世代 acknowledge 後に非音声スレッド（`publish` / `reclaimRetired()` / `releaseAllAfterAudioStopped()`）で解放し音声スレッドの ARC 解放ゼロを維持。`pollSwap()` 前の連続 `publish()` で一時的に複数世代滞留し得るが UAF・二重解放・停止後リークは発生しない。
- **デクリック武装**: 起動時・切替時（`pollSwap`）に `LivePipelineDeclickState` を武装し、先頭 `latencySamples` をゼロ出力してコールドスタートの循環畳み込みリンギングを抑止し、raised-cosine フェード（切替時は 2 ms 減衰＋4 ms 立ち上がり）で接続する。

### 2. 設定永続化スキーマの後方互換性

- `PersistedAppSettings`（`UserDefaultsSettingsStore`、`schemaVersion = 1`、キー `io.github.shota-kamezawa.phaslit.settings.v1`）は全フィールドを `decodeIfPresent` と安全なデフォルト値で復号し、欠損キー・不正値・破損した個別のユーザープリセット要素（lossy decode）があっても起動を失敗させない。
- 主キー未存在時は旧ドメイン・キー（`dev.phaslit.app`）からの一方向自動移行を維持する。
- ハードウェア入力モニターの ON/OFF 状態は予期しないハウリングを防ぐため永続化対象から除外し、起動時は常に OFF とする。

### 3. モード切替時の排他制御（`AudioInputCoordinator`）

- 呼び出しは `@MainActor` で直列化し、`ProcessTapAudioEngine` と `AudioFilePlaybackEngine` の同時 I/O 所有を禁止する。切替時は **旧モード解放後に新モードを開始** する（`updateDSPConfiguration` 失敗時は非アクティブ側もロールバック）。
  - ライブ→ファイル: `liveEngine.stop()` で Tap/Aggregate 破棄・ミュート解除を完了後に開始する。
  - ファイル→ライブ: 一時停止中も含め `fileEngine.releasePlaybackResources()` でグラフを解放後に開始する。
- `InputMonitorAudioEngine` は独立した低遅延パスのため上記 2 モードと並列動作できる。

### 4. ライブ入力の Process Tap 再利用・無音化ハンドオフ・デバイス列挙

- **Process Tap 再利用**: `CATapMuteBehavior.muted` と `CoreAudioProcessTap`（`ReusableProcessTap`）で対象アプリの直接出力を抑止。切替・抜去リトライ時は Aggregate Device を破棄し Tap を再利用（再アタッチ失敗時は新規 Tap へ置換、再失敗時は次リトライまで一時不在）。`stop()`・ソース切替・リトライ終了・`deinit` で破棄しミュート解除。
- **4 ms 無音化ハンドオフ**: 再構成時は `AtomicHandoffMuteFlag` で `LiveHandoffMuteState`（4 ms・最小 64 サンプル）を武装し、無音化確認・タイムアウト（40 ms）・キャンセル後に Aggregate Device を破棄（抜去時は即時）。`passthroughIOProc` は先頭と `routeWithPipeline` 直後で `isFullySilent` を通知し 1 コールバック遅延を回避。
- **内部 Aggregate 除外・出力調停**: `AudioInputDeviceCatalog` / `AudioOutputDeviceCatalog` は `isHidden` と `io.github.shota-kamezawa.phaslit.` / `CADefaultDeviceAggregate-`（UID・表示名）を除外。`AudioOutputDeviceSelection` を 3 エンジンで一元調停し、同一実効デバイス間の切替は再構成をスキップ。

### 5. DSP アルゴリズム概要（公開学術手法・外部依存ゼロ・非 AI）

- **STFT / ISTFT**: `vDSP` ベースの周期 Hann 分析窓＋COLA 正規化 Hann 合成窓（デフォルト FFT 2048 / Hop 512、75% オーバーラップ、ブロック長非依存の定遅延 `fftSize` サンプル）。
- **ステレオ共分散推定とコヒーレンス分解**: 各周波数ビンで時間（EMA）＋周波数（隣接 3 ビン）平滑化したステレオ共分散 `(phiLL, phiRR, Re(phiLR))` から同相コヒーレンス `gamma` を算出し、定電力パン推定位置の相関成分と硬 L/R（`-1.0` / `+1.0`）の無相関成分へ分解する。
- **MMSE Wiener ゲインと空間ソフトマスク**: ガウス型空間ソフトマスク（Isolate / Cut・Width・Depth）と per-hop 1-pole パラメータ平滑化によりチャネル独立の MMSE Wiener ゲイン `(gL, gR)` を適用し、ミュージカルノイズやジッパーノイズを抑制する。
- **ゼロ位相帯域フィルタ**: ゼロパディングなし STFT 上で 4 次 Butterworth（24 dB/oct）の周波数領域ゼロ位相応答（HPF / LPF）を乗算する。二重 Hann 窓＋75% オーバーラップで時間領域エイリアシング・巡回折り返しを実用上抑制しており（80 Hz HPF・48 kHz・`Isolate` で `.standard` 約 `-79 dB` / `.lowLatency` 約 `-60 dB`）、`.lowLatency`（1024 点、ビン幅約 46.9 Hz）の極低域（20〜40 Hz）の遷移幅制約を仕様として許容する。
- **メイクアップゲイン・クリップ保護**: Wet 側（`Bypass` 内側）へ per-hop 平滑化メイクアップゲイン（`0〜+12 dB`）を乗算し、時間領域出力段のゼロ遅延ステレオリンク型ピークリミッター（`StereoClipProtector`、`0 dBFS` 以下はビット完全透過）で超過ピークを抑制する。
