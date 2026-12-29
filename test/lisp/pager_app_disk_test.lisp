;; test/lisp/pager_app_disk_test.lisp
;;
;; [#215] **ページャをアプリ用の円盤(/app)から読み込んで、実機で動かす。**
;;
;; 完了条件のうち「`/app` から読み込んで動くことを実機の段で確かめる」がここ。
;; 核の振る舞い(5 つの対照)は test/lisp/pager_test.lisp にある。
;;
;; **この順でなければ意味を持たない。** 段(test/lisp/qemu_boot_app_pager.lisp)は
;; このファイルを**先に**読む。pager_test.lisp がホスト共有から
;; apps/pager.lisp を読んでしまった後では、「/app から読んだから定義された」と
;; 言えなくなる(定義が先にあっても通ってしまう)。
;; だから下の「読み込む前は未定義である」という陽性対照(規則 8)が要る。
;;
;; 置き場所の約束は apps/hello.lisp と同じで、原本は apps/ にあり
;; ビルドがアプリ専用の FAT32 ディスク(Makefile の APP_DISK_IMG)へ焼き込む。
;; **自動の割り当ては 1 つも無い**ので、読む前に mount を呼ぶ前段が必ず要る
;; (test/lisp/load_disk_test.lisp と同じ)。

;;; ---------------------------------------------------------------------------
;;; 0. 前段: アプリ専用ディスクを名前で引いて割り当てる
;;;
;;;    **装置の名前(blk0/blk1/...)は探査順の連番**なので、付けるディスクの構成が
;;;    変わると同じディスクの名前が動く。構成に依らず同じディスクを指すため、
;;;    チャネルの名前で引く(%device-named、src/lisp/device.lisp)。
;;; ---------------------------------------------------------------------------

(defglobal *pgd-app-device* (%device-named "ide-primary-slave"))

;; **陽性対照: 名前引きが当たっていること。** 当たっていなければ以後の mount は
;; (nil . :fat32) を積むだけで、「読めない」が別の理由で出てしまう
(assert-equal t (if *pgd-app-device* t nil))
(assert-equal t (if (%device-handle *pgd-app-device*) t nil))
;; アプリのディスクは FAT32 である(ここが nil なら焼き込みか結線が狂っている)
(assert-equal t (if (%device-fat32-uuid (%device-handle *pgd-app-device*)) t nil))

(mount "/app" *pgd-app-device* ':fat32)

;;; ---------------------------------------------------------------------------
;;; 1. 【陽性対照】読み込む前は未定義である
;;;
;;;    **これが無いと、次の節は「どこかで定義されていた」でも通る。**
;;;    ページャの関数が 1 つも無いことを先に固定しておく。
;;; ---------------------------------------------------------------------------

(assert-error (pager-run 1 2 3))
(assert-error (pager "/app/pager.lisp"))

;;; ---------------------------------------------------------------------------
;;; 2. 【完了条件】/app から読み込める
;;;
;;;    `.lisp`(拡張子 4 文字)が置けるのは FAT32 だからである。
;;;    旧方式(FAT16)は 8.3 名しか扱えない。
;;; ---------------------------------------------------------------------------

(defglobal *pgd-load-result* (load "/app/pager.lisp"))
(assert-equal t *pgd-load-result*)

;; 読み込んだ結果として、核と皮と頁の高さが在る
(assert-equal 20 (dynamic *pager-page-lines*))
(assert-equal '(pager-end 0 0)
              (pager-run (create-string-input-stream "")
                         (create-string-input-stream "")
                         (create-string-output-stream)))

;;; ---------------------------------------------------------------------------
;;; 3. 【完了条件】/app のファイルを実際に一面ずつ見せる
;;;
;;;    **題材はいま読み込んだ /app/pager.lisp 自身。**
;;;    資料を別に焼き込まないのは、アプリ用の円盤へ入るのが apps/*.lisp だけで
;;;    (Makefile の APP_LISP_SRC)、資料を足すとビルドの規則を広げることになるから。
;;;    自分自身なら「読み込めた経路」と「読める経路」が同じ円盤の同じファイルで
;;;    揃う(= load で読めたのに open-input-file で読めない、の食い違いも見える)。
;;;
;;;    **期待値はファイルの長さに依らない形にする。** 頁の高さ 5 で 1 面だけ出して
;;;    "q" で打ち切れば、出た行数は必ず 5 である(先頭の行だけは固定で言える)。
;;; ---------------------------------------------------------------------------

(defglobal *pgd-nl* (create-string 1 #\newline))
(defglobal *pgd-out* (create-string-output-stream))

;; 行送りの数を数える。**繰り返しは関数の中に入れる**(トップレベルに書いた
;; 繰り返しは 1 反復ごとに再帰的に評価され、スタックを壊す。
;; docs/investigation/app-terminal-io.logic.md §8-10)
(defun %pgd-count-newlines (s)
  (let ((i 0) (n 0) (len (length s)))
    (while (< i len)
      (progn
        (if (char= (elt s i) #\newline) (setq n (+ n 1)) nil)
        (setq i (+ i 1))))
    n))

;; 皮(pager)は (standard-input) / (standard-output) を**それぞれ 1 回だけ**呼ぶ。
;; ここではその 2 つを文字列のストリームへ差し替えて、キー入力なしで動かす
(defglobal *pgd-res*
  (dynamic-let ((*pager-page-lines* 5))
    (with-standard-input (create-string-input-stream (string-append "q" *pgd-nl*))
      (with-standard-output *pgd-out*
        (pager "/app/pager.lisp")))))

(defglobal *pgd-text* (get-output-stream-string *pgd-out*))

;; 1 面(5 行)出して打ち切った
(assert-equal '(pager-quit 1 5) *pgd-res*)
;; **本当に /app/pager.lisp を読んでいること。** 先頭 20 文字はこのアプリの見出し行で、
;; ファイルの長さが変わっても動かない
(assert-equal ";;;; apps/pager.lisp" (subseq *pgd-text* 0 20))
;; 続きがある印が最後に出ている(5 行 + 印)
(assert-equal "--more-- (1) "
              (subseq *pgd-text* (- (length *pgd-text*) 13) (length *pgd-text*)))
;; 5 行ぶんの行送りと、印の前の 1 つ。**行の本数で「一面ぶん」を確かめる**
(assert-equal 5 (%pgd-count-newlines *pgd-text*))

;;; ---------------------------------------------------------------------------
;;; 4. 無いファイルは通知する(ホスト共有へ落ちない)
;;;
;;;    皮が open-input-file の契約をそのまま通していることを見る。
;;;    load と同じ理由(綴り間違いがホスト共有の文面で失敗すると原因が分からない)。
;;; ---------------------------------------------------------------------------

(assert-error-class '<simple-error> (pager "/no-such-mount/x.txt"))
(assert-error-class '<simple-error> (pager "/app/no-such-file.txt"))

;;; ---------------------------------------------------------------------------
;;; 5. 【#216】皮が素の入力を入れて、**必ず元へ戻す**
;;;
;;;    1 打鍵で動かすために皮は素の入力に入る(エコーを止め、行の確定を待たない)。
;;;    **戻し忘れるとこの先の対話が壊れる**(打鍵が画面に出なくなる)ので、
;;;    抜けたあとに切れていることを固定する。
;;;
;;;    term-raw-input は「切り替える前の状態」を返すので、nil が返れば
;;;    「呼ぶ前は切れていた」= 皮がちゃんと戻している、ということである。
;;; ---------------------------------------------------------------------------

(assert-equal nil (term-raw-input nil))

;;; ---------------------------------------------------------------------------
;;; 6. 【#216】頁の高さは実画面に収まるまで切り下げられ、**指定は尊重される**
;;;
;;;    §3 が高さ 5 を指定して 5 行ちょうど出せている(1 面 = 5 行)ことが、
;;;    「皮が指定を黙って上書きしていない」ことの対照である。
;;;    ここでは逆側 —— **実画面より大きい指定は切り下げられる** —— を見る。
;;;    切り下げないと、頁の頭が履歴へ流れて読めなくなる(#215 の ★)。
;;; ---------------------------------------------------------------------------

;; **出た文字列は見ない。** 文字列出力ストリームの器は 1024 バイトで、
;; 超えると黙って切り捨てられる(stream.h の STREAM_STRING_OUTPUT_CAP)。
;; 49 行ぶんは確実に超えるので、ここで見るのは**返り値の行数**だけである
(defglobal *pgd-big-out* (create-string-output-stream))
(defglobal *pgd-big*
  (dynamic-let ((*pager-page-lines* 100000))
    (with-standard-input (create-string-input-stream (string-append "q" *pgd-nl*))
      (with-standard-output *pgd-big-out*
        (pager "/app/pager.lisp")))))

;; 出た行数は「実画面の行数 - 1」以下である(= 切り下げが効いている)
(assert-equal t (<= (car (cdr (cdr *pgd-big*))) (- (term-rows) 1)))
;; **そして 1 行以上出ている**(「全部 0 行」では上の不等式も通ってしまう)
(assert-equal t (> (car (cdr (cdr *pgd-big*))) 0))
;; 束縛を抜けたら既定値へ戻っている
(assert-equal 20 (dynamic *pager-page-lines*))

;;; ---------------------------------------------------------------------------
;;; 7. 【#235 / 陽性対照】**画面を巻き上げない**
;;;
;;;    **これが #235 の実験の本体である。**
;;;
;;;    利用者の実機での観察: **「editor はそこそこ速い。pager はスクロールで
;;;    画面全体を書き換えるのが遅い」。** `editor-run` は JIT に乗っておらず
;;;    `pager-run` は乗っているのに、それでもエディタのほうが速い ——
;;;    **体感を決めているのは確保でも JIT でもなく、画面の書き方である。**
;;;
;;;    直す前のページャは行送りで流していたので、画面の最下行に達したあとは
;;;    **1 行出すごとに画面全体が巻き上がっていた**(framebuffer.c:157-170 の
;;;    `scroll_up` が画面を 1 画素ずつ入れ子ループで**読んで書く**。
;;;    `buffer` は `volatile UINT32 *` で影バッファが無い = 直接 VRAM で、
;;;    **VRAM は読みが特に高い**)。
;;;
;;;    ## なぜ「時間」ではなく「見張りの生死」で判定するのか
;;;
;;;    規則 9 は「時間より確保量と命令数を測る」である。だが**今回の主役は
;;;    どちらでもない** —— 巻き上げは C の中で起きる画素のコピーで、
;;;    Lisp の確保にも命令数にも 1 も現れない。**起きたか・起きなかったか**が
;;;    言えればそれが証拠になる。`term-read-cell` だけがそれを言える
;;;    (#230 がエディタの起動時クリアで使ったのと同じ形)。
;;;
;;;    ## 見張りの置き場所 —— **ページャが 1 マスも書かない行**
;;;
;;;    頁の割り付けは 行 0..n-1 が本文、行 k(= 出した行数 <= n)が続きの印で、
;;;    皮が n を `(- (term-rows) 2)` まで切り下げる。だから
;;;    **最下行(`term-rows` - 1)には誰も書かない。**
;;;    巻き上げが起きれば見張りは上へずれて消える —— **置き場所そのものが
;;;    実験になっている。**
;;;
;;;    ## 直す前の実装でこの対照が落ちることを、**同じ周で**示す(規則 8)
;;;
;;;    下の `%pgd-emit-page-flow` は**直す前の `%pager-emit-page` の写し**である
;;;    (#218 / #227 が「旧実装の写しを残して同じ周で測る」形をやっている)。
;;;    違うのは 1 行だけ: 位置指定の `term-write-at` か、素の `(format out "~A~%")` か。
;;;
;;;    **カーソルの出発点は両方同じ**にしてある。見張りを書いた直後なので
;;;    最下行である —— **実機で利用者が居るのはそこ**である(対話の輪は画面を
;;;    巻き上げ続けるので、カーソルは常に最下行にある)。新しい形はカーソルが
;;;    どこに居ても同じ場所に書くので出発点に依らない。古い形は依る。
;;;
;;;    ## 測る前の宣言(規則 11。**走らせる前に書いた**)
;;;
;;;    | #  | 宣言                                                     | 根拠 |
;;;    |----|----------------------------------------------------------|------|
;;;    | D1 | 新しい形で 1 頁ぶん描いても、見張りは**そのまま残る**     | 最下行へは 1 マスも書かない |
;;;    | D2 | 直す前の写しでは見張りが**残らない**                     | 最下行から流して 1 行ごとに巻き上げる |
;;;    | D3 | 出した行数は**両方とも同じ**(1 頁ぶん)                  | 読み取りの経路は変えていない |
;;;
;;;    **外れたら「外れた」と書く**(規則 16: 期待値を黙って上げない)。
;;; ---------------------------------------------------------------------------

;; 格子の 1 行の頭 n マスを文字列として読む。読めなかったマス(範囲外)は "?"。
;; **全部 nil を返す実装では "?????" が返って落ちる**(探針自身の陰性対照が
;; この 1 文字に入っている。editor_app_disk_test.lisp §3 と同じ形)
(defun %pgd-row (row n)
  (let ((s "") (i 0))
    (while (< i n)
      (progn
        (let ((c (term-read-cell row i)))
          (setq s (string-append s (if (null c) "?" (create-string 1 c)))))
        (setq i (+ i 1))))
    s))

;; 同じ行を n 本。**頁ちょうど**を作るための資料
(defun %pgd-lines (n)
  (let ((s "") (i 0))
    (while (< i n)
      (progn
        (setq s (string-append s (string-append "pageline" *pgd-nl*)))
        (setq i (+ i 1))))
    s))

;; **直す前の `%pager-emit-page` の写し。** 違うのは 1 行だけ
;; (`term-write-at` ではなく素の `~A~%`)。名前を変えてあるので
;; apps/pager.lisp の定義は上書きしない
(defun %pgd-emit-page-flow (src out n)
  (let ((i 0) (going t))
    (while (and going (< i n))
      (progn
        (let ((line (read-line src nil nil)))
          (if (null line)
              (setq going nil)
            (progn
              (format out "~A~%" line)
              (setq i (+ i 1)))))))
    i))

;; 表示先は**実画面**である(1 回だけ取って持ち回る)。
;; **文字列ストリームでは実験にならない** —— 巻き上げを起こすのは実画面へ出る
;; 行送りなので、文字列へ流すとどちらの形でも何も起きない
(defglobal *pgd-screen* (standard-output))

;; 寸法から導く。**固定値を書かない**(解像度で変わる。規則 13)
(defglobal *pgd-watch-row* (- (term-rows) 1))
(defglobal *pgd-page-n* (- (term-rows) 2))
(defglobal *pgd-page-text* (%pgd-lines *pgd-page-n*))

;; **見張りの行はページャが書きうる最大の行より下である。**
;; ここが崩れたら以後の 6 件は何も言っていない(置き場所そのものの検査)
(assert-equal t (> *pgd-watch-row* *pgd-page-n*))

;; D1: 新しい形。**置いてから読み返すまでを 1 つの式で済ませる**
;;     (間に画面への出力が入ると行がずれて、偽の失敗になる)
(defglobal *pgd-watch-new*
  (progn
    (term-write-at *pgd-watch-row* 0 "WATCH" *pgd-screen*)
    (let ((before (%pgd-row *pgd-watch-row* 5)))
      (let ((k (%pager-emit-page (create-string-input-stream *pgd-page-text*)
                                 *pgd-screen* *pgd-page-n*)))
        (list before (%pgd-row *pgd-watch-row* 5) k)))))

(assert-equal "WATCH" (elt *pgd-watch-new* 0))
(assert-equal "WATCH" (elt *pgd-watch-new* 1))
;; **1 頁ぶん本当に描いた。** 0 行なら何も起きないので見張りも残ってしまう
(assert-equal *pgd-page-n* (elt *pgd-watch-new* 2))

;; D2: 直す前の写し。**同じ資料・同じ行数・同じ出発点**で、見張りが残らない
(defglobal *pgd-watch-flow*
  (progn
    (term-write-at *pgd-watch-row* 0 "WATCH" *pgd-screen*)
    (let ((before (%pgd-row *pgd-watch-row* 5)))
      (let ((k (%pgd-emit-page-flow (create-string-input-stream *pgd-page-text*)
                                    *pgd-screen* *pgd-page-n*)))
        (list before (%pgd-row *pgd-watch-row* 5) k)))))

(assert-equal "WATCH" (elt *pgd-watch-flow* 0))
(assert-equal nil (string= "WATCH" (elt *pgd-watch-flow* 1)))
(assert-equal *pgd-page-n* (elt *pgd-watch-flow* 2))

;; **読み返した値そのものを記録に残す**(枠組みは落ちた件しか印字しない)
(format *isiki-test-stream*
        "#pager scroll rows=~D page-n=~D watch-row=~D new=~S flow=~S~%"
        (term-rows) *pgd-page-n* *pgd-watch-row*
        (elt *pgd-watch-new* 1) (elt *pgd-watch-flow* 1))

;;; ---------------------------------------------------------------------------
;;; 8. 【#235 / 判断】**消すのは頁の輪の中。開けなかったときは消さない**
;;;
;;;    行ごとに絶対位置へ書く形にすると、前の頁の残りは勝手に消えない
;;;    (格子にあるものは上書きしない限り残る)。だから**頁ごとに消す**
;;;    (apps/filer.lisp の `%filer-draw` と同じ)。
;;;
;;;    **どこで消すかが判断である。** 核 `pager-run` の頁の輪の中に置いた。
;;;    皮の `with-open-input-file` は開けなければ**そこへ来る前に signal する**
;;;    ので、「**綴り間違いで利用者のコンソールが消える**」にはならない ——
;;;    エディタが #230 で決めたのと同じ筋である(apps/editor.lisp の
;;;    「上の 2 つの断りより前で消してはならない」)。
;;;
;;;    見張りはここでは**別のことを指している。** §7 は「巻き上げが起きたか」を
;;;    見るが、ここは「**消したか・消さなかったか**」を見る ——
;;;    `term-clear` は画面全部を消すので見張りも消える。だから §7 の判定は
;;;    消さない `%pager-emit-page` に対して行ってある(混ぜると両方とも
;;;    何も言わなくなる)。
;;;
;;;    | #  | 宣言                                            | 根拠 |
;;;    |----|-------------------------------------------------|------|
;;;    | D4 | 核を通すと見張りは**空白**になっている          | 頁ごとに画面全部を消す |
;;;    | D5 | 開けなかったときは見張りが**残っている**        | 消すのは開いたあと |
;;; ---------------------------------------------------------------------------

;; D4: 核を通すと消える(3 行 = 1 面で、合図は待たない)
(defglobal *pgd-watch-clear*
  (progn
    (term-write-at *pgd-watch-row* 0 "WATCH" *pgd-screen*)
    (let ((o (create-string-output-stream)))
      (let ((r (dynamic-let ((*pager-page-lines* 3))
                 (pager-run (create-string-input-stream
                              (string-append "l1" (string-append *pgd-nl*
                                (string-append "l2" (string-append *pgd-nl*
                                  (string-append "l3" *pgd-nl*))))))
                            (create-string-input-stream "")
                            o))))
        (list (%pgd-row *pgd-watch-row* 5) r)))))

(assert-equal "     " (elt *pgd-watch-clear* 0))
(assert-equal '(pager-end 1 3) (elt *pgd-watch-clear* 1))

;; D5: 開けなかったときは消さない。**捕まえてから読むまでを 1 つの式で**
;;     (§4 と同じ経路だが、あちらは signal すること自体を見ている)
(defglobal *pgd-watch-refuse*
  (progn
    (term-write-at *pgd-watch-row* 0 "WATCH" *pgd-screen*)
    (let ((r (block %pgd-refuse
               (with-handler (lambda (%pgd-c) (return-from %pgd-refuse 'pgd-signalled))
                 (pager "/app/no-such-file.txt")))))
      (list (%pgd-row *pgd-watch-row* 5) r))))

(assert-equal "WATCH" (elt *pgd-watch-refuse* 0))
(assert-equal 'pgd-signalled (elt *pgd-watch-refuse* 1))

(format *isiki-test-stream*
        "#pager clear: through-core=~S refused=~S~%"
        (elt *pgd-watch-clear* 0) (elt *pgd-watch-refuse* 0))
