---
type: Audit
title: Lean監査の証拠をどう読むか
description: モデル内証明・有限探索・Rust対応・実機確認の違いを具体例で示す。
status: draft
catalog_revision: a7daea0b557cd435c1e55b540392fbdd116348e1
sources:
- id: model-review
  resource: ../../work/formal-models/README.md
  revision: 8c63daa7f8c180af97dff2981c2111f3021ed5e3
  working_tree: modified
  sha256: 6cf3e2c80a4619e0b2222c7e18400499541703da001548dde4f0aacad90f0781
- id: environment-trace
  resource: ../../../../formal/HoiminOracle/HoiminOracle/EnvironmentTrace.lean
  revision: 8c63daa7f8c180af97dff2981c2111f3021ed5e3
  working_tree: clean
- id: environment-histories
  resource: ../../../../crates/hoimin-cli/tests/support/environment_histories.rs
  revision: 8c63daa7f8c180af97dff2981c2111f3021ed5e3
  working_tree: clean
- id: current-initialization
  resource: ../../../../formal/HoiminOracle/HoiminOracle/SchemaMigrationModel.lean
  revision: 97c394760bc02a56be0bfdeb6301257eac80d1c7
  working_tree: modified
  sha256: 2d1710df34ea77b0733ca1fbb5b10bb9d74d93603959cc0e69a24f04decd91f3
- id: schema-internal-fixtures
  resource: ../../../../crates/hoimin-cli/src/session/schema.rs
  revision: 5a8dc6ab7339ca9d5c27948ff62216b0bec19124
  working_tree: clean
  sha256: 4026882d70e8225a1785dee693729079bd8a1e64455408be6070b077e4dc66da
- id: schema-admission-matrix
  resource: ../../../../crates/hoimin-cli/tests/lean_schema_migration_oracle.rs
  revision: b58cc4faa328f76885a8cab2e81703fc665e61a8
  working_tree: clean
  sha256: 1ef130031dd2180e712312e2e25e1c9c1fa3956ef439ad1ce5de9d3e75158804
- id: development
  resource: ../../guides/contributing.md
  revision: a7daea0b557cd435c1e55b540392fbdd116348e1
  working_tree: clean
- id: state
  resource: ../../work/reports/2026-08-09-lean-state-machine-oracle.md
  revision: a7daea0b557cd435c1e55b540392fbdd116348e1
  working_tree: clean
- id: migration
  resource: ../../work/reports/2026-08-11-lean-schema-migration-concurrency-audit.md
  revision: a7daea0b557cd435c1e55b540392fbdd116348e1
  working_tree: clean
- id: cleanup
  resource: ../../work/reports/2026-09-08-issue-342-resource-audit.md
  revision: a7daea0b557cd435c1e55b540392fbdd116348e1
  working_tree: clean
- id: ownership
  resource: ../../work/reports/2026-09-07-issue-363-session-ownership.md
  revision: a7daea0b557cd435c1e55b540392fbdd116348e1
  working_tree: clean
- id: ci
  resource: ../../work/reports/2026-09-08-issue-369-lean-ci-audit.md
  revision: a7daea0b557cd435c1e55b540392fbdd116348e1
  working_tree: clean
---

# 証明・探索・対応試験・実機確認

hoiminのLean監査では、モデル内の性質を証明する作業と、Rust実装をそのモデルと比較する作業を分ける。Rustとの比較には、Leanが生成した期待値付きの事例集（corpus）と、各事例を実装の入力へ変換して結果を観測するテストコード（adapter）を使う。[^development]

| 確認方法 | 確認すること | 残る確認事項 |
| --- | --- | --- |
| Leanの定理 | 明示したモデルと仮定で性質が成立すること | Rust・OS・DBの実装とモデルの一致 |
| 有限探索・壊したモデルとの比較 | 指定した深さ・イベント集合での反例と、検査が誤りを見つける能力 | 範囲外の長さ・入力・実行順序 |
| Rust adapterとcorpus | 同じ前提を構成できる事例で公開APIの観測が一致すること | adapterが強制できない内部の実行時刻や未列挙の入力 |
| 実機確認 | 実行した版・OS・設定での結果 | 別OS・別の資源制御方式・未実行の負荷条件 |

公開 API と比較するケースは `strict`、実装内部のテスト用フックで前提を構成して比較するケースは `internal-fixture`、モデル内で確認するケースは `model-only` と記録する。[^state][^migration][^schema-internal-fixtures]

# Quint の履歴を再生する範囲

環境管理の10モデルでは、Quint の実行設定から履歴名と遷移数の上限を生成する。サンプルと固定シナリオでは上限が異なる場合がある。Lean は各状態から次の状態を独自に計算し、該当する遷移が一つに決まることを確かめる。固定シナリオでは、同じ長さの別の履歴に差し替えても検出できるように、操作の順序も照合する。[^model-review][^environment-trace]

Rust はこのうち7モデルで履歴一覧と長さを検査する。環境選択と監督処理では全履歴を再生する。他の5モデルでは、テストで実行順を制御できるシナリオを選ぶ。Lean が再生した履歴数だけでは、Rust で確認した範囲は分からない。[^environment-histories][^model-review]

# 監査ごとに異なる前提

状態機械の監査では、後始末（cleanup）の完了待ち中に二度目の停止要求を受けると、保留中の後処理要求を処理待ちから外し、別のIDで出し直す不具合を見つけた。修正後は元の後処理要求とIDを保持し、14件のstrictケースが一致した。モデル側の証明は一回の遷移に関する性質や、個別に定めた実行履歴を対象とし、到達可能な全履歴に対する帰納証明は行っていない。[^state]

スキーマ移行では、公開APIから実行順序を固定できるかが問題になる。`forced_stale_reread` は、二つの接続が古い版を読んでから書込み権限を取る順序を公開APIで強制できないため、model-onlyに分類した。同時にopenが成功した結果だけでは、その順序で動いたとは確認できない。[^migration]

Issue #882で旧session DBの移行対応を終了した。
上記は2026-08-11の監査範囲の説明である。
現行の同名モデルと事例集は、schema 5 の直接初期化と未対応版の拒否を扱う。公開 API の48件のうち42件は、版・`application_id`・テーブル構成の組み合わせを比較する。拒否された DB と付随ファイルはバイト単位で比較する。[^current-initialization][^schema-admission-matrix]

書き込みロック取得後の版の再確認と `SQLITE_FULL` 後の巻き戻しは、実際の SQLite を使う `internal-fixture` で比較する。過去の抽象的な巻き戻し事例は `model-only` の記録として残す。[^schema-internal-fixtures]

資源の後始末を扱う監査では、真偽値による抽象モデルと、独立した内部Rust試験を組み合わせている。strictな対応試験や生成corpusによる比較はなく、モデルの成功とRust試験の成功はそれぞれの証拠として読む。[^cleanup]

実行結果の保存・再利用を担うsessionの所有権監査では、有限探索に含めた操作の集合に、再開時の結果検索（lookup）がない。lookupの根拠は別の定理、固定したcorpus、意図的に壊したモデルの検出結果にある。探索が安全と判定しただけでは、lookupについて説明できない。[^ownership]

# Lean実行の資源条件

開発資料は、Leanのビルド、corpusの再生成結果との一致検査、意図的に壊したモデルを見分ける感度検査を直列で行うと定める。各コマンドは時間とメモリを監視する資源guardを通す。実行時には現在の開発資料とCI設定を参照し、過去の報告にある対象数や時間上限をそのまま使わない。[^development]

CI監査報告には、キャッシュなしのビルドでのRSS（常駐メモリ）制限到達、予算統計の起動時評価による時間切れ、その後の修正と追試が記録されている。いずれも実行環境の制約を調べた記録であり、モデルと実装の意味上の不一致とは区別されている。[^ci]

# このページの確認範囲

Issue #1290 では、`0bf9413f` と変更後の環境破棄・wheel 配置モデルを比較した。既存67定理の型と使用公理が一致した。Quint のローカル検証はシミュレーションと固定シナリオで行い、wheel の TLC 検査は含めていない。Lean の事例集と Rust・Python の対応試験の結果は比較記録にまとめた。[^model-review]

その他の監査結果は過去の記録に基づく。成功結果を参照する際は、元報告に記載された版と環境を使う。

モデルの前提、観測する公開APIの結果、adapter、探索深さ、操作の集合、資源制御の実装が変わったら更新する。[progress入力](progress-input.md)は、読取り処理の修正に伴って既存テストデータの分類も見直した例である。

[^model-review]: [本体と配布のモデル、変更前後の比較と再実行手順](../../work/formal-models/README.md)。
[^environment-trace]: [Lean による遷移の復元と照合](../../../../formal/HoiminOracle/HoiminOracle/EnvironmentTrace.lean)。
[^environment-histories]: [Rust で再生する環境管理の履歴](../../../../crates/hoimin-cli/tests/support/environment_histories.rs)。
[^development]: [development.md](../../guides/contributing.md)。
[^state]: [2026-08-09-lean-state-machine-oracle.md](../../work/reports/2026-08-09-lean-state-machine-oracle.md)。
[^migration]: [2026-08-11-lean-schema-migration-concurrency-audit.md](../../work/reports/2026-08-11-lean-schema-migration-concurrency-audit.md)。
[^cleanup]: [2026-09-08-issue-342-resource-audit.md](../../work/reports/2026-09-08-issue-342-resource-audit.md)。
[^ownership]: [2026-09-07-issue-363-session-ownership.md](../../work/reports/2026-09-07-issue-363-session-ownership.md)。
[^ci]: [2026-09-08-issue-369-lean-ci-audit.md](../../work/reports/2026-09-08-issue-369-lean-ci-audit.md)。

[^current-initialization]: [現行session初期化モデル](../../../../formal/HoiminOracle/HoiminOracle/SchemaMigrationModel.lean)。
[^schema-internal-fixtures]: [SQLite のロック取得と容量不足を構成する内部テスト](../../../../crates/hoimin-cli/src/session/schema.rs)。
[^schema-admission-matrix]: [SQLite の受理条件を公開 API で比較するアダプター](../../../../crates/hoimin-cli/tests/lean_schema_migration_oracle.rs)。
