<!--
役割: 開発者・メンテナー向け運用ガイド（環境構築・コマンドの使い分け・言語方針・Quint 形式検証運用・.app 生成・解析 CLI・スクリーンショット生成・ロック/フック運用・バックログ/Issue 運用方針）。
Non-Goals: AGENTS.md の検証コマンド一覧の単純重複、設定ファイル（mise.toml / lefthook.yml / dependabot.yml）の内容転記、時系列の変更履歴は書かない。
メンテナンス原則: 追記ではなく置換（Replace, don't append）。
-->

# 開発・運用ガイド

Phaslit のローカル開発環境構築、検証スクリプトの使い分け、コード・ドキュメント言語方針、Quint 形式プロトコル検証の運用、`.app` バンドル生成、オフライン解析 CLI、スクリーンショット再生成、依存ロック・Git フック運用、およびバックログ・Issue 運用方針をまとめています。

- ローカル検証コマンド一覧・開発ガードレール: [AGENTS.md](../AGENTS.md)
- 設計・ターゲット構成・依存規則・不変条件: [docs/architecture.md](architecture.md)
- UI デザイン仕様・レイアウト不変条件: [docs/design.md](design.md)
- リリース・バージョニングガイド: [docs/release.md](release.md)

## 開発環境セットアップ

- **対応環境**: macOS 14.2 以降（Apple Silicon / Intel）、Swift 6.0 以降（Xcode 本体不要、Command Line Tools でビルド可能）
- **開発ツール管理**: [mise](https://mise.jdx.dev/) を使用します（管理対象ツールとバージョン定義は [`mise.toml`](../mise.toml) を参照）。

```bash
# ロック済み開発ツールをインストール
mise trust
mise install

# Git フック（lefthook.yml）を登録
mise x -- lefthook install
```

## ビルド・テスト・検証コマンドの使い分け

標準のローカル検証コマンド一式は [AGENTS.md](../AGENTS.md) を参照してください。ここでは背景や目的に応じた使い分けを補足します。

- **ビルド確認**: `mise run build`
- **リアルタイム音声スレッド静的検証**: `mise run check:realtime` は Release ビルド済み `PhaslitApp` の逆アセンブル（`otool -tV` / `swift demangle`）を解析し、4 つの音声スレッドエントリポイントおよび主要 DSP 処理関数の直接呼び出し経路にメモリ確保・Swift ARC・ObjC メッセージ送信・ロック・I/O や未許可外部シンボルが含まれていないことを検証します（既存バイナリを指定する場合は `--binary <path>`、ビルドを省略する場合は `--no-build`、解決ルートと許可外部境界の一覧は `--verbose`）。macOS CI（`build-and-test`）でも自動実行します。
- **動的ゼロアロケーション検証**: 主要な音声スレッド定常経路（`StereoSTFTPipeline`・`passthroughIOProc`・`SpatialIsolationAudioUnit.internalRenderBlock`・`inputMonitorIOProc`）の実行時ヒープ確保回数が 0 回であることを、`Tests/` 配下のテスト専用 `malloc_logger` 計測ターゲット（`CPhaslitAllocationTracker` / `PhaslitAllocationTracker`）で `mise run test` / `mise run coverage` 実行時に自動検証します（本番 `Sources/` には非公開 API やテスト用フックを含めず、サニタイザがアロケータを置換する `mise run test:asan` / `mise run test:tsan` では自動スキップ）。
- **単体テスト（`mise run test`）**: Xcode 未インストール（Command Line Tools のみ）＋ Swift 6.4 系環境では Swift Build のツールチェーン選択が非決定的に揺れ、素の `swift test` が `plugin for module 'TestingMacros' not found` で断続的に失敗することがあります。テスト実行時は解決パスを明示する `mise run test` を使用してください。
- **カバレッジ計測・閾値検証**: `mise run coverage` で `Sources/` 配下の全体・ターゲット別・ファイル別カバレッジを、`mise run coverage:scripts` で `scripts/` 配下の Python スクリプト（`scripts/*.py`・`scripts/lib/*.py`）のラインカバレッジを集計出力し、最低ラインカバレッジ閾値を検証します（計測のみ行う場合は `--no-threshold`、Swift の `--filter` / `--skip` や Python の `-p` / `-k` 指定時は閾値検証を自動スキップ、Python の未カバー行表示は `--show-missing`）。
- **サニタイザ検証**: `mise run test:asan`（ASan + C 向け UBSan、`ASAN_OPTIONS=halt_on_error=1`）と `mise run test:tsan`（TSan、`TSAN_OPTIONS=halt_on_error=1`）の 2 軸で全テストターゲットを実行します。通常ビルドと成果物を分離するため `.build/sanitizers/{asan,tsan}` をスクラッチパスに使用し、`--filter` 等の引数はそのまま透過できます（macOS の Swift Build では `--sanitize=undefined` 単独がリンク失敗するため、UBSan ランタイムを同梱する ASan と組み合わせて実行）。
- **形式プロトコル検証**: `mise run check:formal` は `specs/quint/` 配下の全 Quint 仕様に対して `quint typecheck`・`quint test`・`quint run` を実行します（`--backend=typescript` でオフライン完結・固定シード再現）。`.qnt` 仕様・`specs/quint/suites.toml` や `scripts/check-formal.py`・`scripts/lib/formal_suites.py` の変更時は `pre-commit` でも自動実行されます。
- **網羅的モデル検査（TLC）**: `mise run check:formal-verify`（`scripts/check-formal-verify.py`）は `quint verify --backend=tlc` により全登録仕様の状態空間を網羅探索します。必要な JDK（Temurin 25）と Apalache はタスク固有ツールとして `mise.toml` / `mise.lock` に固定されており、通常の `mise install` には含まれず実行時のみオンデマンド導入されます（一時 `QUINT_HOME` / 作業ディレクトリで隔離実行するため `~/.quint` や `_apalache-out/` を残しません）。PR・`main` push 時の CI（[`.github/workflows/ci-formal-verify.yml`](../.github/workflows/ci-formal-verify.yml)、および手動実行）で常時検証します。ローカルでは日常検証では実行せず、通常の変更確認は軽量の `mise run check:formal` を使用し、`check:formal-verify` は新規仕様追加・状態遷移の大幅変更時のスポット確認として扱います。
- **ITF トレース自動再生（モデルベーステスト）**: `mise run test:formal-traces`（`scripts/verify-formal-traces.py`）は Quint が `--out-itf` で生成した ITF JSON トレース（`quint test` および `quint run --mbt`）を共有テストサポート（`PhaslitITFTestSupport`）経由で Swift Testing から読み込み、全 3 仕様の実実装（`LivePipelineSwapBox`・`AudioInputCoordinator`・`LiveHandoffMute`）へ自動再生して状態遷移・不変条件の一致を検証します。通常の `mise run test`（`quint` 未導入環境を含む）は環境変数 `PHASLIT_QUINT_ITF_DIR` 未指定のため外部トレース再生テストを自動スキップし、オフライン単体実行の完結性を維持します。生成・再生を分離する場合は `--traces-dir <dir>` と `--generate-only` / `--replay-only` を、既存のビルド済みテストバイナリを再利用する場合は `--skip-build` を、生成 1 回に対してリプレイのみ反復する場合は `--replay-iterations <N>` を併用できます（運用基準は後述の「形式プロトコル検証（Quint）の運用」を参照）。
- **C11 弱メモリモデル検証（GenMC）**: `mise run check:atomics-genmc`（`depends` で `build:atomics-genmc` を先行実行）は `specs/genmc/Dockerfile`（Dependabot で自動更新するダイジェスト固定 `docker.io/genmc/genmc` ベースイメージ）を Podman でビルドし、コンテナ内の `specs/genmc/run.sh` で `Sources/Core/CPhaslitAtomics/` の無改変コピーと意図的バグ注入（`memory_order` 弱体化・フェンス削除）を `--rc11`・`--imm` の両メモリモデルで検証します。PR・`main` push 時の独立ワークフロー（[`.github/workflows/ci-genmc-verify.yml`](../.github/workflows/ci-genmc-verify.yml) の `GenMC Verify` ジョブ）で常時検証します。ローカルでの実行は任意（日常の `mise run check` には含めない）とし、実行時は Podman を必須とします。コンテナなしでハーネスとバグ注入のコンパイル・正常系スモーク実行のみ確認する場合は `bash specs/genmc/run.sh --compile-check` を使用できます。
- **自動フォーマット・リント修正**: 検査（`mise run lint:swift` / `mise run lint:python` / `mise run lint:dprint`）で指摘が出た場合は、`mise run format:swift`（Swift）、`mise run format:python`（Python / [`ruff.toml`](../ruff.toml) による安全な自動修正・整形）、`mise run format:dprint`（[`dprint.json`](../dprint.json) 対象の Swift・Python 以外）、または `mise run format`（一括）で整形します。
- **厳密なアーキテクチャ検証**: 通常は静的パーサで高速に検証する `mise run check:arch` を使用し、`Package.swift` 変更時など SwiftPM マニフェストを実解決して照合したい場合は `mise run check:arch --dump-package` を実行します。
- **タスク一覧**: 利用可能なタスクの一覧は `mise tasks ls` で確認できます。

## コード・ドキュメント言語方針

読者・用途ごとに日本語と英語を使い分け、開発者・自動検証向けのコードや診断出力の混在を防ぎます。

| 対象領域 | 想定読者・用途 | 言語 | 例外・補足 |
| - | - | - | - |
| `README.md`・`AGENTS.md`・`docs/*.md` | メンテナー・コントリビュータ・開発エージェント | 日本語 | 識別子・コマンド・コード例は原表記 |
| `specs/quint/*.qnt` のコメント | メンテナー・仕様レビュー | 日本語 | モデル定義・識別子は英語 |
| macOS アプリ UI 文言・`LocalizedError`（`Sources/`） | エンドユーザー | 日本語 | 技術用語・単位は英語表記可 |
| `scripts/release.py` のリリースノート生成 | GitHub Releases 閲覧者 | 日本語 | `render_release_notes` の純粋関数を維持 |
| `scripts/ci-helpers.py` の依存更新 PR 本文生成 | GitHub PR レビュアー | 日本語 | `_render_update_pr_body` 等の純粋関数を維持 |
| `Sources/`・`Tests/` のコメント・Doc コメント | 開発者・コードレビュー | 英語 | バッククォート内の UI 文言引用は許容 |
| `Tests/` の `@Test("...")` / `@Suite("...")` 表示名 | 開発者・CI ログ | 英語 | バッククォート内の UI 文言引用は許容 |
| `Sources/Presentation/PhaslitBenchmark/` のエラー文・ヘルプ・出力 | 開発者・CLI 実行ログ | 英語 | バッククォート例外なし（全文字列を検査） |
| `scripts/` のコメント・docstring・`# noqa` 理由 | 開発者・コードレビュー | 英語 | バッククォート内の UI 文言引用は許容 |
| `scripts/*.py` の CLI 出力・例外・違反メッセージ | 開発者・CI ログ | 英語 | 上記 GitHub 本文生成関数内の文字列のみ除外 |

### 機械検証と例外運用（`mise run check:lang`）

- `scripts/check-language-policy.py` が英語原則領域への日本語混入を静的に検知します（`mise run check`・`lefthook.yml` の `pre-commit`・CI の `lint-and-security` ジョブで実行）。
- 英語コメント・docstring・`@Test` / `@Suite` 表示名の中で macOS アプリの UI 文言を引用する場合は、インラインのバッククォート（例: `` `システムデフォルト` ``）で囲みます。バッククォート外や未閉じバッククォートの日本語は違反として検知されます。
- `scripts/release.py`・`scripts/ci-helpers.py` の GitHub 向け日本語本文生成は外部テンプレートへ切り出さず現行の純粋関数のまま維持し、当該関数内の文字列リテラルのみ検査対象から除外します（関数内のコメント・docstring は通常どおり英語で記述します）。

## 形式プロトコル検証（Quint）の運用

- **モデル化要否の判定基準**:
  - **対象**: リアルタイム音声スレッド↔制御スレッド間のロックフリー共有状態・ライフサイクル管理（`CPhaslitAtomics`・`Unmanaged` による遅延回収等）、および複数エンジン・リソース間の排他制御・順序付きティアダウン・ハンドオフ／リトライ状態遷移。
  - **対象外**: 単一スレッドで完結する純粋計算（DSP 数値処理・UI レイアウト等）。過剰適用を避け、通常の単体テスト・ベンチマーク・サニタイザで検証します。
- **設計先行（Spec-First）フロー**:
  - 新規並行プロトコルや既存プロトコルの状態遷移・不変条件を変更する改修では、実装前に `specs/quint/` の仕様を追加・更新し、`mise run check:formal` で前提と安全不変条件を検証してから実装に着手します。
  - 新規仕様または対応実装ファイルを追加した際は、`specs/quint/suites.toml`（`source_files`・`cases`・必要に応じて `trace`）を合わせて更新してください（スキーマ・ファイル存在・未登録仕様は `check:formal`・`check:formal-verify` および `test:scripts` で機械検証）。
- **バグ修正時フロー**:
  - すでに Quint でモデル化されている領域で並行バグが発生した場合は、先に Quint 仕様・アクションテスト・再現シナリオを追加してバグの再現および反例検知を確認してから、仕様と実装を修正します。
- **各モデルの最低品質基準（バグ注入必須）**:
  - 正常モデルに対する安全不変条件の通過とアクションテスト通過だけでなく、意図的バグ注入（ミューテーション）または仮説反証ケース（`expect_violation` 指定）による反例検知を必須とします（`scripts/check-formal.py` で機械検証）。
- **仕様・実装ドリフトの自動検証（ITF トレース再生）**:
  - `LivePipelineSwapBox`・`AudioInputCoordinator`・`LiveHandoffMute` の全 3 仕様は `mise run test:formal-traces` により、Quint が生成する ITF JSON トレース（固定シード・`--backend=typescript`）を共有デコーダ（`PhaslitITFTestSupport`）で読み込み、実実装へ再生して状態と不変条件を照合します。各 Swift テスト側には軽量なインライン ITF フィクスチャと意図的乖離検知テストを含め、通常の `mise run test` でもデコーダ・照合ロジックを常時検証します。
  - macOS CI（`build-and-test`）でも同一ビルドを再利用して `mise run test:formal-traces -- --skip-build --replay-iterations 5` を実行します。対象モデルを追加する際は `specs/quint/suites.toml` の `[suites.trace]` と対応する Swift リプレイテストを追加してください。
- **並行テストのライフタイム安全性**:
  - テスト内でバックグラウンドスレッドを起動する場合は、生の `Thread` や `DispatchQueue.global().async` を使わず、`PhaslitConcurrencyTestSupport` の `ManagedTestThreadGroup` を使用します（`check:tests` の `raw-test-thread` ルールで機械強制）。
  - `ManagedTestThreadGroup` は実行クロージャをワンショットのヒープボックスで保持・実行後に即座に解放してから `onComplete` と `DispatchGroup.leave()` を呼ぶため、スレッド本体クロージャの保持遅延による `weak` 解放検証の競合を防ぎます。ARC の解放タイミング競合はデータ競合ではないため TSan では検知しにくく、並行ハーネス変更時は `mise run test:formal-traces -- --skip-build --replay-iterations 20` 等の反復実行で確認します。

## `.app` バンドルの生成と起動

`mise run build:app` は `Resources/Info.plist` とアプリアイコンを組み込んでアドホック署名済み `build/Phaslit.app` を生成します。Xcode（`actool`）導入済み環境では `Resources/AppIcon.icon` から Liquid Glass 対応の `Assets.car` をコンパイルしつつ互換 `Resources/AppIcon.icns` を同梱し、Command Line Tools のみの環境では互換 `Resources/AppIcon.icns` へフォールバックします。

```bash
# Release 構成で build/Phaslit.app を生成（アドホック署名付き）
mise run build:app

# Debug 構成で生成する場合
mise run build:app debug

# アプリ起動
open build/Phaslit.app
```

## オフライン DSP 定量解析 CLI（`phaslit-analyze`）

任意のローカル音声ファイル（`AVAudioFile` 対応形式）に対して `PhaslitDSP` をオフライン実行し、分離性能や 2D スペクトル分布の定量メトリクスを標準出力へ集計表示する開発専用 CLI です（配布用 `.app` バンドルには含まれず、音声ファイルの書き出し・保存も行いません）。

```bash
# デフォルト設定で解析
swift run phaslit-analyze /path/to/local-audio.mp3

# FFT サイズ・ホップサイズ・解析区間を指定して比較
swift run phaslit-analyze /path/to/local-audio.mp3 --fft-size 1024 --section 30-60

# オプション一覧を表示
swift run phaslit-analyze --help
```

## README 用スクリーンショットの自動生成

[README.md](../README.md) 掲載用の Retina（2x）スクリーンショットは、実音声ファイルを使わずに合成 2D スペクトルデータとモック状態を `ContentView` に与えてオフスクリーン描画するテスト（`ReadmeScreenshotGeneratorTests`）で生成しています。

```bash
# docs/images/ 配下へ再生成
mise run generate:screenshots

# 出力先を変更して確認したい場合
mise run generate:screenshots --output-dir /tmp/phaslit-screenshots
```

通常の `mise run test` / `mise run coverage` 実行時（`PHASLIT_SCREENSHOT_OUTPUT_DIR` 未指定時）はこのテストがスキップされるため、ユニットテストのカバレッジ計測とは分離されています。

## UI ビジュアルカタログの自動生成

主要 UI 状態（14 シーン × Light / Dark）の Retina（2x）PNG とブラウザで並列比較できる HTML インデックス（`index.html`）を、アプリを起動せずオフスクリーン描画テスト（`UICatalogGeneratorTests`）で決定的に生成できます。

```bash
# build/ui-catalog/ 配下へ生成（build/ は .gitignore 対象）
mise run generate:ui-catalog

# 出力先を変更する場合
mise run generate:ui-catalog --output-dir /tmp/phaslit-ui-catalog
```

通常の `mise run test` / `mise run coverage` 実行時（`PHASLIT_UI_CATALOG_OUTPUT_DIR` 未指定時）はこのテストがスキップされます。必須シーン一覧や設計上の制約は [docs/design.md](design.md) を参照してください。

## アプリアイコン派生アセットの自動生成

`Resources/AppIcon.icon` を更新した際は、`mise run generate:icons` で Xcode 同梱の Icon Composer（`ictool`）と `iconutil` を用いて派生アセットを一括再生成できます。

```bash
# README 用 Light/Dark PNG（docs/images/phaslit-app-icon-{light,dark}.png）と
# 互換 Resources/AppIcon.icns をまとめて再生成
mise run generate:icons

# README 用 PNG のみ / 互換 .icns のみ再生成する場合
mise run generate:icons --readme-only
mise run generate:icons --icns-only
```

`ictool` は `xcode-select -p` 配下の `Icon Composer.app` から自動検出し、必要に応じて `--ictool <path>` または環境変数 `ICTOOL_PATH` で明示指定できます。

## 依存ロック・自動更新・Git フック運用

- **依存ロック同期（手作業時の注意）**:
  - [`mise.toml`](../mise.toml) を更新した後は `mise lock` を実行して `mise.lock` を同期してください（CI で `mise lock --check` を検証）。
  - [`dprint.json`](../dprint.json) のプラグインを追加・更新する際は、`dprint add --checksum` または `dprint config update --yes --minimum-dependency-age P3D` を使用し、固定バージョン＋`@<sha256>` チェックサム形式を維持してください（`test:scripts` で機械検証）。
  - GitHub Actions ワークフローを変更した後は `gh actions-lock` を実行して [`.github/workflows/actions.lock`](../.github/workflows/actions.lock) を同期してください（Dependabot 設定は [`.github/dependabot.yml`](../.github/dependabot.yml) を参照）。
- **ツール自動更新ワークフローの承認**: [`.github/workflows/update-mise.yml`](../.github/workflows/update-mise.yml) および [`.github/workflows/update-dprint.yml`](../.github/workflows/update-dprint.yml) が作成する PR は `GITHUB_TOKEN` 起因のため、CI が自動実行されません。内容を確認のうえ、PR 画面の **Approve and run** を承認して CI を実行してください。
- **Git フック（[`lefthook.yml`](../lefthook.yml)）**:
  - `pre-commit`: ステージ済み差分に対する自動整形・再ステージ（`stage_fixed: true`）を直列実行した後、高速な静的検査・規約チェック・スクリプト単体テストを並列実行し、コミット時点で不備を検出します。
  - `pre-push`: Python スクリプトのカバレッジ計測・閾値検証、全体ビルド、`.app` バンドル生成のスモーク確認、およびカバレッジ計測・閾値検証付き Swift 単体テストを順に実行し、実行可能成果物・テスト・カバレッジに問題がないことを push 前に確認します。
  - 具体的なフック定義・対象ファイルフィルタは [`lefthook.yml`](../lefthook.yml) を参照してください。

## バックログ・Issue 運用

未採用のアイデアと採用済みの実行タスクを分離するため、GitHub Discussions と Issues を次のように使い分けます。

- **アイデア蓄積・検討（GitHub Discussions / `Ideas`）**: 未採用の構想・調査メモ・要件壁打ちは **1 アイデア ＝ 1 スレッド** で `Ideas` カテゴリへ起票します（Open な `Ideas` ＝ 未採用バックログ一覧）。
- **採用・実行（GitHub Issues）**:
  - 次期バージョンのスコープ確定時（Epic 作成時）に、採用候補を Issue 化してバージョン Epic（`epic`）の Sub-issue（`effort/S`・`effort/M`）へ紐づけます（原則 1 Sub-issue = 1 Pull Request）。
  - バグ報告や即対応する小改修は Discussion を経由せず直接 Issue を起票します。
  - Web UI からの Issue・PR 作成時は [`.github/ISSUE_TEMPLATE/`](../.github/ISSUE_TEMPLATE/) および [`.github/pull_request_template.md`](../.github/pull_request_template.md) を利用します。
- **Discussion のクローズ基準**:
  - 採用して Issue 化した時点で、作成 Issue へのリンクをコメントして即クローズ（`Resolved`）します。
  - 見送り（不採用）が決まった場合は、理由をコメントしてクローズ（`Outdated`）します。
- **ラベル規約**:
  - `epic`: バージョン単位の親 Issue（全体規模に応じて `effort/*` を併用）
  - `area/dsp`: DSP アルゴリズム・2D スペクトル解析・`phaslit-analyze`
  - `area/audio`: ライブキャプチャ・ファイル再生・入力モニター・HAL・デバイス I/O
  - `area/ui`: SwiftUI・操作性/UX・ショートカット・メニューバー・アイコン/About・ローカライズ
  - `area/infra`: アーキテクチャ整備・CI/ビルド・配布/署名・開発スクリプト
  - 上記に加え、既存の種別ラベル（`enhancement`, `bug`, `documentation` 等）および規模ラベル（`effort/S`・`effort/M`・`effort/L`）を併用します。
