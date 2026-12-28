# アプリの中核を JIT に乗せる — **測る前に宣言する**

規則 11 (R-predeclare)。**この文書は観測より前にコミットする。**
数字が外れたら、この文書は**直さない**。外れたことを結果の側に書く。

対象の issue 相当の事実関係は `docs/investigation/perf-cost-structure.refs.md` にある。

---

## 1. 何をするか

`ZA_MAX_LOCALS_PER_LET = 4`(`src/c/za.c:1098`)のため、
**1 つの `let` が 5 個以上を束ねると、その関数が丸ごと逐次解釈へ落ちる。**

**C は触らない。上限は 4 のままにする。**
アプリ側の `let` を**入れ子に書き換える**だけで JIT に乗せる
(`ZA_MAX_LET_DEPTH` は 16 なので 4×16 まで入る)。

| 関数 | いまの束縛数 | 書き換え後 |
|---|---:|---|
| `pager-run`(`apps/pager.lisp:167-168`) | 5 | 4 + 1 の入れ子 |
| `inspect-run`(`apps/inspect.lisp:538-539`) | 6 | 4 + 2 の入れ子 |

**`editor-run` は対象外。** 束縛を入れ子にしても乗らないことが別の追試で
分かっており、**原因が別に同居している**(`bail` の記録も残らない)。触らない。

### 意味が変わらないことの確認(自分で確かめた)

`let` は**並列束縛**なので、入れ子にすると**後段の init が前段の新しい束縛を見る。**
**どの init も自分たちの束縛名を参照しないときに限って安全**である。

`apps/pager.lisp:167-168` を読んだ。init は 5 つとも
`(dynamic *pager-page-lines*)` / `0` / `0` / `'pager-end` / `t` で、
**`n` / `pages` / `lines` / `reason` / `running` のどれも現れない。**

`apps/inspect.lisp:538-539` を読んだ。init は 6 つとも
`v` / `nil` / `0` / `0` / `'inspect-eof` / `t` で、
**`v` は仮引数**(`(defun inspect-run (v in out)`)であって束縛ではない。
`cur` / `path` / `moves` / `depth` / `reason` / `running` のどれも現れない。

よって**どちらも入れ子にして安全**である。

---

## 2. 減る量の導出(規則 13: 記録せず導出する)

### 2-1 逐次解釈が 1 反復あたり何を確保するか

読んだのは 3 箇所:

| 読んだもの | 分かったこと |
|---|---|
| `src/c/eval.c:28-48` `eval_args` | **引数 1 個につき対を 1 つ**作る(`os_make_cons(head, tail)` の再帰)。組み込みでも同じ |
| `src/lisp/init.lisp:31-32` `defmacro let` | `let` は `((lambda (vars) body) inits)` へ展開される。**つまり `let` 1 つが関数呼び出し 1 回である** |
| `src/c/runtime.c:4709-4758` `os_make_environment_tagged` | frame は**スロットの対 8 個 + 背骨の対 8 個 = 対 16 個 = 256 byte**(`want_code_cursor` が偽なので 9・10 番目のスロットは作らない) |

したがって**逐次解釈での `let` 1 つ = 対 16(frame)+ 対 2(束縛 1 個の alist 入り)+ 対 1(init の引数リスト)= 対 19 = 304 byte。** ★

`or` も `let` へ展開される(`src/lisp/init.lisp:51-58`)ので**同じ値段がかかる。**
`cond` は `if`/`progn` だけ(`:65-70`)、`while` は `block`/`tagbody`/`go` だけ
(`:244-250`)なので、**どちらも 1 反復あたりの対を増やさない**
(`go` の印は行き先ごとに 1 度だけ作られる。`test/lisp/alloc_breakdown.lisp:50-56`)。

### 2-2 `pager-run` の本体(1 行あたり。頁の高さ = 1)

| 場所 | 対 |
|---|---:|
| `(let ((k (%pager-emit-page …))))` の frame + 束縛 + 引数リスト | 19 |
| `(%pager-emit-page src out n)` の引数リスト | 3 |
| `(> k 0)` | 2 |
| `(+ pages 1)` | 2 |
| `(+ lines k)` | 2 |
| `(preview-char src nil nil)` | 3 |
| `(null …)` | 1 |
| `(format out "--more-- (~D) " pages)` | 3 |
| `(%pager-wait-signal in out)` | 2 |
| `(eq … 'pager-quit)` | 2 |
| **合計** | **39** |

**宣言: `pager-run` は 1 行あたり対 39 個 = 624 byte 減る。**

### 2-3 `inspect-run` の本体(1 手あたり。空行の命令)

| 場所 | 対 |
|---|---:|
| `(inspect-show cur path out)` の引数リスト | 3 |
| `(format out "inspect> ")` の引数リスト | 2 |
| `(let ((line …)))` の frame + 束縛 + 引数リスト | 19 |
| `(read-line in nil nil)` の引数リスト | 3 |
| `(null line)` | 1 |
| `(or (string= line "q") (string= line "Q"))` = `let` 19 + `string=` 2 + 2 | 23 |
| `(or (string= line "u") (string= line "U"))` = 同じ | 23 |
| `(string= line "")` | 2 |
| **合計** | **76** |

**宣言: `inspect-run` は 1 手あたり対 76 個 = 1216 byte 減る。**

空行の命令では `q`/`Q`/`u`/`U` の 4 つの `string=` が**全部評価される**
(どれも偽なので `or` が最後まで行く)。だから 23 を 2 回数えている。

### 2-4 ★ この導出が乗っている未検証の前提

- ★ JIT が**組み込みを呼ぶときに引数リストの対を作らない**こと。作るなら減らない
- ★ JIT が**逐次解釈のままの被呼び出し関数**(`inspect-show` など)を呼ぶときに
  引数リストを作らないこと。作るなら、その呼び出し口のぶんだけ減りが小さくなる。
  **したがって実測は宣言値より小さくなりうる**(大きくはならないはずである)
- ★ `os_set_variable` が新規束縛 1 個につき対を 2 つ(`(sym . val)` と背骨)作ること。
  `src/c/eval.c:103` のコメントが「新規束縛時に `os_make_cons` で確保する」と
  言っているだけで、個数までは読んでいない
- ★ JIT が `let` をスタックスロットに置いて frame を**ヒープに作らない**こと
  (`ZA_MAX_LOCALS_PER_LET` という名前がそれを前提にしているが、未確認)

---

## 3. 経路(規則 12)

**逐次解釈 → JIT。** AOT は関係しない(アプリは `load` で読む)。

`%%za-compiled-p` が **NIL → T** になることを、同じ段の出力で示す。

---

## 4. 計器(規則 8・9・10)

- 確保量は **`(%%alloc-reason-bytes i)` を i=0..22 で合計**する。
  **`%%alloc-reason-diff` は使わない**(桶の合計と水位の差であって、確保量ではない)
- 対の個数は **`(%%alloc-reason-count 1)`**(`ALLOC_REASON_CONS`。`src/c/runtime.h:926`)。
  **導出を対の個数で宣言したので、対の個数で答え合わせする**
- **暖機を 1 回入れる。** 勾配法は 1 回限りの確保を打ち消せない
  (`test/lisp/alloc_breakdown.lisp:50-56` で踏んだ)
- **2 点の差を取る勾配法。** n と 2n で測り、差を n で割る
- **陽性対照(規則 8): 対を 1000 個作って 16000 byte 前後が出ること。**
  これが無いと「0 だった」が「確保しない」なのか「計器が死んでいる」のか分からない
- GC の回数(`%%alloc-reason-gc-since-reset`)は**出すだけで条件にしない。**
  桶は確保の累計なので GC が走っても勾配は成立する

測る段は `make test-qemu-app-jit-alloc`(監査ビルド専用)。

---

## 5. 壊していないことの見方

- `make test-qemu-milestone MILESTONE=test/lisp/qemu_boot_app_pager.lisp` が **56 件**
- 同 `qemu_boot_app_inspect.lisp` が **123 件**
- 件数が変わったら**意味が変わったということ**なので、報告して止まる

加えて、測る段そのものが `pager-run` / `inspect-run` の**返り値の 3 つ組**を
固定している(高さ 1・100 行なら `(pager-end 100 100)`、空行 100 手なら
`(inspect-eof 0 0)`)。**直す前と直した後で同じ値が出なければならない。**
