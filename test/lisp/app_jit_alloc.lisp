;; test/lisp/app_jit_alloc.lisp
;;
;; [計器] **アプリの中核(`pager-run` / `inspect-run`)が JIT に乗っているかと、
;; 1 反復あたりの確保量を出す。** 監査ビルド専用。
;;
;;   make test-qemu-app-jit-alloc
;;
;; 宣言は `docs/investigation/perf-jit-coverage.predictions.md`(規則 11。
;; **この計器を走らせる前にコミットしてある**)。
;;
;; ## なぜ勾配法か
;;
;; **絶対値は事前に導けない。** 逐次解釈では「測る行為そのものが確保する」
;; (トップレベルの呼び出しも引数リストの対を作る)ので、1 回の測定には
;; 測定自身の確保が一定量混ざる。**反復数を変えた 2 点の差を取れば消える。**
;;
;; ## なぜ暖機するか
;;
;; **勾配法は 1 回限りの確保を打ち消せない。** `(go %while-loop)` の脱出の印は
;; 行き先ごとに 1 度だけ作られる(`test/lisp/alloc_breakdown.lisp:50-56` で
;; これを踏んで `go = -1` という数字を出した)。先に済ませておく。
;;
;; ## 読み方の注意
;;
;; 確保量は **`(%%alloc-reason-bytes i)` を i=0..22 で合計する**。
;; **`%%alloc-reason-diff` は別物**(桶の合計と水位の差。正しければ 0)なので
;; 確保量として読んではならない。

;;; ---------------------------------------------------------------------------
;;; 0. 道具立て
;;;
;;;    **ホスト共有から読む**(先頭に区切りが無い名前はホスト共有へ行く)。
;;;    このファイルを単独で読んでも成立するよう、自分で load する。
;;; ---------------------------------------------------------------------------

(defglobal aj-load-pager (load "apps/pager.lisp"))
(assert-equal t aj-load-pager)
(defglobal aj-load-inspect (load "apps/inspect.lisp"))
(assert-equal t aj-load-inspect)

;; 理由の番号は src/c/runtime.h の #define と対応する。1 = ALLOC_REASON_CONS
(defglobal aj-reason-count 23)
(defglobal aj-reason-cons 1)

;; 桶を全部足す。**ここで足した結果が「確保量」である。**
;; この関数自身も走れば確保するが、2 点で同じだけ混ざるので勾配で消える
(defun aj-total-bytes ()
  (let ((acc 0) (i 0))
    (while (< i aj-reason-count)
      (progn
        (setq acc (+ acc (%%alloc-reason-bytes i)))
        (setq i (+ i 1))))
    acc))

;;; ---------------------------------------------------------------------------
;;; 1. 陽性対照(規則 8)
;;;
;;;    **計器が生きていることを先に示す。** これが無いと、あとで出る 0 が
;;;    「確保しない」なのか「計器が死んでいる」のか区別できない。
;;;    対は 16 byte(runtime.h の ALLOC_REASON_CONS のコメント)なので
;;;    1000 個で 16000 byte。トップレベルの読み出し自身が数個足すぶんだけ上に出る
;;; ---------------------------------------------------------------------------

(defun aj-make-conses (n)
  (let ((acc nil) (i 0))
    (while (< i n)
      (progn
        (setq acc (cons i acc))
        (setq i (+ i 1))))
    acc))

(%%alloc-reason-reset)
(defglobal aj-pc-keep (aj-make-conses 1000))
(defglobal aj-pc-count (%%alloc-reason-count 1))
(defglobal aj-pc-bytes (%%alloc-reason-bytes 1))

(format *isiki-test-stream* "#jit-alloc positive-control cons-count=~D cons-bytes=~D~%"
        aj-pc-count aj-pc-bytes)

;; 1000 個は確かに作った。**上限も置く**(桁違いに出たら計器のほうを疑う)
(assert-equal t (>= aj-pc-count 1000))
(assert-equal t (< aj-pc-count 1100))
(assert-equal t (>= aj-pc-bytes 16000))
(assert-equal t (< aj-pc-bytes 17600))
;; 対が 16 byte であること自体を縛る
(assert-equal 16 (div aj-pc-bytes aj-pc-count))

;;; ---------------------------------------------------------------------------
;;; 2. どの経路を測っているか(規則 12)
;;;
;;;    **`%%za-compiled-p` を印字する。** 直す前は NIL、直した後は T になる。
;;;    判定(assert)はこのファイルの**末尾**に置く —— 判定で段が落ちても、
;;;    測った数字はすべて先に出力されているようにするため
;;; ---------------------------------------------------------------------------

(defglobal aj-jit-pager (%%za-compiled-p (function pager-run)))
(defglobal aj-jit-inspect (%%za-compiled-p (function inspect-run)))

(format *isiki-test-stream* "#jit-alloc compiled pager-run=~A inspect-run=~A~%"
        aj-jit-pager aj-jit-inspect)

;;; ---------------------------------------------------------------------------
;;; 3. 資料づくり。**測る区間の外でやる**
;;;
;;;    `string-append` は継ぎ足すたびに新しい文字列を作る(= O(n^2) の確保)ので、
;;;    測る区間に入れると本体の確保が埋もれる
;;; ---------------------------------------------------------------------------

;; 文字列リテラルに行送りを直に書く手段が無い(エスケープはバックスラッシュと
;; 二重引用符だけ)ので、1 文字の文字列を作って継ぎ合わせる
(defglobal aj-nl (create-string 1 #\newline))

;; n 行の本文。1 行は "x" だけ
(defun aj-text (n)
  (let ((s "") (i 0))
    (while (< i n)
      (progn
        (setq s (string-append s "x"))
        (setq s (string-append s aj-nl))
        (setq i (+ i 1))))
    s))

;; 行送り n 個。ページャの合図と、inspect の「空行」命令の両方に使う
(defun aj-nls (n)
  (let ((s "") (i 0))
    (while (< i n)
      (progn
        (setq s (string-append s aj-nl))
        (setq i (+ i 1))))
    s))

;;; ---------------------------------------------------------------------------
;;; 4. ページャ: 1 行あたりの確保
;;;
;;;    **頁の高さを 1 にする。** そうすると「1 行出す → 合図を待つ」が
;;;    1 反復になり、`pager-run` の `while` の反復数 = 行数になる。
;;;    動的変数へ直に setq すると以後の全部に漏れるので dynamic-let で束縛する
;;; ---------------------------------------------------------------------------

(defun aj-pager-once (text sig)
  (dynamic-let ((*pager-page-lines* 1))
    (let ((out (create-string-output-stream)))
      (pager-run (create-string-input-stream text)
                 (create-string-input-stream sig)
                 out))))

(defun aj-inspect-once (v cmds)
  (let ((out (create-string-output-stream)))
    (inspect-run v (create-string-input-stream cmds) out)))

;; 暖機。**1 回限りの確保をここで済ませる**
(defglobal aj-warm-pg (aj-pager-once (aj-text 4) (aj-nls 4)))
(defglobal aj-warm-in (aj-inspect-once (list 1 2 3) (aj-nls 4)))

(defglobal aj-n 100)
(defglobal aj-pg-text1 (aj-text 100))
(defglobal aj-pg-text2 (aj-text 200))
(defglobal aj-pg-sig1 (aj-nls 100))
(defglobal aj-pg-sig2 (aj-nls 200))

;; 1 点目: 100 行
(%%alloc-reason-reset)
(defglobal aj-pg-r1 (aj-pager-once aj-pg-text1 aj-pg-sig1))
(defglobal aj-pg-c1 (%%alloc-reason-count 1))
(defglobal aj-pg-b1 (aj-total-bytes))
(defglobal aj-pg-gc1 (%%alloc-reason-gc-since-reset))

;; 2 点目: 200 行
(%%alloc-reason-reset)
(defglobal aj-pg-r2 (aj-pager-once aj-pg-text2 aj-pg-sig2))
(defglobal aj-pg-c2 (%%alloc-reason-count 1))
(defglobal aj-pg-b2 (aj-total-bytes))
(defglobal aj-pg-gc2 (%%alloc-reason-gc-since-reset))

;; **生の値も出す**(規則 13: 1 行あたりの数を読み手が導出し直せるようにする)
(format *isiki-test-stream*
        "#jit-alloc pager raw n=~D bytes1=~D bytes2=~D cons1=~D cons2=~D gc1=~D gc2=~D~%"
        aj-n aj-pg-b1 aj-pg-b2 aj-pg-c1 aj-pg-c2 aj-pg-gc1 aj-pg-gc2)
(format *isiki-test-stream*
        "#jit-alloc pager slope bytes-per-line=~D cons-per-line=~D~%"
        (div (- aj-pg-b2 aj-pg-b1) aj-n)
        (div (- aj-pg-c2 aj-pg-c1) aj-n))

;; **意味が変わっていないこと。** 高さ 1 で n 行なら、n 頁出て n 行出て、
;; 最後まで出し切って終わる。直す前と直した後で同じ値でなければならない
(assert-equal 'pager-end (car aj-pg-r1))
(assert-equal 100 (car (cdr aj-pg-r1)))
(assert-equal 100 (car (cdr (cdr aj-pg-r1))))
(assert-equal 'pager-end (car aj-pg-r2))
(assert-equal 200 (car (cdr aj-pg-r2)))
(assert-equal 200 (car (cdr (cdr aj-pg-r2))))

;;; ---------------------------------------------------------------------------
;;; 5. inspect: 1 手あたりの確保
;;;
;;;    **空行の命令を n 個流す。** 空行は「いまの段をもう一度出す」だけなので、
;;;    どこへも動かず、反復数 = 行数になる(深さも動いた回数も 0 のままである)。
;;;    値は短いリストに固定する —— 長い構造を渡すと `inspect-show` の中の
;;;    上限や要約の分岐で 1 反復あたりの量が変わる
;;; ---------------------------------------------------------------------------

(defglobal aj-in-v (list 1 2 3))
(defglobal aj-in-c1 (aj-nls 100))
(defglobal aj-in-c2 (aj-nls 200))

;; 1 点目: 100 手
(%%alloc-reason-reset)
(defglobal aj-in-r1 (aj-inspect-once aj-in-v aj-in-c1))
(defglobal aj-in-k1 (%%alloc-reason-count 1))
(defglobal aj-in-b1 (aj-total-bytes))
(defglobal aj-in-gc1 (%%alloc-reason-gc-since-reset))

;; 2 点目: 200 手
(%%alloc-reason-reset)
(defglobal aj-in-r2 (aj-inspect-once aj-in-v aj-in-c2))
(defglobal aj-in-k2 (%%alloc-reason-count 1))
(defglobal aj-in-b2 (aj-total-bytes))
(defglobal aj-in-gc2 (%%alloc-reason-gc-since-reset))

(format *isiki-test-stream*
        "#jit-alloc inspect raw n=~D bytes1=~D bytes2=~D cons1=~D cons2=~D gc1=~D gc2=~D~%"
        aj-n aj-in-b1 aj-in-b2 aj-in-k1 aj-in-k2 aj-in-gc1 aj-in-gc2)
(format *isiki-test-stream*
        "#jit-alloc inspect slope bytes-per-move=~D cons-per-move=~D~%"
        (div (- aj-in-b2 aj-in-b1) aj-n)
        (div (- aj-in-k2 aj-in-k1) aj-n))

;; **意味が変わっていないこと。** 空行だけなので動いた回数も深さも 0、
;; 入力が尽きて終わる
(assert-equal 'inspect-eof (car aj-in-r1))
(assert-equal 0 (car (cdr aj-in-r1)))
(assert-equal 0 (car (cdr (cdr aj-in-r1))))
(assert-equal 'inspect-eof (car aj-in-r2))
(assert-equal 0 (car (cdr aj-in-r2)))
(assert-equal 0 (car (cdr (cdr aj-in-r2))))

;;; ---------------------------------------------------------------------------
;;; 6. 判定。**ここが末尾である理由**
;;;
;;;    直す前はこの 2 件が落ちる(それが「NIL だった」ことの記録である)。
;;;    落ちても上の数字はすべて出力済みになるよう、末尾に置いてある
;;; ---------------------------------------------------------------------------

(assert-equal t aj-jit-pager)
(assert-equal t aj-jit-inspect)
