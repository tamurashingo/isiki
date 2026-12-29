;; test/lisp/qemu_boot_vram_cost_probe.lisp
;;
;; **VRAM への書き/読みは、ふつうのメモリより実時間で遅いのか**を測る台本
;; (documents/vram-cost-probe.md)。影バッファを作る前に、その前提を確かめる。
;;
;; **この台本だけは実時間を主要な計器に使う**(規則 9 の例外)。宣言は上記文書の
;; 「規則 9 の例外をここで宣言する」節にあり、**観測より前に置いてある**(規則 11)。
;; 命令数ではキャッシュ RAM への書きと VRAM への書きを区別できないためである。
;;
;; 時間で測るのに付けた条件:
;;   - ばらつきを出す(同じ測定を *vp-reps* 回くり返して全部出す)
;;   - **陽性対照 = n と 2n の勾配**(仕事を 2 倍にしたら時間も 2 倍になること。
;;     ならなければ計器が仕事量を見ていない)
;;   - **陰性対照 = 同一ブート内の再測**(くり返しのばらつきがそれにあたる)
;;   - 命令数もあわせて出す:
;;     make test-qemu-instcount-gate EXTRA_CFLAGS=-DISIKIOS_VRAM_PROBE \
;;       MILESTONE=test/lisp/qemu_boot_vram_cost_probe.lisp
;;
;; **この台本は ISIKIOS_VRAM_PROBE を立てたビルドでしか走らない。**
;; 既定ビルドでは計器ごと消えていて %%VRAM-PROBE が無いからである
;; (vram_probe.h の注記。影を作らないと決めたので既定では 1 バイトも取らない)。
;; `make test-qemu-vram-cost-probe` がフラグ込みで呼ぶので、手で付けなくてよい。
;;
;; 時計は TSC(%%VRAM-PROBE が返すのは TSC の差)。PIT の tick は 100Hz =
;; 10ms 刻みしかないので足りない。ms への換算は %%VRAM-PROBE-TSC-PER-TICK の
;; 較正を通す(1 tick = 10ms)。

(load "test/lisp/test_framework.lisp")

;; **パス1(プラグイン無し)はこの行を取りに来る。**
;; Makefile が sed で拾って gate_start=/gate_end= に渡す
(format *isiki-test-stream* "#gate ~A~%" (%%gate-plugin-args))
(finish-output *isiki-test-stream*)

;;; ---------------------------------------------------------------------------
;;; 寸法と較正
;;; ---------------------------------------------------------------------------

;; (1面の語数 1行の語数 桁数 行数)。**起動時の解像度で決まる実行時の値**なので
;; 記録に残して導出と突き合わせられるようにする
(defglobal *vp-info* (%%vram-probe-info))
(defglobal *vp-words* (car *vp-info*))
(defglobal *vp-stride* (car (cdr *vp-info*)))
(defglobal *vp-cols* (car (cdr (cdr *vp-info*))))
(defglobal *vp-rows* (car (cdr (cdr (cdr *vp-info*)))))

;; **n と 2n。** 2n を 1 面ちょうどにしてあるのは、確保した領域をはみ出さずに
;; 勾配を取れる最大の組み合わせだからである(1,024,000 = 1280x800)。
;; 2n がそのまま「全画面 1 回ぶん」= PR #237 が測った 1,024,000 画素に重なる
(defglobal *vp-n2* *vp-words*)
(defglobal *vp-n1* (div *vp-words* 2))

;; くり返し回数。ばらつきを出すためのもので、母艦の 1 ブートに収まる値
(defglobal *vp-reps* 8)

;; TSC と実時間の橋。20 tick(0.2 秒)ぶん数える
(defglobal *vp-tsc-per-tick* (%%vram-probe-tsc-per-tick 20))

;; **計器を入れたビルドの boot allocator 消費。** 既定ビルドの値
;; (test/lisp/qemu_boot_boot_alloc_used.lisp の #boot-alloc)と引き算すると、
;; この計器が取っている 1 面ぶんがそのまま出る
(format *isiki-test-stream* "#boot-alloc used=~D~%" (%%boot-alloc-used-bytes))

(format *isiki-test-stream*
        "#info words=~D stride=~D cols=~D rows=~D n1=~D n2=~D reps=~D tsc_per_tick=~D~%"
        *vp-words* *vp-stride* *vp-cols* *vp-rows* *vp-n1* *vp-n2* *vp-reps*
        *vp-tsc-per-tick*)
(finish-output *isiki-test-stream*)

;;; ---------------------------------------------------------------------------
;;; ウォームアップ
;;;
;;; 初回の JIT コンパイルや %%vram-probe の初回経路が測定へ乗らないように、
;;; **本番より前に 6 通りすべてを 1 回ずつ通しておく**。
;;; あわせて「VRAM のどのページも 1 回は書かれた」状態になる —— QEMU の
;;; ダーティログは最初の 1 回で外れうるので、**その 1 回目を本番に混ぜない**
;;; (混ぜると 1 回目だけ遅い値が中央値を引っぱる)。
;;; 1 回目が特別かどうかは #warm の行で読めるようにしてある
;;; ---------------------------------------------------------------------------

(defun vp-warm (kind)
  (let ((a (%%vram-probe kind *vp-n2*))
        (b (%%vram-probe kind *vp-n2*)))
    (format *isiki-test-stream* "#warm kind=~D first=~D second=~D~%" kind a b)))

(vp-warm 0)
(vp-warm 1)
(vp-warm 2)
(vp-warm 3)
(vp-warm 4)
(vp-warm 5)
(finish-output *isiki-test-stream*)

;;; ---------------------------------------------------------------------------
;;; 本番。**生の値を全部出す。** 中央値もばらつきも母艦側で出す
;;;
;;; 並べる順を「kind を内側」にしてある。外側にすると、ある kind だけが
;;; 母艦の負荷の高い時間帯に固まって当たりうる。内側にすれば 6 通りが
;;; 同じ時間帯を代わる代わる使うので、母艦のゆらぎが 6 通りへ等しく散る
;;; ---------------------------------------------------------------------------

(defun vp-measure (rep kind)
  (let ((t1 (%%vram-probe kind *vp-n1*))
        (t2 (%%vram-probe kind *vp-n2*)))
    (format *isiki-test-stream* "#t rep=~D kind=~D t1=~D t2=~D~%" rep kind t1 t2)))

(defun vp-round (rep)
  (vp-measure rep 0)
  (vp-measure rep 1)
  (vp-measure rep 2)
  (vp-measure rep 3)
  (vp-measure rep 4)
  (vp-measure rep 5))

(let ((rep 0))
  (while (< rep *vp-reps*)
    (vp-round rep)
    (finish-output *isiki-test-stream*)
    (setq rep (+ rep 1))))

;;; ---------------------------------------------------------------------------
;;; 命令数の区間(ゲート)
;;;
;;; **VRAM と RAM で命令数が同じであること**の確認。ループの本体は
;;; vram_probe.c で同じ関数を共有しているので**構成から同じになる**はずで、
;;; ここで見るのは「その周りの機構まで同じか」である。
;;; 2 パス方式: make test-qemu-instcount-gate MILESTONE=この台本
;;; ---------------------------------------------------------------------------

(defun vp-seg (label kind n)
  (let ((g0 (%%gc-collect-count)) (k0 (get-internal-real-time)))
    (%%gate-open)
    (%%vram-probe kind n)
    (%%gate-close)
    (format *isiki-test-stream* "#seg ~A gc=~D ticks=~D~%"
            label (- (%%gc-collect-count) g0) (- (get-internal-real-time) k0))
    (finish-output *isiki-test-stream*)))

;; **ゲート自身のオフセット**(マーカーの呼び出しぶん)。n=0 で 1 本取る
(vp-seg "empty-gate" 0 0)
(vp-seg "write-vram" 0 *vp-n2*)
(vp-seg "write-ram" 1 *vp-n2*)
(vp-seg "read-vram" 2 *vp-n2*)
(vp-seg "read-ram" 3 *vp-n2*)
(vp-seg "glyph-vram" 4 *vp-n2*)
(vp-seg "glyph-ram" 5 *vp-n2*)

(format *isiki-test-stream* "#hits ~S~%" (%%gate-hits))
(finish-output *isiki-test-stream*)

;;; ---------------------------------------------------------------------------
;;; 合否
;;;
;;; 時間そのものには閾値を置かない(母艦の速度に依るため)。
;;; **計器が使い物になることだけを機械で言う。**
;;; ---------------------------------------------------------------------------

;; 領域が取れていること。取れていなければ %%vram-probe は 0 を返す
(assert-equal t (> *vp-words* 0))
(assert-equal t (> (%%vram-probe 0 *vp-n2*) 0))
(assert-equal t (> (%%vram-probe 1 *vp-n2*) 0))

;; **陽性対照(規則 8)。** 仕事を 2 倍にしたら時間も増えること。
;; これが出ないなら、この計器は仕事量を見ていないので比較に使えない
(assert-equal t (> (%%vram-probe 0 *vp-n2*) (%%vram-probe 0 (div *vp-n2* 8))))
(assert-equal t (> (%%vram-probe 1 *vp-n2*) (%%vram-probe 1 (div *vp-n2* 8))))

;; 較正が成立していること(PIT が回っていて TSC が進んでいる)
(assert-equal t (> *vp-tsc-per-tick* 0))

;; 寸法の不変条件。1 面の語数は 画面の高さ x 1行の語数 で、
;; 画面の高さは字形 16 行ぶん x 行数 以上である(端数が出る解像度もありうる)
(assert-equal t (>= *vp-words* (* (* *vp-rows* 16) *vp-stride*)))

;; ゲートを通った回数(empty-gate + 6 本)
(assert-equal 7 (car (%%gate-hits)))
(assert-equal 7 (cdr (%%gate-hits)))

(isiki-test-report)
(close *isiki-test-stream*)
