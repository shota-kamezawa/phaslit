// -*- mode: Quint; -*-
//
// LivePipelineSwapBox の世代ベース遅延回収プロトコル仕様。
// 対応実装:
//   - Sources/Audio/PhaslitLiveCapture/LivePipelineSwapSlot.swift (LivePipelineSwapBox)
//   - Sources/Core/CPhaslitAtomics/phaslit_atomics.c (PhaslitAtomicPipelineSlot)
//
// 制御スレッドの操作（publish / reclaimRetired / releaseAllAfterAudioStopped）は
// NSLock により直列化される。音声スレッドの pollSwap は採用（audioAdopt）と
// acknowledge（audioAcknowledge）を分離してモデル化し、その間に制御スレッドが
// 割り込むインターリービングを含めて安全性を検証する。

module LivePipelineSwapBoxBase {
  const MAX_GEN: int
  const BUGGY_RECLAIM_BY_PUBLISHED: bool

  var currentGen: int
  var currentPipeline: int
  var publishedGen: int
  var ackedGen: int
  var audioActive: int
  var observedGen: int
  var retired: int -> int
  var alive: Set[int]
  var freed: Set[int]
  var doubleFreed: bool
  var audioRunning: bool
  var isReleased: bool

  pure def wouldDoubleFree(
    toRelease: Set[int],
    aliveSet: Set[int],
    freedSet: Set[int]
  ): bool =
    not(toRelease.subseteq(aliveSet)) or toRelease.intersect(freedSet) != Set()

  pure def reclaimableIds(retiredMap: int -> int, threshold: int): Set[int] =
    retiredMap.keys().filter(id => retiredMap.get(id) <= threshold)

  pure def remainingRetired(
    retiredMap: int -> int,
    released: Set[int]
  ): int -> int =
    retiredMap.keys().exclude(released).mapBy(id => retiredMap.get(id))

  action init = all {
    currentGen' = 1,
    currentPipeline' = 1,
    publishedGen' = 1,
    ackedGen' = 1,
    audioActive' = 1,
    observedGen' = 1,
    retired' = Map(),
    alive' = Set(1),
    freed' = Set(),
    doubleFreed' = false,
    audioRunning' = true,
    isReleased' = false,
  }

  action publish = all {
    not(isReleased),
    currentGen < MAX_GEN,
    val nextGen = currentGen + 1
    val retiredWithPrev =
      if (currentPipeline != 0) retired.put(currentPipeline, nextGen)
      else retired
    val aliveWithNew = alive.union(Set(nextGen))
    val threshold = if (BUGGY_RECLAIM_BY_PUBLISHED) nextGen else ackedGen
    val toRelease = reclaimableIds(retiredWithPrev, threshold)
    all {
      currentGen' = nextGen,
      currentPipeline' = nextGen,
      publishedGen' = nextGen,
      retired' = remainingRetired(retiredWithPrev, toRelease),
      alive' = aliveWithNew.exclude(toRelease),
      freed' = freed.union(toRelease),
      doubleFreed' = (doubleFreed or wouldDoubleFree(toRelease, aliveWithNew, freed)),
      ackedGen' = ackedGen,
      audioActive' = audioActive,
      observedGen' = observedGen,
      audioRunning' = audioRunning,
      isReleased' = isReleased,
    },
  }

  // Swift の `guard !isReleased else { return gen }` に対応。
  action publishAfterRelease = all {
    isReleased,
    currentGen' = currentGen,
    currentPipeline' = currentPipeline,
    publishedGen' = publishedGen,
    ackedGen' = ackedGen,
    audioActive' = audioActive,
    observedGen' = observedGen,
    retired' = retired,
    alive' = alive,
    freed' = freed,
    doubleFreed' = doubleFreed,
    audioRunning' = audioRunning,
    isReleased' = isReleased,
  }

  action reclaimRetired = all {
    not(isReleased),
    retired.keys() != Set(),
    val threshold = if (BUGGY_RECLAIM_BY_PUBLISHED) publishedGen else ackedGen
    val toRelease = reclaimableIds(retired, threshold)
    all {
      retired' = remainingRetired(retired, toRelease),
      alive' = alive.exclude(toRelease),
      freed' = freed.union(toRelease),
      doubleFreed' = (doubleFreed or wouldDoubleFree(toRelease, alive, freed)),
      currentGen' = currentGen,
      currentPipeline' = currentPipeline,
      publishedGen' = publishedGen,
      ackedGen' = ackedGen,
      audioActive' = audioActive,
      observedGen' = observedGen,
      audioRunning' = audioRunning,
      isReleased' = isReleased,
    },
  }

  // Swift の `guard !isReleased, !retiredPipelines.isEmpty else { return 0 }` に対応。
  action reclaimAfterRelease = all {
    isReleased,
    currentGen' = currentGen,
    currentPipeline' = currentPipeline,
    publishedGen' = publishedGen,
    ackedGen' = ackedGen,
    audioActive' = audioActive,
    observedGen' = observedGen,
    retired' = retired,
    alive' = alive,
    freed' = freed,
    doubleFreed' = doubleFreed,
    audioRunning' = audioRunning,
    isReleased' = isReleased,
  }

  // 音声スレッドが try_load で新世代を採用（acknowledge 前に制御スレッドが割り込み得る）。
  action audioAdopt = all {
    audioRunning,
    observedGen == ackedGen,
    publishedGen != observedGen,
    audioActive' = publishedGen,
    observedGen' = publishedGen,
    currentGen' = currentGen,
    currentPipeline' = currentPipeline,
    publishedGen' = publishedGen,
    ackedGen' = ackedGen,
    retired' = retired,
    alive' = alive,
    freed' = freed,
    doubleFreed' = doubleFreed,
    audioRunning' = audioRunning,
    isReleased' = isReleased,
  }

  // 音声スレッドが採用済み世代を acknowledge（release store）で公開。
  action audioAcknowledge = all {
    audioRunning,
    ackedGen != observedGen,
    ackedGen' = observedGen,
    currentGen' = currentGen,
    currentPipeline' = currentPipeline,
    publishedGen' = publishedGen,
    audioActive' = audioActive,
    observedGen' = observedGen,
    retired' = retired,
    alive' = alive,
    freed' = freed,
    doubleFreed' = doubleFreed,
    audioRunning' = audioRunning,
    isReleased' = isReleased,
  }

  // AudioDeviceStop は実行中 IOProc の完了を待つため observedGen == ackedGen でのみ停止する。
  action stopAudio = all {
    audioRunning,
    ackedGen == observedGen,
    audioRunning' = false,
    currentGen' = currentGen,
    currentPipeline' = currentPipeline,
    publishedGen' = publishedGen,
    ackedGen' = ackedGen,
    audioActive' = audioActive,
    observedGen' = observedGen,
    retired' = retired,
    alive' = alive,
    freed' = freed,
    doubleFreed' = doubleFreed,
    isReleased' = isReleased,
  }

  action releaseAllAfterAudioStopped = all {
    not(audioRunning),
    if (isReleased) all {
      currentGen' = currentGen,
      currentPipeline' = currentPipeline,
      publishedGen' = publishedGen,
      ackedGen' = ackedGen,
      audioActive' = audioActive,
      observedGen' = observedGen,
      retired' = retired,
      alive' = alive,
      freed' = freed,
      doubleFreed' = doubleFreed,
      audioRunning' = audioRunning,
      isReleased' = isReleased,
    } else {
      val activeSet =
        if (currentPipeline != 0) Set(currentPipeline)
        else Set()
      val toRelease = activeSet.union(retired.keys())
      all {
        isReleased' = true,
        currentPipeline' = 0,
        retired' = Map(),
        alive' = alive.exclude(toRelease),
        freed' = freed.union(toRelease),
        doubleFreed' = (doubleFreed or wouldDoubleFree(toRelease, alive, freed)),
        currentGen' = currentGen,
        publishedGen' = publishedGen,
        ackedGen' = ackedGen,
        audioActive' = audioActive,
        observedGen' = observedGen,
        audioRunning' = audioRunning,
      }
    },
  }

  action step = any {
    publish,
    publishAfterRelease,
    reclaimRetired,
    reclaimAfterRelease,
    audioAdopt,
    audioAcknowledge,
    stopAudio,
    releaseAllAfterAudioStopped,
  }

  val NoUseAfterFree = audioRunning implies audioActive.in(alive)
  val PublishedAlive = not(isReleased) implies publishedGen.in(alive)
  val NoDoubleFree = not(doubleFreed) and alive.intersect(freed) == Set()
  val NoLeakAfterStop = isReleased implies (alive == Set() and retired.keys() == Set())
  val ProtocolConsistency = and {
    ackedGen <= observedGen,
    observedGen <= publishedGen,
    publishedGen <= currentGen,
    not(isReleased) implies currentPipeline == currentGen,
  }

  // 連続 publish() により反証される仮説（設計上の滞留上限ではないことの確認用）。
  val RetiredBoundedByOne = retired.keys().size() <= 1
}

module LivePipelineSwapBox {
  import LivePipelineSwapBoxBase(
    MAX_GEN = 6,
    BUGGY_RECLAIM_BY_PUBLISHED = false
  ).*

  run basicPublishPollReclaimTest =
    init
      .then(publish)
      .expect(and {
        currentGen == 2,
        publishedGen == 2,
        ackedGen == 1,
        retired.keys() == Set(1),
        alive == Set(1, 2),
        NoUseAfterFree,
      })
      .then(audioAdopt)
      .then(audioAcknowledge)
      .expect(and {
        audioActive == 2,
        ackedGen == 2,
        PublishedAlive,
      })
      .then(reclaimRetired)
      .expect(and {
        retired.keys() == Set(),
        alive == Set(2),
        freed == Set(1),
        NoDoubleFree,
      })
      .then(stopAudio)
      .then(releaseAllAfterAudioStopped)
      .expect(and {
        isReleased,
        NoLeakAfterStop,
        NoDoubleFree,
      })

  run consecutivePublishRetiresMultipleBeforePollTest =
    init
      .then(publish)
      .then(publish)
      .expect(and {
        currentGen == 3,
        retired.keys() == Set(1, 2),
        retired.keys().size() == 2,
        not(RetiredBoundedByOne),
        alive == Set(1, 2, 3),
      })
      .then(reclaimRetired)
      .expect(and {
        retired.keys() == Set(1, 2),
        freed == Set(),
        NoUseAfterFree,
      })
      .then(audioAdopt)
      .then(audioAcknowledge)
      .then(reclaimRetired)
      .expect(and {
        audioActive == 3,
        retired.keys() == Set(),
        alive == Set(3),
        freed == Set(1, 2),
        NoUseAfterFree,
        NoDoubleFree,
      })

  run interleavedPublishBetweenAdoptAndAckTest =
    init
      .then(publish)
      .then(audioAdopt)
      .expect(and {
        audioActive == 2,
        observedGen == 2,
        ackedGen == 1,
      })
      .then(publish)
      .then(reclaimRetired)
      .expect(and {
        currentGen == 3,
        ackedGen == 1,
        alive == Set(1, 2, 3),
        2.in(alive),
        NoUseAfterFree,
      })
      .then(audioAcknowledge)
      .then(reclaimRetired)
      .expect(and {
        ackedGen == 2,
        freed == Set(1),
        retired.keys() == Set(2),
        alive == Set(2, 3),
        NoUseAfterFree,
        NoDoubleFree,
      })

  run publishAutoReclaimsPreviouslyAckedTest =
    init
      .then(publish)
      .then(audioAdopt)
      .then(audioAcknowledge)
      .then(publish)
      .expect(and {
        currentGen == 3,
        ackedGen == 2,
        freed == Set(1),
        retired.keys() == Set(2),
        alive == Set(2, 3),
        NoUseAfterFree,
        NoDoubleFree,
      })

  run stopAndReleaseIdempotencyTest =
    init
      .then(stopAudio)
      .then(releaseAllAfterAudioStopped)
      .expect(and {
        isReleased,
        NoLeakAfterStop,
        NoDoubleFree,
      })
      .then(releaseAllAfterAudioStopped)
      .then(publishAfterRelease)
      .then(reclaimAfterRelease)
      .expect(and {
        isReleased,
        freed == Set(1),
        NoLeakAfterStop,
        NoDoubleFree,
      })
}

module LivePipelineSwapBoxBuggyReclaim {
  import LivePipelineSwapBoxBase(
    MAX_GEN = 6,
    BUGGY_RECLAIM_BY_PUBLISHED = true
  ).*
}
