;; test/lisp/qemu_boot_fb_scroll_instcount.lisp
;;
;; **画面の巻き上げ 1 回あたりの命令数**を測る台本
;; (documents/framebuffer-scroll-cost.md)。
;;
;; 測る対象は `src/c/framebuffer.c` の `newline` が呼ぶ描き直しである。
;; 直す前は `scroll_up`(VRAM を読んで書く)、直した後は `render_frame_buffer`
;; (格子から描き直す。VRAM の読みは 0)。**同じ台本で前後を測って比べる。**
;;
;; 時間では測らない(規則 9)。使うのは命令数ゲートで、2 パス方式である:
;;   make test-qemu-instcount-gate MILESTONE=test/lisp/qemu_boot_fb_scroll_instcount.lisp
;;
;; **画面がどれだけ文字で埋まっているかで向きが変わる**のがこの題材の勘どころ
;; なので、区間を「まっさら」「半分」「全桁」の 3 通りに分けてある。
;; `render_frame_buffer` は非 0 セルの数 N に比例して `draw_char` を払うが、
;; `scroll_up` は画面の中身と無関係に同じ費用を払う。
;;
;; **陰性対照は同じ区間の再測**(同一ブート内)。計器が使い物になることを、
;; 比較に使う前にこの台本自身が示す(qemu_boot_instcount_gate_check.lisp と同じ作法)。

(load "test/lisp/test_framework.lisp")

;; **パス1(プラグイン無し)はこの行を取りに来る。**
;; Makefile が sed で拾って gate_start=/gate_end= に渡す
(format *isiki-test-stream* "#gate ~A~%" (%%gate-plugin-args))
(finish-output *isiki-test-stream*)

;;; ---------------------------------------------------------------------------
;;; 下ごしらえ
;;;
;;; **画面へ出すには (standard-output) を使う。** *isiki-test-stream* は 9p の
;;; ファイルなので、そちらへ書いても framebuffer は 1 画素も動かない
;;; (term_test.lisp が同じやり方で格子を読み返している)
;;; ---------------------------------------------------------------------------

(defglobal *fb-out* (standard-output))

;; 1 区間で起こす巻き上げの回数。導出では 1 回あたり 1,400 万命令ほどなので、
;; 8 回で約 1.1 億命令になる。タイマー割り込みの補正(914 命令/tick)に対して
;; 十分大きく、プラグイン付きの 1 ブートが現実的な長さに収まる値として選んだ
(defglobal *fb-n* 8)

;; 画面の寸法は**起動時の解像度で決まる実行時の値**である。導出
;; (documents/framebuffer-scroll-cost.md)は 1280x800 = 50 行 x 160 桁を
;; 前提にしているので、実際の値を記録に残して突き合わせられるようにする
(defglobal *fb-rows* (term-rows))
(defglobal *fb-cols* (term-cols))

;; 全桁を埋める行。**桁数ちょうどだと write_char が自動で折り返す**ので
;; 1 文字短くする(そこへさらに ~% を出すと空行が 1 本余計に入る)
(defglobal *fb-full* (create-string (- *fb-cols* 1) #\#))
;; 半分だけ埋める行(80 桁相当。実際の桁数の半分で取る)
(defglobal *fb-half* (create-string (div *fb-cols* 2) #\#))

(defun fb-newlines (n)
  (let ((i 0))
    (while (< i n)
      (format *fb-out* "~%")
      (setq i (+ i 1)))))

(defun fb-lines (s n)
  (let ((i 0))
    (while (< i n)
      (format *fb-out* "~A~%" s)
      (setq i (+ i 1)))))

;; 区間の中身。**lambda を渡す形にはしない。**
;; 閉包をその場で作ると、**ゲートの中で初回の JIT コンパイルが走りうる**ので、
;; それが命令数に乗る(ウォームアップをゲートの外でやる意味が消える)。
;; 名前のついた 1 つの関数にしておけば、ゲートの外で暖めた同じ実体が走る。
;; kind が 'blank なら改行だけ、それ以外は s の行を出す
(defun fb-run (kind s n)
  (if (eq kind 'blank)
      (fb-newlines n)
    (fb-lines s n)))

;; 区間を 1 つ測る。gc と tick も一緒に出す。
;; **区間の中で GC が起きたら命令数は信用できない**ので、gc=0 であることを
;; 読む側が見られるようにしておく
(defun fb-seg (label kind s n)
  (let ((g0 (%%gc-collect-count)) (t0 (get-internal-real-time)))
    (%%gate-open)
    (fb-run kind s n)
    (%%gate-close)
    (format *isiki-test-stream* "#seg ~A gc=~D ticks=~D~%"
            label (- (%%gc-collect-count) g0) (- (get-internal-real-time) t0))
    (finish-output *isiki-test-stream*)))

;;; ---------------------------------------------------------------------------
;;; ウォームアップ。**ゲートの外で済ませる**
;;;
;;; JIT のコンパイルとコードページの確保が区間の中に入ると、それが命令数に乗る。
;;; ここで画面も「カーソルが最下行にある」状態になる —— 最下行に居れば
;;; 以後の改行は**毎回**巻き上げを起こす(newline の y >= rows の枝)
;;; ---------------------------------------------------------------------------

(fb-newlines (+ *fb-rows* 8))
(fb-lines *fb-half* 4)
(fb-lines *fb-full* 4)
;; **fb-seg と fb-run そのものも暖めておく。** ここで呼ばないと、最初の区間の
;; 中で fb-seg/fb-run/%%gc-collect-count/get-internal-real-time の初回経路を
;; 払うことになる。捨てる区間なので label に warmup と書いて出しておく
;; (黙って捨てると「#seg の本数とゲートを通った回数が合わない」になる)
(fb-seg "warmup" 'blank *fb-half* 2)
(fb-newlines (+ *fb-rows* 8))   ; 画面をまっさらへ戻す(巻き上げで空行だけにする)

;;; ---------------------------------------------------------------------------
;;; 区間
;;; ---------------------------------------------------------------------------

;; SEG 0: 空のゲート。**ゲート自身のオフセット**(マーカーの呼び出しぶん)
(fb-seg "empty-gate" 'blank *fb-half* 0)

;; SEG 1/2: まっさらな画面での巻き上げ(N = 0)。
;; `render_frame_buffer` が draw_char を 1 回も払わない場合の下限
(fb-seg "blank" 'blank *fb-half* *fb-n*)
(fb-seg "blank-again" 'blank *fb-half* *fb-n*)

;; SEG 3/4: 半分埋まった画面(N ≒ rows * cols/2)。
;; **画面を定常状態にしてから測る** —— 毎回同じ行を出すので、
;; 区間の中でも画面は半分埋まったままである
(fb-lines *fb-half* (+ *fb-rows* 2))
(fb-seg "half" 'text *fb-half* *fb-n*)
(fb-seg "half-again" 'text *fb-half* *fb-n*)

;; SEG 5/6: 全桁埋まった画面(N ≒ rows * (cols-1))。`draw_char` の上乗せが最大
(fb-lines *fb-full* (+ *fb-rows* 2))
(fb-seg "full" 'text *fb-full* *fb-n*)
(fb-seg "full-again" 'text *fb-full* *fb-n*)

;; ゲートを実際に通った回数。プラグインの gate_opens/gate_closes と突き合わせる
(format *isiki-test-stream* "#hits ~S~%" (%%gate-hits))
(finish-output *isiki-test-stream*)

;;; ---------------------------------------------------------------------------
;;; 見た目が変わっていないことの確認(格子を読み返す)
;;;
;;; **巻き上げの結果が同じであること**を機械で言えるのはここだけである。
;;; 下から 2 行目と最下行に別々の印を置き、改行を 1 つ出してから読み返す:
;;;   - 最下行の印が 1 行上がっていること
;;;   - 最下行が空いたこと
;;;   - 1 つ上の行にあった印はさらに 1 つ上へ動いたこと
;;;
;;; `render_frame_buffer` は格子から描くので、**格子の中身が同じなら
;;; 画面の画素も同じになる**(draw_char の呼び方が write_char と同一のため)。
;;; つまり格子を見れば見た目を言える
;;; ---------------------------------------------------------------------------

(term-clear)
(term-write-at (- *fb-rows* 2) 0 "AAA" *fb-out*)
(term-write-at (- *fb-rows* 1) 0 "BBB" *fb-out*)
(defglobal *fb-before*
  (list (term-read-cell (- *fb-rows* 3) 0)
        (term-read-cell (- *fb-rows* 2) 0)
        (term-read-cell (- *fb-rows* 1) 0)))
;; カーソルは "BBB" の直後(最下行)にある。ここで改行すると巻き上げが 1 回起きる
(format *fb-out* "~%")
(defglobal *fb-after*
  (list (term-read-cell (- *fb-rows* 3) 0)
        (term-read-cell (- *fb-rows* 2) 0)
        (term-read-cell (- *fb-rows* 1) 0)))

(format *isiki-test-stream*
        "#scroll rows=~D cols=~D before(r-3,r-2,r-1)=~S after(r-3,r-2,r-1)=~S~%"
        *fb-rows* *fb-cols* *fb-before* *fb-after*)
(finish-output *isiki-test-stream*)

;; **前後で 1 行ぶん上がっていること。** 直す前も直した後も同じ値が出るはずで、
;; 食い違えば見た目が変わったということである
(assert-equal (list #\space #\A #\B) *fb-before*)
(assert-equal (list #\A #\B #\space) *fb-after*)
;; ゲートは 8 区間ぶん通った(warmup + empty-gate + 本番 6 本)
(assert-equal 8 (car (%%gate-hits)))
(assert-equal 8 (cdr (%%gate-hits)))

(isiki-test-report)
(close *isiki-test-stream*)
