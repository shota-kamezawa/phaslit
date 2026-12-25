// -*- mode: Quint; -*-
//
// ライブ入力の 4 ms 無音化ハンドオフ・ReusableProcessTap 再利用プロトコル仕様。
// 対応実装:
//   - Sources/Audio/PhaslitLiveCapture/LivePipelineSwapSlot.swift
//       (LiveHandoffMuteState / AtomicHandoffMuteFlag)
//   - Sources/Audio/PhaslitLiveCapture/CoreAudioPassthroughBackend.swift
//       (CoreAudioProcessTap / CoreAudioPassthroughSession / passthroughIOProc)
//   - Sources/Audio/PhaslitLiveCapture/ProcessTapAudioEngine.swift
//       (ProcessTapAudioEngine の ReusableProcessTap 再利用・リトライ・停止時破棄)
//
// 出力デバイス切替・抜去リトライ・キャンセル・タイムアウト・stop()・ソース切替・deinit を
// モデル化し、以下を検証する:
//   1. 再構成ハンドオフ中の対象アプリ原音漏れ防止（NoRawAudioLeakDuringHandoff）
//   2. 無音化確認・タイムアウト・キャンセル後の Aggregate Device 破棄（NoPrematureAggregateDestroy）
//   3. ReusableProcessTap（CoreAudioProcessTap）の二重破棄なし（NoDoubleDestroyTap）
//   4. 停止・リトライ終了・deinit 時のタップリークなし＝ミュート取り残しなし（NoTapLeakWhenStopped）
//   5. 無音化フラグ整合性とタップ所有権の単一性（HandoffMuteConsistency / TapOwnershipConsistency）
//   6. 単一アクティブセッション / SPSC 前提（SingleActiveProducer）

module LiveHandoffMuteBase {
  const MAX_TAPS: int
  const MAX_RETRIES: int
  const FADE_STEPS: int
  const MAX_SESSION_GEN: int

  const BUGGY_DESTROY_BEFORE_SILENT: bool
  const BUGGY_LEAK_TAP_ON_RETRY_EXHAUST: bool
  const BUGGY_DESTROY_TAP_ON_HANDOFF: bool
  const BUGGY_STALE_RETAINED_TAP: bool
  const BUGGY_DOUBLE_DESTROY_TAP: bool
  const BUGGY_NO_LIFECYCLE_SYNC: bool

  pure val STATE_STOPPED = "stopped"
  pure val STATE_RUNNING = "running"
  pure val STATE_RECONFIGURING = "reconfiguring"

  pure val REASON_NONE = "none"
  pure val REASON_SWITCH = "switch"
  pure val REASON_DISCONNECT = "disconnect"

  pure val WORKER_IDLE = "idle"
  pure val WORKER_HANDOFF_WAITING = "handoffWaiting"
  pure val WORKER_READY_TO_TEARDOWN = "readyToTeardown"
  pure val WORKER_STARTING_SESSION = "startingSession"

  pure val CALLER_IDLE = "idle"
  pure val CALLER_STOPPING = "stopping"
  pure val CALLER_STARTING_A = "startingA"
  pure val CALLER_STARTING_B = "startingB"

  pure val EXIT_NONE = "none"
  pure val EXIT_SILENT = "silent"
  pure val EXIT_TIMEOUT = "timeout"
  pure val EXIT_CANCELLED = "cancelled"

  // エンジン状態（ProcessTapAudioEngine）
  var engineState: str
  var isDeinitialized: bool
  var sessionGen: int
  var activeSource: int
  var reconfigReason: str
  var reconfigAttempt: int
  var engineTap: int
  var engineAggAlive: bool
  var retainedTap: int

  // 直列 reconfigurationQueue 上の進行中 performReconfiguration 状態
  var workerPhase: str
  var workerGen: int
  var workerSource: int
  var workerAttempt: int
  var workerTap: int
  var workerAggAlive: bool

  // 制御スレッドの同期待機状態（stop() / start(source:)）
  var callerOp: str

  // 音声スレッド側 LiveHandoffMuteState / AtomicHandoffMuteFlag 状態
  var lastOutputNonZero: bool
  var muteFlagArmed: bool
  var muteStateMuted: bool
  var fadeRemaining: int
  var muteSilentFlag: bool
  var waitExitReason: str

  // Core Audio HAL タップ実体と CoreAudioProcessTap ハンドル状態
  var nextTapId: int
  var aliveTaps: Set[int]
  var destroyedTaps: Set[int]
  var tapHandleValid: int -> bool

  // 再アタッチ失敗で旧 Tap を破棄した後、新規 Tap 作成もリトライ可能エラーで失敗し、
  // 次リトライまで Tap が存在しない期間（原音が一時的に漏れ得る）を示す。
  var tapReuseFallbackLost: bool

  // scheduleReconfiguration の抜去処理が teardownAndDetachReusableTap() を呼んでいる間（ロック外）に
  // 退避されている Tap・世代（0 = 退避なし）・Aggregate Device 生存フラグ
  var disconnectTap: int
  var disconnectGen: int
  var disconnectAggAlive: bool

  // 安全性違反ラッチ
  var prematureAggregateDestroy: bool
  var doubleDestroyedTap: bool

  pure def hasInFlightSessionOp(wPhase: str, dAggAlive: bool): bool =
    wPhase != WORKER_IDLE or dAggAlive

  pure def tapIsValid(validMap: int -> bool, tapId: int): bool =
    tapId != 0 and validMap.keys().contains(tapId) and validMap.get(tapId)

  pure def invalidateWillDestroy(validMap: int -> bool, tapId: int): bool =
    if (BUGGY_DOUBLE_DESTROY_TAP) tapId != 0
    else tapIsValid(validMap, tapId)

  pure def destroySetFor(validMap: int -> bool, tapIds: Set[int]): Set[int] =
    tapIds.filter(id => invalidateWillDestroy(validMap, id))

  pure def wouldDoubleDestroy(
    toDestroy: Set[int],
    aliveSet: Set[int],
    destroyedSet: Set[int]
  ): bool =
    not(toDestroy.subseteq(aliveSet)) or toDestroy.intersect(destroyedSet) != Set()

  pure def markHandlesInvalid(validMap: int -> bool, tapIds: Set[int]): int -> bool =
    if (BUGGY_DOUBLE_DESTROY_TAP) validMap
    else validMap.keys().mapBy(id => if (tapIds.contains(id)) false else validMap.get(id))

  action init = all {
    engineState' = STATE_STOPPED,
    isDeinitialized' = false,
    sessionGen' = 0,
    activeSource' = 0,
    reconfigReason' = REASON_NONE,
    reconfigAttempt' = 0,
    engineTap' = 0,
    engineAggAlive' = false,
    retainedTap' = 0,
    workerPhase' = WORKER_IDLE,
    workerGen' = 0,
    workerSource' = 0,
    workerAttempt' = 0,
    workerTap' = 0,
    workerAggAlive' = false,
    callerOp' = CALLER_IDLE,
    lastOutputNonZero' = true,
    muteFlagArmed' = false,
    muteStateMuted' = false,
    fadeRemaining' = 0,
    muteSilentFlag' = false,
    waitExitReason' = EXIT_NONE,
    nextTapId' = 1,
    aliveTaps' = Set(),
    destroyedTaps' = Set(),
    tapHandleValid' = Map(),
    tapReuseFallbackLost' = false,
    disconnectTap' = 0,
    disconnectGen' = 0,
    disconnectAggAlive' = false,
    prematureAggregateDestroy' = false,
    doubleDestroyedTap' = false,
  }

  // ProcessTapAudioEngine.start(source:) 成功（高速パス／バグ注入パス）
  action startSessionForSource(source: int): bool = all {
    not(isDeinitialized),
    callerOp == CALLER_IDLE,
    BUGGY_NO_LIFECYCLE_SYNC or not(hasInFlightSessionOp(workerPhase, disconnectAggAlive)),
    source.in(Set(1, 2)),
    nextTapId <= MAX_TAPS,
    val detachedTaps = Set(engineTap, retainedTap).exclude(Set(0))
    val toDestroy = destroySetFor(tapHandleValid, detachedTaps)
    val newTap = nextTapId
    val clearedValid = markHandlesInvalid(tapHandleValid, detachedTaps)
    all {
      engineState' = STATE_RUNNING,
      isDeinitialized' = isDeinitialized,
      sessionGen' = sessionGen + 1,
      activeSource' = source,
      reconfigReason' = REASON_NONE,
      reconfigAttempt' = 0,
      engineTap' = newTap,
      engineAggAlive' = true,
      retainedTap' = 0,
      workerPhase' = workerPhase,
      workerGen' = workerGen,
      workerSource' = workerSource,
      workerAttempt' = workerAttempt,
      workerTap' = workerTap,
      workerAggAlive' = workerAggAlive,
      callerOp' = callerOp,
      lastOutputNonZero' = lastOutputNonZero,
      muteFlagArmed' = muteFlagArmed,
      muteStateMuted' = muteStateMuted,
      fadeRemaining' = fadeRemaining,
      muteSilentFlag' = muteSilentFlag,
      waitExitReason' = waitExitReason,
      nextTapId' = nextTapId + 1,
      aliveTaps' = aliveTaps.exclude(toDestroy).union(Set(newTap)),
      destroyedTaps' = destroyedTaps.union(toDestroy),
      tapHandleValid' = clearedValid.put(newTap, true),
      tapReuseFallbackLost' = false,
      disconnectTap' = disconnectTap,
      disconnectGen' = disconnectGen,
      disconnectAggAlive' = disconnectAggAlive,
      prematureAggregateDestroy' = prematureAggregateDestroy,
      doubleDestroyedTap' =
        (doubleDestroyedTap or wouldDoubleDestroy(toDestroy, aliveTaps, destroyedTaps)),
    },
  }

  action startSourceA = startSessionForSource(1)
  action startSourceB = startSessionForSource(2)

  // ProcessTapAudioEngine.start(source:) 失敗（高速パス／バグ注入パス）
  action startSessionFailure = all {
    not(isDeinitialized),
    callerOp == CALLER_IDLE,
    BUGGY_NO_LIFECYCLE_SYNC or not(hasInFlightSessionOp(workerPhase, disconnectAggAlive)),
    val detachedTaps = Set(engineTap, retainedTap).exclude(Set(0))
    val toDestroy = destroySetFor(tapHandleValid, detachedTaps)
    all {
      engineState' = STATE_STOPPED,
      isDeinitialized' = isDeinitialized,
      sessionGen' = sessionGen + 1,
      activeSource' = 0,
      reconfigReason' = REASON_NONE,
      reconfigAttempt' = 0,
      engineTap' = 0,
      engineAggAlive' = false,
      retainedTap' = 0,
      workerPhase' = workerPhase,
      workerGen' = workerGen,
      workerSource' = workerSource,
      workerAttempt' = workerAttempt,
      workerTap' = workerTap,
      workerAggAlive' = workerAggAlive,
      callerOp' = callerOp,
      lastOutputNonZero' = lastOutputNonZero,
      muteFlagArmed' = muteFlagArmed,
      muteStateMuted' = muteStateMuted,
      fadeRemaining' = fadeRemaining,
      muteSilentFlag' = muteSilentFlag,
      waitExitReason' = waitExitReason,
      nextTapId' = nextTapId,
      aliveTaps' = aliveTaps.exclude(toDestroy),
      destroyedTaps' = destroyedTaps.union(toDestroy),
      tapHandleValid' = markHandlesInvalid(tapHandleValid, detachedTaps),
      tapReuseFallbackLost' = false,
      disconnectTap' = disconnectTap,
      disconnectGen' = disconnectGen,
      disconnectAggAlive' = disconnectAggAlive,
      prematureAggregateDestroy' = prematureAggregateDestroy,
      doubleDestroyedTap' =
        (doubleDestroyedTap or wouldDoubleDestroy(toDestroy, aliveTaps, destroyedTaps)),
    },
  }

  // ProcessTapAudioEngine.stop() および targetProcessTerminated（高速パス／バグ注入パス）
  action stopEngine = all {
    not(isDeinitialized),
    callerOp == CALLER_IDLE,
    BUGGY_NO_LIFECYCLE_SYNC or not(hasInFlightSessionOp(workerPhase, disconnectAggAlive)),
    val detachedTaps = Set(engineTap, retainedTap).exclude(Set(0))
    val toDestroy = destroySetFor(tapHandleValid, detachedTaps)
    all {
      engineState' = STATE_STOPPED,
      isDeinitialized' = isDeinitialized,
      sessionGen' = sessionGen + 1,
      activeSource' = 0,
      reconfigReason' = REASON_NONE,
      reconfigAttempt' = 0,
      engineTap' = 0,
      engineAggAlive' = false,
      retainedTap' = 0,
      workerPhase' = workerPhase,
      workerGen' = workerGen,
      workerSource' = workerSource,
      workerAttempt' = workerAttempt,
      workerTap' = workerTap,
      workerAggAlive' = workerAggAlive,
      callerOp' = callerOp,
      lastOutputNonZero' = lastOutputNonZero,
      muteFlagArmed' = muteFlagArmed,
      muteStateMuted' = muteStateMuted,
      fadeRemaining' = fadeRemaining,
      muteSilentFlag' = muteSilentFlag,
      waitExitReason' = waitExitReason,
      nextTapId' = nextTapId,
      aliveTaps' = aliveTaps.exclude(toDestroy),
      destroyedTaps' = destroyedTaps.union(toDestroy),
      tapHandleValid' = markHandlesInvalid(tapHandleValid, detachedTaps),
      tapReuseFallbackLost' = false,
      disconnectTap' = disconnectTap,
      disconnectGen' = disconnectGen,
      disconnectAggAlive' = disconnectAggAlive,
      prematureAggregateDestroy' = prematureAggregateDestroy,
      doubleDestroyedTap' =
        (doubleDestroyedTap or wouldDoubleDestroy(toDestroy, aliveTaps, destroyedTaps)),
    },
  }

  // 進行中ワーカー／抜去破棄ありの start(source:) 前半: 世代を進めて旧セッションをキャンセルし待機へ入る。
  action beginStartSessionForSource(source: int): bool = all {
    not(isDeinitialized),
    not(BUGGY_NO_LIFECYCLE_SYNC),
    callerOp == CALLER_IDLE,
    hasInFlightSessionOp(workerPhase, disconnectAggAlive),
    source.in(Set(1, 2)),
    val detachedTaps = Set(engineTap, retainedTap).exclude(Set(0))
    val toDestroy = destroySetFor(tapHandleValid, detachedTaps)
    all {
      engineState' = STATE_STOPPED,
      isDeinitialized' = isDeinitialized,
      sessionGen' = sessionGen + 1,
      activeSource' = 0,
      reconfigReason' = REASON_NONE,
      reconfigAttempt' = 0,
      engineTap' = 0,
      engineAggAlive' = false,
      retainedTap' = 0,
      workerPhase' = workerPhase,
      workerGen' = workerGen,
      workerSource' = workerSource,
      workerAttempt' = workerAttempt,
      workerTap' = workerTap,
      workerAggAlive' = workerAggAlive,
      callerOp' = if (source == 1) CALLER_STARTING_A else CALLER_STARTING_B,
      lastOutputNonZero' = lastOutputNonZero,
      muteFlagArmed' = muteFlagArmed,
      muteStateMuted' = muteStateMuted,
      fadeRemaining' = fadeRemaining,
      muteSilentFlag' = muteSilentFlag,
      waitExitReason' = waitExitReason,
      nextTapId' = nextTapId,
      aliveTaps' = aliveTaps.exclude(toDestroy),
      destroyedTaps' = destroyedTaps.union(toDestroy),
      tapHandleValid' = markHandlesInvalid(tapHandleValid, detachedTaps),
      tapReuseFallbackLost' = false,
      disconnectTap' = disconnectTap,
      disconnectGen' = disconnectGen,
      disconnectAggAlive' = disconnectAggAlive,
      prematureAggregateDestroy' = prematureAggregateDestroy,
      doubleDestroyedTap' =
        (doubleDestroyedTap or wouldDoubleDestroy(toDestroy, aliveTaps, destroyedTaps)),
    },
  }

  action beginStartSourceA = beginStartSessionForSource(1)
  action beginStartSourceB = beginStartSessionForSource(2)

  // 進行中ワーカー／抜去破棄ありの stop() 前半: 世代を進めて旧セッションをキャンセルし待機へ入る。
  action beginStopEngine = all {
    not(isDeinitialized),
    not(BUGGY_NO_LIFECYCLE_SYNC),
    callerOp == CALLER_IDLE,
    hasInFlightSessionOp(workerPhase, disconnectAggAlive),
    val detachedTaps = Set(engineTap, retainedTap).exclude(Set(0))
    val toDestroy = destroySetFor(tapHandleValid, detachedTaps)
    all {
      engineState' = STATE_STOPPED,
      isDeinitialized' = isDeinitialized,
      sessionGen' = sessionGen + 1,
      activeSource' = 0,
      reconfigReason' = REASON_NONE,
      reconfigAttempt' = 0,
      engineTap' = 0,
      engineAggAlive' = false,
      retainedTap' = 0,
      workerPhase' = workerPhase,
      workerGen' = workerGen,
      workerSource' = workerSource,
      workerAttempt' = workerAttempt,
      workerTap' = workerTap,
      workerAggAlive' = workerAggAlive,
      callerOp' = CALLER_STOPPING,
      lastOutputNonZero' = lastOutputNonZero,
      muteFlagArmed' = muteFlagArmed,
      muteStateMuted' = muteStateMuted,
      fadeRemaining' = fadeRemaining,
      muteSilentFlag' = muteSilentFlag,
      waitExitReason' = waitExitReason,
      nextTapId' = nextTapId,
      aliveTaps' = aliveTaps.exclude(toDestroy),
      destroyedTaps' = destroyedTaps.union(toDestroy),
      tapHandleValid' = markHandlesInvalid(tapHandleValid, detachedTaps),
      tapReuseFallbackLost' = false,
      disconnectTap' = disconnectTap,
      disconnectGen' = disconnectGen,
      disconnectAggAlive' = disconnectAggAlive,
      prematureAggregateDestroy' = prematureAggregateDestroy,
      doubleDestroyedTap' =
        (doubleDestroyedTap or wouldDoubleDestroy(toDestroy, aliveTaps, destroyedTaps)),
    },
  }

  // 待機中 stop() の完了（全進行中ワーカー・抜去破棄が終了済み）。
  action finishStopEngine = all {
    callerOp == CALLER_STOPPING,
    not(hasInFlightSessionOp(workerPhase, disconnectAggAlive)),
    engineState' = engineState,
    isDeinitialized' = isDeinitialized,
    sessionGen' = sessionGen,
    activeSource' = activeSource,
    reconfigReason' = reconfigReason,
    reconfigAttempt' = reconfigAttempt,
    engineTap' = engineTap,
    engineAggAlive' = engineAggAlive,
    retainedTap' = retainedTap,
    workerPhase' = workerPhase,
    workerGen' = workerGen,
    workerSource' = workerSource,
    workerAttempt' = workerAttempt,
    workerTap' = workerTap,
    workerAggAlive' = workerAggAlive,
    callerOp' = CALLER_IDLE,
    lastOutputNonZero' = lastOutputNonZero,
    muteFlagArmed' = muteFlagArmed,
    muteStateMuted' = muteStateMuted,
    fadeRemaining' = fadeRemaining,
    muteSilentFlag' = muteSilentFlag,
    waitExitReason' = waitExitReason,
    nextTapId' = nextTapId,
    aliveTaps' = aliveTaps,
    destroyedTaps' = destroyedTaps,
    tapHandleValid' = tapHandleValid,
    tapReuseFallbackLost' = tapReuseFallbackLost,
    disconnectTap' = disconnectTap,
    disconnectGen' = disconnectGen,
    disconnectAggAlive' = disconnectAggAlive,
    prematureAggregateDestroy' = prematureAggregateDestroy,
    doubleDestroyedTap' = doubleDestroyedTap,
  }

  // 待機中 start(source:) の成功完了（全進行中ワーカー・抜去破棄の終了後に新セッションを開始）。
  action finishStartSessionSuccess = all {
    callerOp.in(Set(CALLER_STARTING_A, CALLER_STARTING_B)),
    not(hasInFlightSessionOp(workerPhase, disconnectAggAlive)),
    nextTapId <= MAX_TAPS,
    val newTap = nextTapId
    val targetSource = if (callerOp == CALLER_STARTING_A) 1 else 2
    all {
      engineState' = STATE_RUNNING,
      isDeinitialized' = isDeinitialized,
      sessionGen' = sessionGen,
      activeSource' = targetSource,
      reconfigReason' = REASON_NONE,
      reconfigAttempt' = 0,
      engineTap' = newTap,
      engineAggAlive' = true,
      retainedTap' = 0,
      workerPhase' = workerPhase,
      workerGen' = workerGen,
      workerSource' = workerSource,
      workerAttempt' = workerAttempt,
      workerTap' = workerTap,
      workerAggAlive' = workerAggAlive,
      callerOp' = CALLER_IDLE,
      lastOutputNonZero' = lastOutputNonZero,
      muteFlagArmed' = muteFlagArmed,
      muteStateMuted' = muteStateMuted,
      fadeRemaining' = fadeRemaining,
      muteSilentFlag' = muteSilentFlag,
      waitExitReason' = waitExitReason,
      nextTapId' = nextTapId + 1,
      aliveTaps' = aliveTaps.union(Set(newTap)),
      destroyedTaps' = destroyedTaps,
      tapHandleValid' = tapHandleValid.put(newTap, true),
      tapReuseFallbackLost' = false,
      disconnectTap' = disconnectTap,
      disconnectGen' = disconnectGen,
      disconnectAggAlive' = disconnectAggAlive,
      prematureAggregateDestroy' = prematureAggregateDestroy,
      doubleDestroyedTap' = doubleDestroyedTap,
    },
  }

  // 待機中 start(source:) の失敗完了。
  action finishStartSessionFailure = all {
    callerOp.in(Set(CALLER_STARTING_A, CALLER_STARTING_B)),
    not(hasInFlightSessionOp(workerPhase, disconnectAggAlive)),
    engineState' = STATE_STOPPED,
    isDeinitialized' = isDeinitialized,
    sessionGen' = sessionGen,
    activeSource' = 0,
    reconfigReason' = REASON_NONE,
    reconfigAttempt' = 0,
    engineTap' = 0,
    engineAggAlive' = false,
    retainedTap' = 0,
    workerPhase' = workerPhase,
    workerGen' = workerGen,
    workerSource' = workerSource,
    workerAttempt' = workerAttempt,
    workerTap' = workerTap,
    workerAggAlive' = workerAggAlive,
    callerOp' = CALLER_IDLE,
    lastOutputNonZero' = lastOutputNonZero,
    muteFlagArmed' = muteFlagArmed,
    muteStateMuted' = muteStateMuted,
    fadeRemaining' = fadeRemaining,
    muteSilentFlag' = muteSilentFlag,
    waitExitReason' = waitExitReason,
    nextTapId' = nextTapId,
    aliveTaps' = aliveTaps,
    destroyedTaps' = destroyedTaps,
    tapHandleValid' = tapHandleValid,
    tapReuseFallbackLost' = false,
    disconnectTap' = disconnectTap,
    disconnectGen' = disconnectGen,
    disconnectAggAlive' = disconnectAggAlive,
    prematureAggregateDestroy' = prematureAggregateDestroy,
    doubleDestroyedTap' = doubleDestroyedTap,
  }

  // ProcessTapAudioEngine.deinit（実行中ワークアイテムがない状態での解放）
  action deinitEngine = all {
    not(isDeinitialized),
    callerOp == CALLER_IDLE,
    workerPhase == WORKER_IDLE,
    disconnectTap == 0,
    not(disconnectAggAlive),
    val detachedTaps = Set(engineTap, retainedTap).exclude(Set(0))
    val toDestroy = destroySetFor(tapHandleValid, detachedTaps)
    all {
      engineState' = STATE_STOPPED,
      isDeinitialized' = true,
      sessionGen' = sessionGen + 1,
      activeSource' = 0,
      reconfigReason' = REASON_NONE,
      reconfigAttempt' = 0,
      engineTap' = 0,
      engineAggAlive' = false,
      retainedTap' = 0,
      workerPhase' = workerPhase,
      workerGen' = workerGen,
      workerSource' = workerSource,
      workerAttempt' = workerAttempt,
      workerTap' = workerTap,
      workerAggAlive' = workerAggAlive,
      callerOp' = callerOp,
      lastOutputNonZero' = lastOutputNonZero,
      muteFlagArmed' = muteFlagArmed,
      muteStateMuted' = muteStateMuted,
      fadeRemaining' = fadeRemaining,
      muteSilentFlag' = muteSilentFlag,
      waitExitReason' = waitExitReason,
      nextTapId' = nextTapId,
      aliveTaps' = aliveTaps.exclude(toDestroy),
      destroyedTaps' = destroyedTaps.union(toDestroy),
      tapHandleValid' = markHandlesInvalid(tapHandleValid, detachedTaps),
      tapReuseFallbackLost' = false,
      disconnectTap' = disconnectTap,
      disconnectGen' = disconnectGen,
      disconnectAggAlive' = disconnectAggAlive,
      prematureAggregateDestroy' = prematureAggregateDestroy,
      doubleDestroyedTap' =
        (doubleDestroyedTap or wouldDoubleDestroy(toDestroy, aliveTaps, destroyedTaps)),
    },
  }

  // 出力デバイス切替・サンプルレート変更等（tearDownSessionImmediately = false）
  action scheduleOutputSwitch = all {
    not(isDeinitialized),
    engineState == STATE_RUNNING,
    engineState' = STATE_RECONFIGURING,
    isDeinitialized' = isDeinitialized,
    sessionGen' = sessionGen,
    activeSource' = activeSource,
    reconfigReason' = REASON_SWITCH,
    reconfigAttempt' = 0,
    engineTap' = engineTap,
    engineAggAlive' = engineAggAlive,
    retainedTap' = retainedTap,
    workerPhase' = workerPhase,
    workerGen' = workerGen,
    workerSource' = workerSource,
    workerAttempt' = workerAttempt,
    workerTap' = workerTap,
    workerAggAlive' = workerAggAlive,
    callerOp' = callerOp,
    lastOutputNonZero' = lastOutputNonZero,
    muteFlagArmed' = muteFlagArmed,
    muteStateMuted' = muteStateMuted,
    fadeRemaining' = fadeRemaining,
    muteSilentFlag' = muteSilentFlag,
    waitExitReason' = waitExitReason,
    nextTapId' = nextTapId,
    aliveTaps' = aliveTaps,
    destroyedTaps' = destroyedTaps,
    tapHandleValid' = tapHandleValid,
    tapReuseFallbackLost' = tapReuseFallbackLost,
    disconnectTap' = disconnectTap,
    disconnectGen' = disconnectGen,
    disconnectAggAlive' = disconnectAggAlive,
    prematureAggregateDestroy' = prematureAggregateDestroy,
    doubleDestroyedTap' = doubleDestroyedTap,
  }

  // 出力デバイス抜去の前半（scheduleReconfiguration のロック内: activeSession を取り外し、
  // Aggregate Device の即時破棄対象として Tap を退避する）
  action beginOutputDisconnect = all {
    not(isDeinitialized),
    callerOp == CALLER_IDLE,
    engineState.in(Set(STATE_RUNNING, STATE_RECONFIGURING)),
    engineAggAlive,
    disconnectTap == 0,
    not(disconnectAggAlive),
    engineState' = STATE_RECONFIGURING,
    isDeinitialized' = isDeinitialized,
    sessionGen' = sessionGen,
    activeSource' = activeSource,
    reconfigReason' = REASON_DISCONNECT,
    reconfigAttempt' = 0,
    engineTap' = 0,
    engineAggAlive' = false,
    retainedTap' = retainedTap,
    workerPhase' = workerPhase,
    workerGen' = workerGen,
    workerSource' = workerSource,
    workerAttempt' = workerAttempt,
    workerTap' = workerTap,
    workerAggAlive' = workerAggAlive,
    callerOp' = callerOp,
    lastOutputNonZero' = lastOutputNonZero,
    muteFlagArmed' = muteFlagArmed,
    muteStateMuted' = muteStateMuted,
    fadeRemaining' = fadeRemaining,
    muteSilentFlag' = muteSilentFlag,
    waitExitReason' = waitExitReason,
    nextTapId' = nextTapId,
    aliveTaps' = aliveTaps,
    destroyedTaps' = destroyedTaps,
    tapHandleValid' = tapHandleValid,
    tapReuseFallbackLost' = tapReuseFallbackLost,
    disconnectTap' = engineTap,
    disconnectGen' = sessionGen,
    disconnectAggAlive' = true,
    prematureAggregateDestroy' = prematureAggregateDestroy,
    doubleDestroyedTap' = doubleDestroyedTap,
  }

  // 出力デバイス抜去の後半（teardownAndDetachReusableTap() 完了後に再度ロックを取り、
  // 世代一致かつ activeSession 不在の場合のみ retainedReusableTap へ格納する）
  action finishOutputDisconnect = all {
    disconnectTap != 0,
    val canRetain =
      if (BUGGY_STALE_RETAINED_TAP) disconnectGen == sessionGen
      else (disconnectGen == sessionGen and not(engineAggAlive))
    val retain = canRetain and not(BUGGY_DESTROY_TAP_ON_HANDOFF)
    val stalePrevious =
      if (retain) Set(retainedTap).exclude(Set(0, disconnectTap))
      else Set()
    val tapsToInvalidate =
      if (retain) stalePrevious
      else Set(disconnectTap)
    val toDestroy = destroySetFor(tapHandleValid, tapsToInvalidate)
    all {
      engineState' = engineState,
      isDeinitialized' = isDeinitialized,
      sessionGen' = sessionGen,
      activeSource' = activeSource,
      reconfigReason' = reconfigReason,
      reconfigAttempt' = reconfigAttempt,
      engineTap' = engineTap,
      engineAggAlive' = engineAggAlive,
      retainedTap' = if (retain) disconnectTap else retainedTap,
      workerPhase' = workerPhase,
      workerGen' = workerGen,
      workerSource' = workerSource,
      workerAttempt' = workerAttempt,
      workerTap' = workerTap,
      workerAggAlive' = workerAggAlive,
      callerOp' = callerOp,
      lastOutputNonZero' = lastOutputNonZero,
      muteFlagArmed' = muteFlagArmed,
      muteStateMuted' = muteStateMuted,
      fadeRemaining' = fadeRemaining,
      muteSilentFlag' = muteSilentFlag,
      waitExitReason' = waitExitReason,
      nextTapId' = nextTapId,
      aliveTaps' = aliveTaps.exclude(toDestroy),
      destroyedTaps' = destroyedTaps.union(toDestroy),
      tapHandleValid' = markHandlesInvalid(tapHandleValid, tapsToInvalidate),
      tapReuseFallbackLost' = if (retain) false else tapReuseFallbackLost,
      disconnectTap' = 0,
      disconnectGen' = 0,
      disconnectAggAlive' = false,
      prematureAggregateDestroy' = prematureAggregateDestroy,
      doubleDestroyedTap' =
        (doubleDestroyedTap or wouldDoubleDestroy(toDestroy, aliveTaps, destroyedTaps)),
    },
  }

  // performReconfiguration 開始（稼働中 oldSession あり: beginMutedHandoff で無音化を武装）
  action workerBeginHandoff(nonZeroStream: bool): bool = all {
    workerPhase == WORKER_IDLE,
    engineState == STATE_RECONFIGURING,
    engineAggAlive,
    val staleRetained = Set(retainedTap).exclude(Set(0))
    val toDestroy = destroySetFor(tapHandleValid, staleRetained)
    all {
      engineState' = engineState,
      isDeinitialized' = isDeinitialized,
      sessionGen' = sessionGen,
      activeSource' = activeSource,
      reconfigReason' = reconfigReason,
      reconfigAttempt' = reconfigAttempt,
      engineTap' = 0,
      engineAggAlive' = false,
      retainedTap' = 0,
      workerPhase' = WORKER_HANDOFF_WAITING,
      workerGen' = sessionGen,
      workerSource' = activeSource,
      workerAttempt' = reconfigAttempt,
      workerTap' = engineTap,
      workerAggAlive' = true,
      callerOp' = callerOp,
      lastOutputNonZero' = nonZeroStream,
      muteFlagArmed' = true,
      muteStateMuted' = false,
      fadeRemaining' = FADE_STEPS,
      muteSilentFlag' = false,
      waitExitReason' = EXIT_NONE,
      nextTapId' = nextTapId,
      aliveTaps' = aliveTaps.exclude(toDestroy),
      destroyedTaps' = destroyedTaps.union(toDestroy),
      tapHandleValid' = markHandlesInvalid(tapHandleValid, staleRetained),
      tapReuseFallbackLost' = tapReuseFallbackLost,
      disconnectTap' = disconnectTap,
      disconnectGen' = disconnectGen,
      disconnectAggAlive' = disconnectAggAlive,
      prematureAggregateDestroy' = prematureAggregateDestroy,
      doubleDestroyedTap' =
        (doubleDestroyedTap or wouldDoubleDestroy(toDestroy, aliveTaps, destroyedTaps)),
    },
  }

  action workerBeginHandoffNonZero = workerBeginHandoff(true)
  action workerBeginHandoffSilentStream = workerBeginHandoff(false)

  // performReconfiguration 開始（oldSession なし: 抜去即時破棄後またはリトライ時）
  action workerBeginFromRetainedTap = all {
    workerPhase == WORKER_IDLE,
    engineState == STATE_RECONFIGURING,
    not(engineAggAlive),
    if (BUGGY_NO_LIFECYCLE_SYNC) true else not(disconnectAggAlive),
    engineState' = engineState,
    isDeinitialized' = isDeinitialized,
    sessionGen' = sessionGen,
    activeSource' = activeSource,
    reconfigReason' = reconfigReason,
    reconfigAttempt' = reconfigAttempt,
    engineTap' = engineTap,
    engineAggAlive' = engineAggAlive,
    retainedTap' = 0,
    workerPhase' = WORKER_STARTING_SESSION,
    workerGen' = sessionGen,
    workerSource' = activeSource,
    workerAttempt' = reconfigAttempt,
    workerTap' = retainedTap,
    workerAggAlive' = false,
    callerOp' = callerOp,
    lastOutputNonZero' = lastOutputNonZero,
    muteFlagArmed' = false,
    muteStateMuted' = false,
    fadeRemaining' = 0,
    muteSilentFlag' = false,
    waitExitReason' = EXIT_NONE,
    nextTapId' = nextTapId,
    aliveTaps' = aliveTaps,
    destroyedTaps' = destroyedTaps,
    tapHandleValid' = tapHandleValid,
    tapReuseFallbackLost' = tapReuseFallbackLost,
    disconnectTap' = disconnectTap,
    disconnectGen' = disconnectGen,
    disconnectAggAlive' = disconnectAggAlive,
    prematureAggregateDestroy' = prematureAggregateDestroy,
    doubleDestroyedTap' = doubleDestroyedTap,
  }

  // passthroughIOProc: 無音化武装の観測、フェード進行、先頭/routeWithPipeline 直後の無音化通知
  // AudioDeviceStop が完了するまで IOProc は待機終了後（readyToTeardown）も走り得る。
  action ioProcTick = all {
    workerAggAlive,
    workerPhase.in(Set(WORKER_HANDOFF_WAITING, WORKER_READY_TO_TEARDOWN)),
    muteFlagArmed,
    val mutedAfterArm = true
    val fadeAfterArm =
      if (not(muteStateMuted))
        if (lastOutputNonZero) FADE_STEPS else 0
      else fadeRemaining
    val fadeAfterRoute =
      if (fadeAfterArm == 0) 0
      else fadeAfterArm - 1
    val silentNow = fadeAfterRoute == 0
    all {
      engineState' = engineState,
      isDeinitialized' = isDeinitialized,
      sessionGen' = sessionGen,
      activeSource' = activeSource,
      reconfigReason' = reconfigReason,
      reconfigAttempt' = reconfigAttempt,
      engineTap' = engineTap,
      engineAggAlive' = engineAggAlive,
      retainedTap' = retainedTap,
      workerPhase' = workerPhase,
      workerGen' = workerGen,
      workerSource' = workerSource,
      workerAttempt' = workerAttempt,
      workerTap' = workerTap,
      workerAggAlive' = workerAggAlive,
      callerOp' = callerOp,
      lastOutputNonZero' = lastOutputNonZero,
      muteFlagArmed' = muteFlagArmed,
      muteStateMuted' = mutedAfterArm,
      fadeRemaining' = fadeAfterRoute,
      muteSilentFlag' = (muteSilentFlag or silentNow),
      waitExitReason' = waitExitReason,
      nextTapId' = nextTapId,
      aliveTaps' = aliveTaps,
      destroyedTaps' = destroyedTaps,
      tapHandleValid' = tapHandleValid,
      tapReuseFallbackLost' = tapReuseFallbackLost,
      disconnectTap' = disconnectTap,
      disconnectGen' = disconnectGen,
      disconnectAggAlive' = disconnectAggAlive,
      prematureAggregateDestroy' = prematureAggregateDestroy,
      doubleDestroyedTap' = doubleDestroyedTap,
    },
  }

  // waitUntilMutedHandoffSilent の終了経路（無音化確認 / タイムアウト / キャンセル）
  action workerWaitExitSilent = all {
    workerPhase == WORKER_HANDOFF_WAITING,
    muteSilentFlag,
    engineState' = engineState,
    isDeinitialized' = isDeinitialized,
    sessionGen' = sessionGen,
    activeSource' = activeSource,
    reconfigReason' = reconfigReason,
    reconfigAttempt' = reconfigAttempt,
    engineTap' = engineTap,
    engineAggAlive' = engineAggAlive,
    retainedTap' = retainedTap,
    workerPhase' = WORKER_READY_TO_TEARDOWN,
    workerGen' = workerGen,
    workerSource' = workerSource,
    workerAttempt' = workerAttempt,
    workerTap' = workerTap,
    workerAggAlive' = workerAggAlive,
    callerOp' = callerOp,
    lastOutputNonZero' = lastOutputNonZero,
    muteFlagArmed' = muteFlagArmed,
    muteStateMuted' = muteStateMuted,
    fadeRemaining' = fadeRemaining,
    muteSilentFlag' = muteSilentFlag,
    waitExitReason' = EXIT_SILENT,
    nextTapId' = nextTapId,
    aliveTaps' = aliveTaps,
    destroyedTaps' = destroyedTaps,
    tapHandleValid' = tapHandleValid,
    tapReuseFallbackLost' = tapReuseFallbackLost,
    disconnectTap' = disconnectTap,
    disconnectGen' = disconnectGen,
    disconnectAggAlive' = disconnectAggAlive,
    prematureAggregateDestroy' = prematureAggregateDestroy,
    doubleDestroyedTap' = doubleDestroyedTap,
  }

  action workerWaitExitTimeout = all {
    workerPhase == WORKER_HANDOFF_WAITING,
    not(muteSilentFlag),
    engineState' = engineState,
    isDeinitialized' = isDeinitialized,
    sessionGen' = sessionGen,
    activeSource' = activeSource,
    reconfigReason' = reconfigReason,
    reconfigAttempt' = reconfigAttempt,
    engineTap' = engineTap,
    engineAggAlive' = engineAggAlive,
    retainedTap' = retainedTap,
    workerPhase' = WORKER_READY_TO_TEARDOWN,
    workerGen' = workerGen,
    workerSource' = workerSource,
    workerAttempt' = workerAttempt,
    workerTap' = workerTap,
    workerAggAlive' = workerAggAlive,
    callerOp' = callerOp,
    lastOutputNonZero' = lastOutputNonZero,
    muteFlagArmed' = muteFlagArmed,
    muteStateMuted' = muteStateMuted,
    fadeRemaining' = fadeRemaining,
    muteSilentFlag' = muteSilentFlag,
    waitExitReason' = EXIT_TIMEOUT,
    nextTapId' = nextTapId,
    aliveTaps' = aliveTaps,
    destroyedTaps' = destroyedTaps,
    tapHandleValid' = tapHandleValid,
    tapReuseFallbackLost' = tapReuseFallbackLost,
    disconnectTap' = disconnectTap,
    disconnectGen' = disconnectGen,
    disconnectAggAlive' = disconnectAggAlive,
    prematureAggregateDestroy' = prematureAggregateDestroy,
    doubleDestroyedTap' = doubleDestroyedTap,
  }

  action workerWaitExitCancelled = all {
    workerPhase == WORKER_HANDOFF_WAITING,
    workerGen != sessionGen,
    engineState' = engineState,
    isDeinitialized' = isDeinitialized,
    sessionGen' = sessionGen,
    activeSource' = activeSource,
    reconfigReason' = reconfigReason,
    reconfigAttempt' = reconfigAttempt,
    engineTap' = engineTap,
    engineAggAlive' = engineAggAlive,
    retainedTap' = retainedTap,
    workerPhase' = WORKER_READY_TO_TEARDOWN,
    workerGen' = workerGen,
    workerSource' = workerSource,
    workerAttempt' = workerAttempt,
    workerTap' = workerTap,
    workerAggAlive' = workerAggAlive,
    callerOp' = callerOp,
    lastOutputNonZero' = lastOutputNonZero,
    muteFlagArmed' = muteFlagArmed,
    muteStateMuted' = muteStateMuted,
    fadeRemaining' = fadeRemaining,
    muteSilentFlag' = muteSilentFlag,
    waitExitReason' = EXIT_CANCELLED,
    nextTapId' = nextTapId,
    aliveTaps' = aliveTaps,
    destroyedTaps' = destroyedTaps,
    tapHandleValid' = tapHandleValid,
    tapReuseFallbackLost' = tapReuseFallbackLost,
    disconnectTap' = disconnectTap,
    disconnectGen' = disconnectGen,
    disconnectAggAlive' = disconnectAggAlive,
    prematureAggregateDestroy' = prematureAggregateDestroy,
    doubleDestroyedTap' = doubleDestroyedTap,
  }

  // teardownAndDetachReusableTap() + 世代チェック（キャンセル時は即座に tapToReuse?.invalidate()）
  action workerTeardownAndDetach = all {
    if (BUGGY_DESTROY_BEFORE_SILENT)
      workerPhase.in(Set(WORKER_READY_TO_TEARDOWN, WORKER_HANDOFF_WAITING))
    else
      workerPhase == WORKER_READY_TO_TEARDOWN,
    val premature = not(muteSilentFlag) and waitExitReason == EXIT_NONE
    val cancelled = workerGen != sessionGen
    val shouldDestroyTap = cancelled or BUGGY_DESTROY_TAP_ON_HANDOFF
    val targetTaps = if (shouldDestroyTap) Set(workerTap).exclude(Set(0)) else Set()
    val toDestroy = destroySetFor(tapHandleValid, targetTaps)
    all {
      engineState' = engineState,
      isDeinitialized' = isDeinitialized,
      sessionGen' = sessionGen,
      activeSource' = activeSource,
      reconfigReason' = reconfigReason,
      reconfigAttempt' = reconfigAttempt,
      engineTap' = engineTap,
      engineAggAlive' = engineAggAlive,
      retainedTap' = retainedTap,
      workerPhase' = if (cancelled) WORKER_IDLE else WORKER_STARTING_SESSION,
      workerGen' = workerGen,
      workerSource' = workerSource,
      workerAttempt' = workerAttempt,
      workerTap' = if (shouldDestroyTap) 0 else workerTap,
      workerAggAlive' = false,
      callerOp' = callerOp,
      lastOutputNonZero' = lastOutputNonZero,
      muteFlagArmed' = false,
      muteStateMuted' = false,
      fadeRemaining' = 0,
      muteSilentFlag' = false,
      waitExitReason' = EXIT_NONE,
      nextTapId' = nextTapId,
      aliveTaps' = aliveTaps.exclude(toDestroy),
      destroyedTaps' = destroyedTaps.union(toDestroy),
      tapHandleValid' = markHandlesInvalid(tapHandleValid, targetTaps),
      tapReuseFallbackLost' = tapReuseFallbackLost,
      disconnectTap' = disconnectTap,
      disconnectGen' = disconnectGen,
      disconnectAggAlive' = disconnectAggAlive,
      prematureAggregateDestroy' = (prematureAggregateDestroy or premature),
      doubleDestroyedTap' =
        (doubleDestroyedTap or wouldDoubleDestroy(toDestroy, aliveTaps, destroyedTaps)),
    },
  }

  // backend.startSession(..., reusingTap:) 成功（既存 Tap 再利用）
  action workerStartReuseSuccess = all {
    workerPhase == WORKER_STARTING_SESSION,
    tapIsValid(tapHandleValid, workerTap),
    val currentGenMatch = workerGen == sessionGen
    // 成功時に並行抜去で残った retainedTap があれば、activeSession と同時に生存させず破棄する。
    val staleRetained =
      if (currentGenMatch and not(BUGGY_STALE_RETAINED_TAP)) Set(retainedTap).exclude(Set(0, workerTap))
      else Set()
    val targetInvalid =
      if (currentGenMatch) staleRetained
      else Set(workerTap)
    val toDestroy = destroySetFor(tapHandleValid, targetInvalid)
    all {
      engineState' = if (currentGenMatch) STATE_RUNNING else engineState,
      isDeinitialized' = isDeinitialized,
      sessionGen' = sessionGen,
      activeSource' = activeSource,
      reconfigReason' = if (currentGenMatch) REASON_NONE else reconfigReason,
      reconfigAttempt' = if (currentGenMatch) 0 else reconfigAttempt,
      engineTap' = if (currentGenMatch) workerTap else engineTap,
      engineAggAlive' = if (currentGenMatch) true else engineAggAlive,
      retainedTap' = if (currentGenMatch and not(BUGGY_STALE_RETAINED_TAP)) 0 else retainedTap,
      workerPhase' = WORKER_IDLE,
      workerGen' = workerGen,
      workerSource' = workerSource,
      workerAttempt' = workerAttempt,
      workerTap' = 0,
      workerAggAlive' = false,
      callerOp' = callerOp,
      lastOutputNonZero' = lastOutputNonZero,
      muteFlagArmed' = muteFlagArmed,
      muteStateMuted' = muteStateMuted,
      fadeRemaining' = fadeRemaining,
      muteSilentFlag' = muteSilentFlag,
      waitExitReason' = waitExitReason,
      nextTapId' = nextTapId,
      aliveTaps' = aliveTaps.exclude(toDestroy),
      destroyedTaps' = destroyedTaps.union(toDestroy),
      tapHandleValid' = markHandlesInvalid(tapHandleValid, targetInvalid),
      tapReuseFallbackLost' = false,
      disconnectTap' = disconnectTap,
      disconnectGen' = disconnectGen,
      disconnectAggAlive' = disconnectAggAlive,
      prematureAggregateDestroy' = prematureAggregateDestroy,
      doubleDestroyedTap' =
        (doubleDestroyedTap or wouldDoubleDestroy(toDestroy, aliveTaps, destroyedTaps)),
    },
  }

  // prepareTapAndAggregate フォールバック成功（既存 Tap 再アタッチ失敗 → 破棄 → 新規 Tap 作成成功）
  action workerStartFallbackFreshSuccess = all {
    workerPhase == WORKER_STARTING_SESSION,
    nextTapId <= MAX_TAPS,
    val oldTapSet = Set(workerTap).exclude(Set(0))
    val destroyOld = destroySetFor(tapHandleValid, oldTapSet)
    val clearedOld = markHandlesInvalid(tapHandleValid, oldTapSet)
    val newTap = nextTapId
    val currentGenMatch = workerGen == sessionGen
    val staleRetained =
      if (currentGenMatch and not(BUGGY_STALE_RETAINED_TAP)) Set(retainedTap).exclude(Set(0, workerTap))
      else Set()
    val destroyStale = destroySetFor(clearedOld, staleRetained)
    val aliveAfterOld = aliveTaps.exclude(destroyOld).exclude(destroyStale)
    all {
      engineState' = if (currentGenMatch) STATE_RUNNING else engineState,
      isDeinitialized' = isDeinitialized,
      sessionGen' = sessionGen,
      activeSource' = activeSource,
      reconfigReason' = if (currentGenMatch) REASON_NONE else reconfigReason,
      reconfigAttempt' = if (currentGenMatch) 0 else reconfigAttempt,
      engineTap' = if (currentGenMatch) newTap else engineTap,
      engineAggAlive' = if (currentGenMatch) true else engineAggAlive,
      retainedTap' = if (currentGenMatch and not(BUGGY_STALE_RETAINED_TAP)) 0 else retainedTap,
      workerPhase' = WORKER_IDLE,
      workerGen' = workerGen,
      workerSource' = workerSource,
      workerAttempt' = workerAttempt,
      workerTap' = 0,
      workerAggAlive' = false,
      callerOp' = callerOp,
      lastOutputNonZero' = lastOutputNonZero,
      muteFlagArmed' = muteFlagArmed,
      muteStateMuted' = muteStateMuted,
      fadeRemaining' = fadeRemaining,
      muteSilentFlag' = muteSilentFlag,
      waitExitReason' = waitExitReason,
      nextTapId' = nextTapId + 1,
      aliveTaps' = if (currentGenMatch) aliveAfterOld.union(Set(newTap)) else aliveAfterOld,
      destroyedTaps' =
        if (currentGenMatch) destroyedTaps.union(destroyOld).union(destroyStale)
        else destroyedTaps.union(destroyOld).union(Set(newTap)),
      tapHandleValid' = markHandlesInvalid(clearedOld, staleRetained).put(newTap, currentGenMatch),
      tapReuseFallbackLost' = if (currentGenMatch) false else tapReuseFallbackLost,
      disconnectTap' = disconnectTap,
      disconnectGen' = disconnectGen,
      disconnectAggAlive' = disconnectAggAlive,
      prematureAggregateDestroy' = prematureAggregateDestroy,
      doubleDestroyedTap' =
        (doubleDestroyedTap or wouldDoubleDestroy(destroyOld.union(destroyStale), aliveTaps, destroyedTaps)),
    },
  }

  // フォールバックの新規 Tap 作成もリトライ可能エラーで失敗: 旧 Tap は破棄済みで、次リトライまで Tap が存在しない。
  action workerStartFallbackFreshRetryableFailure = all {
    workerPhase == WORKER_STARTING_SESSION,
    workerAttempt < MAX_RETRIES,
    workerTap != 0,
    val currentGenMatch = workerGen == sessionGen
    val staleRetained =
      if (currentGenMatch) Set(retainedTap).exclude(Set(0, workerTap))
      else Set()
    val tapsToInvalidate = Set(workerTap).union(staleRetained)
    val toDestroy = destroySetFor(tapHandleValid, tapsToInvalidate)
    all {
      engineState' = engineState,
      isDeinitialized' = isDeinitialized,
      sessionGen' = sessionGen,
      activeSource' = activeSource,
      reconfigReason' = reconfigReason,
      reconfigAttempt' = if (currentGenMatch) workerAttempt + 1 else reconfigAttempt,
      engineTap' = engineTap,
      engineAggAlive' = engineAggAlive,
      retainedTap' = if (currentGenMatch) 0 else retainedTap,
      workerPhase' = WORKER_IDLE,
      workerGen' = workerGen,
      workerSource' = workerSource,
      workerAttempt' = workerAttempt,
      workerTap' = 0,
      workerAggAlive' = false,
      callerOp' = callerOp,
      lastOutputNonZero' = lastOutputNonZero,
      muteFlagArmed' = muteFlagArmed,
      muteStateMuted' = muteStateMuted,
      fadeRemaining' = fadeRemaining,
      muteSilentFlag' = muteSilentFlag,
      waitExitReason' = waitExitReason,
      nextTapId' = nextTapId,
      aliveTaps' = aliveTaps.exclude(toDestroy),
      destroyedTaps' = destroyedTaps.union(toDestroy),
      tapHandleValid' = markHandlesInvalid(tapHandleValid, tapsToInvalidate),
      tapReuseFallbackLost' = (currentGenMatch or tapReuseFallbackLost),
      disconnectTap' = disconnectTap,
      disconnectGen' = disconnectGen,
      disconnectAggAlive' = disconnectAggAlive,
      prematureAggregateDestroy' = prematureAggregateDestroy,
      doubleDestroyedTap' =
        (doubleDestroyedTap or wouldDoubleDestroy(toDestroy, aliveTaps, destroyedTaps)),
    },
  }

  // リトライ可能エラー（attempt < MAX_RETRIES）: rollback は再利用 Tap を保持し retainedTap へ戻す
  action workerStartRetryableFailure = all {
    workerPhase == WORKER_STARTING_SESSION,
    workerAttempt < MAX_RETRIES,
    val currentGenMatch = workerGen == sessionGen
    // tapToReuse == nil（workerTap == 0）の場合、並行抜去が保持した retainedTap を破棄・上書きしない。
    val tapsToInvalidate =
      if (currentGenMatch)
        if (workerTap != 0 and retainedTap != 0 and retainedTap != workerTap) Set(retainedTap) else Set()
      else Set(workerTap).exclude(Set(0))
    val toDestroy = destroySetFor(tapHandleValid, tapsToInvalidate)
    all {
      engineState' = engineState,
      isDeinitialized' = isDeinitialized,
      sessionGen' = sessionGen,
      activeSource' = activeSource,
      reconfigReason' = reconfigReason,
      reconfigAttempt' = if (currentGenMatch) workerAttempt + 1 else reconfigAttempt,
      engineTap' = engineTap,
      engineAggAlive' = engineAggAlive,
      retainedTap' = if (currentGenMatch and workerTap != 0) workerTap else retainedTap,
      workerPhase' = WORKER_IDLE,
      workerGen' = workerGen,
      workerSource' = workerSource,
      workerAttempt' = workerAttempt,
      workerTap' = 0,
      workerAggAlive' = false,
      callerOp' = callerOp,
      lastOutputNonZero' = lastOutputNonZero,
      muteFlagArmed' = muteFlagArmed,
      muteStateMuted' = muteStateMuted,
      fadeRemaining' = fadeRemaining,
      muteSilentFlag' = muteSilentFlag,
      waitExitReason' = waitExitReason,
      nextTapId' = nextTapId,
      aliveTaps' = aliveTaps.exclude(toDestroy),
      destroyedTaps' = destroyedTaps.union(toDestroy),
      tapHandleValid' = markHandlesInvalid(tapHandleValid, tapsToInvalidate),
      tapReuseFallbackLost' = tapReuseFallbackLost,
      disconnectTap' = disconnectTap,
      disconnectGen' = disconnectGen,
      disconnectAggAlive' = disconnectAggAlive,
      prematureAggregateDestroy' = prematureAggregateDestroy,
      doubleDestroyedTap' =
        (doubleDestroyedTap or wouldDoubleDestroy(toDestroy, aliveTaps, destroyedTaps)),
    },
  }

  // prepareTapAndAggregate で既存 Tap を破棄後にフォールバックも失敗し、catch で再度 invalidate() される経路
  action workerStartFallbackFreshFailure = all {
    workerPhase == WORKER_STARTING_SESSION,
    workerTap != 0,
    val firstDestroy = destroySetFor(tapHandleValid, Set(workerTap))
    val validAfterFirst = markHandlesInvalid(tapHandleValid, Set(workerTap))
    val aliveAfterFirst = aliveTaps.exclude(firstDestroy)
    val destroyedAfterFirst = destroyedTaps.union(firstDestroy)
    val doubleOnFirst = wouldDoubleDestroy(firstDestroy, aliveTaps, destroyedTaps)

    // ProcessTapAudioEngine の catch 節で tapToReuse?.invalidate() が 2 回目として呼ばれる
    val secondDestroy = destroySetFor(validAfterFirst, Set(workerTap))
    val doubleOnSecond = wouldDoubleDestroy(secondDestroy, aliveAfterFirst, destroyedAfterFirst)

    val currentGenMatch = workerGen == sessionGen
    val engineDetached =
      if (currentGenMatch) Set(engineTap, retainedTap).exclude(Set(0))
      else Set()
    val destroyEngine = destroySetFor(validAfterFirst, engineDetached)
    val doubleOnEngine = wouldDoubleDestroy(destroyEngine, aliveAfterFirst, destroyedAfterFirst)
    val allCleared = markHandlesInvalid(validAfterFirst, engineDetached)
    all {
      engineState' = if (currentGenMatch) STATE_STOPPED else engineState,
      isDeinitialized' = isDeinitialized,
      sessionGen' = if (currentGenMatch) sessionGen + 1 else sessionGen,
      activeSource' = if (currentGenMatch) 0 else activeSource,
      reconfigReason' = if (currentGenMatch) REASON_NONE else reconfigReason,
      reconfigAttempt' = if (currentGenMatch) 0 else reconfigAttempt,
      engineTap' = if (currentGenMatch) 0 else engineTap,
      engineAggAlive' = if (currentGenMatch) false else engineAggAlive,
      retainedTap' = if (currentGenMatch) 0 else retainedTap,
      workerPhase' = WORKER_IDLE,
      workerGen' = workerGen,
      workerSource' = workerSource,
      workerAttempt' = workerAttempt,
      workerTap' = 0,
      workerAggAlive' = false,
      callerOp' = callerOp,
      lastOutputNonZero' = lastOutputNonZero,
      muteFlagArmed' = muteFlagArmed,
      muteStateMuted' = muteStateMuted,
      fadeRemaining' = fadeRemaining,
      muteSilentFlag' = muteSilentFlag,
      waitExitReason' = waitExitReason,
      nextTapId' = nextTapId,
      aliveTaps' = aliveAfterFirst.exclude(secondDestroy).exclude(destroyEngine),
      destroyedTaps' = destroyedAfterFirst.union(secondDestroy).union(destroyEngine),
      tapHandleValid' = allCleared,
      tapReuseFallbackLost' = if (currentGenMatch) false else tapReuseFallbackLost,
      disconnectTap' = disconnectTap,
      disconnectGen' = disconnectGen,
      disconnectAggAlive' = disconnectAggAlive,
      prematureAggregateDestroy' = prematureAggregateDestroy,
      doubleDestroyedTap' = (doubleDestroyedTap or doubleOnFirst or doubleOnSecond or doubleOnEngine),
    },
  }

  // 非リトライ失敗またはリトライ上限到達: tapToReuse?.invalidate() 後にエンジン停止
  action workerStartFinalFailure = all {
    workerPhase == WORKER_STARTING_SESSION,
    val currentGenMatch = workerGen == sessionGen
    val engineDetached =
      if (currentGenMatch) Set(engineTap, retainedTap).exclude(Set(0))
      else Set()
    val workerTapSet =
      if (BUGGY_LEAK_TAP_ON_RETRY_EXHAUST) Set()
      else Set(workerTap).exclude(Set(0))
    val tapsToInvalidate = engineDetached.union(workerTapSet)
    val toDestroy = destroySetFor(tapHandleValid, tapsToInvalidate)
    all {
      engineState' = if (currentGenMatch) STATE_STOPPED else engineState,
      isDeinitialized' = isDeinitialized,
      sessionGen' = if (currentGenMatch) sessionGen + 1 else sessionGen,
      activeSource' = if (currentGenMatch) 0 else activeSource,
      reconfigReason' = if (currentGenMatch) REASON_NONE else reconfigReason,
      reconfigAttempt' = if (currentGenMatch) 0 else reconfigAttempt,
      engineTap' = if (currentGenMatch) 0 else engineTap,
      engineAggAlive' = if (currentGenMatch) false else engineAggAlive,
      retainedTap' = if (currentGenMatch) 0 else retainedTap,
      workerPhase' = WORKER_IDLE,
      workerGen' = workerGen,
      workerSource' = workerSource,
      workerAttempt' = workerAttempt,
      workerTap' = 0,
      workerAggAlive' = false,
      callerOp' = callerOp,
      lastOutputNonZero' = lastOutputNonZero,
      muteFlagArmed' = muteFlagArmed,
      muteStateMuted' = muteStateMuted,
      fadeRemaining' = fadeRemaining,
      muteSilentFlag' = muteSilentFlag,
      waitExitReason' = waitExitReason,
      nextTapId' = nextTapId,
      aliveTaps' = aliveTaps.exclude(toDestroy),
      destroyedTaps' = destroyedTaps.union(toDestroy),
      tapHandleValid' = markHandlesInvalid(tapHandleValid, tapsToInvalidate),
      tapReuseFallbackLost' = if (currentGenMatch) false else tapReuseFallbackLost,
      disconnectTap' = disconnectTap,
      disconnectGen' = disconnectGen,
      disconnectAggAlive' = disconnectAggAlive,
      prematureAggregateDestroy' = prematureAggregateDestroy,
      doubleDestroyedTap' =
        (doubleDestroyedTap or wouldDoubleDestroy(toDestroy, aliveTaps, destroyedTaps)),
    },
  }

  action step = all {
    MAX_SESSION_GEN <= 0 or sessionGen < MAX_SESSION_GEN,
    any {
      startSourceA,
      startSourceB,
      startSessionFailure,
      stopEngine,
      beginStartSourceA,
      beginStartSourceB,
      beginStopEngine,
      finishStopEngine,
      finishStartSessionSuccess,
      finishStartSessionFailure,
      deinitEngine,
      scheduleOutputSwitch,
      beginOutputDisconnect,
      finishOutputDisconnect,
      workerBeginHandoffNonZero,
      workerBeginHandoffSilentStream,
      workerBeginFromRetainedTap,
      ioProcTick,
      workerWaitExitSilent,
      workerWaitExitTimeout,
      workerWaitExitCancelled,
      workerTeardownAndDetach,
      workerStartReuseSuccess,
      workerStartFallbackFreshSuccess,
      workerStartRetryableFailure,
      workerStartFallbackFreshFailure,
      workerStartFallbackFreshRetryableFailure,
      workerStartFinalFailure,
    },
  }

  // 1. 再構成ハンドオフ中の対象アプリ原音漏れ防止（稼働中・再構成中は常にミュート済み Process Tap が生存）。
  //    例外: 再アタッチ・新規 Tap 作成の双方が失敗して次リトライを待つ期間（tapReuseFallbackLost）
  val NoRawAudioLeakDuringHandoff = and {
    engineState == STATE_RUNNING implies
      (engineTap != 0 and engineTap.in(aliveTaps) and engineAggAlive),
    (engineState == STATE_RECONFIGURING and not(tapReuseFallbackLost)) implies aliveTaps != Set(),
  }

  // 2. 無音化確認・タイムアウト・キャンセル前の Aggregate Device 破棄禁止
  val NoPrematureAggregateDestroy = not(prematureAggregateDestroy)

  // 3. ReusableProcessTap（CoreAudioProcessTap）の二重破棄なし
  val NoDoubleDestroyTap = and {
    not(doubleDestroyedTap),
    aliveTaps.intersect(destroyedTaps) == Set(),
  }

  // 4. 停止・リトライ終了・deinit 時のタップリークなし（＝対象アプリのミュート取り残しなし）
  val NoTapLeakWhenStopped = and {
    (engineState == STATE_STOPPED and workerPhase == WORKER_IDLE and disconnectTap == 0) implies and {
      aliveTaps == Set(),
      not(engineAggAlive),
      not(workerAggAlive),
      engineTap == 0,
      retainedTap == 0,
      workerTap == 0,
    },
    isDeinitialized implies and {
      engineState == STATE_STOPPED,
      workerPhase == WORKER_IDLE,
      disconnectTap == 0,
      aliveTaps == Set(),
      not(engineAggAlive),
      not(workerAggAlive),
    },
  }

  // 5. 無音化ハンドオフフラグと待機終了理由の整合性
  val HandoffMuteConsistency = and {
    muteSilentFlag implies (muteFlagArmed and muteStateMuted and fadeRemaining == 0),
    (workerPhase == WORKER_READY_TO_TEARDOWN and not(BUGGY_DESTROY_BEFORE_SILENT)) implies
      waitExitReason.in(Set(EXIT_SILENT, EXIT_TIMEOUT, EXIT_CANCELLED)),
    (waitExitReason == EXIT_SILENT) implies muteSilentFlag,
    (waitExitReason == EXIT_CANCELLED) implies (workerGen != sessionGen),
    not(workerAggAlive) implies (not(muteFlagArmed) and not(muteSilentFlag)),
  }

  // 6. タップ所有権の排他性・孤立タップ不在
  val TapOwnershipConsistency = and {
    (engineTap != 0 and retainedTap != 0) implies engineTap != retainedTap,
    (engineTap != 0 and workerTap != 0) implies engineTap != workerTap,
    (retainedTap != 0 and workerTap != 0) implies retainedTap != workerTap,
    (disconnectTap != 0 and engineTap != 0) implies disconnectTap != engineTap,
    (disconnectTap != 0 and retainedTap != 0) implies disconnectTap != retainedTap,
    (disconnectTap != 0 and workerTap != 0) implies disconnectTap != workerTap,
    aliveTaps.subseteq(Set(engineTap, retainedTap, workerTap, disconnectTap).exclude(Set(0))),
    engineState == STATE_RUNNING implies retainedTap == 0,
    not(engineAggAlive and retainedTap != 0),
    tapReuseFallbackLost implies (engineState == STATE_RECONFIGURING and aliveTaps.exclude(Set(disconnectTap)) == Set()),
  }

  // 7. 単一アクティブセッション（SPSC SpatialSpectrumBuffer 前提）
  val SingleActiveProducer = and {
    not(engineAggAlive and workerAggAlive),
    not(engineAggAlive and disconnectAggAlive),
    not(workerAggAlive and disconnectAggAlive),
    engineAggAlive implies (workerPhase == WORKER_IDLE and not(disconnectAggAlive)),
    (engineState == STATE_STOPPED and callerOp == CALLER_IDLE) implies
      (workerPhase == WORKER_IDLE and not(workerAggAlive) and not(disconnectAggAlive)),
  }
}

module LiveHandoffMute {
  import LiveHandoffMuteBase(
    MAX_TAPS = 8,
    MAX_RETRIES = 2,
    FADE_STEPS = 2,
    MAX_SESSION_GEN = 0,
    BUGGY_DESTROY_BEFORE_SILENT = false,
    BUGGY_LEAK_TAP_ON_RETRY_EXHAUST = false,
    BUGGY_DESTROY_TAP_ON_HANDOFF = false,
    BUGGY_STALE_RETAINED_TAP = false,
    BUGGY_DOUBLE_DESTROY_TAP = false,
    BUGGY_NO_LIFECYCLE_SYNC = false
  ).*

  // 通常の出力デバイス切替: 4 ms フェード完了を routeWithPipeline 直後に通知し、同一 Tap を再利用する。
  run normalOutputSwitchMutedHandoffTest =
    init
      .then(startSourceA)
      .expect(and {
        engineState == STATE_RUNNING,
        engineTap == 1,
        aliveTaps == Set(1),
        NoRawAudioLeakDuringHandoff,
      })
      .then(scheduleOutputSwitch)
      .then(workerBeginHandoffNonZero)
      .expect(and {
        workerPhase == WORKER_HANDOFF_WAITING,
        muteFlagArmed,
        not(muteSilentFlag),
        workerTap == 1,
        aliveTaps == Set(1),
      })
      .then(ioProcTick)
      .expect(and {
        muteStateMuted,
        fadeRemaining == 1,
        not(muteSilentFlag),
      })
      .then(ioProcTick)
      .expect(and {
        fadeRemaining == 0,
        muteSilentFlag,
        HandoffMuteConsistency,
      })
      .then(workerWaitExitSilent)
      .then(workerTeardownAndDetach)
      .expect(and {
        workerPhase == WORKER_STARTING_SESSION,
        not(workerAggAlive),
        workerTap == 1,
        aliveTaps == Set(1),
        NoRawAudioLeakDuringHandoff,
        NoPrematureAggregateDestroy,
      })
      .then(workerStartReuseSuccess)
      .expect(and {
        engineState == STATE_RUNNING,
        engineTap == 1,
        engineAggAlive,
        aliveTaps == Set(1),
        destroyedTaps == Set(),
        NoRawAudioLeakDuringHandoff,
        NoDoubleDestroyTap,
      })

  // 無音ストリーム中の出力切替: 1 コールバック目の先頭チェックで即座に muteSilentFlag が立つ。
  run silentStreamImmediateHandoffTest =
    init
      .then(startSourceA)
      .then(scheduleOutputSwitch)
      .then(workerBeginHandoffSilentStream)
      .then(ioProcTick)
      .expect(and {
        muteStateMuted,
        fadeRemaining == 0,
        muteSilentFlag,
        HandoffMuteConsistency,
      })
      .then(workerWaitExitSilent)
      .then(workerTeardownAndDetach)
      .then(workerStartReuseSuccess)
      .expect(and {
        engineState == STATE_RUNNING,
        engineTap == 1,
        aliveTaps == Set(1),
        NoPrematureAggregateDestroy,
      })

  // タイムアウト後のハンドオフ継続、およびハンドオフ待機中の stop() キャンセルによるリークなし停止。
  run timeoutAndCancelHandoffTest =
    init
      .then(startSourceA)
      .then(scheduleOutputSwitch)
      .then(workerBeginHandoffNonZero)
      .then(workerWaitExitTimeout)
      .then(workerTeardownAndDetach)
      .then(workerStartReuseSuccess)
      .expect(and {
        engineState == STATE_RUNNING,
        engineTap == 1,
        NoPrematureAggregateDestroy,
      })
      .then(scheduleOutputSwitch)
      .then(workerBeginHandoffNonZero)
      .then(beginStopEngine)
      .expect(and {
        engineState == STATE_STOPPED,
        callerOp == CALLER_STOPPING,
        workerGen != sessionGen,
        SingleActiveProducer,
      })
      .then(workerWaitExitCancelled)
      .then(workerTeardownAndDetach)
      .expect(and {
        workerPhase == WORKER_IDLE,
        not(workerAggAlive),
        SingleActiveProducer,
      })
      .then(finishStopEngine)
      .expect(and {
        engineState == STATE_STOPPED,
        callerOp == CALLER_IDLE,
        workerPhase == WORKER_IDLE,
        aliveTaps == Set(),
        destroyedTaps == Set(1),
        NoTapLeakWhenStopped,
        NoDoubleDestroyTap,
        SingleActiveProducer,
      })

  // 出力デバイス抜去: Aggregate Device を即時破棄しつつ Tap を保持し、リトライ成功で同一 Tap を再利用。
  run disconnectImmediateTeardownAndRetrySuccessTest =
    init
      .then(startSourceA)
      .then(beginOutputDisconnect)
      .then(finishOutputDisconnect)
      .expect(and {
        engineState == STATE_RECONFIGURING,
        not(engineAggAlive),
        retainedTap == 1,
        aliveTaps == Set(1),
        NoRawAudioLeakDuringHandoff,
      })
      .then(workerBeginFromRetainedTap)
      .then(workerStartRetryableFailure)
      .expect(and {
        engineState == STATE_RECONFIGURING,
        reconfigAttempt == 1,
        retainedTap == 1,
        aliveTaps == Set(1),
        NoRawAudioLeakDuringHandoff,
      })
      .then(workerBeginFromRetainedTap)
      .then(workerStartRetryableFailure)
      .expect(and {
        reconfigAttempt == 2,
        retainedTap == 1,
        aliveTaps == Set(1),
      })
      .then(workerBeginFromRetainedTap)
      .then(workerStartReuseSuccess)
      .expect(and {
        engineState == STATE_RUNNING,
        engineTap == 1,
        engineAggAlive,
        aliveTaps == Set(1),
        destroyedTaps == Set(),
        NoRawAudioLeakDuringHandoff,
      })

  // リトライ上限到達・最終失敗時: Tap を破棄してミュートを解除しリークを残さない。
  run retryExhaustionReleasesTapTest =
    init
      .then(startSourceA)
      .then(beginOutputDisconnect)
      .then(finishOutputDisconnect)
      .then(workerBeginFromRetainedTap)
      .then(workerStartRetryableFailure)
      .then(workerBeginFromRetainedTap)
      .then(workerStartFinalFailure)
      .expect(and {
        engineState == STATE_STOPPED,
        workerPhase == WORKER_IDLE,
        aliveTaps == Set(),
        destroyedTaps == Set(1),
        NoTapLeakWhenStopped,
        NoDoubleDestroyTap,
      })

  // ハンドオフ待機中のソース切替と deinit 解放: 旧セッション破棄完了後にのみ新セッションが起動し、deinit で完全解放。
  run sourceSwitchDuringHandoffAndDeinitTest =
    init
      .then(startSourceA)
      .then(scheduleOutputSwitch)
      .then(workerBeginHandoffNonZero)
      .then(beginStartSourceB)
      .expect(and {
        engineState == STATE_STOPPED,
        callerOp == CALLER_STARTING_B,
        not(engineAggAlive),
        workerTap == 1,
        aliveTaps == Set(1),
        TapOwnershipConsistency,
        SingleActiveProducer,
      })
      .then(workerWaitExitCancelled)
      .then(workerTeardownAndDetach)
      .expect(and {
        workerPhase == WORKER_IDLE,
        not(workerAggAlive),
        aliveTaps == Set(),
        destroyedTaps == Set(1),
        SingleActiveProducer,
      })
      .then(finishStartSessionSuccess)
      .expect(and {
        callerOp == CALLER_IDLE,
        engineState == STATE_RUNNING,
        activeSource == 2,
        engineTap == 2,
        aliveTaps == Set(2),
        destroyedTaps == Set(1),
        NoRawAudioLeakDuringHandoff,
        NoDoubleDestroyTap,
        SingleActiveProducer,
      })
      .then(deinitEngine)
      .expect(and {
        isDeinitialized,
        engineState == STATE_STOPPED,
        aliveTaps == Set(),
        destroyedTaps == Set(1, 2),
        NoTapLeakWhenStopped,
        NoDoubleDestroyTap,
        SingleActiveProducer,
      })

  // 再利用フォールバック失敗時の 2 回目 invalidate() が冪等であり二重破棄を起こさない。
  run fallbackFreshTapFailureIdempotentInvalidateTest =
    init
      .then(startSourceA)
      .then(scheduleOutputSwitch)
      .then(workerBeginHandoffSilentStream)
      .then(ioProcTick)
      .then(workerWaitExitSilent)
      .then(workerTeardownAndDetach)
      .then(workerStartFallbackFreshSuccess)
      .expect(and {
        engineState == STATE_RUNNING,
        engineTap == 2,
        aliveTaps == Set(2),
        destroyedTaps == Set(1),
        NoDoubleDestroyTap,
      })
      .then(beginOutputDisconnect)
      .then(finishOutputDisconnect)
      .then(workerBeginFromRetainedTap)
      .then(workerStartFallbackFreshFailure)
      .expect(and {
        engineState == STATE_STOPPED,
        workerPhase == WORKER_IDLE,
        aliveTaps == Set(),
        destroyedTaps == Set(1, 2),
        NoTapLeakWhenStopped,
        NoDoubleDestroyTap,
      })

  // 再アタッチ失敗後に新規 Tap 作成もリトライ可能エラーで失敗: 次リトライで新規 Tap により復旧し、復旧前の stop() でもリークしない。
  run fallbackFreshRetryableFailureRecoveryTest =
    init
      .then(startSourceA)
      .then(beginOutputDisconnect)
      .then(finishOutputDisconnect)
      .then(workerBeginFromRetainedTap)
      .then(workerStartFallbackFreshRetryableFailure)
      .expect(and {
        engineState == STATE_RECONFIGURING,
        reconfigAttempt == 1,
        retainedTap == 0,
        aliveTaps == Set(),
        destroyedTaps == Set(1),
        tapReuseFallbackLost,
        NoRawAudioLeakDuringHandoff,
        NoDoubleDestroyTap,
        TapOwnershipConsistency,
      })
      .then(workerBeginFromRetainedTap)
      .then(workerStartFallbackFreshSuccess)
      .expect(and {
        engineState == STATE_RUNNING,
        engineTap == 2,
        aliveTaps == Set(2),
        destroyedTaps == Set(1),
        not(tapReuseFallbackLost),
        NoRawAudioLeakDuringHandoff,
        NoDoubleDestroyTap,
      })

  run fallbackLostThenStopReleasesWithoutLeakTest =
    init
      .then(startSourceA)
      .then(beginOutputDisconnect)
      .then(finishOutputDisconnect)
      .then(workerBeginFromRetainedTap)
      .then(workerStartFallbackFreshRetryableFailure)
      .then(stopEngine)
      .expect(and {
        engineState == STATE_STOPPED,
        aliveTaps == Set(),
        destroyedTaps == Set(1),
        not(tapReuseFallbackLost),
        NoTapLeakWhenStopped,
        NoDoubleDestroyTap,
      })

  // 待機終了後・AudioDeviceStop 完了前に IOProc が走っても無音化フラグ整合性は保たれる。
  run ioProcTickAfterWaitExitTest =
    init
      .then(startSourceA)
      .then(scheduleOutputSwitch)
      .then(workerBeginHandoffNonZero)
      .then(workerWaitExitTimeout)
      .then(ioProcTick)
      .expect(and {
        workerPhase == WORKER_READY_TO_TEARDOWN,
        muteStateMuted,
        fadeRemaining == 1,
        not(muteSilentFlag),
        HandoffMuteConsistency,
      })
      .then(workerTeardownAndDetach)
      .then(workerStartReuseSuccess)
      .expect(and {
        engineState == STATE_RUNNING,
        aliveTaps == Set(1),
        NoPrematureAggregateDestroy,
        NoRawAudioLeakDuringHandoff,
      })

  // 再構成ワーカーの startSession 実行中の stop(): キャンセルされた新セッションの破棄完了後に stop() が完了する。
  run stopDuringWorkerStartingSessionWaitsForTeardownTest =
    init
      .then(startSourceA)
      .then(scheduleOutputSwitch)
      .then(workerBeginHandoffSilentStream)
      .then(ioProcTick)
      .then(workerWaitExitSilent)
      .then(workerTeardownAndDetach)
      .expect(and {
        workerPhase == WORKER_STARTING_SESSION,
        workerTap == 1,
        aliveTaps == Set(1),
        SingleActiveProducer,
      })
      .then(beginStopEngine)
      .expect(and {
        engineState == STATE_STOPPED,
        callerOp == CALLER_STOPPING,
        workerGen != sessionGen,
        SingleActiveProducer,
      })
      .then(workerStartReuseSuccess)
      .expect(and {
        workerPhase == WORKER_IDLE,
        engineState == STATE_STOPPED,
        aliveTaps == Set(),
        destroyedTaps == Set(1),
        SingleActiveProducer,
      })
      .then(finishStopEngine)
      .expect(and {
        callerOp == CALLER_IDLE,
        engineState == STATE_STOPPED,
        aliveTaps == Set(),
        destroyedTaps == Set(1),
        NoTapLeakWhenStopped,
        NoDoubleDestroyTap,
        SingleActiveProducer,
      })

  // 再構成ワーカーの startSession 実行中のソース切替: 旧ワーカー完了後にのみ新セッションが開始する。
  run sourceSwitchDuringWorkerStartingSessionWaitsForTeardownTest =
    init
      .then(startSourceA)
      .then(scheduleOutputSwitch)
      .then(workerBeginHandoffSilentStream)
      .then(ioProcTick)
      .then(workerWaitExitSilent)
      .then(workerTeardownAndDetach)
      .then(beginStartSourceB)
      .expect(and {
        callerOp == CALLER_STARTING_B,
        not(engineAggAlive),
        SingleActiveProducer,
      })
      .then(workerStartFallbackFreshSuccess)
      .expect(and {
        workerPhase == WORKER_IDLE,
        callerOp == CALLER_STARTING_B,
        not(engineAggAlive),
        aliveTaps == Set(),
        destroyedTaps == Set(1, 2),
        NoDoubleDestroyTap,
        SingleActiveProducer,
      })
      .then(finishStartSessionSuccess)
      .expect(and {
        callerOp == CALLER_IDLE,
        engineState == STATE_RUNNING,
        activeSource == 2,
        engineTap == 3,
        aliveTaps == Set(3),
        destroyedTaps == Set(1, 2),
        NoRawAudioLeakDuringHandoff,
        NoDoubleDestroyTap,
        SingleActiveProducer,
      })

  // 出力デバイス抜去の即時破棄中の stop(): 抜去破棄の完了と Tap 無効化後に stop() が完了する。
  run stopDuringOutputDisconnectImmediateTeardownTest =
    init
      .then(startSourceA)
      .then(beginOutputDisconnect)
      .expect(and {
        disconnectAggAlive,
        disconnectTap == 1,
        SingleActiveProducer,
      })
      .then(beginStopEngine)
      .expect(and {
        engineState == STATE_STOPPED,
        callerOp == CALLER_STOPPING,
        disconnectAggAlive,
        SingleActiveProducer,
      })
      .then(finishOutputDisconnect)
      .expect(and {
        not(disconnectAggAlive),
        disconnectTap == 0,
        aliveTaps == Set(),
        destroyedTaps == Set(1),
        SingleActiveProducer,
      })
      .then(finishStopEngine)
      .expect(and {
        callerOp == CALLER_IDLE,
        engineState == STATE_STOPPED,
        aliveTaps == Set(),
        destroyedTaps == Set(1),
        NoTapLeakWhenStopped,
        NoDoubleDestroyTap,
        SingleActiveProducer,
      })

  // 出力デバイス抜去の即時破棄中のソース切替: 抜去破棄の完了後にのみ新セッションが開始する。
  run sourceSwitchDuringOutputDisconnectImmediateTeardownTest =
    init
      .then(startSourceA)
      .then(beginOutputDisconnect)
      .then(beginStartSourceB)
      .expect(and {
        engineState == STATE_STOPPED,
        callerOp == CALLER_STARTING_B,
        disconnectAggAlive,
        SingleActiveProducer,
      })
      .then(finishOutputDisconnect)
      .expect(and {
        not(disconnectAggAlive),
        disconnectTap == 0,
        aliveTaps == Set(),
        destroyedTaps == Set(1),
        SingleActiveProducer,
      })
      .then(finishStartSessionSuccess)
      .expect(and {
        callerOp == CALLER_IDLE,
        engineState == STATE_RUNNING,
        activeSource == 2,
        engineTap == 2,
        aliveTaps == Set(2),
        destroyedTaps == Set(1),
        NoRawAudioLeakDuringHandoff,
        NoDoubleDestroyTap,
        SingleActiveProducer,
      })
}

module LiveHandoffMuteBounded {
  import LiveHandoffMuteBase(
    MAX_TAPS = 8,
    MAX_RETRIES = 2,
    FADE_STEPS = 2,
    MAX_SESSION_GEN = 4,
    BUGGY_DESTROY_BEFORE_SILENT = false,
    BUGGY_LEAK_TAP_ON_RETRY_EXHAUST = false,
    BUGGY_DESTROY_TAP_ON_HANDOFF = false,
    BUGGY_STALE_RETAINED_TAP = false,
    BUGGY_DOUBLE_DESTROY_TAP = false,
    BUGGY_NO_LIFECYCLE_SYNC = false
  ).*
}

module LiveHandoffMuteBuggyPrematureDestroy {
  import LiveHandoffMuteBase(
    MAX_TAPS = 8,
    MAX_RETRIES = 2,
    FADE_STEPS = 2,
    MAX_SESSION_GEN = 0,
    BUGGY_DESTROY_BEFORE_SILENT = true,
    BUGGY_LEAK_TAP_ON_RETRY_EXHAUST = false,
    BUGGY_DESTROY_TAP_ON_HANDOFF = false,
    BUGGY_STALE_RETAINED_TAP = false,
    BUGGY_DOUBLE_DESTROY_TAP = false,
    BUGGY_NO_LIFECYCLE_SYNC = false
  ).*
}

module LiveHandoffMuteBuggyRetryLeak {
  import LiveHandoffMuteBase(
    MAX_TAPS = 8,
    MAX_RETRIES = 2,
    FADE_STEPS = 2,
    MAX_SESSION_GEN = 0,
    BUGGY_DESTROY_BEFORE_SILENT = false,
    BUGGY_LEAK_TAP_ON_RETRY_EXHAUST = true,
    BUGGY_DESTROY_TAP_ON_HANDOFF = false,
    BUGGY_STALE_RETAINED_TAP = false,
    BUGGY_DOUBLE_DESTROY_TAP = false,
    BUGGY_NO_LIFECYCLE_SYNC = false
  ).*
}

module LiveHandoffMuteBuggyHandoffLeak {
  import LiveHandoffMuteBase(
    MAX_TAPS = 8,
    MAX_RETRIES = 2,
    FADE_STEPS = 2,
    MAX_SESSION_GEN = 0,
    BUGGY_DESTROY_BEFORE_SILENT = false,
    BUGGY_LEAK_TAP_ON_RETRY_EXHAUST = false,
    BUGGY_DESTROY_TAP_ON_HANDOFF = true,
    BUGGY_STALE_RETAINED_TAP = false,
    BUGGY_DOUBLE_DESTROY_TAP = false,
    BUGGY_NO_LIFECYCLE_SYNC = false
  ).*
}

module LiveHandoffMuteBuggyDoubleDestroy {
  import LiveHandoffMuteBase(
    MAX_TAPS = 8,
    MAX_RETRIES = 2,
    FADE_STEPS = 2,
    MAX_SESSION_GEN = 0,
    BUGGY_DESTROY_BEFORE_SILENT = false,
    BUGGY_LEAK_TAP_ON_RETRY_EXHAUST = false,
    BUGGY_DESTROY_TAP_ON_HANDOFF = false,
    BUGGY_STALE_RETAINED_TAP = false,
    BUGGY_DOUBLE_DESTROY_TAP = true,
    BUGGY_NO_LIFECYCLE_SYNC = false
  ).*
}

module LiveHandoffMuteBuggyStaleRetainedTap {
  import LiveHandoffMuteBase(
    MAX_TAPS = 8,
    MAX_RETRIES = 2,
    FADE_STEPS = 2,
    MAX_SESSION_GEN = 0,
    BUGGY_DESTROY_BEFORE_SILENT = false,
    BUGGY_LEAK_TAP_ON_RETRY_EXHAUST = false,
    BUGGY_DESTROY_TAP_ON_HANDOFF = false,
    BUGGY_STALE_RETAINED_TAP = true,
    BUGGY_DOUBLE_DESTROY_TAP = false,
    BUGGY_NO_LIFECYCLE_SYNC = true
  ).*
}

module LiveHandoffMuteBuggyNoLifecycleSync {
  import LiveHandoffMuteBase(
    MAX_TAPS = 8,
    MAX_RETRIES = 2,
    FADE_STEPS = 2,
    MAX_SESSION_GEN = 0,
    BUGGY_DESTROY_BEFORE_SILENT = false,
    BUGGY_LEAK_TAP_ON_RETRY_EXHAUST = false,
    BUGGY_DESTROY_TAP_ON_HANDOFF = false,
    BUGGY_STALE_RETAINED_TAP = false,
    BUGGY_DOUBLE_DESTROY_TAP = false,
    BUGGY_NO_LIFECYCLE_SYNC = true
  ).*
}
