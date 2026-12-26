---
type: Contract
title: session所有権とレポートの検証
description: 保存・復旧の権限、スキーマ移行、結果の生成側と読取り側の検証責務を整理する。
status: draft
catalog_revision: 6e9f34cf4ef6c3930ebca53b96034e446a0c992b
sources:
- id: zstandard-contract
  resource: ../../../../formal/quint/README.md
  revision: 3227a61630959aa6f2a6f65bb185bb2607135e6f
  working_tree: clean
  sha256: aebdec878253ce7357d6b2bf2eff7b68eb27c9eb123865785ae5584de1460949
- id: zstandard-reader
  resource: ../../../../crates/hoimin-cli/src/artifacts/report_archive.rs
  revision: 3227a61630959aa6f2a6f65bb185bb2607135e6f
  working_tree: clean
  sha256: 479bcff3efb3884df89222393143c8ac31c33aa8816b3fa628aca93245c5e162
- id: zstandard-writer
  resource: ../../../../crates/hoimin-cli/src/report/archive.rs
  revision: 3227a61630959aa6f2a6f65bb185bb2607135e6f
  working_tree: clean
  sha256: def353f294cf042894182aa3e47fe88427774403537f175f15d392fc9a54efa9
- id: local-exit-implementation
  resource: ../../../../crates/hoimin-core/src/report.rs
  revision: 1d192acf04de8983697c76ba2e4344965bb359a3
  working_tree: clean
  sha256: b05effca875352062dcc58b2e71c7421ec9ab1a44170a933e7fc4e925a7a96c4
- id: local-exit-model
  resource: ../../../../formal/HoiminOracle/HoiminOracle/MutationScoreExitPolicyModel.lean
  revision: 1d192acf04de8983697c76ba2e4344965bb359a3
  working_tree: clean
  sha256: 48530b2e41ad3b0bfa3041419b382b530804f8eaf461f7fafd9636abf39451ff
- id: local-exit-proofs
  resource: ../../../../formal/HoiminOracle/HoiminOracle/MutationScoreExitPolicyProofs.lean
  revision: 1d192acf04de8983697c76ba2e4344965bb359a3
  working_tree: clean
  sha256: e5e4921ca8140a74ad2be4a9f16784804dee1bd5812d043986be35d3767a0242
- id: local-exit-correspondence
  resource: ../../../../crates/hoimin-core/tests/lean_mutation_score_exit_policy_oracle.rs
  revision: 1d192acf04de8983697c76ba2e4344965bb359a3
  working_tree: clean
  sha256: e9e8d2cca8ea875b2bc0d8cf79e4ce9bc23b1c6972127d7c731465a0fec65925
- id: local-exit-policy
  resource: ../../../user/guides/usage.md
  revision: 1d192acf04de8983697c76ba2e4344965bb359a3
  working_tree: clean
  sha256: 04408b018d7fb26baa5e2cf184a95ca84df7e7498cc9c61c69881ae3f06efa06
- id: issue-1089-plan
  resource: ../../../../crates/hoimin-cli/src/plan.rs
  revision: 5064140df8e8f24df42045664d72dbf887ef8372
  working_tree: modified
  sha256: e34591c735a58bd8ca351e275c854bb54fe7a0a0f5124777bd10f15d3a5e9a6b
- id: issue-1089-mutation
  resource: ../../../../crates/hoimin-cli/src/workspace/mutation.rs
  revision: 5064140df8e8f24df42045664d72dbf887ef8372
  working_tree: modified
  sha256: 955b4304f5b6fae66eca93581a4eabff3f7f6f028d1bb46baf88eab8d1064dfa
- id: issue-1085-admission
  resource: ../../../../crates/hoimin-cli/src/session/schema.rs
  revision: 11eb28d3ff43c441c3aabc78cd7fa6d7d0c72493
  working_tree: modified
  sha256: 416c1a569781ec3eaf11569cc4c210769f1a698cbff155041d003d0ba571831b
- id: issue-1085-links
  resource: ../../../../crates/hoimin-cli/src/file_links.rs
  revision: 11eb28d3ff43c441c3aabc78cd7fa6d7d0c72493
  working_tree: modified
  sha256: 6492447baf8846938a6fdd1442523e352ca9a9b826e8c29322010ca041be17b5
- id: issue-1083-plan
  resource: ../../../../crates/hoimin-cli/src/plan.rs
  revision: 6ad22aaa87c6298f8c84e3a2c00cbd016cf0b7db
  working_tree: modified
  sha256: 84c5774eacf043f9ddba81631484639af866a72cfcecac0cfc18719f780e61b9
- id: issue-1083-store
  resource: ../../../../crates/hoimin-cli/src/review/store.rs
  revision: 6ad22aaa87c6298f8c84e3a2c00cbd016cf0b7db
  working_tree: modified
  sha256: e55ff07f3b422d81e515312a0714723c26488b2124b6c061e1f9c8cca42bd085
- id: issue-1077-admission
  resource: ../../../../crates/hoimin-cli/src/review/store.rs
  revision: 12b34294ba2f61cd6b26425695b9ff08ed289875
  working_tree: modified
  sha256: 2ba3f3f8acd7f0e6afbaa715af20b2b175dc66fb4e7e222f533d50a644896212
- id: issue-1078-borrow
  resource: ../../../../crates/hoimin-cli/src/review/mod.rs
  revision: 12b34294ba2f61cd6b26425695b9ff08ed289875
  working_tree: modified
  sha256: 84a821117d03f5c7e8c1472829fd61a0ecd1ad2aa10e507191c9b892284663a4
- id: issue-1073-correspondence
  resource: ../../../../formal/HoiminOracle/HoiminOracle/SchemaMigrationCases.lean
  revision: 03c7e00fc2087fa87c3c0ee9ab9f70c766fc6956
  working_tree: modified
  sha256: dad6aeb5e49b0071758e611814942697b968f036ec4de0001dbcb64d95c5a37f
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
- id: issue-1073-schema
  resource: ../../../../crates/hoimin-cli/src/session/schema.rs
  revision: 03c7e00fc2087fa87c3c0ee9ab9f70c766fc6956
  working_tree: modified
  sha256: 55a54dc28ee87d4224410e7e6dbdc30697ce6a6575eeebc183cf05077c1f5019
- id: issue-1075-identity
  resource: ../../../../crates/hoimin-core/src/machine.rs
  revision: 03c7e00fc2087fa87c3c0ee9ab9f70c766fc6956
  working_tree: modified
  sha256: 835e5c9b7026eff2493507fbb6a8f00ed431dabaf24b64b5bb4f446d196f9784
- id: issue-1071-store
  resource: ../../../../crates/hoimin-cli/src/review/store.rs
  revision: d45174b7d5b337e9792e2f9559c4c4adf81fa9ab
  working_tree: modified
  sha256: 7a23490e33c6a50bc1e0bfebac51e82004e188b923e7bfdf9e438d90c3ef908d
- id: issue-1071-tests
  resource: ../../../../crates/hoimin-cli/src/review/store_tests.rs
  revision: d45174b7d5b337e9792e2f9559c4c4adf81fa9ab
  working_tree: modified
  sha256: 00ae79648d9dcc7c0b19965d8d8c9ff7958605964d24904fadbc815fa44c7117
- id: issue-1062-review
  resource: ../../../../crates/hoimin-cli/src/artifacts/run_report.rs
  revision: 8691e86562bf65ccf1624b784f845ed92bbda1cc
  working_tree: modified
  sha256: ac37c8dece911431b8a2da6568f9ed62844ab6e3dfa91b7bb2cc5c97ad27dc50
- id: issue-1061-duplicate
  resource: ../../../../crates/hoimin-cli/src/progress/duplicate.rs
  revision: 8691e86562bf65ccf1624b784f845ed92bbda1cc
  working_tree: modified
  sha256: 78a08d19e2bdcbbb840b4aeff0209bfa05f5bef1d9cab3bb6b7bf0c8735c15cd
- id: issues-1054-report
  resource: ../../../../crates/hoimin-cli/src/artifacts/run_report.rs
  revision: f55f42c66b21861ae5302c057b4b600ec5d765c1
  working_tree: modified
  sha256: f6947f2d3ce54be207c85e92c64ebe22d6d4ecbee939a02e7ae425c976ae56cf
- id: issues-1054-jsonl
  resource: ../../../../crates/hoimin-cli/src/artifacts/run_report/jsonl.rs
  revision: f55f42c66b21861ae5302c057b4b600ec5d765c1
  working_tree: modified
  sha256: ab38e1ae32aac3bf96c3f440d7e7c289a6efe76d746692966eabf35522801af8
- id: issues-1054-reader
  resource: ../../../../crates/hoimin-cli/src/artifacts/mod.rs
  revision: f55f42c66b21861ae5302c057b4b600ec5d765c1
  working_tree: modified
  sha256: d9a70cbc2be8f1f8b61fddc4a319b201c1a055d2be9090e0ef516a5f53be5498
- id: issues-1054-event-kinds
  resource: ../../../../crates/hoimin-core/src/report.rs
  revision: f55f42c66b21861ae5302c057b4b600ec5d765c1
  working_tree: modified
  sha256: c1213c52126df94d78243bb7f0fb66e1505f9f6a365be99162053536686d75ee
- id: issues-1054-report-heap
  resource: ../../../../crates/hoimin-cli/tests/progress_report_heap.rs
  revision: f55f42c66b21861ae5302c057b4b600ec5d765c1
  working_tree: untracked
  sha256: 1a4183d460853dc06a835d518042a69b23e076ff05486dfd91ed1bff34a5959b
- id: issues-1054-evidence
  resource: ../../work/maintenance/2026-10-21-git-capture-and-streaming-inputs/README.md
  revision: f55f42c66b21861ae5302c057b4b600ec5d765c1
  working_tree: untracked
  sha256: be5e14dd130bf7616f3847d7837e37cda43cb1464fd50128cbc774e361e233f3
- id: issue-1012-machine
  resource: ../../../../crates/hoimin-core/src/machine.rs
  revision: 9d457e322ff1ed91e69e448c1cd40e4a8949baca
  working_tree: modified
  sha256: dba580bb386e9a027e6affcf7e8007d756a3bf5662fe283f84bf5c56c88d31ec
- id: issue-1012-wire
  resource: ../../../../crates/hoimin-core/src/report.rs
  revision: 9d457e322ff1ed91e69e448c1cd40e4a8949baca
  working_tree: modified
  sha256: f3674b4cf88918e63ea4e5ce413f36719d4b0340b61a6ad5f63524674165c54a
- id: issue-1012-duration
  resource: ../../../../crates/hoimin-core/src/resume.rs
  revision: 9d457e322ff1ed91e69e448c1cd40e4a8949baca
  working_tree: modified
  sha256: f8176f3b4497d59622c9803c63e8c913f0316613ce276b115485af79c0755612
- id: issue-1012-schema
  resource: ../../../user/reference/json-schema/run-event.schema.json
  revision: 9d457e322ff1ed91e69e448c1cd40e4a8949baca
  working_tree: modified
  sha256: 6713198b5af80b4ca991df8a9578cf0663952d7bf6f2cc1c6e66843aff96c5d4
- id: issue-1012-cli-tests
  resource: ../../../../crates/hoimin-cli/tests/resolved_timeout.rs
  revision: 9d457e322ff1ed91e69e448c1cd40e4a8949baca
  working_tree: untracked
  sha256: 3cd512099adcb60d52d55cbf01b645c728bcbcb4b0e6ac53f4ab9def0c142d55
- id: issue-1028-render
  resource: ../../../../crates/hoimin-cli/src/progress/render.rs
  revision: 1f7feae33fa310aae87fbadb390105f6d770439d
  working_tree: modified
  sha256: 0802b707760b136653bf85bf31d76d673fd0e8779841598701dced7214cf313b
- id: issue-1028-schema
  resource: ../../../user/reference/json-schema/progress-result.schema.json
  revision: 1f7feae33fa310aae87fbadb390105f6d770439d
  working_tree: modified
  sha256: fba27c4aa373ab62638c0d6adb5c87b4462b434950d5fac8fccaeb6ae59a9ce6
- id: issue-1028-tests
  resource: ../../../../crates/hoimin-cli/tests/progress.rs
  revision: 1f7feae33fa310aae87fbadb390105f6d770439d
  working_tree: modified
  sha256: 32bc287a216836d6f5c97f829e5c66960e448c5f4d01980838fe8b6cfc645c66
- id: issue-1028-compatibility
  resource: ../../../user/reference/compatibility.md
  revision: 4759e485282bbf212687a814ddf7bd4f9d1c9aa3
  working_tree: modified
  sha256: 87096a1e8a6486afd86bed2df9a7d7cfb2ccb919b561c2d49843e09a0cc77280
- id: issue-1027-report
  resource: ../../../../crates/hoimin-core/src/report.rs
  revision: 05c909c54a3bdf3485db2c833456fabe83c7dfaf
  working_tree: modified
  sha256: f69d7a62ce1a7b031ee3d61884579d9f1aea0f700b0f9ab66276f5bf24441cf7
- id: issue-1027-reader
  resource: ../../../../crates/hoimin-cli/src/artifacts/run_report.rs
  revision: 05c909c54a3bdf3485db2c833456fabe83c7dfaf
  working_tree: modified
  sha256: b515f46a76dba90841832c03dbac5a4dfc106477dd302e946d5e8bdb065a1666
- id: issue-1027-tests
  resource: ../../../../crates/hoimin-cli/src/artifacts/run_report/closed_wire_tests.rs
  working_tree: untracked
  sha256: 3845091e939050c2db85e5f65eb3cd6fff19e591762811ea14049ec19aa10d30
- id: issue-1010-wire
  resource: ../../../../crates/hoimin-core/src/report.rs
  revision: 6ea967d6b1682596d6a2c0dda3d1c458f9ce5e6a
  working_tree: modified
  sha256: b000930d1bd41fe60dd9dc9e459c3947cb667711ceec450c0d8673c95904f993
- id: issue-1010-human
  resource: https://github.com/HayaoSuzuki/hoimin/blob/34e3349099ce7fd61838629ee8c0d0b814e65a5d/crates/hoimin-cli/src/report/human.rs
  original_resource: ../../../crates/hoimin-cli/src/report/human.rs
  revision: 6ea967d6b1682596d6a2c0dda3d1c458f9ce5e6a
  working_tree: modified
  sha256: bc69723f31cb4e44a565471939a52377f48b25c3faf807e461509679675945dd
  recovered_revision: 34e3349099ce7fd61838629ee8c0d0b814e65a5d
  recovered_blob: 4b5d7cfc1193ddd9e69a6c75cc566c965df1d88c
- id: issue-1015-wire
  resource: ../../../../crates/hoimin-core/src/report.rs
  revision: 6e9f34cf4ef6c3930ebca53b96034e446a0c992b
  working_tree: clean
  sha256: b05effca875352062dcc58b2e71c7421ec9ab1a44170a933e7fc4e925a7a96c4
- id: issue-1015-janitor
  resource: ../../../../crates/hoimin-core/src/report/janitor.rs
  revision: 6e9f34cf4ef6c3930ebca53b96034e446a0c992b
  working_tree: modified
  sha256: c35b0ffe4db423ee053acaf494de3d0f5eeeb4692b56ed3496a45ac3c25f09f9
- id: issue-1015-compatibility
  resource: ../../../user/reference/compatibility.md
  revision: 6e9f34cf4ef6c3930ebca53b96034e446a0c992b
  working_tree: modified
  sha256: 1110a08a917fae5ff9be9098330e8fa78837b4e72b11c551e7a5700a888b4200
- id: issue-1004-reader
  resource: ../../../../crates/hoimin-cli/src/artifacts/run_report.rs
  revision: 6d78789eca05fad577b2a8dcce83077f9389ee06
  working_tree: modified
  sha256: 55fc1aab381c73d4adbb1de145d6402cb7e1fc0d0c6f3124cede9d8fe3d61fd3
- id: issue-1004-config
  resource: ../../../../crates/hoimin-core/src/config.rs
  revision: 6d78789eca05fad577b2a8dcce83077f9389ee06
  working_tree: modified
  sha256: 6c0aa32efc26a872a6f5c3aaf32c7b9cfad9cb5ae58d4aa83a9ce5c26461fba4
- id: issue-1002-human-text
  resource: ../../../../crates/hoimin-cli/src/human_text.rs
  revision: b02ee7d51709de664ee88db68abca34025db3487
  working_tree: untracked
  sha256: 00322fd04c933a8ee575787e2f65bbb641059fd043a8493d76beca57a6ccf357
- id: issue-1002-human-report
  resource: https://github.com/HayaoSuzuki/hoimin/blob/34e3349099ce7fd61838629ee8c0d0b814e65a5d/crates/hoimin-cli/src/report/human.rs
  original_resource: ../../../crates/hoimin-cli/src/report/human.rs
  revision: b02ee7d51709de664ee88db68abca34025db3487
  working_tree: modified
  sha256: 996c546875b4f7563cb35df742d4cd23aad5dc6e83f4c8d5a6aa69aedad3d4c1
  reference_revision: 34e3349099ce7fd61838629ee8c0d0b814e65a5d
  reference_sha256: bc69723f31cb4e44a565471939a52377f48b25c3faf807e461509679675945dd
  reference_scope: Integrated renderer; original working-tree bytes were not recovered.
- id: issue-1002-human-tests
  resource: ../../../../crates/hoimin-cli/tests/report_handler.rs
  revision: 3d9e33d178a451e39e182495f4a5bb3a4c5ebfa0
  working_tree: modified
  sha256: af99502af3e8b1dab50efbd3ce2c9b0e4ae1db4dfebe4a5692f407ceec524c93
- id: issue-992-identity
  resource: ../../../../crates/hoimin-core/src/candidate.rs
  revision: 50b9c089ca73aeca2205636a2a9e1823cd244d39
  working_tree: clean
  sha256: 0bec0dbf0fa391f301a1bec2f41b783732ac4248676adb055113f7370affa54f
- id: issue-992-reader
  resource: ../../../../crates/hoimin-cli/src/artifacts/run_report.rs
  revision: 50b9c089ca73aeca2205636a2a9e1823cd244d39
  working_tree: clean
  sha256: 1de6d012acebb98f0e26abcc19a5b372c2cd20751f4f988a9e9c2a4518c26dba
- id: issue-940-policy
  resource: ../../../../crates/hoimin-core/src/resume.rs
  revision: 465ff928c1f2ceb9f9b8f8084465475e45799ee8
  working_tree: modified
  sha256: 53f4c43a3777542ca8e70ef8c7547bbd677298159fbda01e177919bdb886623a
- id: issue-940-review
  resource: ../../work/maintenance/2026-10-16-issue-940.md
  working_tree: untracked
  sha256: 5757dba4774fa7dd8c558c8490efbde5e24b62cc864078f49168b3141c9d4d96
- id: issue-939-reader
  resource: ../../../../crates/hoimin-cli/src/artifacts/run_report.rs
  revision: 465ff928c1f2ceb9f9b8f8084465475e45799ee8
  working_tree: modified
  sha256: 1fe4df8f53caeb995059243a9139a0b0eeded7f24c421d0eb5624bdbaa78b911
- id: issue-939-compatibility
  resource: ../../../user/reference/compatibility.md
  revision: 465ff928c1f2ceb9f9b8f8084465475e45799ee8
  working_tree: modified
  sha256: 789f97d7475c4fbabdc81bb7aa735674429711e8bc00253872658f2d149527c3
- id: issue-939-verification
  resource: ../../work/maintenance/2026-10-16-issue-939.md
  revision: 0b29290f26055f49b4754efe68928ace0366b613
  working_tree: modified
  sha256: fc49c4d781f1778b5ac857c2e965d00f8a038f84e5850338ae5279b1aed294f9
- id: issue-923-config
  resource: ../../../../crates/hoimin-core/src/config.rs
  revision: 7c3a9105c432ec1e0ba2483ada42b10133d071a6
  working_tree: modified
  sha256: 1c0680d4872c468f4c1c3fb6433b589da1f7752bc6f10b70d71eba876bcefb08
- id: issue-923-compatibility
  resource: ../../../user/reference/compatibility.md
  revision: 7c3a9105c432ec1e0ba2483ada42b10133d071a6
  working_tree: modified
  sha256: b060c02db7f6e3adc035a61f2d954caa387674b64cbb273269587e170baf0c1c
- id: issue-916-budget
  resource: ../../work/plans/2026-10-15-issue-916.md
  working_tree: untracked
  sha256: 9fc14e91942ef296cbf2f92c1e40941ce36f4676f6bac27d534a3687484eb9ee
- id: issue-899-changed-selection
  resource: ../../work/designs/2026-10-15-issue-899-design.md
  revision: 7b6cb19ba0181759f6b5726f985c5fd7700d313e
  working_tree: clean
  sha256: fa68b3e4aa56ab0ee3dd19f818a0b932a033dce550dbc869f956c261578b501f
- id: issue-899-changed-review
  resource: ../../work/reports/2026-10-15-issue-899-review.md
  revision: ad65b8ce55b0dabc59712775e362d5d614b27559
  working_tree: modified
  sha256: 50a53fa428a46289ede33f60ae1bcc342f8cfa3b2a03e37ebc5ad127ff5444bc

- id: issue-896-config
  resource: ../../../../crates/hoimin-core/src/config.rs
  revision: e7e3cae8c4e048ee77d2bf644b47da1792211cbe
  working_tree: clean
  sha256: b8d4ea9dad267336367c965fe24ae50634b3fa774e74cbd914e29bc74db6a4ac
- id: issue-896-design
  resource: ../../work/designs/2026-10-15-issue-896-typed-session-design.md
  revision: e7e3cae8c4e048ee77d2bf644b47da1792211cbe
  working_tree: clean
  sha256: 889039df4653837fba4f306bc7bf5ba3b24e1d2a54425d8682c6b92a66502644
- id: issue-896-review
  resource: ../../work/reports/2026-10-15-issue-896-review.md
  revision: e7e3cae8c4e048ee77d2bf644b47da1792211cbe
  working_tree: modified
  sha256: 01f6c1cb4bbd07a56eba9df40235dbb6df9abe179fa0f33b4716bdf22c6d7316
- id: session-load-outcome
  resource: ../../../../crates/hoimin-core/src/event.rs
  revision: 056cb558953ddf5eb8b229976ee894ae7c6bc87f
  working_tree: modified
  sha256: bca9bd30a23da838ee97a3bcd4ad11933e738ac5c3a07afd298c185823daebe2
- id: current-initialization
  resource: ../../../../formal/HoiminOracle/HoiminOracle/SchemaMigrationModel.lean
  revision: 97c394760bc02a56be0bfdeb6301257eac80d1c7
  working_tree: modified
  sha256: 2d1710df34ea77b0733ca1fbb5b10bb9d74d93603959cc0e69a24f04decd91f3
- id: tracing-readme
  resource: ../../../user/guides/usage.md
  revision: e7e3cae8c4e048ee77d2bf644b47da1792211cbe
  working_tree: modified
  sha256: b399ad551c4e410c3cbae8f4a03def0422847e89b7f2d839d573a2129e17e10b
- id: tracing-runtime
  resource: ../../../../crates/hoimin-cli/src/telemetry.rs
  revision: 3912d73220917308ce6a966ad2b57ec9b566490c
  working_tree: untracked
  sha256: 394031b25745c4c532e6dabbf6f33eb6a7487d3a952593e00861cce25544abf6
- id: resume-copy-audit
  resource: ../../work/audits/2026-09-15-resume-copy/README.md
  working_tree: untracked
  sha256: 85e48710c73efb62a5ce970061dc6af55720579ee837a7c4e6fe762acfb61048
- id: issue-464
  resource: ../../work/designs/2026-09-14-issue-464-baseline-output-design.md
  working_tree: untracked
  sha256: 4a10160c54d1b56ab624fc7a28885247bb7e23de622250d3f0ed56a774c7d445
- id: issue-516
  resource: ../../work/designs/2026-09-12-issue-516-session-ownership-identities-design.md
  working_tree: untracked
  sha256: 41e0f7660f2903f726d4c6fe1f9ee974d525864bcf2b8cb90e475e428d64555c
- id: issue-477
  resource: ../../work/designs/2026-09-11-issue-477-import-roots-design.md
  working_tree: untracked
  sha256: a30ed5f129c635e75431212d590171ab03e5973640a4d6624775ee43fd81dcdd

- id: issue-472
  resource: ../../work/designs/2026-09-11-issue-472-session-artifacts-design.md
  working_tree: untracked
  sha256: 5b5845127b78ddbd381fb54394645b515b2c4faf23d996aa05167a2376052724

- id: issue-460
  resource: ../../work/designs/2026-09-11-issue-460-progress-result-design.md
  working_tree: untracked
  sha256: afce723f905aee27b86620e9ac5e81d5db2f408c4f4407e9e1a878b3932c3d33
- id: ownership
  resource: ../../work/designs/2026-09-07-issue-363-session-ownership-design.md
  revision: a7daea0b557cd435c1e55b540392fbdd116348e1
  working_tree: clean
- id: session
  resource: ../../../../crates/hoimin-cli/src/session/mod.rs
  revision: 31245fbf096967b36bc15523067080b506f88fe9
  working_tree: modified
  sha256: b58af93b83f10a4617c60327ea98c74b35a5841dd70aa357b7c3ef55df637ecd
- id: ownership-report
  resource: ../../work/reports/2026-09-07-issue-363-session-ownership.md
  revision: a7daea0b557cd435c1e55b540392fbdd116348e1
  working_tree: clean
- id: migration
  resource: ../../work/reports/2026-08-11-lean-schema-migration-concurrency-audit.md
  revision: a7daea0b557cd435c1e55b540392fbdd116348e1
  working_tree: clean
- id: reader
  resource: ../../../../crates/hoimin-cli/src/artifacts/run_report.rs
  revision: 31245fbf096967b36bc15523067080b506f88fe9
  working_tree: modified
  sha256: c6d0546d6e35310263c0af07e69ec7a2a96b5cd4ff21063ad59265c2ee562d90
- id: schema
  resource: ../../../user/reference/json-schema/run-event.schema.json
  revision: bcbb8bea00188ca27c0dd98a1e10a5c3a40a0d56
  working_tree: modified
  sha256: 138e91eff19449de5bb39548f1b11a69b4a41eba1e41a3d33ec14b895248a4f6
- id: issue-488
  resource: ../../work/designs/2026-09-11-issue-488-windows-resource-scope-design.md
  working_tree: untracked
  sha256: 9187c4029df0e3f1e0be45f43d11fa4b875201fcbcb7e0a22a4b4c0f31510d4a

- id: issue-487
  resource: ../../work/designs/2026-09-11-issue-487-resource-report-policy-design.md
  working_tree: untracked
  sha256: 81204e5418b7fe3eac61795402199e9427a1b3157f89525d8267cb502d324e80

- id: issue-484
  resource: ../../work/designs/2026-09-11-issue-484-metrics-destinations-design.md
  working_tree: untracked
  sha256: b146daf296d69374ad01ac86d5a5becd30b721b1983d5a54507cd0f1750ef3e7
- id: integration-484-472
  resource: ../../work/plans/2026-09-11-issue-484-metrics-destinations.md
  revision: 6f6cc91a2a190a4fba8d94a3b1e66caa1f761d5d
  working_tree: modified
  sha256: 5a4e7f914fc2bb31c1a038a63735aa91405fa10a0a531f7cd39189a07b26f9f2
- id: issue-563-repair
  resource: ../../work/designs/2026-09-24-issue-563-design.md
  revision: 51b4a4b61f9e9e10a621eb3574e5caad28e8111c
  working_tree: clean

- id: issue-887-environment
  resource: ../../work/plans/2026-10-14-issue-887.md

- id: issue-895-design
  resource: ../../work/reports/typed-mutation-outcomes/design.md
  revision: 62cee6bbd684d13dd69a67bd3a627901103f8624
  working_tree: clean
  sha256: 283d6d959f953906bb88271e7146d18ecc9a39a7ca12813f13552247a30f544d
- id: issue-895-review
  resource: ../../work/reports/typed-mutation-outcomes/review.md
  revision: 48d7f94968289be7a8469fd06f42d0702fc9ffba
  working_tree: modified
  sha256: e40737eaa4b50c6cfaa94d52f2859040c7f69c1813bb011f12f6493fbf1fb946
- id: issue-895-outcome
  resource: ../../../../crates/hoimin-core/src/resume.rs
  revision: 31245fbf096967b36bc15523067080b506f88fe9
  working_tree: modified
  sha256: 657834488419381773ecc3b2c4da69574ad00328723db2f35e729e97b2d6e92e
- id: issue-895-session-schema
  resource: ../../../../crates/hoimin-cli/src/session/schema.rs
  revision: 31245fbf096967b36bc15523067080b506f88fe9
  working_tree: modified
  sha256: fc255db429a29687c107b9d9eb1acaaa87b97ac0bd1aad84de000cb5891ae38f

- id: issue-949-reader
  resource: ../../../../crates/hoimin-cli/src/artifacts/run_report.rs
  revision: ddb8ed9504beb04c06bfe11821ebcafffa332714
  working_tree: modified
  sha256: 585817301a29f83d660b42c293025105adcdc1defd568e1b48a9027f8da6f17a
- id: issue-949-record
  resource: ../../work/maintenance/2026-10-16-issue-949.md
  revision: 35c21145ccdfb6a044f9ae1dad2a5e4ff90deece
  working_tree: modified
  sha256: bca74014f517c33728e844b9e876a77b24ef3025c7e42fc75afb89d5849580f1
- id: issue-979-compatibility
  resource: ../../../user/reference/compatibility.md
  revision: 4ebed4457519920e9a28f8f653d8ce96985acdad
  working_tree: clean
  sha256: 3db98744cba6c95b2828d98298038c52242135a2607f2855c58d100205243fb4

- id: issue-973-evidence
  resource: ../../work/maintenance/2026-10-18-cli-ownership-and-resource-limits/task-4-report.md
  working_tree: untracked
  sha256: 7734e75cb40e9041460b3c816ebf2b8f5b56d72f4a63e8db5ee8f7d0cf74236f
- id: issue-985-admission
  resource: ../../work/maintenance/2026-10-18-issue-985.md
  revision: c293cf62325f2e39e07760770adeba4a592bea9d
  working_tree: clean
  sha256: d9584be78df3b4d8810d1c52e6188d09cabfbc6156769d7c85b7cf8049a5f305

- id: issue-984-compatibility
  resource: ../../../user/reference/compatibility.md
  revision: c4078e0dadc58bdbc7953b6d5a23cd76160d6ecf
  working_tree: modified
  sha256: 881f774b6a135f3d50f3acca3e379a0c8f0742349fd84964d526caa4073c421a

- id: issue-984-evidence
  resource: ../../work/maintenance/2026-10-19-issue-984-baseline-restoration.md
  revision: d0d2472ed6797fcc07b286af3056e19dccbedc98
  working_tree: clean
  sha256: 7c4907d6190fa9019c36eb65207a3b5685ebc6da4737612022cb9aead5739ee6

- id: priority-six-compatibility
  resource: ../../../user/reference/compatibility.md
  revision: 3aaf82b0d5b695a548dda33ea248ceaa1dd68219
  working_tree: modified
  sha256: 6dc4ae3fda223f4b3a2a0654042d98eac38f1fe010e267f79321d282388f0eb2

- id: issue-1094-admission
  resource: ../../../../crates/hoimin-cli/src/session/schema.rs
  revision: e8f0e7b7f86a849d1305ef1ccaddd80c1df80f0b
  working_tree: modified
  sha256: 705da2e21a4855f6a40d1e5360fd8b59f8edf42c23c23746ecbec4e0842955ab
- id: issue-1094-public
  resource: ../../../../crates/hoimin-cli/tests/session_hardlinks.rs
  revision: e8f0e7b7f86a849d1305ef1ccaddd80c1df80f0b
  working_tree: modified
  sha256: 1df772f2c399d48506234f7503fc5210ac85f66e6b1e2f86f7f0e5a99de25252
- id: current-report-boundary
  resource: ../../../../crates/hoimin-cli/src/artifacts/run_report.rs
  revision: bcbb8bea00188ca27c0dd98a1e10a5c3a40a0d56
  working_tree: modified
  sha256: 08d74dfcd48c82c4fd45e7e26172c84bf4ff98ed60f97b6d47a6307a2f994b9a
- id: current-progress-input
  resource: ../../../../crates/hoimin-cli/src/progress/input.rs
  revision: bcbb8bea00188ca27c0dd98a1e10a5c3a40a0d56
  working_tree: modified
  sha256: 67f32d1981554b266a979c205a32122693ffde740961ed0b7fd27b04b63ceb02
- id: current-progress-errors
  resource: ../../../../crates/hoimin-cli/src/progress/mod.rs
  revision: bcbb8bea00188ca27c0dd98a1e10a5c3a40a0d56
  working_tree: clean
  sha256: 086838ab315e348dd32a4e9d08c31a42f9a6978ad08cd3ede2f276a5176219f2
- id: current-review-input
  resource: ../../../../crates/hoimin-cli/src/review/input.rs
  revision: bcbb8bea00188ca27c0dd98a1e10a5c3a40a0d56
  working_tree: modified
  sha256: 23c9b1eb94ce51cd16deaf1f0bee765d9213046c23fb7d189d0c2057cd7a9d62
- id: current-run-render
  resource: ../../../../crates/hoimin-cli/src/report/mod.rs
  revision: bcbb8bea00188ca27c0dd98a1e10a5c3a40a0d56
  working_tree: modified
  sha256: 331d1e1d279288c2c9c73b7ec3e4347f23e760a155d438fdd001a40c63418dd9
- id: current-telemetry
  resource: ../../../../crates/hoimin-cli/src/telemetry.rs
  revision: bcbb8bea00188ca27c0dd98a1e10a5c3a40a0d56
  working_tree: clean
  sha256: e4bd89401b4f2b43f018d24fc3c38ef539c8c546779c3878ca11738c16290328
- id: current-output-contract
  resource: ../../../user/reference/compatibility.md
  revision: bcbb8bea00188ca27c0dd98a1e10a5c3a40a0d56
  working_tree: modified
  sha256: d3cde017c7a078819cd698980c7177c36f19f33ee6bfe30fef15d3d2e5a8b05c
---

# Current report, reader and diagnostic boundaries

`run` and executing `verify` emit schema-10 JSONL to stdout. With `--report-out`,
they also save those bytes in a Zstandard file. Hoimin verifies the staged file
through the progress reader before installing it at a vacant destination. A
save failure can affect the CLI exit code independently of the run's summary.
Plan, verify dry-run, progress, review and metrics produce single JSON
documents.[^zstandard-contract][^zstandard-writer][^current-output-contract]

Progress and `review --report` admit Zstandard regular files by frame magic.
The shared reader validates through EOF and enforces limits on stored bytes,
decoded bytes, frame count and each frame's effective window. The JSONL parser
also limits physical line length, nesting, retained bytes and identity count.
Progress bounds required reads and optional duplicate comparisons separately.
Optional budget exhaustion leaves a comparison unconfirmed, while required
processing continues.[^zstandard-contract][^zstandard-reader]

The artifact decoder owns typed/projected JSONL event decoding and structural checks:
closed payloads, schema versions, event sequencing, candidate identity and
summary coherence. It returns `DecodedReport<C>` or neutral `ReportReadError`
without resolving project paths or deciding a command's usability policy.
Progress classifies missing or failed baselines and incomplete runs. Review
checks the report's project claim lexically against the selected plan and
requires a complete run with a passing baseline. Both treat recorded commands and
mutations as data. Execution uses caller-selected trusted project settings or a
trusted plan plus locally checked candidates.[^zstandard-contract][^current-report-boundary][^current-progress-errors]

[^zstandard-contract]: [Zstandard report format, budgets and authority](../../../../formal/quint/README.md#zstandard-execution-report-migration).
[^zstandard-reader]: [Streaming archive reader](../../../../crates/hoimin-cli/src/artifacts/report_archive.rs).
[^zstandard-writer]: [Staged archive writer and installation](../../../../crates/hoimin-cli/src/report/archive.rs).

Tracing is opt-in through `RUST_LOG` and emits JSON Lines to stderr for terminals
and redirected streams. Default-level and module/target-level directives support
comma-separated combinations, such as `warn,hoimin_cli=debug`. Advanced span/field
filters are outside the supported logging syntax. Empty or invalid filters disable
tracing; logging defaults to off. The diagnostics worker retains
a bounded queue, a 64 KiB record limit, whole-record dropping under pressure and
a maximum 250 ms shutdown wait. It has no terminal refresh timer or progress
snapshot. Command errors/warnings and captured test-output diagnostics retain
their separate presentation; the tracing stream is not a mutation-result report.
[^current-telemetry][^current-run-render][^current-output-contract]

These descriptions come from source inspection. Documentation validation in
this update does not establish new runtime, native Windows or proof results.


# 導出したstatusの送受信（Issue #1010）

report schema 9では、JSONの`mutants[]`とJSONLの`mutant_finished`に必須の`status`を出力する。reportの直列化処理は`MutationOutcome::status()`から値を計算する。読取り処理は受け取った値とoutcomeの分類を照合し、矛盾を拒否した後にstatusを破棄する。実行状態、集計、progress、resumeの分類根拠はoutcomeのままである。`Exit(1)`でも出力回収が`close_timed_out`なら`error`となる。[^issue-1010-wire]

JSON Schemaはstatusの必須性と七つの値を検査する。outcomeとの意味上の一致はRustのstrict readerが検査するため、汎用のschema検証だけでは一致を確認できない。旧schemaの番号だけを書き換えても現行reportにはならない。[^issue-1010-wire]

humanの完了行には、候補ID、位置、演算子、引用符付きの元の式と置換後の式、判定をまとめる。共通の`HumanText`で各外部文字列を一度escapeするため、制御文字を含む場合も完了行は一行を保つ。並列実行の完了順が開始順と異なっても、候補IDを開始行で探す必要はない。[^issue-1010-human]

# Current report identity validation (Issue #992)

The common current JSON/JSONL reader checks each candidate's saved ID against
`CandidateIdentityRef` after structural validation. Progress and review consume
this guarantee and reject mismatches with exit 2. Progress requires no source
workspace access; review retains its additional checked-plan and source checks.
The identity uses schema, source hash, canonical path, span, operator and
replacement, excluding display line, column, symbol and discovery order.
Both borrowed and owned projections use one hash encoder, preserving mutant-ID
v1 bytes and valid schema-8 writer output.[^issue-992-identity][^issue-992-reader]

# Single project root in saved reports (Issue #949)

Issue #949 introduced the single root in report schema 7. The schema-9
implementation recorded here stores it only in
`run.normalized_config.selection.root` for JSON and
`normalized_config.selection.root` for `run_started` JSONL. Typed configuration
readers reject the former outer root even when its value agrees. Review resolves
its project identity from the one selection root. Progress retains its opaque
configuration contract and still checks report versions and event structure.
Older report versions require their producing binary or a rerun; changing a
schema number cannot convert old reports.[^issue-949-reader][^issue-949-record]

That change raised the floor to 0.11.0 and retained fingerprint 11 and session 5.
Issue #979 introduced floor 0.12.0, report/event schema 8 and fingerprint 12;
runtime configuration and execution fingerprints omit discovery timeout.
Issue #984 raised the floor to 0.13.0 and fingerprint to 13 so incomplete
sessions cannot reuse conclusive results produced before baseline restoration.
Session schema 5 remains. Different ample plan timeouts produce the same current
execution fingerprint when discovery results agree; historical schema-11 and
schema-12 fingerprint bytes are incompatible. The environment field-13 framing
remains unchanged. The combined schema-9 cleanup/status change raises the package
floor to 0.14.0 while retaining fingerprint 13. Earlier sections retain their
historical versions.[^issue-949-record][^issue-979-compatibility][^issue-984-compatibility][^priority-six-compatibility]

A new successful baseline and restoration do not recompute a reused `killed` or
`survived` result. The fingerprint version therefore owns this execution-policy
boundary. When no compatible current incomplete run exists, an older latest
incomplete fingerprint can produce `session.resume.incompatible`. Users can keep
the DB and choose a new path or a deliberate non-resume run. Compatible current
history still wins, and completed old history retains fresh-run behavior; no
conversion or deletion is performed.[^issue-984-compatibility]

The historical-session regression uses genuine frozen schema-12 input/digest
and a stored executed failure. Reverting only the epoch makes that fixture
incorrectly resumable; restoring schema 13 rejects it and preserves its rows.
Current reuse, completed-old fresh behavior and current-compatible preference
remain positive controls. This is a typed SQLite fixture and executed handler
check, not a rebuilt historical binary.[^issue-984-evidence]

[^issue-984-compatibility]: [Baseline restoration and result reuse](../../../user/reference/compatibility.md#baseline-restoration-and-result-reuse-in-0130).
[^issue-984-evidence]: [Resume compatibility checks and limits](../../work/maintenance/2026-10-19-issue-984-baseline-restoration.md).

[^issue-949-reader]: [Shared report readers](../../../../crates/hoimin-cli/src/artifacts/run_report.rs).
[^issue-949-record]: [Issue #949 design, self-reviews and verification](../../work/maintenance/2026-10-16-issue-949.md).


# Session load result

SessionLoaded carries exactly one SessionLoadOutcome: Resumed owns the saved run
reference, and Fresh carries one observed history reason. The machine selects its
next effects with one match. Missing outcomes and legacy resume/fresh_reason fields
are rejected; no fallback supplies a reason. Report ResumeOutcome remains a separate
status/reason contract. The public no_compatible_run reason is removed at floor
0.7.0; report schema 5 includes the environment snapshot change, while persisted
session rows do not change.[^session-load-outcome][^issue-887-environment]


# 実行単位ごとの所有権

sessionは、一回の実行（run）の結果を保存・再利用する仕組みである。保存処理を担当する `SessionHandler` は、`begin` または成功した `load` で、そのrunを操作する所有権を得る。[^ownership]

結果保存の `persist` と再開時の結果検索 `lookup` には、要求されたrunの所有権が必要である。他のrunを所有していても代用できない。`finish` で所有権を解放した後は、未完了のrunでも再取得が必要になる。現在の実装でも、DB処理より前に `require_ownership` を呼ぶことを静的に確認した。[^ownership][^session]

所有権がなければ、保存は `session.persist.owner`、検索は `session.lookup.owner` で先に拒否する。そのため、破損DBやトランザクション失敗を調べるテストデータ（fixture）は、先に正当な所有権を確立してから障害を起こす必要がある。所有権がないままでは、試験したいDB処理へ到達しない。[^ownership-report]

Issue484の設計では、metrics出力によるsession DB、SQLite副ファイル、所有権ロックの置換も衝突検査の対象とする。WALによる復旧を上書きの安全性の根拠にせず、使用中の具体的なパスを保護する。別のリンクエントリを置き換える場合と、DBやロック自体のエントリを置き換える場合を区別する。[^issue-484]

保存先の同一性を確定できない場合は、実行結果を維持してmetricsの保存を見送り、終了時に `metrics.write` で通知する。未作成の親ディレクトリや対応範囲外の別名もこの扱いとし、既知の衝突をbaseline前に拒否する場合と区別する。[^issue-484]

# 実行中のsession生成物とworkspace検査

Issue #472 の設計では、指定されたsessionのDB、WAL・SHM・journal、所有権ロック用ディレクトリをpreflightのsnapshot作成前に特定し、workerコピーと元workspaceの変更検査から共通の規則で除外する。除外対象は実際に使うパスで指定し、通常のDB fixtureや似た名前のファイルには広げない。明示的なincludeでも実行中のsession生成物をコピー対象に戻さない。[^issue-472]

相対sessionパスは呼出し元のカレントディレクトリを基準に解決する。SQLiteを開くパスとロック名の決定に同じ解決結果を使い、DBを早期作成してsnapshotへ紛れ込ませない。所有権の取得と排他制御は維持し、元ソースや通常fixtureの変更は従来どおり拒否する。これは選択規則の設計であり、過去のLean監査結果を新しい実装全体の保証として扱わない。[^issue-472]

# session初期化と過去の移行監査

2026-08-11のスキーマ移行監査では、DBの書込みロック取得後の版再確認、失敗時に変更をまとめて取り消す処理、旧データの保持、未対応の新しい版の扱いをモデル化した。公開APIで二つのopenを同時に始める試験では、両者が古い版を読んでからロックを取ったかまでは確定できない。この特定の実行順序を要求するケースは、モデル内だけで確認する `model-only` に分類している。[^migration]

一方、run所有権の修正報告では、macOSとLinuxの非rootユーザー環境で、Leanの期待値と公開APIの結果を比較する20件の `strict` ケースが一致した。有限の実行順序を調べる探索は深さ4までであり、深さ8は当時の時間制限で完了していない。これらの結果が示す範囲に、Windows・実際のクラッシュ・SQLite自体の正しさは含まれない。[^ownership-report]

Issue #895以降、session DBはschema 5だけを開く。
初期化できるのは、新規パスまたは `user_version = 0`・`application_id = 0` で schema object がない空の DB だけとする。schema 5を一つのトランザクションで直接作成し、旧版1〜4と未対応の新しい版は変更せず拒否する。
過去の移行監査は当時の実装の記録であり、現在の移行対応を示さない。
`SchemaMigration` の事例集には公開 API と比較する `strict` が48件ある。このうち42件では、版・`application_id`・カタログの組み合わせを変え、受理の可否とエラー種別を照合する。未対応版は、`application_id` やカタログも不適合な場合に版のエラーを返す。拒否された DB と付随ファイルはバイト単位で比較する。[^schema-admission-matrix]

`internal-fixture` 2件のうち、一つは両接続が空の DB を読んだ後に先行接続をコミットし、後続接続が書き込みロックの取得後に schema 5 を読むことを確かめる。もう一つは、初期化トランザクション中に `SQLITE_FULL` を起こし、版・スキーマ・ファイルが変更前に戻ることを確かめる。別用途のテーブルを持つ旧 fixture は、現行 API が DDL より前に拒否するため、モデル内の事例として記録する。[^issue-1073-correspondence][^schema-internal-fixtures]
SQLiteのWAL実装や実際のクラッシュを証明するものではない。[^current-initialization]

# 結果の生成と読取りの責務

JSON Schemaは結果の構造を定める元資料として保持する。ただし、構造上正しいJSONにも、値どうしが矛盾した結果は入り得るため、読取り処理で意味上の整合性も検査する。現在のprogress読取り処理は、件数検査後に `validate_summary_coherence` を呼び、完了状態と終了コードが整合するか確認する。[^schema][^reader]

この集計値の検査の詳細は[progress入力の後続修正](../audits/progress-input.md)を参照する。Issue #460 の設計は、個々の結果の検証を `MutantFinished::validate_result` にまとめ、生成側の `ReportSequence` とprogress読取りで共有する。終了理由がある場合は出力状態も含めてstatusを照合し、矛盾した入力は比較処理へ渡す前に拒否する。この旧検証はIssue #895のtyped outcomeへ置き換わり、独立した可変statusやnullable実行証拠は受理しない。schema 9のstatusは、outcomeと照合して破棄する表示値である。[^issue-460]

# progressのレポート入力スキーマ

Progress and review read JSONL streams from Zstandard files. Events must match
`REPORT_SCHEMA_VERSION` (10). Both readers reject older or unsupported future
versions without a legacy decoder or conversion. Both consumers reject
unknown fields in schema-closed event payloads and descendants; progress retains
open outer configuration fields while checking recognized closed children.
[^zstandard-contract][^issue-1027-report][^issue-1027-reader]

スキーマ限定後も、候補ID・run ID・sequence・summary・単一結果の検証を維持する。JSONLの一行ずつの読取り、設定を不透明なJSONとして扱うprogressの方針も維持する。旧レポートは生成元バイナリで読むか、意図する版で実行し直す。planの再生成だけでは過去のreportは復元されない。手順と互換性通知は[利用方法](../../../user/guides/usage.md)と[互換性方針](../../../user/reference/compatibility.md)を参照する。[^reader]

# 再確認条件

run所有権、再利用条件、結果置換、DBスキーマ、集計値と終了コードの規則、JSON読取り処理を変更したら更新する。保存・読取り・比較の各処理で同じ前提が維持されるかを調べる。旧報告にある未解決という記述は、その報告の時点として扱う。

# Windowsの制限値を読むときの単位

Issue488では、Windowsのnormalized_config内のmax-memory／max-processesを、各root process treeの上限として説明する。resource_modeのhardはOSによる強制方式を表し、複数のtreeを合計した上限を意味しない。jobsを増やした場合の合計量も考慮して設定する必要がある。[^issue-488]

この制限単位の修正は、開始・再利用結果へbackend情報を渡すIssue487とは独立している。既存の出力構造を説明するためだけに重複した情報伝播APIや新たなschema欄を追加しない。[^issue-488]

# 選択した資源制限方式と再利用結果

Issue487では、実際に選択したbackendのmodeと識別用mechanismを、run開始前にcoreへ渡す。runヘッダーと、再利用・停止によって生成する結果は同じrunの方針を表す。best-effortを許可する設定から実行方式を推測せず、実プロセスの結果は実行側から受け取ったmodeを保つ。[^issue-487]

再利用結果のterminationとoutputはnull、経過時間は0のままとする。過去のプロセスを今回実行したことにはせず、保存済みの履歴も表示のために書き換えない。JSONとJSONLの実行、自然に未完了となったsessionからのresumeを通じて、ヘッダー・実行結果・再利用結果を照合する。[^issue-487]

# Issue 477: import順序と再利用条件

明示import rootの順序は実行されるモジュールを変え得るため、正規化した順序付きリストをfingerprintへ加える。fingerprint schemaはv6からv7へ進め、旧sessionは既存の版不一致診断に従う。rootの値や順序が異なる結果を再利用せず、同じ順序の重複は除く。過去のrunレポートでフィールドがない場合の読取りと、旧plan・旧sessionの実行互換性は別に扱う。[^issue-477]

[^ownership]: [2026-09-07-issue-363-session-ownership-design.md](../../work/designs/2026-09-07-issue-363-session-ownership-design.md)。
[^session]: [mod.rs](../../../../crates/hoimin-cli/src/session/mod.rs)。
[^ownership-report]: [2026-09-07-issue-363-session-ownership.md](../../work/reports/2026-09-07-issue-363-session-ownership.md)。
[^migration]: [2026-08-11-lean-schema-migration-concurrency-audit.md](../../work/reports/2026-08-11-lean-schema-migration-concurrency-audit.md)。
[^reader]: [run_report.rs](../../../../crates/hoimin-cli/src/artifacts/run_report.rs)。
[^schema]: [run-event.schema.json](../../../user/reference/json-schema/run-event.schema.json)。

[^issue-488]: [2026-09-11-issue-488-windows-resource-scope-design.md](../../work/designs/2026-09-11-issue-488-windows-resource-scope-design.md)。

[^issue-487]: [2026-09-11-issue-487-resource-report-policy-design.md](../../work/designs/2026-09-11-issue-487-resource-report-policy-design.md)。

[^issue-484]: [2026-09-11-issue-484-metrics-destinations-design.md](../../work/designs/2026-09-11-issue-484-metrics-destinations-design.md)。

[^issue-477]: [2026-09-11-issue-477-import-roots-design.md](../../work/designs/2026-09-11-issue-477-import-roots-design.md)。

[^issue-472]: [2026-09-11-issue-472-session-artifacts-design.md](../../work/designs/2026-09-11-issue-472-session-artifacts-design.md)。

[^issue-460]: [2026-09-11-issue-460-progress-result-design.md](../../work/designs/2026-09-11-issue-460-progress-result-design.md)。

# sessionとmetricsの統合後のパス保護

Issue472と484の統合後は、metricsもSessionHandlerと同じSessionArtifactsから実DB・副ファイル・所有権ロックのパスを得る。正規化前の設定パスを検査し、symlink自体と正規化された実DBの両方を保護する。Windowsでは設定名側の副ファイルも保護対象として維持するため、実DBと別名であってもそれらをmetrics出力先には使えない。[^integration-484-472]

検査後にsessionのコピー除外と正規化を行い、metrics出力の許可結果と実DBのパスを同じ完了通知で引き渡す。新しいWindows専用検証では、symlink作成の省略を成功として扱わない。実機結果は統合記録で別途確認する。[^integration-484-472]

[^integration-484-472]: [Issue484の実装・統合記録](../../work/plans/2026-09-11-issue-484-metrics-destinations.md)。

# active session の所有権ディレクトリ（Issue #516）

session の所有権ロックを置くディレクトリについて、指定パスから構成した表記と、既存ディレクトリを canonicalize した実体パスを `SessionArtifacts` から取得する。workspace の事前除外と metrics の衝突判定が同じ一覧を使う。これにより、ロック用の別名がプロジェクト内の実体ディレクトリを指す場合も、hoimin 自身の書込みを元ソースの変更と誤認しないようにする。[^issue-516]

macOSで、並列数1・2、root内外の別名、大小文字の別名、実際のタイムアウト後の再開を検証した。Linux・Windowsの実機検証はローカルでは行っていない。既存の I/O 事前処理でのみ実体を解決し、存在しないロックディレクトリを作成しない。元ソース・通常の fixture の変更検知、所有権競合の検出、metrics の安全な別エントリ置換は維持する。[^issue-516]

[^issue-516]: [Issue 516: Share active session ownership-tree identities](../../work/designs/2026-09-12-issue-516-session-ownership-identities-design.md)。

## Environment metadata and report readers (Issue #887)

Issue #1004 adds semantic acceptance to strict review's typed `RunConfig`
deserializer. Invalid selectors, operators, argv, limits, and non-normalized
import roots fail before project-root canonicalization. The deserializer reads
the original configuration object before checking it, preserving duplicate-key
rejection. Progress still selects an opaque configuration type and accepts an
object or null without these semantic or filesystem checks. The saved report
shape remains unchanged.[^issue-1004-reader][^issue-1004-config]

[^issue-1004-reader]: [Shared reader and regressions](../../../../crates/hoimin-cli/src/artifacts/run_report.rs).
[^issue-1004-config]: [Checked configuration boundary](../../../../crates/hoimin-core/src/config.rs).

Report schema 6 retains the validated `environment` snapshot introduced in schema
5 in place of separate names and an optional hash. Progress and review consume
the writer's schema; preserve schema-5 and older reports with their producing
binary or rerun rather than rewriting their version fields. Captured plaintext never enters snapshot metadata.
Plan schema 7 requires regeneration of older plans. Fingerprint schema 11 and its
exact bytes remain stable, so this format change alone does not require a new
session; the current typed-outcome contract uses SQLite schema 5. [^issue-887-environment]

[^issue-887-environment]: [Issue 887 typed snapshot verification](../../work/plans/2026-10-14-issue-887.md).

## baseline失敗時の保存済み出力

`run` と `verify` は失敗またはプロセスの時間切れとなったbaselineについて、cleanup前に保存済みの標準出力・標準エラーをstderr診断へ逐次出力する。`--max-output` の末尾保持上限に従い、保持量・観測量・切詰め有無とraw byte offsetを示す。非UTF8は置換文字、端末制御文字はエスケープで表す。stdoutのスキーマは変えない。保存にはstderrのリダイレクトを使う。キャンセルや出力先の詰まりで総時間制限に達すると出力は途中で止まりうる。[^issue-464]

[^issue-464]: [原文](../../work/designs/2026-09-14-issue-464-baseline-output-design.md)。

## コピー方針変更時の再開互換性

`5e631ef`ではinclude/excludeがfingerprintへ含まれず、コピーされる補助ファイルが変わっても旧条件のkilled/survivedを再利用した（#563）。[監査の証拠と限界](../audits/resume-copy-2026-09.md)に、設定変更の4反例と据置き・出力上限変更の正例を記録した。修正時にはコピー設定の比較方法とfingerprint schemaの更新を決める。[^resume-copy-audit]

[^resume-copy-audit]: [コピー方針とsession再開](../../work/audits/2026-09-15-resume-copy/README.md)。

## 2026-09-24: Issue #563の修正

2026-09-24の#563修正では、include/excludeの順序付きリストをfingerprintへ追加し、schemaを8へ進めた。パターンの表記と順序を保持するため、同じ意味でも異なる表記の設定では新規runになる場合がある。旧fingerprintの結果を新しいrunへ混在させず、jobs/max-outputだけの変更は従来どおり互換とする。[^issue-563-repair]

[^issue-563-repair]: [修正設計](../../work/designs/2026-09-24-issue-563-design.md)。


## 過去の端末進捗と診断ログ（2026-09-26、#1104で廃止）

2026-09-26時点では、`run`・`plan`・`verify` が端末stderrへ処理段階・完了件数・経過時間を約1秒ごとに表示していた。診断ログも端末ではテキスト、リダイレクト先ではJSON Linesを使っていた。この表示と端末による形式切替は#1104で削除した。現在の契約は冒頭の節を参照する。[^tracing-readme][^tracing-runtime]

当時の実行結果とOSの範囲は[レビュー記録](../../work/reports/2026-09-26-tracing-progress.md)に残す。これらの結果を現在の診断workerの検証結果として扱わない。

[^tracing-readme]: [利用方法](../../../user/guides/usage.md)。
[^tracing-runtime]: [CLIの診断出力](../../../../crates/hoimin-cli/src/telemetry.rs)。

[^current-initialization]: [現行session初期化モデル](../../../../formal/HoiminOracle/HoiminOracle/SchemaMigrationModel.lean)。

[^session-load-outcome]: [Session completion contract](../../../../crates/hoimin-core/src/event.rs).

## Typed mutation outcomes (Issue 895)

`MutantResult` and report-schema-6 `MutantFinished` own one `MutationOutcome`.
Executed outcomes require termination, explicit output state, output spool, and
elapsed duration. Status derives centrally from this evidence, including the
output-close-timeout error override. Reused outcomes permit only killed or
survived; `NotRun` means no classified completed result is available, even when
a process started. Synthetic outcomes project zero elapsed and absent output.
Diagnostics remain independent evidence and never reconstruct output state.
Baseline execution policy and report fields are unchanged. [^issue-895-design][^issue-895-outcome]

Session schema 5 stores outcome JSON directly and derives the narrow StoredResult
status on lookup. Old flat result wire and initialized session versions 1-4 are
rejected without adapters. [^issue-895-session-schema] New current report/session goldens retain historical
files separately. Report lifecycle sequence, identity, and summary coherence
remain independently validated. The typed report-sequence Lean model retains
lifecycle proofs and explicit synthetic/output-close cases; those claims do not
prove operating-system execution or cancellation behavior. [^issue-895-review]

Recheck execution classification, reuse and stopped-drain semantics, strict JSON
payloads, transaction replacement and diagnostic preservation, schema fixtures,
and both report/progress oracle projections when changing this boundary.

[^issue-895-design]: [Typed mutation outcome design](../../work/reports/typed-mutation-outcomes/design.md).
[^issue-895-review]: [Issue 895 review and verification ledger](../../work/reports/typed-mutation-outcomes/review.md).

[^issue-895-outcome]: [MutationOutcome and result domain](../../../../crates/hoimin-core/src/resume.rs).
[^issue-895-session-schema]: [Current session schema](../../../../crates/hoimin-cli/src/session/schema.rs).


## Typed changed selection (Issue #899)

Plan schema 7 and report schema 6 store changed selection as null when disabled,
or as an object containing required bounded `context` and optional `diff_base`
when enabled. Boolean changed values and the former sibling context/base fields
are rejected. Regenerate older plans; preserve older reports with their producing
binary or rerun. No conversion updates existing files. The CLI's flags, explicit
selector intersections, Git base semantics, and effective target fingerprints
retain their meaning. [^issue-899-changed-selection][^issue-899-changed-review]

[^issue-899-changed-selection]: [Typed changed selection design](../../work/designs/2026-10-15-issue-899-design.md).

[^issue-899-changed-review]: [Issue 899 review and verification](../../work/reports/2026-10-15-issue-899-review.md). Current executed scopes, fixture corrections, limitations and release-floor checks.

## Normalized session intent (Issue #896)

Raw CLI input retains `--session` and `--resume`. Normalization converts them once
into `SessionMode::Disabled`, `Fresh(SessionConfig)` or `Resume(SessionConfig)`.
An enabled mode owns its path; a resumed mode without a session path cannot be
constructed. Path normalization changes the configuration inside the enabled
mode without replacing its intent.[^issue-896-config][^issue-896-design]

Report schema 6 serializes disabled intent as `{"mode":"disabled"}` and enabled
intent as `{"mode":"fresh","config":{"path":"..."}}` or the corresponding
`resume` mode. Normalized readers reject the obsolete independent `resume` field
and old session objects. Plan schema 7 still omits runtime session intent, and
session database schema 5 stores typed mutation outcomes. `SessionLoadOutcome` and report
`ResumeOutcome` describe the observed selection result, not the request mode.
CLI options, session exclusions and metrics collision rules remain in their
existing guides.[^issue-896-config][^issue-896-design]

The branch review distinguishes static inspection, Windows checks and pending
platform checks. Changing session normalization or path ownership requires
rechecking all three modes, strict Schema decoding and collision rules.[^issue-896-review]

[^issue-896-config]: [Normalized configuration](../../../../crates/hoimin-core/src/config.rs).
[^issue-896-design]: [Typed session design](../../work/designs/2026-10-15-issue-896-typed-session-design.md).
[^issue-896-review]: [Review and verification](../../work/reports/2026-10-15-issue-896-review.md).

## Required persisted budgets (Issue #916)

New schema-5 session databases require a positive eight-byte BLOB budget with
NOT NULL enforced independently of CHECK constraints. Existing schema-5 databases
with nullable DDL remain readable and writable without schema rewrites when
their budget values satisfy that contract. NULL is corrupt stored data and
returns `session.corrupt`, as do other invalid storage types; it no longer has a
separate compatibility diagnosis. Selection, ownership rechecks and conditional
updates retain their ordering. Schema version 5, release floor 0.8.0 and unsigned
big-endian budget encoding remain unchanged.[^issue-916-budget]

The original schema-5 golden retains the previous nullable DDL for compatibility
and corrupt-reading tests. A separate required-budget golden checks complete
schema and logical-row regeneration for newly created databases. Budget/resume
oracle correspondence concerns current positive budgets and eligibility; old
NULL migration conventions are historical, not supported reader states.

[^issue-916-budget]: [Required session budget design and validation plan](../../work/plans/2026-10-15-issue-916.md).

# Required saved run arrays (Issue #923)

`RunConfig` requires an explicit `import_roots` array, as it already requires
`fingerprint_files`. Missing and null arrays fail typed configuration/event
reading and review's report reader. Empty arrays remain valid. Progress keeps
`normalized_config` opaque and does not apply these typed field requirements.
Report schema 6, session schema 5 and fingerprint bytes remain unchanged. Read
affected reports with their producing binary or rerun; current writer output
needs no regeneration.[^issue-923-config][^issue-923-compatibility]

[^issue-923-config]: [Normalized configuration types](../../../../crates/hoimin-core/src/config.rs).
[^issue-923-compatibility]: [Required saved arrays compatibility notice](../../../user/reference/compatibility.md#required-saved-configuration-arrays-in-090).

## Typed reuse decision (Issue 940)

`resume_policy` returns `ResumeDecision::Reuse(ReusedMutationStatus)` for Killed
and Survived. Its callers receive the reusable status from the decision, without
reading the broad stored status again. StoredResult still permits Timeout,
OutOfMemory, ProcessLimit, Error and NotRun; those results require rerunning.
[^issue-940-policy]

The public Rust enum now carries a payload. Its derived Serde reuse value changes
from `"Reuse"` to an object such as `{"Reuse":"killed"}`. Callers must bind the
payload or match `Reuse(_)`; there is no compatibility adapter. Report schema 6,
session schema 5 and their result formats remain unchanged. Review records the
repository consumers and checks; changing reuse eligibility requires checking
both policy and persisted-result round trips.[^issue-940-review]

[^issue-940-policy]: [Resume decision and policy](../../../../crates/hoimin-core/src/resume.rs).
[^issue-940-review]: [Issue 940 review and verification](../../work/maintenance/2026-10-16-issue-940.md).

## Duplicate report configuration fields (Issue #939)

Review decodes `run.normalized_config` into `RunConfig` as part of the original
JSON document decode. It rejects duplicate known configuration fields before a
map can discard them, including nested fields and equivalent escaped key names.
Required-field, null, unknown-field and typed-value checks remain in the existing
configuration decoders. The private report document selects its configuration
type per consumer; schema and event structure validation stay shared.[^issue-939-reader]

At #939, progress accepted an opaque object or null without typed configuration
checks. Issue #1027 retains that outer contract while validating recognized
schema-closed children as described below. Neither change adds review's project
filesystem checks to progress. The #939 duplicate-field correction required no
regeneration or version-floor increase.[^issue-939-reader][^issue-939-compatibility][^issue-1027-reader]

The verification record distinguishes raw-JSON RED/GREEN regressions, preserved
progress behavior, existing Lean corpus correspondence and broader test results.
Recheck these contracts when changing the report header representation,
configuration decoding or the JSON/JSONL read boundary.[^issue-939-verification]

[^issue-939-reader]: [Shared report reader](../../../../crates/hoimin-cli/src/artifacts/run_report.rs).
[^issue-939-compatibility]: [Duplicate report configuration compatibility notice](../../../user/reference/compatibility.md#duplicate-report-configuration-fields).
[^issue-939-verification]: [Issue 939 implementation and verification](../../work/maintenance/2026-10-16-issue-939.md).

# Preflight fingerprint ownership (Issue #973)

`RunState::with_fingerprint` was removed because preflight overwrote its value.
Fresh BeginSession, resumed LoadSession and a fresh fallback after LoadSession
all use the preflight fingerprint. Enabled sessions without it still fail with
`MissingFingerprint`; disabled sessions need none, and stopping before preflight
does not begin a session. No compatibility constructor remains.[^issue-973-evidence]

[^issue-979-compatibility]: [Current format and fingerprint migration](../../../user/reference/compatibility.md).
[^issue-973-evidence]: [Fingerprint-flow characterization and constructor removal](../../work/maintenance/2026-10-18-cli-ownership-and-resource-limits/task-4-report.md).

# Regular-file report inputs (Issue #985)

Progress opens reports through the shared regular-file admission helper and
parses the validated descriptor. On Unix, nonblocking open followed by descriptor
metadata validation rejects writerless FIFOs, including symlink paths, without
waiting for a writer. Regular-file symlinks,
JSON/JSONL parsing and caller-specific errors retain their behavior; review's
64 MiB input cap is not applied to progress. This admission rule does not bound
all filesystem operation times or process RSS.[^issue-985-admission]

The public CLI tests independently exercise the file kinds, both report formats
and an input exceeding review's cap. Their deadline guard kills and reaps the
child on regression. The record reports macOS tests and leaves other platform
execution explicit.[^issue-985-admission]

[^issue-985-admission]: [Regular-file admission and verification record](../../work/maintenance/2026-10-18-issue-985.md).

[^issue-992-identity]: [crates/hoimin-core/src/candidate.rs](../../../../crates/hoimin-core/src/candidate.rs).
[^issue-992-reader]: [crates/hoimin-cli/src/artifacts/run_report.rs](../../../../crates/hoimin-cli/src/artifacts/run_report.rs).


# Historical human report escaping (Issue #1002; retired in #1104)

This section records the retired renderer and its original test observations.
The linked committed renderer shows the integrated implementation at `34e33490`.
The Issue #1002 intermediate working-tree SHA remains in the source metadata;
those exact intermediate bytes were not recovered, so `reference_sha256`
identifies the linked committed file separately. Current JSON serializers retain
logical field values, and the remaining `HumanText` uses serve plain errors, help
and warnings rather than a human report format.[^issue-1002-human-report][^current-run-render][^current-output-contract]

Human run events, fingerprint provenance, session diagnostics and ordinary event
diagnostics share the `HumanText` presentation policy with preview, review and
progress. External fields escape controls and line separators while preserving
ordinary Unicode. Renderer-owned separators remain actual newlines. Machine
serializers continue to receive the original strings.[^issue-1002-human-text][^issue-1002-human-report]

The `baseline.output` diagnostic body alone uses an explicit multiline projection:
LF/TAB remain readable, other controls are escaped, and existing textual escapes
are preserved once. Its code and level still use ordinary single-line projection.
This preserves the separate child-output streaming contract without changing
capture, chunking or JSON/JSONL messages.[^issue-1002-human-report][^issue-1002-human-tests]

Parameterized renderer tests cover C0/C1 controls, Unicode, literal backslashes,
and baseline layout. Property tests require single-line human fields to contain
no control characters or Unicode line separators. JSON/JSONL tests compare the
original candidate and diagnostic values after parsing. These are native macOS
results, not evidence of native Linux/Windows execution or of Unicode visual
spoofing prevention.[^issue-1002-human-tests]

[^issue-1002-human-text]: [Shared human text projection](../../../../crates/hoimin-cli/src/human_text.rs).
[^issue-1002-human-report]: [Integrated historical human renderer](https://github.com/HayaoSuzuki/hoimin/blob/34e3349099ce7fd61838629ee8c0d0b814e65a5d/crates/hoimin-cli/src/report/human.rs).
[^issue-1002-human-tests]: [Human and machine report regression tests](../../../../crates/hoimin-cli/tests/report_handler.rs).

## Janitor report schema 9 (Issue #1015)

Report/event schema 9 replaces `disk.stale_roots_reclaimed` with required nullable
`disk.janitor`. Rust decoding rejects a missing field; explicit null means no
observation. Non-null summaries distinguish inspected, reclaimed, already absent,
preserved and unresolved roots, acknowledged deleted entries, and scan/detail
omissions. Readers reject older report versions instead of adapting their shapes.
[^issue-1015-wire]

The 0.14.0 package floor carries this report change. Plan schema 10, session schema
5, fingerprint 13 and candidate identities do not change. Run and verify always
include bounded ordinary retention details and failure diagnostics. The CLI
`--verbose` flag, runtime `ReportPresentation` type and argument, and
`detail_omissions.suppressed_normal_details` field have been removed. Detail
capacity losses and message truncations remain explicit; counts and exit policy
do not depend on retained details. This section supersedes earlier current
report-version and floor statements, without changing historical verification
evidence.[^issue-1015-compatibility][^issue-1015-janitor]

[^issue-1015-janitor]: [Current janitor wire types](../../../../crates/hoimin-core/src/report/janitor.rs).
[^issue-1015-wire]: [Core report types and required-nullable decoder](../../../../crates/hoimin-core/src/report.rs).
[^issue-1015-compatibility]: [Schema 9 compatibility notice](../../../user/reference/compatibility.md#structured-startup-cleanup-in-0140).

[^issue-1010-wire]: [MutantFinishedの直列化と検査](../../../../crates/hoimin-core/src/report.rs)。
[^issue-1010-human]: [当時のhuman完了行](https://github.com/HayaoSuzuki/hoimin/blob/34e3349099ce7fd61838629ee8c0d0b814e65a5d/crates/hoimin-cli/src/report/human.rs)。

[^priority-six-compatibility]: [Current combined schema-9 notice](../../../user/reference/compatibility.md#structured-startup-cleanup-in-0140).

# Closed current report payloads (Issue #1027)

Current JSON/JSONL event payloads and schema-closed descendants reject unknown
fields. The shared streaming envelope consumes and validates `kind` once before
typed payload decoding. It retains original map entries, so duplicate known
keys and escaped equivalent names are rejected without a generic JSON map
discarding them. Nested raw disk integers still reach their existing decoder.
Candidate identity, status/outcome, sequence and summary checks remain separate
semantic requirements.[^issue-1027-report][^issue-1027-reader]

Progress accepts null or an open outer `normalized_config` object and leaves
unrecognized configuration fields opaque. Recognized `environment`, `session`
and `selection.changed` children use their typed decoders, including closed-field
and duplicate-key checks. Review continues to decode the complete `RunConfig`.
The change does not close intentionally open objects or introduce an older-schema
compatibility path.[^issue-1027-reader]

Regression matrices cover valid, unknown-field and duplicate-key inputs across
event variants and nested objects in JSON and JSONL. Producer output and golden
fixtures remain accepted; invalid progress/review inputs return exit 2. The
[report review record](../../work/maintenance/2026-10-20-git-report-and-runtime-boundaries/report.md)
records the executed scopes. These tests establish the closure boundary, not
general equivalence between every JSON Schema constraint and Rust validation.
Recheck new event variants and nested wire objects at both the schema and typed
reader boundaries.[^issue-1027-tests]

[^issue-1027-report]: [Event envelope and closed payload types](../../../../crates/hoimin-core/src/report.rs).
[^issue-1027-reader]: [Shared progress/review typed readers](../../../../crates/hoimin-cli/src/artifacts/run_report.rs).
[^issue-1027-tests]: [JSON/JSONL closed-object regression matrix](../../../../crates/hoimin-cli/src/artifacts/run_report/closed_wire_tests.rs).

# Local execution exit policy

A complete `run` or `verify` returns 0 even when mutants survive. Reports retain
mutant statuses, counts, scores and histories for agent investigation. Errors,
baseline failures, incomplete runs and cancellation retain exit codes 2, 3, 4 and
130 respectively. Progress emits comparison states in JSON and provides no
regression exit gate.[^local-exit-policy]

The core exit policy has four independent fault flags: interruption,
infrastructure error, baseline failure and incompleteness. It no longer carries
a survivor flag; killed/survived counts still determine the reported mutation
score.[^local-exit-implementation] The Lean model and proofs express the same
fault precedence and complete-run success rule. The Rust oracle adapter checks
the generated cases against the policy and score functions; that correspondence
does not establish native process or filesystem behavior.[^local-exit-model][^local-exit-proofs][^local-exit-correspondence]

[^local-exit-policy]: [Current result and exit-code contract](../../../user/guides/usage.md#results) and [progress comparisons](../../../user/guides/usage.md#mutation-progress-reports).
[^local-exit-implementation]: [Core exit policy and mutation summary](../../../../crates/hoimin-core/src/report.rs).
[^local-exit-model]: [Mutation score and exit-policy model](../../../../formal/HoiminOracle/HoiminOracle/MutationScoreExitPolicyModel.lean).
[^local-exit-proofs]: [Score and exit-policy proofs](../../../../formal/HoiminOracle/HoiminOracle/MutationScoreExitPolicyProofs.lean).
[^local-exit-correspondence]: [Rust correspondence with generated policy cases](../../../../crates/hoimin-core/tests/lean_mutation_score_exit_policy_oracle.rs).


# Progress output schema 3 (Issue #1028)

Progress JSON emits schema 3 for both details modes. The required `details`
field is null when the caller did not request details. A requested object keeps
its availability and eligibility fields; an unusable final adjacent pair yields
`available: false`. The canonical schema permits exactly these null/object
forms and rejects missing details and superseded output versions.[^issue-1028-render][^issue-1028-schema]

Details limits bound the listed transitions. They do not alter comparison counts
or stalled/saturated decisions. The regression exit gate was later removed;
valid comparisons now return 0 for every state, while input, validation and
output failures return 2.[^local-exit-policy] The progress tests cover zero and
ordinary limits, available and unavailable pairs, unequal candidate sets, and duplicate-identity input rejection. At the Issue #1028 snapshot they compared output
with a shared golden and retained JSONL, human output and input-reader
regressions; #1104 subsequently removed the human renderer.[^issue-1028-tests]

The package floor remains 0.14.0. The current-format policy does not require
backward compatibility or a minor-version increase for this output change.
At the Issue #1028 snapshot, report/event schema 9, plan schema 10, session
schema 5 and fingerprint schema 13 were unchanged. A progress output version is independent of the report input
version.[^issue-1028-compatibility]

The sources record their comparison revisions and content hashes.
The focused checks ran on macOS; this entry does not claim Linux or Windows
execution. Recheck these claims when changing JSON serialization, details
selection, display limits, schema definitions or exit policy.

[^issue-1028-render]: [Progress JSON rendering](../../../../crates/hoimin-cli/src/progress/render.rs).
[^issue-1028-schema]: [Current progress schema](../../../user/reference/json-schema/progress-result.schema.json).
[^issue-1028-tests]: [Progress integration and schema checks](../../../../crates/hoimin-cli/tests/progress.rs).
[^issue-1028-compatibility]: [Current-format policy and progress output](../../../user/reference/compatibility.md).

# Resolved individual mutant timeout (Issue #1012)

Current report/event schema 10 requires `resolved_mutant_timeout` in the final
summary. JSON places it under `summary`; JSONL includes it on `run_finished`.
The machine stores the cap when constructing its first `RunMutant` request and
shares that exact Duration with every subsequent request and the final summary.
The reporter does not calculate a second value. Auto and fixed arithmetic,
classification, exit policy and formal proof sources remain unchanged.[^issue-1012-machine][^issue-1012-wire]

The field is either an object with integer `secs` and `nanos`, preserving
nanoseconds, or explicit null. Null means no mutant process request was
constructed, including failed baselines, empty selections, reuse-only runs and
pre-dispatch stops. Missing fields, arrays, unknown duration fields and nanos
outside 0..999,999,999 are rejected. The same canonical duration decoder serves
elapsed and resolved timeout fields.[^issue-1012-duration][^issue-1012-schema]

Public CLI regressions cover auto JSON, fixed JSONL, failed baselines and
verify's saved fixed value. Current readers accept schema 10 directly; older
reports must be regenerated. Plan schema 10, session schema 5, fingerprint
schema 13 and progress output schema 3 retain their existing formats. Recheck
the request/summary correspondence and no-request cases when changing dispatch
or timeout resolution.[^issue-1012-cli-tests][^issue-1012-wire]

[^issue-1012-machine]: [Execution requests and summary](../../../../crates/hoimin-core/src/machine.rs).
[^issue-1012-wire]: [Current report wire types](../../../../crates/hoimin-core/src/report.rs).
[^issue-1012-duration]: [Canonical report duration decoder](../../../../crates/hoimin-core/src/resume.rs).
[^issue-1012-schema]: [Current event schema](../../../user/reference/json-schema/run-event.schema.json).
[^issue-1012-cli-tests]: [Public timeout reporting tests](../../../../crates/hoimin-cli/tests/resolved_timeout.rs).

# Streaming progress inputs (Issue #1055)

Progress probes routing from the opened descriptor, rewinds it, and decodes JSON
through a buffered reader. Both passes share the initial-length budget, so an
append between routing and decoding cannot expand the budget. JSONL exposes one
physical line to the JSON decoder without retaining its raw bytes. Each nonblank line
must contain exactly one event; multiline events and trailing JSON are rejected.
The fingerprint covers the complete successful decoding read, including ignored
whitespace.[^issues-1054-report][^issues-1054-jsonl][^issues-1054-reader]

No fixed total-size or line cap is imposed. The initial-length read policy
rejects observed append and early truncation, but does not detect every in-place
rewrite. Retained mutants and JSONL sequence-validation state remain necessary.
The core event decoder still temporarily holds one event's RawValue and decoded
payload; eliminating the report/line buffer does not bound all heap to a small
constant. The run header ignores opaque configuration directly without an
internally tagged enum's intermediate tree.[^issues-1054-report][^issues-1054-jsonl]

After schema checks, raw events convert once to typed baseline/mutant/summary
payloads. Both the run header and the shared event envelope require a string
`kind` before enum dispatch; externally tagged object forms are rejected.
Structural validation and usable-result construction no longer repeat
kind matches or depend on unreachable document-kind branches. Identity,
sequence, summary, duplicate-key and closed-descendant checks remain in place.
Progress keeps adjacent report pairs and the multiple-report stall/saturation
semantics. Review's bounded-input policy and persistence remain unchanged.
[^issues-1054-report][^issues-1054-event-kinds][^issues-1054-report-heap]

[^issues-1054-report]: [Shared report reader and typed payloads](../../../../crates/hoimin-cli/src/artifacts/run_report.rs).
[^issues-1054-jsonl]: [Streaming physical-line reader](../../../../crates/hoimin-cli/src/artifacts/run_report/jsonl.rs).
[^issues-1054-reader]: [Finite regular-file read policy](../../../../crates/hoimin-cli/src/artifacts/mod.rs).
[^issues-1054-report-heap]: [Bounded JSON/JSONL heap regression](../../../../crates/hoimin-cli/tests/progress_report_heap.rs).

[^issues-1054-event-kinds]: [String-only shared event discriminator](../../../../crates/hoimin-core/src/report.rs).

Current implementation and bounded verification evidence: see the change record.
[^issues-1054-evidence]

[^issues-1054-evidence]: [Implementation and validation record](../../work/maintenance/2026-10-21-git-capture-and-streaming-inputs/README.md).

# Optional duplicate confirmation and review decoding (Issues #1061 and #1062)

Progress's optional byte confirmation reopens equal-fingerprint report paths.
Both opened descriptors now have initial-length budgets through `SnapshotReader`.
Observed growth or early truncation omits the duplicate annotation, as other
confirmation I/O failures do, without making the input unusable or changing
comparison/saturation. Exact bytes still decide collisions. This is finite
reading, not an atomic snapshot or detection of all same-length rewrites.
[^issue-1061-duplicate]

Review's JSON-only entry decodes the current typed configuration/document once
and checks the document schema before the review caller resolves the project root. It no longer
probes the header solely to prioritize unsupported-schema guidance for obsolete
shapes. Nested event and structure checks remain in the decoder; complete-run and
passing-baseline policy now belongs to review input processing.
Progress's JSON/JSONL dispatch probe is still necessary and remains separate;
review retains its existing 64 MiB input bound.[^issue-1062-review]

See the [audit and implementation record](../audits/design-2026-10-22-post1059.md)
for static findings, observed regression sensitivity and execution limits.

[^issue-1061-duplicate]: [Finite optional byte confirmation](../../../../crates/hoimin-cli/src/progress/duplicate.rs).
[^issue-1062-review]: [Single typed review decode](../../../../crates/hoimin-cli/src/artifacts/run_report.rs).

# Publish completed review stores (Issue #1071)

First review-store creation initializes and validates schema 2 in an owned private
directory beside the destination. SQLite is closed and the DB file synced before
no-clobber publication. The store then opens the public pathname; a competing
initializer opens and validates the winner there. Incomplete private state is
never exposed as the public destination. Existing empty, corrupt, foreign and
unsupported stores are still rejected, with no schema-zero repair or polling.
Review history and expected-revision conflict semantics remain.[^issue-1071-store]

The private directory owns temporary databases and journals through ordinary
errors and unwinding. Forced termination can leave private remnants, which later
initializers neither adopt nor delete; the public destination remains retryable
if publication has not occurred. This rule does not prove all SQLite crash
recovery or power-loss durability, and directory fsync is not added. Recheck
no-clobber behavior, handle lifetimes and native platform tests when changing
publication or the tempfile dependency.[^issue-1071-store]

Tests inject errors/panics before publication, preserve a newly appeared foreign
file, reopen a populated winner, and rendezvous two private initializers before
publication. Existing invalid-store bytes remain unchanged. These deterministic
error/unwind tests are distinct from forced-kill experiments; native execution
scope is recorded separately.[^issue-1071-tests]

[^issue-1071-store]: [Private review-store initialization and publication](../../../../crates/hoimin-cli/src/review/store.rs).
[^issue-1071-tests]: [Review-store failure and concurrent-initialization regressions](../../../../crates/hoimin-cli/src/review/store_tests.rs).

See [Issues #1070–#1071 evidence](../../work/maintenance/2026-10-22-manifest-reads-and-review-publication/README.md)
for current verification, rather than extending earlier formal-model results to
filesystem publication.

# session 受入れと実行 ID の所有者（Issues #1073・#1075）

session の受入れは版番号だけで決めない。application ID が 0 であり、現行
initializer と同じ table・制約・index を持つ schema 5 を受け入れる。必須の
budget 制約がない過去の nullable schema 5 は、行が有効でも拒否する。別用途の
DB や未対応版に WAL を設定せず、新しい保存先を案内する。[^issue-1073-schema]

閉じた WAL DB の事前確認には immutable read を使い、補助ファイルの生成を
避ける。rollback mode では通常の read-only 接続で初期化中のロックを尊重する。
書込み接続の版・用途・schema 検査は同じ read transaction で行い、空の DB の
初期化前には書込みロック下で再確認する。WAL 設定は受入れ・初期化の後とする。
これは任意の同時書換えや hot journal recovery の保証ではなく、immutable な
事前確認は active WAL frame を読まない。[^issue-1073-schema]

`RunState` は `RunIdentity::Ephemeral` / `Session` に ID を一つだけ所有する。
設定上の session mode と、create/resume の受理によって session が確立した事実を
区別する。確立時に生成 ID を置き換え、report・process・result は同じ ID を読む。
lookup・保存・finish は確立した session にだけ実行する。既存の最終化状態は別の
責務として残し、ID のための重複フィールドや fallback を設けない。[^issue-1075-identity]

[^issue-1073-schema]: [Session admission and initialization](../../../../crates/hoimin-cli/src/session/schema.rs).
[^issue-1075-identity]: [Single run-identity owner](../../../../crates/hoimin-core/src/machine.rs).

動作検証と保証の範囲は [実装記録](../../work/maintenance/2026-10-22-session-admission-and-run-identity/README.md)
を参照する。過去の Lean モデルの結果を、新しい DB 識別処理の証明として扱わない。

[^issue-1073-correspondence]: [Schema oracle correspondence modes](../../../../formal/HoiminOracle/HoiminOracle/SchemaMigrationCases.lean).
[^schema-internal-fixtures]: [SQLite のロック取得と容量不足を構成する内部テスト](../../../../crates/hoimin-cli/src/session/schema.rs)。
[^schema-admission-matrix]: [SQLite の受理条件を公開 API で比較するアダプター](../../../../crates/hoimin-cli/tests/lean_schema_migration_oracle.rs)。

## Review admission and display ownership (Issues #1077–#1078)

Existing review stores are inspected as regular files before SQLite is opened.
A SQLite journal header other than DELETE format is rejected without opening
SQLite, so rejecting a foreign WAL store cannot create its `-wal`/`-shm` files.
This bounded inspection does not claim protection against concurrent path
replacement, foreign writers or hot-journal recovery.[^issue-1077-admission]

The loaded snapshot owns review events through synchronous rendering. Private
rows borrow their history slice and latest event rather than cloning a second
history. JSON still includes both the latest review and complete history;
persistent history and revision-conflict semantics remain.[^issue-1078-borrow]

[^issue-1077-admission]: [Review store admission](../../../../crates/hoimin-cli/src/review/store.rs).
[^issue-1078-borrow]: [Borrowed review projection](../../../../crates/hoimin-cli/src/review/mod.rs).

## Borrowed review identity checks (Issue #1083)

Read-only plan admission and stored review-key validation use the existing
CandidateIdentityRef instead of materializing owned descriptors/identities just
for stable-ID comparison. Schema, normalization and mismatch rejection keep their
meaning. Persisted ReviewKey ownership, full descriptor comparison and source
validation remain separate responsibilities.[^issue-1083-plan][^issue-1083-store]

[^issue-1083-plan]: [Read-only plan identity validation](../../../../crates/hoimin-cli/src/plan.rs).
[^issue-1083-store]: [Stored key validation](../../../../crates/hoimin-cli/src/review/store.rs).

# Session hardlink admission (Issue #1085)

Existing session paths must point to regular files with a single hard link.
Admission checks the opened descriptor's native link count before opening any
file-backed SQLite connection, enabling WAL, initializing schema or creating a
run ownership lock. A multi-link file is rejected even when it already contains
a current session; hoimin does not unlink, convert or repair it. New destinations
and single-link empty/current databases keep the existing admission behavior.
[^issue-1085-admission][^issue-1085-links]

This protects pre-existing aliases, including a session path sharing an empty
project source. It is not synchronization against concurrent path replacement or
link creation. No schema version, legacy reader or migration is introduced.
See the [implementation evidence](../../work/maintenance/2026-10-22-session-hardlinks-and-borrowed-data/README.md)
for public CLI and closed-database regression coverage.

[^issue-1085-admission]: [Session admission before SQLite access](../../../../crates/hoimin-cli/src/session/schema.rs).
[^issue-1085-links]: [Native descriptor link counts](../../../../crates/hoimin-cli/src/file_links.rs).

# Complete borrowed descriptors during verify and mutation (Issue #1089)

Verify compares rediscovered and planned descriptors using the complete borrowed
CandidateDescriptorRef; source validation accepts the current candidate without
an owned descriptor projection. Schema, path, span, original/replacement,
operator, location, symbol and hash remain comparison inputs. Assigned ID and
sequence remain excluded from descriptor comparison; the separate stable-ID
check still validates identity.[^issue-1089-plan]

Worker mutation validation likewise passes the current candidate to the shared
core source validator. Manifest length/hash, finite reads, encoding, original
matching, stable identity, permission and write ordering retain their checks.
Source bytes and runtime-contract evidence retain ownership independently of
the descriptor view.[^issue-1089-mutation]

See the [implementation evidence](../../work/maintenance/2026-10-22-borrowed-descriptor-validation/README.md)
for measured representative validation/comparison windows and limits.

[^issue-1089-plan]: [crates/hoimin-cli/src/plan.rs](../../../../crates/hoimin-cli/src/plan.rs).

[^issue-1089-mutation]: [crates/hoimin-cli/src/workspace/mutation.rs](../../../../crates/hoimin-cli/src/workspace/mutation.rs).

# Session companion admission (Issue #1094)

Before any file-backed SQLite connection, session admission also checks existing
journal, WAL and SHM entries. Missing entries are allowed; symlinks/nonregular
entries and inspection errors fail before SQLite can create or modify artifacts.
For regular entries, the opened descriptor must have one native hard link. A
shared companion produces the same typed SharedFile category as a shared database
body, even for foreign or unsupported databases. The check uses the canonical
SessionArtifacts database path and SqliteCompanions native suffixes.
[^issue-1094-admission][^issue-1094-public]

No unlink/repair/journal-mode conversion, schema migration, public setting,
dependency or project-wide inode index is introduced. Single-link sessions and
actual incomplete-run resume remain supported. The checks do not synchronize
with concurrent pathname replacement or link creation. See the
[implementation evidence](../../work/maintenance/2026-10-23-session-companion-hardlinks/README.md) for the
RED/GREEN matrices, normal controls and platform verification scope.

[^issue-1094-admission]: [Pre-connection companion and native unit checks](../../../../crates/hoimin-cli/src/session/schema.rs).
[^issue-1094-public]: [Public CLI source-protection and resume regressions](../../../../crates/hoimin-cli/tests/session_hardlinks.rs).

[^current-report-boundary]: [Neutral structural report reader](../../../../crates/hoimin-cli/src/artifacts/run_report.rs).
[^current-progress-input]: [Progress usability classification](../../../../crates/hoimin-cli/src/progress/input.rs).
[^current-progress-errors]: [Progress output and input errors](../../../../crates/hoimin-cli/src/progress/mod.rs).
[^current-review-input]: [Review input acceptance](../../../../crates/hoimin-cli/src/review/input.rs).
[^current-run-render]: [Current execution report encoders](../../../../crates/hoimin-cli/src/report/mod.rs).
[^current-telemetry]: [Binary-owned JSON diagnostics](../../../../crates/hoimin-cli/src/telemetry.rs).
[^current-output-contract]: [Current CLI and format policy](../../../user/reference/compatibility.md).
