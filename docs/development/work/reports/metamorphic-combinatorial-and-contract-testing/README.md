# メタモルフィック・組合せ・契約・増強テストの評価

2026-11-22。対象は #1177、#1179、#1182、#1186。
今回の結果は、テスト改善手順への取り込みを支持する一方、hoimin に専用の生成・診断機構を追加する根拠にはまだならない。
実験は現在の実用コードのコピーで行ったが、対象は同一リポジトリの小さい3箇所に限られる。
各手法一般の有効性を否定する結果ではない。

| Issue | 今回の判断 | 次に着手する内容 |
|---|---|---|
| [#1186](https://github.com/HayaoSuzuki/hoimin/issues/1186) 入力・assertion増強 | 手順改善を優先。専用生成器は保留 | survivor の原因を入力不足と観測不足に分け、両方を変える前に片方ずつ比較する手順を既存skillへ取り込む |
| [#1182](https://github.com/HayaoSuzuki/hoimin/issues/1182) mock/fake契約 | 実依存との契約比較を採用候補にする。自動診断は保留 | mockの外へ出る境界を確認し、実依存・fakeに同じ観測を適用する。呼び出し列の完全一致を意味的正しさと同一視しない |
| [#1179](https://github.com/HayaoSuzuki/hoimin/issues/1179) 組合せテスト | 小規模では全列挙を優先。組合せ生成器の内蔵は保留 | 全列挙が実用的でない対象を選び、制約を含む網羅率と未検出faultを再評価する。生成結果の検算は必須 |
| [#1177](https://github.com/HayaoSuzuki/hoimin/issues/1177) メタモルフィックテスト | 独立した仕様根拠がある関係を外部テストで使う。自動生成器は保留 | 正解を直接書きにくい別対象、特に変換往復や異なる実装の比較で追加評価する。今回の合計は直接オラクルが安価 |

この文書は評価結果と提案であり、上表のskill変更や製品機能は実装していない。

## 実験の条件

製品コードの基準は `89889b94b5113bf7979b05766a709cfd4afa74db`。
測定時のHEAD `1e23185e` は前回の研究資料だけを追加したコミットで、対象ソースは同じ。
`tools/ci_metrics.py` と `tools/ci_selection.py` のバイト列を複製し、既存テストの該当関数も本体とparametrizeを保って抽出した。
ソース、テスト原本、hoiminバイナリ、外部generatorのハッシュは [provenance.json](evidence/provenance.json) にある。
使用環境はWindows、Python 3.14.9、Hypothesis 6.170.15、allpairspy 2.5.1、hoimin 0.15.0。

同じ群の各比較では、候補辞書全体の一致を検証した。
CLI が生成した19種類のmutantを25条件、延べ140回、140.40秒で実行した（入力準備・未変異テストを含む）。
全25条件でbaseline成功・完走を確認し、timeoutや収集エラーをkillに数えていない。
未変異の評価テストは538ケース成功した。
Gitインデックスから復元したコピーでも同じ538ケースが成功し、ソースのハッシュ一致を確認した（[clean-checkout.json](evidence/clean-checkout.json)）。
予算と実行前レビューは [design.md](design.md)、測定値は [execution.json](evidence/execution.json)、候補ごとの結果と再実行診断は [analysis.json](evidence/analysis.json) に保存した。

## #1177: 合計の関係は一部の誤りを見逃す

`total` は欠測を `None` として保存し、既知の測定値は合計する。
順序反転による不変性、連結と部分和の関係、欠測の吸収を検査した。
数値は0〜9の整数、長さ8以下とし、IEEE浮動小数の一般的な結合則は仮定していない。
同じmutantを関係の両側で実行している。

| テスト | 検出 / 候補 |
|---|---:|
| 既存の欠測・ゼロの単体テスト | 3 / 4 |
| 関係だけ | 2 / 4 |
| 既存の単体テスト＋関係 | 3 / 4 |
| 既存の単体テスト＋関係＋独立した合計assertion | 4 / 4 |
| 既存の単体テスト＋既存の集計テスト | 4 / 4 |

単体テストで残ったのは、既知の数値を捨てて合計0を返す変異だった。
非ゼロの合計を検査する既存の集計テストはこれを既に検出している。
したがって、この対象では関係追加による既存テスト以上の検出力は得られなかった。

候補関係の反例も元コードで検査した。
`[1e308, 1e308, -1e308]` の順序反転は合計を `inf` から `1e308` に変え、要素複製は合計を変え、欠測を0で置換すると結果の意味が変わる。
これら3関係を採用しない理由を [analysis.json](evidence/analysis.json) に記録した。
これは人為的な候補の検査であり、LLM生成器の正答率測定ではない。

[MR-Coupler](https://arxiv.org/abs/2604.10126) は機能的な結び付きから関係候補を生成し、増強とmutation analysisで検証する研究である。
今回測ったのは外部pytestで関係を実行・比較する部分であり、論文の生成器や実バグ検出率の再現ではない。

## #1179: 網羅率と検出力を別々に検査する

cgroup判定の4因子は、pushか、mainか、明示的許可があるか、Rustが対象か。
判定式自体は実コードを使い、その直前のGit差分分類だけを置換して各条件を独立に設定した。
このモデルには禁止組合せがなく、全16通りが実行できる。
比較したCLI mutantは比較演算子の反転3件と `and` → `or` の3件。

| 入力集合 | ケース数 | 検出 / 候補 |
|---|---:|---:|
| 既存CLIテスト | 5 | 6 / 6 |
| 全列挙 | 16 | 6 / 6 |
| allpairspy 2-way | 6 | 6 / 6 |
| 同件数のrandom、3seed | 各6 | 6 / 6、6 / 6、4 / 6 |
| 検算・補完済み3-way | 10 | 6 / 6 |
| 同件数のrandom、3seed | 各10 | 6 / 6、6 / 6、6 / 6 |

allpairspy 2.5.1 の `AllPairs([[False, True]] * 4, n=3)` は5行を返したが、必要な32個の3因子射影のうち14個が欠けた。
最初の検算で実験を停止し、生の出力と欠落を保存した。
欠けた射影を多く覆う行を全16通りから決定的に追加し、10行で全射影を満たすことを再検査してから比較した。
したがって、表の3-wayはgeneratorの生出力ではなく補完済み集合である。
この発見をライブラリ全般や他の版へ一般化しない。
[allpairspy公式資料](https://github.com/thombashi/allpairspy) はn-wise生成を案内しているが、保証の代わりにはならない。

さらに「4条件のうち一つを落とす」4種類の既知仕様違反を、CLI候補とは分けた有限モデルで各入力集合に適用した。
結果は [analysis.json](evidence/analysis.json) の `seeded_model_probes` にある。
同じkill数でも、別の誤りに対する検出力が同じとは限らない。
Leanでは、正しい3-way集合でも一つの条件脱落を見逃す反例を証明した。

[NISTの組合せテスト資料](https://www.nist.gov/publications/practical-combinatorial-testing) に基づく入力設計は有用だが、今回の規模では16通りを直接書ける。
異なる実行経路を使う既存CLIテストとin-processテストの時間差を、組合せ生成による高速化とは解釈しない。
制約付き・多数因子の問題での採用判断は未解決。

## #1182: 固定fakeの見逃しと過剰なmock検査を区別する

`changed_paths` が利用する実Gitとの契約を、一時リポジトリ内のrenameで比較した。
追加テストには空白・日本語を含むパスを使い、出力順序は契約に含めなかった。
固定fakeと引数完全一致fakeは意図的な対照であり、既存製品のmockに見つかった不具合ではない。

| テスト | 検出 / 候補 |
|---|---:|
| 固定出力fake | 0 / 9 |
| 引数を完全一致で検査するfake | 9 / 9 |
| 実Gitとの契約テスト | 8 / 9 |
| 既存の実Gitテスト | 8 / 9 |

対象はGit引数の削除9件。
最後の `--` を省く変異は今回の契約入力で結果が変わらず、実Gitテストでは生存した。
引数完全一致fakeだけがこれを失敗させるため、「9件検出」を「8件検出」より良い結果とは評価しない。
これは観測した入力内での同値性であり、全入力についての等価mutant判定ではない。

`--no-renames` と `-z` を除いた要求についても実Gitと固定fakeを直接比較した。
この2種類の不一致は、mutationなしの通常の契約テストだけで検出できた。
Gitのrename・NUL区切りの根拠は [git-diff公式仕様](https://git-scm.com/docs/git-diff) にある。
mutationは「引数の変化をfakeが観測しない」弱点を示すが、本物への接続や独立した契約定義を自動で代替しない。

[Spadiniらのmock研究](https://pure.tudelft.nl/ws/portalfiles/portal/94079936/Spadini2019_Article_MockObjectsForTestingJavaSyste.pdf) を動機とする契約維持の評価であり、mutationによる実在の契約逸脱発見は今回0件。
次は既存のmockを持つ別プロジェクトで実在の修正候補が得られるかを測る必要がある。

## #1186: 入力だけを広げてもassertionの不足は残る

各条件40ケースに揃えて入力とassertionを分離した。
狭い入力は0だけ、広い入力は0〜9。
狭い領域は9種類で尽きるため、同件数化のため繰り返した。40種類の独立入力があるという意味ではない。
弱いassertionは「数値で非負」、強いassertionは整数の逐次加算から独立に計算した期待値との一致。

| 入力 | 弱いassertion | 強いassertion |
|---|---:|---:|
| 狭い | 2 / 4 | 3 / 4 |
| 広い | 2 / 4 | 4 / 4 |
| 別seedの広い入力 | 2 / 4 | 4 / 4 |

入力だけの増強では追加検出がなく、両方の改善で4件を検出した。
ただし、既存の集計テストも既に4件を検出している。
この2×2は原因切り分けのための人工的な弱いテストを含み、既存テストから新しいバグを発見した実験ではない。
合計のような対象なら正の値を含む期待値テストを手で一つ追加する方が簡単で、生成基盤が必要な場面ではない。

[DSpot](https://arxiv.org/abs/1811.08330) はJavaの既存テスト増強と開発者による採用を評価している。
今回はその考え方を分解してPythonで比較したもので、自動生成品質・人間の採用率・レビュー工数削減は測っていない。
外部エージェントや人が仕様から候補を作り、既存 `plan` / `verify` で検証するための機能不足は、この範囲では見つからなかった。

## 形式検証と限界

[Evaluation.lean](Evaluation.lean) の6定理はLean 4.32.2で検証し、公理への依存がないことを確認した。
3-wayで十分という誤解と、関係成立が正しさを保証するという誤解を防ぐための有限モデル・反例である。
Python実装、Git、hoiminの実装全体を証明したものではない。
意図的に壊した2モデルが失敗することも確認した。
最初のモナドによる列挙表現では30秒の期限に達したため、同じ16入力を明示列挙にして再検証した。
WindowsではLean内部のメモリ上限と実時間期限を使い、POSIXのプロセス群RSS監視は使っていない。

mutantは網羅的に生成したバグ集合ではなく、固定した演算子が生成した19種類に限られる。
現行テストを超える実バグ発見、外部プロジェクトでの効果、人間による採用・レビュー時間は未測定。
これらが確認できるまでは、研究手法の採用と専用機能の実装を分けて判断する。

## 再実行

リポジトリ直下で、開発用Python、ビルド済み `target/debug/hoimin`、Gitを用意する。
WindowsではPythonとバイナリに `.exe` が必要。
以下はPowerShell用。CLIの一時workspace・プロセス制御が許可される環境で実行する。

```powershell
uv pip install --python .venv/Scripts/python.exe --target .superpowers/evaluation-deps allpairspy==2.5.1
.venv/Scripts/python.exe docs/development/work/reports/metamorphic-combinatorial-and-contract-testing/evaluate.py
.venv/Scripts/python.exe docs/development/work/reports/metamorphic-combinatorial-and-contract-testing/check_evidence.py
.venv/Scripts/python.exe docs/development/work/reports/metamorphic-combinatorial-and-contract-testing/verify_model.py --lean C:/Users/hayao/.elan/toolchains/leanprover--lean4---v4.32.2/bin/lean.exe
```

最後のコマンドのLeanパスは実環境に合わせる。
保存planには測定環境の絶対パスがあるので、別環境ではplanを直接再利用せず `evaluate.py` で再作成する。
`pilot-evidence.json.gz` は先行測定で、既存集計テストを比較に追加する前・入力件数を揃える前の記録。本文の比較には含めない。
