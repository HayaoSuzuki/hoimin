---
type: Decision
title: 隔離コピーと状態遷移の設計
description: 元ソースへの変異適用を避け、状態遷移と入出力をcrateごとに分離する設計を説明する。
status: draft
catalog_revision: a7daea0b557cd435c1e55b540392fbdd116348e1
sources:
- id: issue-966-copy
  resource: ../../../../crates/hoimin-cli/src/workspace/copy.rs
  revision: 229ce38535142958ab75aa1b0462d8be37dbf77e
  working_tree: modified
  sha256: d9cdd033e8b3b770c59ea3f1014ca216d4e4a004118af74676e3ec344532eed8
- id: issue-966-tests
  resource: ../../../../crates/hoimin-cli/src/workspace/copy/grant_tests.rs
  working_tree: untracked
  sha256: c707105b21724059d5a16381d83142f0cb205c4d54c4e3ccecff300f44575c0a
- id: issue-966-record
  resource: ../../work/maintenance/2026-10-17-issue-966.md
  working_tree: untracked
  sha256: cb53d6166cfe5bff6452f9367780465b1e95f8ffeb99f529d752cefdc856f57e
- id: c4-runtime-views
  resource: ../../architecture/c4-model.md
  revision: fdf299604cc995ef4c501670104b4ee52eb04cbd
  working_tree: clean
  sha256: 2b785ebbb17576cd58b55ef84553f0b16b207633197129b6608db3e00bf7fffa
- id: relative-path-policy
  resource: ../../../../crates/hoimin-core/src/relative_path.rs
  working_tree: untracked
  sha256: 86f995f1ab938411b3a942d46ef3309c40ec7a0e74b05465cadb0fcdfd0f1882
- id: workspace-path-selection
  resource: ../../../../crates/hoimin-cli/src/workspace/mod.rs
  revision: b87a5a4a68d628679ac501573894fedb7149d5b6
  working_tree: modified
  sha256: 11c1696fc03fcf75f20359a788bcbf27d20b7dab10ba180ecca64e2ed6437d7f
- id: portable-file-reader
  resource: ../../../../crates/hoimin-cli/src/source_file/reader.rs
  revision: d153ffb6896174b5515416b08c3a97b9745eb03a
  working_tree: clean
  sha256: 9f7b840fb5d22ea95036d882e9cd1b462221471a54e3dace5e9e3f7cf8123238
- id: candidate-path-policy
  resource: ../../../../crates/hoimin-core/src/candidate.rs
  revision: b87a5a4a68d628679ac501573894fedb7149d5b6
  working_tree: modified
  sha256: 0a03dc4eb5d5e1bcfcd96bb167e9818a30144f7634ecf8ba941b2596b3d94d7e
- id: candidate-path-tests
  resource: ../../../../crates/hoimin-core/tests/candidate_policy.rs
  revision: b87a5a4a68d628679ac501573894fedb7149d5b6
  working_tree: modified
  sha256: 876febae6c90fcbdc18e79d97ba1179fa5553871d1369d95f85405041d663d1e
- id: workspace-path-policy
  resource: ../../../user/guides/usage.md
  revision: 5a45bdc3bd444771c4c57e30fe211f174850ce93
  working_tree: untracked
  sha256: 6894a34743882cc26fdd1f39cb536c94dfc20d5f1dcf33b3cb7f3da9b13e6bef
- id: workspace-path-implementation
  resource: ../../../../crates/hoimin-cli/src/workspace/root.rs
  revision: b87a5a4a68d628679ac501573894fedb7149d5b6
  working_tree: modified
  sha256: 3b65378aca980b10180bc4edc4fa0ae5e166b6ae170c9f7655f163df6ec31ed2
- id: workspace-path-tests
  resource: ../../../../crates/hoimin-cli/tests/workspace_handler.rs
  revision: a3b78d913f57ffc89edf753f6ae36bd940873f1e
  working_tree: clean
- id: workspace-path-e2e
  resource: ../../../../crates/hoimin-cli/tests/run_e2e.rs
  revision: a3b78d913f57ffc89edf753f6ae36bd940873f1e
  working_tree: clean
- id: issue-466-revalidation
  resource: ../../work/reports/2026-09-14-issue-466-revalidation.md
  working_tree: untracked
  sha256: 75fd46a6a0e5fac58f369fb837d571388ddb46969b1458139caa7fbde1b3f0d1
- id: issue-466
  resource: ../../work/designs/2026-09-14-issue-466-retired-blank-line-discovery-design.md
  revision: 8b33167a049e3cae0fc05e96ccf2253c660b7023
  working_tree: modified
  sha256: dfa895dc4f91c1b8a912112008488426525d26376d7e09d397a6f65cbae8d8db

- id: issue-477
  resource: ../../work/designs/2026-09-11-issue-477-import-roots-design.md
  working_tree: untracked
  sha256: a30ed5f129c635e75431212d590171ab03e5973640a4d6624775ee43fd81dcdd

- id: issue-465
  resource: ../../work/designs/2026-09-11-issue-465-retired-discovery-design.md
  working_tree: untracked
  sha256: 7efd3035a37d38c95404f12774387450f94dc0be0a69af1da905056df54cedf6

- id: issue-462
  resource: ../../work/designs/2026-09-11-issue-462-retired-reader-design.md
  working_tree: untracked
  sha256: d60d84425e841eeca29a40a71a9b73a18be18a43e0a306b149add1f7c029b2b0
- id: initial
  resource: ../../work/designs/2026-07-18-python-mutation-tool-design.md
  revision: a7daea0b557cd435c1e55b540392fbdd116348e1
  working_tree: clean
- id: migration
  resource: ../../work/designs/2026-07-19-remove-python-libcst-design.md
  revision: a7daea0b557cd435c1e55b540392fbdd116348e1
  working_tree: clean
- id: core
  resource: ../../../../crates/hoimin-core/Cargo.toml
  revision: fdf299604cc995ef4c501670104b4ee52eb04cbd
  working_tree: clean
  sha256: f13f0f6845526fd90160e523a794b12f4436af6d46d3408c2862072f1d05347a
- id: machine
  resource: ../../../../crates/hoimin-core/src/machine.rs
  revision: fdf299604cc995ef4c501670104b4ee52eb04cbd
  working_tree: clean
  sha256: 39465adc9a578a5478c8b1bb6e4ce06fcd94ca018200a497b779167e215abcaf
- id: analyzer
  resource: ../../../../crates/hoimin-python/src/lib.rs
  revision: 5033e1bb74c4b01c66dc86c3c9f70fc1b8bf11ee
  working_tree: clean
  sha256: 07cb1fee8759b7b20d738e9533998c06e1c5679e744061265d5da4394a40be3e
- id: issue-484
  resource: ../../work/designs/2026-09-11-issue-484-metrics-destinations-design.md
  working_tree: untracked
  sha256: b146daf296d69374ad01ac86d5a5becd30b721b1983d5a54507cd0f1750ef3e7
- id: issue-984-c4
  resource: ../../architecture/c4-model.md
  revision: fdf299604cc995ef4c501670104b4ee52eb04cbd
  working_tree: clean
  sha256: 2b785ebbb17576cd58b55ef84553f0b16b207633197129b6608db3e00bf7fffa
- id: source-file-boundary
  resource: ../../../../crates/hoimin-cli/src/source_file.rs
  revision: d153ffb6896174b5515416b08c3a97b9745eb03a
  working_tree: clean
  sha256: 50d4f421b2a18cd3f33d98049a30cd949f38ef5e5805e196252adccf4ba60654
- id: cli-oracle-config
  resource: ../../../../crates/hoimin-cli/tests/support/exception_hierarchy_config.rs
  revision: d153ffb6896174b5515416b08c3a97b9745eb03a
  working_tree: clean
  sha256: 30e03ab23839b3315f8144ed43d83f2812e7eaad0f814ad205398404952a3474
- id: workspace-allocation-probe
  resource: ../../../../crates/hoimin-cli/tests/support/workspace_metadata_probe.rs
  revision: d153ffb6896174b5515416b08c3a97b9745eb03a
  working_tree: clean
  sha256: 5723c28aac8503dfa72f374437977392e701f2f477aa0a6f9fc3ffe934d4f206
---

# Current C4 views

The [C4 architecture views](../../architecture/c4-model.md) describe the runtime
at the recorded PR #1105 source revision: system context, application and data
containers, execution components, selected core types, and a successful-run
sequence. They distinguish the linked Rust crates from runtime containers and
the external test command from the in-process analyzer. This is source-based
architecture documentation, not new runtime, platform or model-proof evidence.[^c4-runtime-views]

[^c4-runtime-views]: [hoimin through the C4 model](../../architecture/c4-model.md).

The successful-run sequence now includes worker restoration between a successful
baseline and discovery. The accepted reset completion permits the next phase;
baseline report acknowledgement is independent. Ordered verification continues
with its budget check after the same boundary. Explicit candidate-ID verification
skips this budget observation. The diagram remains an
abbreviation; the [runtime contract](runtime-lifecycle.md#baseline-restoration-gates-dispatch-issue-984)
records failure and stop ownership.[^issue-984-c4]

[^issue-984-c4]: [Execution sequence with baseline restoration](../../architecture/c4-model.md).


# Workspace allowance ownership

`WorkspacePlan.aggregate_bytes` owns the immutable planned allowance.
`PlanState.reservation` stores only an optional reservation ID: the first valid
grant binds the plan, including when the allowance is zero. Grant validation
checks preflight identity, worker range, planned allowance and bound reservation
in that order, then claims the worker slot. The reservation no longer stores a
second allowance or repeats its comparison.[^issue-966-copy]

The state mutex still protects initial binding, worker admission and first grant
publication. `CopyAllowance.granted` publishes that grant to copies, while
`charged` tracks their dynamic usage. Failed materialization releases the worker
slot and partial charges but retains the reservation; another reservation is
rejected and the same one may retry. These responsibilities have distinct owners
and require no compatibility state.[^issue-966-copy]

The finite grant tests cover zero allowance and rejection precedence. A bounded
property test keeps each plan's allowance fixed and compares requests against
an independent accepted-input history. The [implementation record](../../work/maintenance/2026-10-17-issue-966.md)
records current execution evidence and its platform and Lean-oracle limits;
it does not claim a new formal proof of concurrent filesystem behavior.[^issue-966-tests][^issue-966-record]

[^issue-966-copy]: [Workspace plan and copy accounting](../../../../crates/hoimin-cli/src/workspace/copy.rs).
[^issue-966-tests]: [Grant admission tests](../../../../crates/hoimin-cli/src/workspace/copy/grant_tests.rs).
[^issue-966-record]: [Issue #966 implementation and verification](../../work/maintenance/2026-10-17-issue-966.md).

# 作業コピーへの変異適用

hoiminの初期設計では、一時領域に作ったテスト実行用のコピー（worker）へソースの変異を適用する方式を採用した。元の作業ツリーを書き換えて後で戻す方式では、強制終了によって復元処理が動かず、変異したソースが残るおそれがある。コピーを使う方式は、この復元処理への依存を避けるための判断だった。[^initial]

別案として、実行時に選べる複数の変異を一つのソースへ埋め込む方式も検討した。こちらは例外発生時の呼出し履歴やモジュール実行の意味への影響が課題となり、初版の対象外とした。[^initial]

# 作業コピーのファイル名

Linux/macOSの作業コピーでは、ファイル名とディレクトリ名に `:` を許可する。従来は変異候補と共通のパス検査を使っていたため、`.dockerfiles/appconfig/app:env:conf-sample` のようなテスト対象外のファイルでも、コピー準備中に拒否してbaseline前に停止していた。コミット `a3b78d9` で作業コピー用の検査を分離した。Windowsではドライブ指定や代替データストリームとしての解釈を防ぐため、引き続き `:` を拒否する。空要素、`.`、`..`、絶対パス、バックスラッシュ、NULも作業コピーのパスとして拒否する。[^workspace-path-policy][^workspace-path-implementation]

許可されたファイルはコピー、workerの復元、原本変更検出の対象となる。テストに不要なら `--exclude '.dockerfiles/**'` で明示的に除外できる。変異候補とfingerprint入力には、従来のOS共通のパス制約を適用する。[^workspace-path-policy][^workspace-path-tests]

パスの字句検査はcoreの `RelativePathPolicy` に集約する。空要素、`.`、`..`、絶対パス、バックスラッシュ、NULの拒否は共通とし、`Portable` はさらに `:` を拒否する。`UnixWorkspace` は `:` を許可する。workspaceはOSに応じて方針を一度選び、ファイル操作と除外指定の検査で共有する。両方の方針を同一環境でテストするため、Windows向けのコロン拒否規則もmacOS上で検査できる。ただし、これはWindowsのファイル操作を実行する検証ではない。[^relative-path-policy][^workspace-path-selection]

解析器・Git・fingerprintの読取りは、`Portable` を適用する `PortableFileReader` を通す。ファイル操作を担当する `WorkerRoot` はworkspace内部だけで使い、呼び出し元にportable用の検査を要求しない。変異候補と保存形式の検査に使う既存の `normalized_relative_path` も同じ方針へ委譲する。これにより、字句検査の共通部分と利用箇所ごとの許可範囲を分ける。字句検査だけでファイルシステム上の包含関係は保証できないため、ディレクトリハンドルを基準にした操作とsymlinkの拒否はファイル操作層で継続する。[^portable-file-reader][^relative-path-policy][^candidate-path-policy][^workspace-path-implementation]

NULの拒否も共通化した。従来の変異候補検査がNULを含むパスを受理することを回帰テストで確認し、共通検査への委譲後に拒否することを確認した。変異候補とfingerprintの `:` 制約を今回緩めないのは、候補ID・保存形式・入力選択の互換性に変更を広げないためである。これらの形式で対応範囲を広げる場合は、作業コピーとは別に契約を検討する。[^candidate-path-policy][^candidate-path-tests]

2026-10-01にmacOSで、追加した回帰テスト3件の修正前の失敗と修正後の成功を確認した。対象は `colon_paths_are_copied_restored_and_checked_for_original_changes`、`colon_paths_can_be_explicitly_excluded_from_copy_and_integrity_checks`、`baseline_and_mutants_can_read_colon_named_workspace_fixtures` である。コピー・復元・原本変更検出・明示除外と、実際のCLI経由でのbaselineおよび変異テストからのファイル読取りを確認した。LinuxとWindowsでは今回実行していない。パス検査やOS別のファイル操作を変更した場合は、この境界と回帰テストを再確認する。[^workspace-path-tests][^workspace-path-e2e]

# 状態遷移と入出力の分離

制御を担当する `hoimin-core` は、状態と完了通知（event）を受け取り、次の状態と実行要求（effect）を返す。入出力を担当する `hoimin-cli` はその要求を実行し、完了通知をcoreへ返す。この分離によって、状態遷移の判断をファイル操作やプロセス起動から独立して扱う。[^initial]

現在の実装にも状態遷移関数 `transition` があり、coreの通常依存にはTokio・SQLite・OS API用のcrateを置いていない。これはカタログ作成時にコードと依存宣言を読んで確認した結果である。[^core][^machine]

| 構成要素 | 担当する処理 |
| --- | --- |
| core | 状態遷移、実行要求の識別、結果分類、予算と終了判断 |
| target / analyzer | ファイルシステム・Gitからの対象選択、Python構文からの候補生成 |
| workspace / process | コピー、指定バイト範囲の変更、テスト起動、復元、資源制御 |
| report / session | 結果出力、SQLite保存、互換性の判定と再利用 |

この表は初期設計に記された分担を示す。実行順序や例外処理の正しさは、各処理に対応する試験・監査で確認する必要がある。[^initial]

# Rust解析器への移行

2026-07-18の初期設計にはLibCSTヘルパーが登場する。その翌日の移行設計では、解析専用のPythonコードとLibCSTを撤去する方針を定めた。現在の解析器では、Rust内でRuffの構文解析器と抽象構文木（AST）を使う。[^migration][^analyzer]

したがって、初期設計にあるヘルパー起動や版取得は現行手順として使えない。利用者が指定するテストコマンドでPythonを起動することと、hoiminの解析器がPythonに依存することも区別する。[^migration]

# 廃止したRust関数探索

Issue #465 の関数取りこぼしは、Rustの関数を正規表現で列挙してcargo-mutantsの候補を絞るPython製開発ツールの問題だった。コミット `2f27e2a` で探索処理と候補フィルタを含む連携全体が削除されている。今回、その削除が作業対象に含まれること、現行の呼出し元が残っていないこと、開発スキルの契約テスト3件の成功を確認した。既存の機能削除による解消であり、新しいRust構文解析器を実装したものではない。Pythonソースを解析する現行hoiminのRust実装とは対象が異なる。[^issue-465]

Issue #466 の空行数に対する処理時間増加も、同じ開発ツールの正規表現によるRust関数探索で発生していた。履歴上の `_FUNCTION` は改行を含む `\s` で始まり、ファイル全体への `findall` が候補数の検査より先に完了する構造だった。コミット `2f27e2a` はこの探索処理、コマンド入口、補助パッケージを削除している。現行ツリーで削除コミットの包含、対象ファイルと呼出し元の不在、cargo-mutantsを実行しない開発方針を確認した。これは既存の削除による解消であり、正規表現の修正版や新しい性能測定ではない。将来Rust mutation discoveryを再導入する場合は、構文の対応範囲、時間予算の確認点、固定時間閾値に依存しない入力規模試験を改めて設計する。[^issue-466]

# 廃止した開発ツールの不具合

Issue #462 のFIFO読取り停止は、Pythonで実装されていたRust mutation testing用の開発ツールに関するものだった。コミット `2f27e2a` で読み取り関数・探索処理・コマンド入口が削除されており、現在の開発手順もcargo-mutantsを実行しない方針である。今回、削除コミットが作業対象に含まれること、現行ツリーに呼出し元が残っていないこと、現行スキルの契約テスト3件の成功を確認した。これは既存の機能削除による解消であり、現行Rust実装全体のFIFO安全性を示す検証ではない。[^issue-462]

# コピー方式で防げる変更の範囲

コピー方式で避けるのは、元ソースへ変異を適用する操作である。任意の出力先や子プロセスによる変更まで防ぐ設計とは読み取れない。[境界監査](../audits/boundary-2026-09.md)では、metrics出力先と元ソースが重なる場合を別の問題として記録している。

Issue484の設計では、選択済みソースや明示fingerprint入力、使用中のsessionとmetrics出力先が衝突する場合をbaseline前に拒否する。renameで置き換えるディレクトリエントリを比較し、別のhardlinkやsymlinkの参照先を同一視しない。衝突を拒否した後の最終出力も保護の対象とする。[^issue-484]

保存先の同一性を確定できない場合は、実行結果を維持してmetricsの保存を見送り、終了時に `metrics.write` で通知する。未作成の親ディレクトリや対応範囲外の別名もこの扱いとし、既知の衝突をbaseline前に拒否する場合と区別する。[^issue-484]

crateの依存、実行要求と完了通知、コピーへの変異適用、解析器の起動方法を変更したら、このページを見直す。終了処理の条件は[状態・終了処理](runtime-lifecycle.md)、検証の根拠は[Leanの証拠範囲](../audits/lean-evidence.md)で確認できる。

# 変異対象とimport rootの分離

Issue 477では、path-only `.pth` に登録した元のsrcディレクトリがworkerより先にimportされる問題を扱う。`--import-root src` はworkerのimport探索先を明示し、`--file`・`--line` の候補範囲を広げない。worker root、明示したimport root、source root、継承PYTHONPATHの順序を保つ。指定ディレクトリがコピーに存在しない場合はbaseline前に拒否する。正規パッケージのpath-only `.pth` を検証対象とし、独自finderや環境変数を無視するPython起動まで保証しない。[^issue-477]

[^initial]: [2026-07-18-python-mutation-tool-design.md](../../work/designs/2026-07-18-python-mutation-tool-design.md)。
[^workspace-path-policy]: [利用方法](../../../user/guides/usage.md)。
[^workspace-path-implementation]: [workspace/root.rs](../../../../crates/hoimin-cli/src/workspace/root.rs)。
[^workspace-path-tests]: [workspace_handler.rs](../../../../crates/hoimin-cli/tests/workspace_handler.rs)。
[^workspace-path-e2e]: [run_e2e.rs](../../../../crates/hoimin-cli/tests/run_e2e.rs)。
[^migration]: [2026-07-19-remove-python-libcst-design.md](../../work/designs/2026-07-19-remove-python-libcst-design.md)。
[^core]: [Cargo.toml](../../../../crates/hoimin-core/Cargo.toml)。
[^machine]: [machine.rs](../../../../crates/hoimin-core/src/machine.rs)。
[^analyzer]: [hoimin-python/src/lib.rs](../../../../crates/hoimin-python/src/lib.rs)。

[^issue-484]: [2026-09-11-issue-484-metrics-destinations-design.md](../../work/designs/2026-09-11-issue-484-metrics-destinations-design.md)。

[^issue-477]: [2026-09-11-issue-477-import-roots-design.md](../../work/designs/2026-09-11-issue-477-import-roots-design.md)。

[^issue-465]: [2026-09-11-issue-465-retired-discovery-design.md](../../work/designs/2026-09-11-issue-465-retired-discovery-design.md)。

[^issue-466]: [2026-09-14-issue-466-retired-blank-line-discovery-design.md](../../work/designs/2026-09-14-issue-466-retired-blank-line-discovery-design.md)。

[^issue-462]: [2026-09-11-issue-462-retired-reader-design.md](../../work/designs/2026-09-11-issue-462-retired-reader-design.md)。

# Issue #466 の再確認（2026-09-14）

基準コミット `8b33167` で削除と先行PR #527の包含、現在の呼出し元の不在を再確認した。受け入れ条件4項目は連携の廃止により対象外となる。`tools/performance_shapes.py` は現在存在するため、ディレクトリ全体の不在を判定条件にしない。今回の確認は構文互換性や性能改善の実測を保証しない。[^issue-466-revalidation]

[^issue-466-revalidation]: [Issue 466 retirement revalidation and self-review](../../work/reports/2026-09-14-issue-466-revalidation.md)。

[^relative-path-policy]: [crates/hoimin-core/src/relative_path.rs](../../../../crates/hoimin-core/src/relative_path.rs)。

[^workspace-path-selection]: [crates/hoimin-cli/src/workspace/mod.rs](../../../../crates/hoimin-cli/src/workspace/mod.rs)。

[^portable-file-reader]: [Portable source reader](../../../../crates/hoimin-cli/src/source_file/reader.rs)。

[^candidate-path-policy]: [crates/hoimin-core/src/candidate.rs](../../../../crates/hoimin-core/src/candidate.rs)。

[^candidate-path-tests]: [crates/hoimin-core/tests/candidate_policy.rs](../../../../crates/hoimin-core/tests/candidate_policy.rs)。


## Budget projection

`hoimin-core` owns the timeout types, automatic timeout and budget projection.
The run machine compares capacity with the remaining budget and waits for
acknowledgement of any warning before starting analysis. The CLI uses the
core timeout policy when reducing tests. See [budget projection](../budget-projection.md)
and the [crate dependency graph](../../architecture/c4-model.md).[^c4-runtime-views]

## Shared file access and test-support ownership (PR #1105)

The CLI's `source_file` module owns capability-relative parent traversal and
regular-file reads, with `SourceFileError` and `PortableFileReadError` for read
consumers. Analysis, Git selection, fingerprints, plan/verify and review use this
boundary without importing `WorkerRoot` or `WorkspaceError`. Workspace operations
retain mutation, restoration and cleanup authority and adapt shared access errors
to their own type. Both paths use the same no-follow opening primitives, including
the native Windows handle-relative opener.[^source-file-boundary][^portable-file-reader]

Byte budgets come from the opened descriptor for ordinary source reads; callers
can impose a separate fixed cap through bounded reads. These limits neither
create an atomic filesystem snapshot nor impose a filesystem I/O deadline. The
C4 views separate this source boundary from workspace lifetime ownership and
from the core's pure execution decisions.[^source-file-boundary][^portable-file-reader][^c4-runtime-views]

CLI oracle adapters construct execution configuration in CLI test support. The
shared Python corpus helper supplies cases and expectations without depending on
`RunConfig`. Live allocation regression tests compile their probe from
`tests/support`; the earlier probe under `docs/development/work/maintenance` remains historical
measurement evidence and is not their source dependency. This separation adds
no runtime container or crate dependency.[^cli-oracle-config][^workspace-allocation-probe]

[^source-file-boundary]: [Shared capability-relative file access](../../../../crates/hoimin-cli/src/source_file.rs).
[^cli-oracle-config]: [CLI oracle configuration](../../../../crates/hoimin-cli/tests/support/exception_hierarchy_config.rs).
[^workspace-allocation-probe]: [Maintained allocation probe](../../../../crates/hoimin-cli/tests/support/workspace_metadata_probe.rs).
