// -*- mode: Quint; -*-
//
// AudioInputCoordinator のモード切替排他制御・解放順序・設定ロールバック仕様。
// 対応実装:
//   - Sources/Application/PhaslitApplication/AudioInputMode.swift (AudioInputCoordinator)
//
// モード遷移・停止・DSP 設定更新は @MainActor（PhaslitViewModel / LiveCaptureController /
// FilePlaybackController）から直列に呼び出される前提とする。
// 複数エンジンにまたがる操作（switchMode / startLiveCapture / loadAudioFile / playFile /
// updateDSPConfiguration）は中間フェーズ（phase）へ分割し、中間状態における排他性・
// 解放先行順序・設定ロールバックの安全性を検証する。
//
// また AVAudioFilePlaybackBackend は pause() / stop() 後も AVAudioEngine グラフを保持し、
// releasePlaybackResources() / unloadFile() / loadFile() で解体するため、
// fileIO（グラフ保持）と filePlaying（再生中）を区別してモデル化する。

module AudioInputCoordinatorBase {
  const BUGGY_START_BEFORE_RELEASE: bool
  const BUGGY_SKIP_DSP_ROLLBACK: bool
  const BUGGY_SHUTDOWN_LEAK: bool

  pure val MODE_LIVE = "liveCapture"
  pure val MODE_FILE = "filePlayback"

  pure val PHASE_IDLE = "idle"
  pure val PHASE_SWITCH_TEARDOWN_LIVE = "switchTeardownLive"
  pure val PHASE_SWITCH_TEARDOWN_FILE = "switchTeardownFile"
  pure val PHASE_START_LIVE = "startLive"
  pure val PHASE_PLAY_FILE = "playFile"
  pure val PHASE_UPDATE_DSP_ACTIVE = "updateDSPActive"

  pure val CONFIG_STANDARD = 1
  pure val CONFIG_LOW_LATENCY = 2

  var mode: str
  var phase: str
  var liveIO: bool
  var fileLoaded: bool
  var fileIO: bool
  var filePlaying: bool
  var liveHandler: bool
  var fileHandler: bool
  var liveConfig: int
  var fileConfig: int
  var prevLiveConfig: int
  var prevFileConfig: int
  var pendingConfig: int
  var updatingMode: str
  var isShutdown: bool
  var releaseOrderViolated: bool

  pure def toggledConfig(cfg: int): int =
    if (cfg == CONFIG_STANDARD) CONFIG_LOW_LATENCY else CONFIG_STANDARD

  action init = all {
    mode' = MODE_LIVE,
    phase' = PHASE_IDLE,
    liveIO' = false,
    fileLoaded' = false,
    fileIO' = false,
    filePlaying' = false,
    liveHandler' = true,
    fileHandler' = true,
    liveConfig' = CONFIG_STANDARD,
    fileConfig' = CONFIG_STANDARD,
    prevLiveConfig' = CONFIG_STANDARD,
    prevFileConfig' = CONFIG_STANDARD,
    pendingConfig' = CONFIG_STANDARD,
    updatingMode' = MODE_LIVE,
    isShutdown' = false,
    releaseOrderViolated' = false,
  }

  // 同一モードへの switchMode は no-op。
  action switchModeSame = all {
    phase == PHASE_IDLE,
    mode' = mode,
    phase' = phase,
    liveIO' = liveIO,
    fileLoaded' = fileLoaded,
    fileIO' = fileIO,
    filePlaying' = filePlaying,
    liveHandler' = liveHandler,
    fileHandler' = fileHandler,
    liveConfig' = liveConfig,
    fileConfig' = fileConfig,
    prevLiveConfig' = prevLiveConfig,
    prevFileConfig' = prevFileConfig,
    pendingConfig' = pendingConfig,
    updatingMode' = updatingMode,
    isShutdown' = isShutdown,
    releaseOrderViolated' = releaseOrderViolated,
  }

  // liveCapture -> filePlayback: exchangeMode 後に liveEngine.stop() で旧モードを解放する。
  action beginSwitchToFile = all {
    phase == PHASE_IDLE,
    mode == MODE_LIVE,
    mode' = MODE_FILE,
    phase' = PHASE_SWITCH_TEARDOWN_LIVE,
    liveIO' = liveIO,
    fileLoaded' = fileLoaded,
    fileIO' = fileIO,
    filePlaying' = filePlaying,
    liveHandler' = liveHandler,
    fileHandler' = fileHandler,
    liveConfig' = liveConfig,
    fileConfig' = fileConfig,
    prevLiveConfig' = prevLiveConfig,
    prevFileConfig' = prevFileConfig,
    pendingConfig' = pendingConfig,
    updatingMode' = updatingMode,
    isShutdown' = isShutdown,
    releaseOrderViolated' = releaseOrderViolated,
  }

  action finishSwitchTeardownLive = all {
    phase == PHASE_SWITCH_TEARDOWN_LIVE,
    liveIO' = false,
    phase' = PHASE_IDLE,
    mode' = mode,
    fileLoaded' = fileLoaded,
    fileIO' = fileIO,
    filePlaying' = filePlaying,
    liveHandler' = liveHandler,
    fileHandler' = fileHandler,
    liveConfig' = liveConfig,
    fileConfig' = fileConfig,
    prevLiveConfig' = prevLiveConfig,
    prevFileConfig' = prevFileConfig,
    pendingConfig' = pendingConfig,
    updatingMode' = updatingMode,
    isShutdown' = isShutdown,
    releaseOrderViolated' = releaseOrderViolated,
  }

  // filePlayback -> liveCapture: exchangeMode 後に fileEngine.releasePlaybackResources() でグラフを解放する。
  action beginSwitchToLive = all {
    phase == PHASE_IDLE,
    mode == MODE_FILE,
    mode' = MODE_LIVE,
    phase' = PHASE_SWITCH_TEARDOWN_FILE,
    liveIO' = liveIO,
    fileLoaded' = fileLoaded,
    fileIO' = fileIO,
    filePlaying' = filePlaying,
    liveHandler' = liveHandler,
    fileHandler' = fileHandler,
    liveConfig' = liveConfig,
    fileConfig' = fileConfig,
    prevLiveConfig' = prevLiveConfig,
    prevFileConfig' = prevFileConfig,
    pendingConfig' = pendingConfig,
    updatingMode' = updatingMode,
    isShutdown' = isShutdown,
    releaseOrderViolated' = releaseOrderViolated,
  }

  action finishSwitchTeardownFile = all {
    phase == PHASE_SWITCH_TEARDOWN_FILE,
    fileIO' = false,
    filePlaying' = false,
    phase' = PHASE_IDLE,
    mode' = mode,
    liveIO' = liveIO,
    fileLoaded' = fileLoaded,
    liveHandler' = liveHandler,
    fileHandler' = fileHandler,
    liveConfig' = liveConfig,
    fileConfig' = fileConfig,
    prevLiveConfig' = prevLiveConfig,
    prevFileConfig' = prevFileConfig,
    pendingConfig' = pendingConfig,
    updatingMode' = updatingMode,
    isShutdown' = isShutdown,
    releaseOrderViolated' = releaseOrderViolated,
  }

  // startLiveCapture: 正常時は fileEngine.releasePlaybackResources() 完了後に liveEngine.start() を呼ぶ。
  action beginStartLiveCapture = all {
    phase == PHASE_IDLE,
    mode' = MODE_LIVE,
    phase' = PHASE_START_LIVE,
    isShutdown' = false,
    if (BUGGY_START_BEFORE_RELEASE) all {
      liveIO' = true,
      fileIO' = fileIO,
      filePlaying' = filePlaying,
      releaseOrderViolated' = (releaseOrderViolated or fileIO),
    } else all {
      liveIO' = liveIO,
      fileIO' = false,
      filePlaying' = false,
      releaseOrderViolated' = releaseOrderViolated,
    },
    fileLoaded' = fileLoaded,
    liveHandler' = liveHandler,
    fileHandler' = fileHandler,
    liveConfig' = liveConfig,
    fileConfig' = fileConfig,
    prevLiveConfig' = prevLiveConfig,
    prevFileConfig' = prevFileConfig,
    pendingConfig' = pendingConfig,
    updatingMode' = updatingMode,
  }

  action finishStartLiveCaptureSuccess = all {
    phase == PHASE_START_LIVE,
    liveIO' = true,
    fileIO' = false,
    filePlaying' = false,
    phase' = PHASE_IDLE,
    mode' = mode,
    fileLoaded' = fileLoaded,
    liveHandler' = liveHandler,
    fileHandler' = fileHandler,
    liveConfig' = liveConfig,
    fileConfig' = fileConfig,
    prevLiveConfig' = prevLiveConfig,
    prevFileConfig' = prevFileConfig,
    pendingConfig' = pendingConfig,
    updatingMode' = updatingMode,
    isShutdown' = isShutdown,
    releaseOrderViolated' = releaseOrderViolated,
  }

  action finishStartLiveCaptureFailure = all {
    phase == PHASE_START_LIVE,
    liveIO' = false,
    fileIO' = false,
    filePlaying' = false,
    phase' = PHASE_IDLE,
    mode' = mode,
    fileLoaded' = fileLoaded,
    liveHandler' = liveHandler,
    fileHandler' = fileHandler,
    liveConfig' = liveConfig,
    fileConfig' = fileConfig,
    prevLiveConfig' = prevLiveConfig,
    prevFileConfig' = prevFileConfig,
    pendingConfig' = pendingConfig,
    updatingMode' = updatingMode,
    isShutdown' = isShutdown,
    releaseOrderViolated' = releaseOrderViolated,
  }

  // loadAudioFile 成功: 既存グラフ解体・新ファイル読込後、liveCapture モードなら停止へ遷移する。
  action beginLoadAudioFileSuccess = all {
    phase == PHASE_IDLE,
    fileLoaded' = true,
    fileIO' = false,
    filePlaying' = false,
    isShutdown' = false,
    mode' = MODE_FILE,
    phase' = if (mode == MODE_LIVE) PHASE_SWITCH_TEARDOWN_LIVE else PHASE_IDLE,
    liveIO' = liveIO,
    liveHandler' = liveHandler,
    fileHandler' = fileHandler,
    liveConfig' = liveConfig,
    fileConfig' = fileConfig,
    prevLiveConfig' = prevLiveConfig,
    prevFileConfig' = prevFileConfig,
    pendingConfig' = pendingConfig,
    updatingMode' = updatingMode,
    releaseOrderViolated' = releaseOrderViolated,
  }

  // loadAudioFile 失敗: 既存状態（稼働中ライブキャプチャ等）を変更しない。
  action loadAudioFileFailure = all {
    phase == PHASE_IDLE,
    mode' = mode,
    phase' = phase,
    liveIO' = liveIO,
    fileLoaded' = fileLoaded,
    fileIO' = fileIO,
    filePlaying' = filePlaying,
    liveHandler' = liveHandler,
    fileHandler' = fileHandler,
    liveConfig' = liveConfig,
    fileConfig' = fileConfig,
    prevLiveConfig' = prevLiveConfig,
    prevFileConfig' = prevFileConfig,
    pendingConfig' = pendingConfig,
    updatingMode' = updatingMode,
    isShutdown' = isShutdown,
    releaseOrderViolated' = releaseOrderViolated,
  }

  // playFile: 正常時は liveEngine.stop() 完了後に fileEngine.play() を呼ぶ。
  action beginPlayFile = all {
    phase == PHASE_IDLE,
    mode' = MODE_FILE,
    phase' = PHASE_PLAY_FILE,
    isShutdown' = false,
    if (BUGGY_START_BEFORE_RELEASE) all {
      liveIO' = liveIO,
      fileIO' = if (fileLoaded) true else fileIO,
      filePlaying' = if (fileLoaded) true else filePlaying,
      releaseOrderViolated' = (releaseOrderViolated or (fileLoaded and liveIO)),
    } else all {
      liveIO' = false,
      fileIO' = fileIO,
      filePlaying' = filePlaying,
      releaseOrderViolated' = releaseOrderViolated,
    },
    fileLoaded' = fileLoaded,
    liveHandler' = liveHandler,
    fileHandler' = fileHandler,
    liveConfig' = liveConfig,
    fileConfig' = fileConfig,
    prevLiveConfig' = prevLiveConfig,
    prevFileConfig' = prevFileConfig,
    pendingConfig' = pendingConfig,
    updatingMode' = updatingMode,
  }

  action finishPlayFileSuccess = all {
    phase == PHASE_PLAY_FILE,
    fileLoaded,
    liveIO' = false,
    fileIO' = true,
    filePlaying' = true,
    phase' = PHASE_IDLE,
    mode' = mode,
    fileLoaded' = fileLoaded,
    liveHandler' = liveHandler,
    fileHandler' = fileHandler,
    liveConfig' = liveConfig,
    fileConfig' = fileConfig,
    prevLiveConfig' = prevLiveConfig,
    prevFileConfig' = prevFileConfig,
    pendingConfig' = pendingConfig,
    updatingMode' = updatingMode,
    isShutdown' = isShutdown,
    releaseOrderViolated' = releaseOrderViolated,
  }

  action finishPlayFileFailure = all {
    phase == PHASE_PLAY_FILE,
    liveIO' = false,
    fileIO' = false,
    filePlaying' = false,
    phase' = PHASE_IDLE,
    mode' = mode,
    fileLoaded' = fileLoaded,
    liveHandler' = liveHandler,
    fileHandler' = fileHandler,
    liveConfig' = liveConfig,
    fileConfig' = fileConfig,
    prevLiveConfig' = prevLiveConfig,
    prevFileConfig' = prevFileConfig,
    pendingConfig' = pendingConfig,
    updatingMode' = updatingMode,
    isShutdown' = isShutdown,
    releaseOrderViolated' = releaseOrderViolated,
  }

  action stopLiveCapture = all {
    phase == PHASE_IDLE,
    liveIO' = false,
    mode' = mode,
    phase' = phase,
    fileLoaded' = fileLoaded,
    fileIO' = fileIO,
    filePlaying' = filePlaying,
    liveHandler' = liveHandler,
    fileHandler' = fileHandler,
    liveConfig' = liveConfig,
    fileConfig' = fileConfig,
    prevLiveConfig' = prevLiveConfig,
    prevFileConfig' = prevFileConfig,
    pendingConfig' = pendingConfig,
    updatingMode' = updatingMode,
    isShutdown' = isShutdown,
    releaseOrderViolated' = releaseOrderViolated,
  }

  // pause() は AVAudioEngine グラフ（fileIO）を保持したまま再生のみ停止する。
  action pauseFile = all {
    phase == PHASE_IDLE,
    filePlaying,
    filePlaying' = false,
    fileIO' = fileIO,
    mode' = mode,
    phase' = phase,
    liveIO' = liveIO,
    fileLoaded' = fileLoaded,
    liveHandler' = liveHandler,
    fileHandler' = fileHandler,
    liveConfig' = liveConfig,
    fileConfig' = fileConfig,
    prevLiveConfig' = prevLiveConfig,
    prevFileConfig' = prevFileConfig,
    pendingConfig' = pendingConfig,
    updatingMode' = updatingMode,
    isShutdown' = isShutdown,
    releaseOrderViolated' = releaseOrderViolated,
  }

  // stop() は AVAudioEngine グラフ（fileIO）を保持したまま再生のみ停止する。
  action stopFile = all {
    phase == PHASE_IDLE,
    fileLoaded,
    filePlaying' = false,
    fileIO' = fileIO,
    mode' = mode,
    phase' = phase,
    liveIO' = liveIO,
    fileLoaded' = fileLoaded,
    liveHandler' = liveHandler,
    fileHandler' = fileHandler,
    liveConfig' = liveConfig,
    fileConfig' = fileConfig,
    prevLiveConfig' = prevLiveConfig,
    prevFileConfig' = prevFileConfig,
    pendingConfig' = pendingConfig,
    updatingMode' = updatingMode,
    isShutdown' = isShutdown,
    releaseOrderViolated' = releaseOrderViolated,
  }

  action unloadFile = all {
    phase == PHASE_IDLE,
    fileLoaded' = false,
    fileIO' = false,
    filePlaying' = false,
    mode' = mode,
    phase' = phase,
    liveIO' = liveIO,
    liveHandler' = liveHandler,
    fileHandler' = fileHandler,
    liveConfig' = liveConfig,
    fileConfig' = fileConfig,
    prevLiveConfig' = prevLiveConfig,
    prevFileConfig' = prevFileConfig,
    pendingConfig' = pendingConfig,
    updatingMode' = updatingMode,
    isShutdown' = isShutdown,
    releaseOrderViolated' = releaseOrderViolated,
  }

  // stopAll: I/O のみ解放し、fileLoaded とイベントハンドラは保持する。
  action stopAll = all {
    phase == PHASE_IDLE,
    liveIO' = false,
    fileIO' = false,
    filePlaying' = false,
    mode' = mode,
    phase' = phase,
    fileLoaded' = fileLoaded,
    liveHandler' = liveHandler,
    fileHandler' = fileHandler,
    liveConfig' = liveConfig,
    fileConfig' = fileConfig,
    prevLiveConfig' = prevLiveConfig,
    prevFileConfig' = prevFileConfig,
    pendingConfig' = pendingConfig,
    updatingMode' = updatingMode,
    isShutdown' = isShutdown,
    releaseOrderViolated' = releaseOrderViolated,
  }

  // shutdown: イベントハンドラ解除・全 I/O 停止・unloadFile による完全解放。
  action shutdown = all {
    phase == PHASE_IDLE,
    liveHandler' = false,
    fileHandler' = false,
    liveIO' = false,
    fileIO' = false,
    filePlaying' = false,
    fileLoaded' = if (BUGGY_SHUTDOWN_LEAK) fileLoaded else false,
    isShutdown' = true,
    mode' = mode,
    phase' = phase,
    liveConfig' = liveConfig,
    fileConfig' = fileConfig,
    prevLiveConfig' = prevLiveConfig,
    prevFileConfig' = prevFileConfig,
    pendingConfig' = pendingConfig,
    updatingMode' = updatingMode,
    releaseOrderViolated' = releaseOrderViolated,
  }

  // updateDSPConfiguration: 非アクティブ側を先行更新し、次にアクティブ側を更新する。
  action beginUpdateDSPConfig = all {
    phase == PHASE_IDLE,
    val activeConfig = if (mode == MODE_LIVE) liveConfig else fileConfig
    val nextConfig = toggledConfig(activeConfig)
    all {
      prevLiveConfig' = liveConfig,
      prevFileConfig' = fileConfig,
      pendingConfig' = nextConfig,
      updatingMode' = mode,
      liveConfig' = if (mode == MODE_FILE) nextConfig else liveConfig,
      fileConfig' = if (mode == MODE_LIVE) nextConfig else fileConfig,
      phase' = PHASE_UPDATE_DSP_ACTIVE,
      mode' = mode,
      liveIO' = liveIO,
      fileLoaded' = fileLoaded,
      fileIO' = fileIO,
      filePlaying' = filePlaying,
      liveHandler' = liveHandler,
      fileHandler' = fileHandler,
      isShutdown' = isShutdown,
      releaseOrderViolated' = releaseOrderViolated,
    },
  }

  // 非アクティブ側エンジンの更新段階で拒否された場合は設定を変更せず終了する。
  action updateDSPConfigInactiveReject = all {
    phase == PHASE_IDLE,
    mode' = mode,
    phase' = phase,
    liveIO' = liveIO,
    fileLoaded' = fileLoaded,
    fileIO' = fileIO,
    filePlaying' = filePlaying,
    liveHandler' = liveHandler,
    fileHandler' = fileHandler,
    liveConfig' = liveConfig,
    fileConfig' = fileConfig,
    prevLiveConfig' = prevLiveConfig,
    prevFileConfig' = prevFileConfig,
    pendingConfig' = pendingConfig,
    updatingMode' = updatingMode,
    isShutdown' = isShutdown,
    releaseOrderViolated' = releaseOrderViolated,
  }

  action finishUpdateDSPConfigSuccess = all {
    phase == PHASE_UPDATE_DSP_ACTIVE,
    liveConfig' = if (updatingMode == MODE_LIVE) pendingConfig else liveConfig,
    fileConfig' = if (updatingMode == MODE_FILE) pendingConfig else fileConfig,
    fileIO' = if (updatingMode == MODE_FILE and not(filePlaying)) false else fileIO,
    phase' = PHASE_IDLE,
    mode' = mode,
    liveIO' = liveIO,
    fileLoaded' = fileLoaded,
    filePlaying' = filePlaying,
    liveHandler' = liveHandler,
    fileHandler' = fileHandler,
    prevLiveConfig' = prevLiveConfig,
    prevFileConfig' = prevFileConfig,
    pendingConfig' = pendingConfig,
    updatingMode' = updatingMode,
    isShutdown' = isShutdown,
    releaseOrderViolated' = releaseOrderViolated,
  }

  // アクティブ側エンジンの再初期化失敗時は I/O を停止し、正常時は非アクティブ側をロールバックする。
  action finishUpdateDSPConfigFailRollback = all {
    phase == PHASE_UPDATE_DSP_ACTIVE,
    (updatingMode == MODE_LIVE and liveIO) or (updatingMode == MODE_FILE and filePlaying),
    liveIO' = if (updatingMode == MODE_LIVE) false else liveIO,
    fileIO' = if (updatingMode == MODE_FILE) false else fileIO,
    filePlaying' = if (updatingMode == MODE_FILE) false else filePlaying,
    liveConfig' =
      if (updatingMode == MODE_LIVE) prevLiveConfig
      else if (BUGGY_SKIP_DSP_ROLLBACK) liveConfig
      else prevLiveConfig,
    fileConfig' =
      if (updatingMode == MODE_FILE) prevFileConfig
      else if (BUGGY_SKIP_DSP_ROLLBACK) fileConfig
      else prevFileConfig,
    phase' = PHASE_IDLE,
    mode' = mode,
    fileLoaded' = fileLoaded,
    liveHandler' = liveHandler,
    fileHandler' = fileHandler,
    prevLiveConfig' = prevLiveConfig,
    prevFileConfig' = prevFileConfig,
    pendingConfig' = pendingConfig,
    updatingMode' = updatingMode,
    isShutdown' = isShutdown,
    releaseOrderViolated' = releaseOrderViolated,
  }

  action step = any {
    switchModeSame,
    beginSwitchToFile,
    finishSwitchTeardownLive,
    beginSwitchToLive,
    finishSwitchTeardownFile,
    beginStartLiveCapture,
    finishStartLiveCaptureSuccess,
    finishStartLiveCaptureFailure,
    beginLoadAudioFileSuccess,
    loadAudioFileFailure,
    beginPlayFile,
    finishPlayFileSuccess,
    finishPlayFileFailure,
    stopLiveCapture,
    pauseFile,
    stopFile,
    unloadFile,
    stopAll,
    shutdown,
    beginUpdateDSPConfig,
    updateDSPConfigInactiveReject,
    finishUpdateDSPConfigSuccess,
    finishUpdateDSPConfigFailRollback,
  }

  val NoSimultaneousIO = not(liveIO and fileIO)

  val ReleaseBeforeAcquire = and {
    not(releaseOrderViolated),
    phase == PHASE_START_LIVE implies not(fileIO),
    phase == PHASE_PLAY_FILE implies not(liveIO),
  }

  val ModeMatchesActiveIO = (phase == PHASE_IDLE) implies and {
    liveIO implies mode == MODE_LIVE,
    fileIO implies mode == MODE_FILE,
  }

  val FileStateConsistency = and {
    filePlaying implies fileIO,
    fileIO implies fileLoaded,
  }

  val NoResourcesAfterShutdown = isShutdown implies and {
    not(liveIO),
    not(fileIO),
    not(filePlaying),
    not(fileLoaded),
    not(liveHandler),
    not(fileHandler),
  }

  val DSPConfigConsistent = (phase == PHASE_IDLE) implies (liveConfig == fileConfig)
}

module AudioInputCoordinator {
  import AudioInputCoordinatorBase(
    BUGGY_START_BEFORE_RELEASE = false,
    BUGGY_SKIP_DSP_ROLLBACK = false,
    BUGGY_SHUTDOWN_LEAK = false
  ).*

  run liveToFileAndBackExclusivityTest =
    init
      .then(beginStartLiveCapture)
      .expect(and {
        phase == PHASE_START_LIVE,
        not(fileIO),
        ReleaseBeforeAcquire,
      })
      .then(finishStartLiveCaptureSuccess)
      .expect(and {
        mode == MODE_LIVE,
        liveIO,
        not(fileIO),
        NoSimultaneousIO,
        ModeMatchesActiveIO,
      })
      .then(beginLoadAudioFileSuccess)
      .expect(and {
        mode == MODE_FILE,
        fileLoaded,
        phase == PHASE_SWITCH_TEARDOWN_LIVE,
        NoSimultaneousIO,
      })
      .then(finishSwitchTeardownLive)
      .expect(and {
        not(liveIO),
        not(fileIO),
        phase == PHASE_IDLE,
        ModeMatchesActiveIO,
      })
      .then(beginPlayFile)
      .expect(and {
        phase == PHASE_PLAY_FILE,
        not(liveIO),
        ReleaseBeforeAcquire,
      })
      .then(finishPlayFileSuccess)
      .expect(and {
        mode == MODE_FILE,
        not(liveIO),
        fileIO,
        filePlaying,
        FileStateConsistency,
        ModeMatchesActiveIO,
      })
      .then(pauseFile)
      .expect(and {
        not(filePlaying),
        fileIO,
        fileLoaded,
        FileStateConsistency,
      })
      .then(beginStartLiveCapture)
      .expect(and {
        phase == PHASE_START_LIVE,
        not(fileIO),
        not(filePlaying),
        fileLoaded,
        ReleaseBeforeAcquire,
      })
      .then(finishStartLiveCaptureSuccess)
      .expect(and {
        mode == MODE_LIVE,
        liveIO,
        not(fileIO),
        fileLoaded,
        NoSimultaneousIO,
        ModeMatchesActiveIO,
      })

  run failedLoadPreservesActiveLiveCaptureTest =
    init
      .then(beginStartLiveCapture)
      .then(finishStartLiveCaptureSuccess)
      .then(loadAudioFileFailure)
      .expect(and {
        mode == MODE_LIVE,
        liveIO,
        not(fileIO),
        not(fileLoaded),
        NoSimultaneousIO,
        ModeMatchesActiveIO,
      })

  run stopAllAndShutdownCleanupTest =
    init
      .then(beginLoadAudioFileSuccess)
      .then(finishSwitchTeardownLive)
      .then(beginPlayFile)
      .then(finishPlayFileSuccess)
      .then(stopAll)
      .expect(and {
        not(liveIO),
        not(fileIO),
        not(filePlaying),
        fileLoaded,
        liveHandler,
        fileHandler,
        not(isShutdown),
      })
      .then(beginPlayFile)
      .then(finishPlayFileSuccess)
      .then(shutdown)
      .expect(and {
        isShutdown,
        NoResourcesAfterShutdown,
      })
      .then(shutdown)
      .expect(and {
        isShutdown,
        NoResourcesAfterShutdown,
      })

  run dspConfigUpdateAndRollbackLiveTest =
    init
      .then(beginStartLiveCapture)
      .then(finishStartLiveCaptureSuccess)
      .then(beginUpdateDSPConfig)
      .expect(and {
        phase == PHASE_UPDATE_DSP_ACTIVE,
        liveConfig == CONFIG_STANDARD,
        fileConfig == CONFIG_LOW_LATENCY,
      })
      .then(finishUpdateDSPConfigFailRollback)
      .expect(and {
        phase == PHASE_IDLE,
        not(liveIO),
        liveConfig == CONFIG_STANDARD,
        fileConfig == CONFIG_STANDARD,
        DSPConfigConsistent,
      })

  run dspConfigUpdateAndRollbackFileTest =
    init
      .then(beginLoadAudioFileSuccess)
      .then(finishSwitchTeardownLive)
      .then(beginPlayFile)
      .then(finishPlayFileSuccess)
      .then(beginUpdateDSPConfig)
      .expect(and {
        phase == PHASE_UPDATE_DSP_ACTIVE,
        liveConfig == CONFIG_LOW_LATENCY,
        fileConfig == CONFIG_STANDARD,
      })
      .then(finishUpdateDSPConfigFailRollback)
      .expect(and {
        phase == PHASE_IDLE,
        not(fileIO),
        not(filePlaying),
        liveConfig == CONFIG_STANDARD,
        fileConfig == CONFIG_STANDARD,
        DSPConfigConsistent,
      })

  run switchModeFromPausedFileReleasesGraphTest =
    init
      .then(beginLoadAudioFileSuccess)
      .then(finishSwitchTeardownLive)
      .then(beginPlayFile)
      .then(finishPlayFileSuccess)
      .then(pauseFile)
      .expect(and {
        mode == MODE_FILE,
        fileIO,
        not(filePlaying),
      })
      .then(beginSwitchToLive)
      .expect(and {
        mode == MODE_LIVE,
        phase == PHASE_SWITCH_TEARDOWN_FILE,
        fileIO,
      })
      .then(finishSwitchTeardownFile)
      .expect(and {
        mode == MODE_LIVE,
        phase == PHASE_IDLE,
        not(fileIO),
        not(filePlaying),
        fileLoaded,
        ModeMatchesActiveIO,
      })
}

module AudioInputCoordinatorBuggyStartOrder {
  import AudioInputCoordinatorBase(
    BUGGY_START_BEFORE_RELEASE = true,
    BUGGY_SKIP_DSP_ROLLBACK = false,
    BUGGY_SHUTDOWN_LEAK = false
  ).*
}

module AudioInputCoordinatorBuggyNoRollback {
  import AudioInputCoordinatorBase(
    BUGGY_START_BEFORE_RELEASE = false,
    BUGGY_SKIP_DSP_ROLLBACK = true,
    BUGGY_SHUTDOWN_LEAK = false
  ).*
}

module AudioInputCoordinatorBuggyShutdown {
  import AudioInputCoordinatorBase(
    BUGGY_START_BEFORE_RELEASE = false,
    BUGGY_SKIP_DSP_ROLLBACK = false,
    BUGGY_SHUTDOWN_LEAK = true
  ).*
}
