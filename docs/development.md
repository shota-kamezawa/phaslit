<!--
役割: 開発者・メンテナー向け運用ガイド（環境構築・コマンドの使い分け・言語方針・Quint 形式検証運用・.app 生成・解析 CLI・スクリーンショット生成・CI 運用方針・ロック/フック運用・バックログ/Issue 運用方針）。
Non-Goals: AGENTS.md の検証コマンド一覧の単純重複、設定ファイル（mise.toml / lefthook.yml / dependabot.yml）の内容転記、時系列の変更履歴は書かない。
メンテナンス原則: 追記ではなく置換（Replace, don't append）。
-->

# 開発・運用ガイド

Phaslit のローカル開発環境構築、検証タスクの使い分け、コード・ドキュメント言語方針、Quint 形式プロトコル検証の運用、`.app` バンドル生成、オフライン解析 CLI、スクリーンショット再生成、CI 運用方針、依存ロック・Git フック運用、およびバックログ・Issue 運用方針をまとめています。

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

## ビルド・テスト・検証の運用と使い分け

標準のローカル検証コマンドは [AGENTS.md](../AGENTS.md)、全タスク一覧は `mise tasks ls`、各タスクのオプションやデフォルト値は `mise run <task> --help` を参照してください。ここではタスク単体のヘルプでは見えにくい運用上の使い分け・環境制約・検証の仕組みのみ補足します。

- **単体テスト（`mise run test` を使う理由）**: Xcode 未インストール（Command Line Tools のみ）＋ Swift 6.4 系環境では Swift Build のツールチェーン選択が非決定的に揺れ、素の `swift test` が `plugin for module 'TestingMacros' not found` で断続的に失敗することがあります。テスト実行時は解決パスを明示する `mise run test` を使用してください。
- **動的ゼロアロケーション検証**: 主要な音声スレッド定常経路（`StereoSTFTPipeline`・`passthroughIOProc`・`SpatialIsolationAudioUnit.internalRenderBlock`・`inputMonitorIOProc`）の実行時ヒープ確保回数が 0 回であることを、`Tests/` 配下のテスト専用 `malloc_logger` 計測ターゲット（`CPhaslitAllocationTracker` / `PhaslitAllocationTracker`）で `mise run test` / `mise run coverage` 実行時に自動検証します（本番 `Sources/` には非公開 API やテスト用フックを含めず、サニタイザがアロケータを置換する `mise run test --sanitizer <asan|tsan>` では自動スキップ）。
- **リアルタイム音声スレッド静的検証（`mise run check:realtime`）**: Release ビルド済み `PhaslitApp` の逆アセンブル（`otool -tV` / `swift demangle`）を解析し、4 つの音声スレッドエントリポイントおよび主要 DSP 処理関数の直接呼び出し経路にメモリ確保・Swift ARC・ObjC メッセージ送信・ロック・I/O や未許可外部シンボルが含まれないことを検証します。
- **サニタイザ検証（`mise run test --sanitizer <asan|tsan>`）**: 通常ビルドと成果物を分離するため `.build/sanitizers/{asan,tsan}` をスクラッチパスに使用します（macOS の Swift Build では `--sanitize=undefined` 単独がリンク失敗するため、UBSan ランタイムを同梱する ASan と組み合わせて実行）。
- **形式検証の実行区分（日常 / スポット / CI）**:
  - **日常検証（`mise run check:formal`）**: `--backend=typescript` でオフライン完結・固定シード再現。
  - **網羅的モデル検査（`mise run check:formal-verify`）**: `quint verify --backend=tlc` で状態空間を網羅探索します。必要な JDK（Temurin 25）と Apalache はタスク固有ツール（`# MISE tools` / `mise.lock`）に固定され実行時のみオンデマンド導入されます（一時 `QUINT_HOME` / 作業ディレクトリで隔離実行）。常時検証は CI に任せ、ローカルでは新規仕様追加・状態遷移の大幅変更時のスポット確認として使用します。
  - **ITF トレース自動再生（`mise run test:formal-traces`）**: Quint の ITF JSON トレースを実実装へ再生して状態遷移・不変条件を照合します。通常の `mise run test` では `PHASLIT_QUINT_ITF_DIR` 未指定のため自動スキップされ、オフライン単体実行の完結性を維持します（運用基準は後述）。
  - **C11 弱メモリモデル検証（`mise run check:atomics-genmc`）**: `specs/genmc/Dockerfile`（ダイジェスト固定 `docker.io/genmc/genmc`）を Podman でビルドし、`Sources/Core/CPhaslitAtomics/` の無改変コピーと意図的バグ注入を `--rc11`・`--imm` の両メモリモデルで検証します。常時検証は CI に任せ、ローカル実行は任意（Podman 必須。コンテナなしのコンパイル・スモーク確認は `bash specs/genmc/run.sh --compile-check`）。

### テスト記述の指針

- **テーブル駆動の適用対象**: 同一の検証ロジックで入力・境界値・バリデーション・デコード耐性などを複数ケース網羅するテストに適用します（Swift は `@Test(arguments:)` + `CustomTestStringConvertible`、Python は `unittest` の `self.subTest(case=...)`）。2 ケース程度の小規模テストでは専用型を増やさず、タプルまたは通常の個別テストに留めます。
- **テーブル化しない対象**: `Then` にケース別の条件分岐が必要になるテストや、複雑な状態遷移・ライフサイクル・並行シナリオはテーブルへ押し込まず個別テストとして記述します。
- **ケース定義型の配置と評価タイミング**: フィールドが多く名前付き表現が有効な場合にのみ専用型（Swift の `struct`、Python の `@dataclass(frozen=True)`）を定義し、利用箇所の直前に配置します。テスト対象の処理はケース配列の構築時ではなくテスト本体（`When`）で実行します。
- **`Given` / `When` / `Then` コメントの使い分け**: セットアップ・実行・検証が明確に分かれるテストで使用し、1 行アサーションのみの自明なテストでは省略します（`When / Then` のような混在コメントは避けます）。

## コード・ドキュメント言語方針

読者・用途ごとに日本語と英語を使い分け、開発者・自動検証向けのコードや診断出力の混在を防ぎます。

| 対象領域 | 想定読者・用途 | 言語 | 例外・補足 |
| - | - | - | - |
| `README.md`・`AGENTS.md`・`docs/*.md` | メンテナー・コントリビュータ・開発エージェント | 日本語 | `README.md` は日本語原本。識別子・コマンド・コード例は原表記 |
| `README.en.md` | 日本語圏外のユーザー | 英語 | `README.md` と 1 行ずつ構造・リンク・`docs/images/{ja,en}/` 対応を同期（言語切替リンクの日本語表記のみ例外） |
| `specs/quint/*.qnt` のコメント | メンテナー・仕様レビュー | 日本語 | モデル定義・識別子は英語 |
| macOS アプリ UI 文言・`LocalizedError`・権限説明（`*.lproj/*.strings`） | エンドユーザー | 英語（ベース）＋日本語 | `PhaslitLocalization` の `Localizable.strings` と `Resources/<lang>.lproj/InfoPlist.strings` で管理。技術用語・単位・組み込みプリセット名は英語共通維持 |
| GitHub リリースノート・依存更新 PR の自動生成本文 | GitHub 閲覧者・レビュアー | 日本語 | `check:lang` の許可リスト登録済み関数内のみ |
| `Sources/` の Swift 文字列リテラル | アプリ実装・CLI | 英語のみ | バッククォート例外なし（UI 文言の日本語直書きを禁止し `.strings` へ外出し） |
| `Sources/`・`Tests/` のコメント・Doc コメント | 開発者・コードレビュー | 英語 | バッククォート内の UI 文言引用は許容 |
| `Tests/` の `@Test("...")` / `@Suite("...")` 表示名 | 開発者・CI ログ | 英語 | バッククォート内の UI 文言引用は許容 |
| `Sources/Presentation/PhaslitBenchmark/` のエラー文・ヘルプ・出力 | 開発者・CLI 実行ログ | 英語 | `PhaslitDSP` の `STFTPipelineError` とともに英語固定 |
| `mise-tasks/` のコメント（`# MISE` / `# USAGE` 含む）・docstring・`# noqa` 理由 | 開発者・コードレビュー | 英語 | バッククォート内の UI 文言引用は許容 |
| `mise-tasks/`（`_tests/` 除く）の CLI 出力・例外・違反メッセージ | 開発者・CI ログ | 英語 | 上記 GitHub 本文生成関数内の文字列のみ除外 |

### 機械検証と例外運用（`mise run check:lang`）

- `mise run check:lang` が英語原則領域への日本語混入、`.strings` リソースの整合性、および `README.md` / `README.en.md` の同期状態を静的に検知します。
- `Sources/` 配下の Swift 文字列リテラルにはバッククォート例外を設けず、日本語直書きを全面禁止します（ユーザー向け文言は `PhaslitL10n` 経由で `.strings` から参照します）。
- `.strings` 検証では `Sources/Core/PhaslitLocalization/Resources/<lang>.lproj/Localizable.strings` と `Resources/<lang>.lproj/InfoPlist.strings` を対象に、`plutil -lint` 構文検査・重複キー／空値禁止・ベースロケール（`en`）とのキー完全一致・位置指定子を含む書式指定子一致・両バンドル間の `<lang>.lproj` ロケール一覧一致を検証します。
- `README.md` と `README.en.md` は総行数・行ごとの Markdown/HTML 構造（`alt` / `title` 属性を除く）・リンク／画像パスの一致、および `README.en.md` の日本語残存（言語切替リンクの `README.md` アンカー内を除く）を検査します。ローカライズ済みスクリーンショットは `README.md` の `docs/images/ja/<filename>` と `README.en.md` の `docs/images/en/<filename>` が同一ファイル名で対応していること、`docs/images/ja/` ↔ `docs/images/en/` の実ファイル存在およびディレクトリ内のペア一致を検証し、それ以外のリンク・共有アイコン（`docs/images/phaslit-app-icon-*.png` 等）は完全一致を要求します。
- 英語コメント・docstring・`@Test` / `@Suite` 表示名の中で macOS アプリの UI 文言を引用する場合は、インラインのバッククォート（例: `` `システムデフォルト` ``）で囲みます。バッククォート外や未閉じバッククォートの日本語は違反として検知されます。
- GitHub 向け日本語本文（リリースノート・依存更新 PR 本文）は、`check:lang` の許可リストに登録された本文生成関数内の文字列リテラルのみ検査対象から除外します（関数内のコメント・docstring は通常どおり英語で記述します）。

## 形式プロトコル検証（Quint）の運用

- **モデル化要否の判定基準**:
  - **対象**: リアルタイム音声スレッド↔制御スレッド間のロックフリー共有状態・ライフサイクル管理（`CPhaslitAtomics`・`Unmanaged` による遅延回収等）、および複数エンジン・リソース間の排他制御・順序付きティアダウン・ハンドオフ／リトライ状態遷移。
  - **対象外**: 単一スレッドで完結する純粋計算（DSP 数値処理・UI レイアウト等）。過剰適用を避け、通常の単体テスト・ベンチマーク・サニタイザで検証します。
- **設計先行（Spec-First）フロー**:
  - 新規並行プロトコルや既存プロトコルの状態遷移・不変条件を変更する改修では、実装前に `specs/quint/` の仕様を追加・更新し、`mise run check:formal` で前提と安全不変条件を検証してから実装に着手します。
  - 新規仕様または対応実装ファイルを追加した際は、`specs/quint/suites.toml`（`source_files`・`cases`・必要に応じて `trace`）を合わせて更新してください（スキーマ・ファイル存在・未登録仕様は `check:formal`・`check:formal-verify` および `test:tasks` で機械検証）。
- **バグ修正時フロー**:
  - すでに Quint でモデル化されている領域で並行バグが発生した場合は、先に Quint 仕様・アクションテスト・再現シナリオを追加してバグの再現および反例検知を確認してから、仕様と実装を修正します。
- **各モデルの最低品質基準（バグ注入必須）**:
  - 正常モデルに対する安全不変条件の通過とアクションテスト通過だけでなく、意図的バグ注入（ミューテーション）または仮説反証ケース（`expect_violation` 指定）による反例検知を必須とします（`mise run check:formal` で機械検証）。
- **仕様・実装ドリフトの自動検証（ITF トレース再生）**:
  - `LivePipelineSwapBox`・`AudioInputCoordinator`・`LiveHandoffMute` の全 3 仕様は `mise run test:formal-traces` により、Quint が生成する ITF JSON トレース（固定シード・`--backend=typescript`）を共有デコーダ（`PhaslitITFTestSupport`）で読み込み、実実装へ再生して状態と不変条件を照合します。各 Swift テスト側には軽量なインライン ITF フィクスチャと意図的乖離検知テストを含め、通常の `mise run test` でもデコーダ・照合ロジックを常時検証します。
  - 対象モデルを追加する際は `specs/quint/suites.toml` の `[suites.trace]` と対応する Swift リプレイテストを追加してください。
- **並行テストのライフタイム安全性**:
  - テスト内でバックグラウンドスレッドを起動する場合は、生の `Thread` や `DispatchQueue.global().async` を使わず、`PhaslitConcurrencyTestSupport` の `ManagedTestThreadGroup` を使用します（`check:tests` の `raw-test-thread` ルールで機械強制）。
  - `ManagedTestThreadGroup` は実行クロージャをワンショットのヒープボックスで保持・実行後に即座に解放してから `onComplete` と `DispatchGroup.leave()` を呼ぶため、スレッド本体クロージャの保持遅延による `weak` 解放検証の競合を防ぎます。ARC の解放タイミング競合はデータ競合ではないため TSan では検知しにくく、並行ハーネス変更時は `mise run test:formal-traces --skip-build --replay-iterations 20` 等の反復実行で確認します。

## ビルド・アセット生成タスクの前提

各生成タスクの引数・出力先オプションは `mise run <task> --help` を参照してください。環境依存のフォールバックや通常テストとの分離設計のみ補足します。

- **`.app` バンドル生成（`mise run build`）**: Xcode（`actool`）導入済み環境では `Resources/AppIcon.icon` から Liquid Glass 対応の `Assets.car` をコンパイルしつつ互換 `Resources/AppIcon.icns` を同梱し、Command Line Tools のみの環境では互換 `Resources/AppIcon.icns` へフォールバックします（生成後の起動は `open build/Phaslit.app`）。
- **README スクリーンショット / UI ビジュアルカタログ（`mise run generate:screenshots` / `mise run generate:ui-catalog`）**: 実音声ファイルを使わず合成データとモック状態のオフスクリーン描画テストで決定的に生成します。`generate:screenshots` は 1 回の実行で `docs/images/ja/`（`README.md` 用）と `docs/images/en/`（`README.en.md` 用）の両方に計 8 枚の Retina PNG を生成し、`generate:ui-catalog` は `--locale en|ja`（既定 `en`）で指定言語の 15 シーン × Light / Dark カタログを生成します。通常の `mise run test` / `mise run coverage` 実行時は対応環境変数未指定のため自動スキップされ、カバレッジ計測から分離されます（UI カタログの必須シーン・制約は [docs/design.md](design.md) を参照）。
- **アプリアイコン派生アセット（`mise run generate:icons`）**: `Resources/AppIcon.icon` 更新時に Xcode 同梱の Icon Composer（`ictool`）と `iconutil` で README 用 Light/Dark PNG と互換 `.icns` を再生成します（`ictool` は `xcode-select -p` 配下から自動検出）。

## オフライン DSP 定量解析 CLI（`phaslit-analyze`）

任意のローカル音声ファイル（`AVAudioFile` 対応形式）に対して `PhaslitDSP` をオフライン実行し、分離性能や 2D スペクトル分布の定量メトリクスを標準出力へ集計表示する開発専用 CLI です（配布用 `.app` バンドルには含まれず、音声ファイルの書き出し・保存も行いません）。

```bash
# デフォルト設定で解析
swift run phaslit-analyze /path/to/local-audio.mp3

# FFT サイズ・ホップサイズ・解析区間を指定して比較
swift run phaslit-analyze /path/to/local-audio.mp3 --fft-size 1024 --section 30-60

# Motion 軸（時間対比スリット）で解析
swift run phaslit-analyze /path/to/local-audio.mp3 --axis motion

# オプション一覧を表示
swift run phaslit-analyze --help
```

## CI 運用と高速化施策の見送り方針

macOS ビルド・テストワークフロー（[`.github/workflows/ci-build-and-test.yml`](../.github/workflows/ci-build-and-test.yml)）では、以下の高速化施策を採用しない方針としています。速度改善を検討する際は、単一ジョブ・標準 GitHub-hosted ランナーの枠内で完結する施策（重複ビルド削減・ステップ内並列化・キャッシュ最適化など）を優先してください。

- **ジョブ分割（複数 macOS ランナーへの並列化）**: GitHub-hosted の macOS ランナーは確保待ち（キュー滞留）が最大のボトルネックになりやすく、ジョブを増やすとランナー確保の待機やタイムアウトのリスクがかえって悪化するため、単一ジョブ構成を維持しています。
- **Self-hosted runner の導入**: 端末・OS・ツールチェーンの維持管理やセキュリティ対策に伴う運用コストが高いため採用していません。
- **GitHub-hosted Larger runners（Large ランナー）の利用**: GitHub Team / Enterprise 向けの Organization 機能であり、個人リポジトリ（Team / Organization ではない）では利用できないため採用していません。

## 依存ロック・自動更新・Git フック運用

- **依存ロック同期（手作業時の注意）**:
  - [`mise.toml`](../mise.toml) を更新した後は `mise lock` を実行して `mise.lock` を同期してください（CI で `mise lock --check` を検証）。
  - [`dprint.json`](../dprint.json) のプラグインを追加・更新する際は、`dprint add --checksum` または `dprint config update --yes --minimum-dependency-age P3D` を使用し、固定バージョン＋`@<sha256>` チェックサム形式を維持してください（`test:tasks` で機械検証）。
  - GitHub Actions ワークフローを変更した後は `gh actions-lock` を実行して [`.github/workflows/actions.lock`](../.github/workflows/actions.lock) を同期してください（Dependabot 設定は [`.github/dependabot.yml`](../.github/dependabot.yml) を参照）。
- **ツール自動更新ワークフローの承認**: [`.github/workflows/update-mise.yml`](../.github/workflows/update-mise.yml) および [`.github/workflows/update-dprint.yml`](../.github/workflows/update-dprint.yml) が作成する PR は `GITHUB_TOKEN` 起因のため、CI が自動実行されません。内容を確認のうえ、PR 画面の **Approve and run** を承認して CI を実行してください。
- **Git フック（[`lefthook.yml`](../lefthook.yml)）**:
  - `pre-commit`: ステージ済み差分に対する自動整形・再ステージ（`stage_fixed: true`）を直列実行した後、高速な静的検査・規約チェック・タスク単体テストを並列実行し、コミット時点で不備を検出します。
  - `pre-push`: Python タスクのカバレッジ計測・閾値検証、全体ビルド、`.app` バンドル生成のスモーク確認、およびカバレッジ計測・閾値検証付き Swift 単体テストを順に実行し、実行可能成果物・テスト・カバレッジに問題がないことを push 前に確認します。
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
  - `area/infra`: アーキテクチャ整備・CI/ビルド・配布/署名・開発タスク
  - 上記に加え、既存の種別ラベル（`enhancement`, `bug`, `documentation` 等）および規模ラベル（`effort/S`・`effort/M`・`effort/L`）を併用します。
