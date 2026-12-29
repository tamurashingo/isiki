
PWD = $(shell pwd)

# OVMFのcode pflashイメージ。Homebrew版qemuでの既定値。CI等では
# `make test-qemu OVMF_CODE=/usr/share/OVMF/OVMF_CODE.fd` のように上書きする
OVMF_CODE ?= /opt/homebrew/opt/qemu/share/qemu/edk2-x86_64-code.fd

# [測定] ゲストに与えるメモリ量。Lispヒープは起動時にUEFIの最大
# EfiConventionalMemory領域から取るので、これを下げるとGC頻度が上がる。
# **生成コードを一切変えずにGC圧を上げられる**のが要点で、
# 「GC_DEBUGを有効にするとcc_carのインライン化が消えて観測できない」という
# 壁を迂回できる(%%DIAG-GC-STRESSはGC_DEBUG専用)。
#   make test-qemu QEMU_MEM=96M
# 下げすぎるとinit.lispのload前に落ちる。ヒープ先頭アドレスも動くので、
# os_heap_initのheap_base > MAGIC_MUST_BE_BELOW 検査も併せて効く。
QEMU_MEM ?= 256M

# [測定] カーネル本体へ渡す追加フラグ。未初期化スタック読み出しの追跡に使う:
#   make build EXTRA_CFLAGS=-ftrivial-auto-var-init=pattern
# スタックフレームをパターンで埋めるので、未初期化のまま読んだ値がそのパターンなら
# その場で分かる。レイアウトが変わっても**ゴミはゴミのまま**読まれるので、
# 「無関係な変更で症状が消える」形の問題が摂動で消えなくなる。
EXTRA_CFLAGS ?=

# [測定] GC発火テスト用の小さいヒープの大きさ(byte)。空ならソース側の既定値
# (test/c/runtime_test.c の #ifndef SMALL_HEAP_SIZE)を使う。この値を見ている
# ネイティブのユニットテストは runtime_test だけなので、そこにしか渡さない。
#   make test SMALL_HEAP_SIZE=80000
# 通る窓は数KBしかない。**小さすぎるとGC後も確保できず、os_panicがユニットテストでは
# 無限ループになるので「失敗」ではなく「ハング」として現れる**。大きすぎると
# isqrt等の「GCが発火する」アサーションがNGになる。組み込み関数(os_set_function)を
# 足したときは、この口で掃引して通る最小値を実測し直す
SMALL_HEAP_SIZE ?=

# [測定] **ヒープ枯渇テスト専用**のヒープの大きさ(byte)。空ならソース側の既定値
# (test/c/runtime_test.c の #ifndef HEAP_EXHAUSTION_HEAP_SIZE。既定 4MB)を使う。
#   make test HEAP_EXHAUSTION_SIZE=2000000
# **上の SMALL_HEAP_SIZE とは別の口である。** 共有してはいけない:
#   SMALL_HEAP_SIZE … GC が発火することを見たい。os_bootstrap の恒久消費ぎりぎり
#                     (通る窓 5KB 未満)。小さすぎるとハング、大きすぎると GC が出ない
#   こちら          … **予備領域(定数 ~68KB)が丸ごと入る**ことが要件。
#                     半空間の 1/8 に収まらないと検査自体が無効になる
#                     (runtime.c の heap_update_soft_end)。小さすぎると
#                     「何も検出しない試験」になるので、下限側の番犬を試験に入れてある
HEAP_EXHAUSTION_SIZE ?=

# 命令数ベースの性能計測(documents/performance-measurement.md参照)で使う
# TCGプラグインのビルドに必要な、ホストにインストール済みのqemu-system-x86_64
# バージョン(`qemu-system-x86_64 --version`で確認)。プラグインABI
# (QEMU_PLUGIN_VERSION)はヘッダのバージョンとホストのQEMU本体バージョンが
# 一致している必要があるため、`.envrc`等で実際のホスト側バージョンに
# 合わせて上書きすること
QEMU_VERSION_FOR_PLUGIN ?= 10.2.1

TARGET = esp_dir/EFI/BOOT/BOOTX64.EFI
SRCDIR = src/c
# トランスパイラ(transpileターゲット)の生成物。git管理対象外で、これらの
# 入力Lispファイルが変更された時だけ再生成される(下記$(LISP_COMPILED)ルール)。
# test/lisp/transpile_fixture.lispはトランスパイラの動作確認用フィクスチャ
# (テスト専用、global_environmentへは登録されない)で、本番のカーネルバイナリには
# 含めず$(LISP_COMPILED_FIXTURE)という別ファイルへコンパイルする(transpile.lispの
# main参照)
TRANSPILE_LISP_SRC = src/lisp/transpile.lisp test/lisp/transpile_fixture.lisp src/lisp/init_aot.lisp src/lisp/utility.lisp src/lisp/device.lisp src/lisp/ide.lisp src/lisp/partition.lisp src/lisp/mount.lisp src/lisp/file-node.lisp src/lisp/fat16.lisp src/lisp/fat32.lisp src/lisp/file-cmd.lisp src/lisp/bench_aot.lisp
LISP_COMPILED = $(SRCDIR)/lisp_compiled.c
LISP_COMPILED_FIXTURE = $(TESTDIR)/lisp_compiled_fixture.c
# カーネルへ同梱するLispソースをバイト配列にした生成物。$(LISP_COMPILED)と同じ作法
# (git管理対象外・入力が変わった時だけ再生成・$(SRC)に入れてリンクする)。
# 同梱対象の一覧は生成器が唯一の真実源なので、ここへ書き写さず--print-inputsで受け取る
# (書き写すとMakefileを直したときに黙って食い違う。print-transpile-srcと同じ理由)。
# 宣言は手書きの$(SRCDIR)/init_lisp_src.hで、生成物がそれを#includeする
INIT_LISP_SRC = $(SRCDIR)/init_lisp_src.c
INIT_LISP_EMBED_SRC := $(shell python3 tools/gen_embedded_lisp.py --print-inputs)
# $(shell)は失敗しても**空文字列を返すだけ**で、makeは止まらない。一覧が空になると
# $(INIT_LISP_SRC)が「前提条件を持たないルール」に化け、**生成物が古いまま黙って
# 使われる**(入力を変えても再生成されない)。静かに弱くなるより、ここで止める
ifeq ($(strip $(INIT_LISP_EMBED_SRC)),)
$(error 同梱対象の一覧が取れなかった: python3 tools/gen_embedded_lisp.py --print-inputs を確認すること)
endif
SRC = $(SRCDIR)/main.c $(SRCDIR)/kernel.c $(SRCDIR)/interrupt.c $(SRCDIR)/keymap.c $(SRCDIR)/framebuffer.c $(SRCDIR)/process.c $(SRCDIR)/runtime.c $(SRCDIR)/lisp.c $(SRCDIR)/reader.c $(SRCDIR)/za.c $(SRCDIR)/disasm.c $(SRCDIR)/disasm_symtab.c $(SRCDIR)/disasm_symtab_lookup.c $(SRCDIR)/disasm_lisp.c $(SRCDIR)/eval.c $(SRCDIR)/print.c $(SRCDIR)/repl.c $(SRCDIR)/subprimitive.c $(SRCDIR)/terminal.c $(SRCDIR)/vram_probe.c $(SRCDIR)/drivers/pci.c $(SRCDIR)/drivers/virtio.c $(SRCDIR)/drivers/virtqueue.c $(SRCDIR)/drivers/ide.c $(SRCDIR)/block_device.c $(SRCDIR)/ide_subprimitive.c $(SRCDIR)/bench_subprimitive.c $(SRCDIR)/p9.c $(SRCDIR)/transport_virtio9p.c $(SRCDIR)/virtio9p.c $(SRCDIR)/stream.c $(SRCDIR)/stream_lisp.c $(SRCDIR)/mount.c $(SRCDIR)/format.c $(SRCDIR)/load.c $(SRCDIR)/clock.c $(LISP_COMPILED) $(INIT_LISP_SRC)
# $(TARGET) の依存には生成物(disasm_symtab.c)を含めない。含めると自分が作る
# ファイルに依存して毎回作り直しになる
SRC_NO_SYMTAB = $(filter-out $(SRCDIR)/disasm_symtab.c,$(SRC))
HDR = $(SRCDIR)/kernel.h $(SRCDIR)/interrupt.h $(SRCDIR)/framebuffer.h $(SRCDIR)/process.h $(SRCDIR)/version.h $(SRCDIR)/font8x16.h $(SRCDIR)/runtime.h $(SRCDIR)/lisp.h $(SRCDIR)/reader.h $(SRCDIR)/za.h $(SRCDIR)/za_jit_tags.h $(SRCDIR)/disasm.h $(SRCDIR)/disasm_lisp.h $(SRCDIR)/eval.h $(SRCDIR)/print.h $(SRCDIR)/repl.h $(SRCDIR)/subprimitive.h $(SRCDIR)/vram_probe.h $(SRCDIR)/drivers/pci.h $(SRCDIR)/drivers/virtio.h $(SRCDIR)/drivers/virtqueue.h $(SRCDIR)/drivers/ide.h $(SRCDIR)/block_device.h $(SRCDIR)/ide_subprimitive.h $(SRCDIR)/bench_subprimitive.h $(SRCDIR)/p9.h $(SRCDIR)/p9_transport.h $(SRCDIR)/transport_virtio9p.h $(SRCDIR)/virtio9p.h $(SRCDIR)/stream.h $(SRCDIR)/stream_lisp.h $(SRCDIR)/mount.h $(SRCDIR)/format.h $(SRCDIR)/load.h $(SRCDIR)/clock.h $(SRCDIR)/init_lisp_src.h

GIT_HASH := $(shell git rev-parse --short HEAD 2>/dev/null || echo unknown)
BUILD_DATE := $(shell date -u +"%Y-%m-%dT%H:%M:%SZ")

# [GCデバッグ] documents/pitfalls.md 原則4/原則6。GC_DEBUG=1でstale領域の
# staleポインタのデリファレンス検査を有効にする(%%DIAG-GC-STRESSで実行時に
# 強制GCの間隔も設定できる)。GC_PAINT=1を併用すると旧From空間をトラップパターンで
# 塗り潰すが、GC非管理の生データ(os_stream_t等)を壊すため既定では無効。
# 通常ビルドでは空なので影響しない
GC_DEBUG_FLAGS = $(if $(GC_DEBUG),-DISIKIOS_GC_DEBUG,)$(if $(GC_PAINT), -DISIKIOS_GC_PAINT,)

# [調査] 16byte境界監査(documents/alignment-survey-report.md)。ALIGN_AUDIT=1 の
# ときだけ各アロケータとgc_copy_valueに計数を入れ、QEMU試験なら電源断の直前に、
# ネイティブのユニットテストならatexitでヒストグラムを出す。
# 既定では空なので通常ビルドの挙動・性能は変わらない(runtime.hのマクロが
# ((void)0)に畳まれる)
ALIGN_AUDIT_FLAGS = $(if $(ALIGN_AUDIT),-DISIKIOS_ALIGN_AUDIT,)

# [検証] JIT_DUMP=1 で、JITがコンパイルした関数ごとに
# 「出力サイズ・マスクしたバイト数・バイト列のハッシュ」をシリアルへ出す。
# タグ定数の整理が出力を変えていないことを確かめるための計測専用フラグで、
# 既定では空なので通常ビルドには1命令も入らない
# (documents/jit-tag-constants.md Step 1)
JIT_DUMP_FLAGS = $(if $(JIT_DUMP),-DISIKIOS_JIT_DUMP,)

# [測定] 上のSMALL_HEAP_SIZEをコンパイル行へ渡す形にしたもの。空のときは何も
# 渡さないので、ソース側の#ifndefの既定値がそのまま効く
SMALL_HEAP_FLAGS = $(if $(SMALL_HEAP_SIZE),-DSMALL_HEAP_SIZE=$(SMALL_HEAP_SIZE),)
HEAP_EXHAUSTION_FLAGS = $(if $(HEAP_EXHAUSTION_SIZE),-DHEAP_EXHAUSTION_HEAP_SIZE=$(HEAP_EXHAUSTION_SIZE),)

# [同梱 / 設計判断L5] NO_EMBEDDED_INIT=1 で、カーネルへ同梱した基盤ライブラリを
# **起動時に読まない**ビルドにする。既定(空)では必ず読む。
# これが要るのは、**基盤ライブラリ未読込の状態そのものを要件とする試験が1件ある**
# ためである(test/lisp/qemu_boot_no_init_signal.lisp。条件クラスが1つも無い状態で
# signalしても戻ってくることを見る)。同梱を無条件にするとあの試験は前提から崩れる。
# make test-qemu-no-embedded-init から使う
NO_EMBEDDED_INIT_FLAGS = $(if $(NO_EMBEDDED_INIT),-DISIKIOS_NO_EMBEDDED_INIT,)

# [同梱] BOOT_SMOKE=1 で、**9Pを使わずに**「立ち上がって(let ((x 1)) x)が通る」ことを
# 確かめる段のビルドにする。判定結果はシリアルへ出して自分で電源断する
# (9Pが無いと .qemu-test-trigger も test-results.txt も使えない。
# 画面は -display none で見えないので、ホストから見える線はシリアルだけである)。
# make test-qemu-no-9p から使う。**これがM1の本番の判定である**
BOOT_SMOKE_FLAGS = $(if $(BOOT_SMOKE),-DISIKIOS_BOOT_SMOKE,)

BUILD_TMPDIR = tmp

# [GCデバッグ] $(TARGET)はSRC/HDRのファイル依存で追跡するため、**フラグだけ変えても
# 再ビルドされない**。以前はrm -f $(TARGET)を手で打つ運用にしていたが、忘れると
# 「塗り潰し有効のつもりで無効のバイナリを測る」ことになり、しかも無言で成立する
# (documents/pitfalls.md 原則6)。使用したフラグをスタンプに残し、変わったときだけ
# スタンプを更新して$(TARGET)の再ビルドを促す
#
# EXTRA_CFLAGSもスタンプに含める。これは「計測のための一時的なフラグ」を渡す口で、
# まさに**同じセッション中に付けたり外したりする**使われ方をする。含めていなかった
# ために実際に踏んだ(2026-09-17、16byte境界化の前後比較):
#   make ... EXTRA_CFLAGS=-DOS_HEAP_ALIGN=8ULL   # 比較用のバイナリを作る
#   make ...                                     # 戻したつもり
# 2回目はSRC/HDRが更新されていないので再ビルドされず、**8byte版のバイナリのまま
# 測って heap-align=8 と報告された**。ALIGN_AUDITが使用値を出力に混ぜていたので
# 気づけたが、出していなければそのまま誤った比較表になっていた。
#
# SMALL_HEAP_FLAGSも同じ理由で含める。掃引のために**まさに付けたり外したりする**口で、
# 署名の外に置くと「渡したつもりで古いバイナリを測る」事故が無言で成立する。
# カーネル本体はこの値を使わないので$(TARGET)の再ビルドは本来不要だが、
# 「新しいビルドフラグは必ず署名に入れる」を例外なしの規則にしておく方を採る
GC_DEBUG_STAMP = $(BUILD_TMPDIR)/.gc-debug-flags
BUILD_FLAG_SIGNATURE = $(GC_DEBUG_FLAGS) $(ALIGN_AUDIT_FLAGS) $(JIT_DUMP_FLAGS) $(SMALL_HEAP_FLAGS) $(HEAP_EXHAUSTION_FLAGS) $(NO_EMBEDDED_INIT_FLAGS) $(BOOT_SMOKE_FLAGS) $(EXTRA_CFLAGS)
.PHONY: FORCE
FORCE:
$(GC_DEBUG_STAMP): FORCE
	@mkdir -p $(BUILD_TMPDIR)
	@echo '$(BUILD_FLAG_SIGNATURE)' | cmp -s - $@ 2>/dev/null || echo '$(BUILD_FLAG_SIGNATURE)' > $@
OBJ = $(patsubst $(SRCDIR)/%.c,$(BUILD_TMPDIR)/%.o,$(SRC))

# fat16_test.img/fat32_test.imgのような固定テストフィクスチャはtmp/に置くが、
# ブート用イメージ(boot_fat32.img)はビルド成果物なのでimages/に分けて置く
IMAGES_DIR = images

TESTDIR = test/c
TEST_COMMON_SRC = $(SRCDIR)/runtime.c $(SRCDIR)/lisp.c

TEST_SRC_RUNTIME = $(TEST_COMMON_SRC) $(SRCDIR)/process.c $(SRCDIR)/za.c $(SRCDIR)/eval.c $(SRCDIR)/reader.c $(SRCDIR)/stream.c $(SRCDIR)/mount.c $(TESTDIR)/runtime_test.c
TEST_BIN_RUNTIME = $(BUILD_TMPDIR)/runtime_test

TEST_SRC_LISP = $(TEST_COMMON_SRC) $(SRCDIR)/process.c $(SRCDIR)/za.c $(SRCDIR)/eval.c $(SRCDIR)/reader.c $(SRCDIR)/stream.c $(SRCDIR)/mount.c $(TESTDIR)/lisp_test.c
TEST_BIN_LISP = $(BUILD_TMPDIR)/lisp_test

TEST_SRC_PROCESS = $(TEST_COMMON_SRC) $(SRCDIR)/process.c $(SRCDIR)/za.c $(SRCDIR)/eval.c $(SRCDIR)/reader.c $(SRCDIR)/stream.c $(SRCDIR)/mount.c $(TESTDIR)/process_test.c
TEST_BIN_PROCESS = $(BUILD_TMPDIR)/process_test

TEST_SRC_READER = $(TEST_COMMON_SRC) $(SRCDIR)/process.c $(SRCDIR)/reader.c $(SRCDIR)/stream.c $(SRCDIR)/mount.c $(SRCDIR)/za.c $(SRCDIR)/eval.c $(TESTDIR)/reader_test.c
TEST_BIN_READER = $(BUILD_TMPDIR)/reader_test

TEST_SRC_EVAL = $(TEST_COMMON_SRC) $(SRCDIR)/process.c $(SRCDIR)/za.c $(SRCDIR)/eval.c $(SRCDIR)/reader.c $(SRCDIR)/stream.c $(SRCDIR)/mount.c $(TESTDIR)/eval_test.c
TEST_BIN_EVAL = $(BUILD_TMPDIR)/eval_test

TEST_SRC_PRINT = $(TEST_COMMON_SRC) $(SRCDIR)/process.c $(SRCDIR)/print.c $(SRCDIR)/za.c $(SRCDIR)/eval.c $(SRCDIR)/reader.c $(SRCDIR)/stream.c $(SRCDIR)/mount.c $(TESTDIR)/print_test.c
TEST_BIN_PRINT = $(BUILD_TMPDIR)/print_test

TEST_SRC_REPL = $(TEST_COMMON_SRC) $(SRCDIR)/process.c $(SRCDIR)/reader.c $(SRCDIR)/stream.c $(SRCDIR)/mount.c $(SRCDIR)/za.c $(SRCDIR)/eval.c $(SRCDIR)/print.c $(SRCDIR)/repl.c $(TESTDIR)/repl_test.c
TEST_BIN_REPL = $(BUILD_TMPDIR)/repl_test

TEST_SRC_SUBPRIMITIVE = $(TEST_COMMON_SRC) $(SRCDIR)/process.c $(SRCDIR)/subprimitive.c $(SRCDIR)/za.c $(SRCDIR)/eval.c $(SRCDIR)/reader.c $(SRCDIR)/stream.c $(SRCDIR)/mount.c $(TESTDIR)/subprimitive_test.c
TEST_BIN_SUBPRIMITIVE = $(BUILD_TMPDIR)/subprimitive_test

TEST_SRC_SCRIPT = $(TEST_COMMON_SRC) $(SRCDIR)/process.c $(SRCDIR)/reader.c $(SRCDIR)/stream.c $(SRCDIR)/mount.c $(SRCDIR)/stream_lisp.c $(SRCDIR)/za.c $(SRCDIR)/disasm.c $(SRCDIR)/disasm_symtab_lookup.c $(SRCDIR)/disasm_lisp.c $(SRCDIR)/eval.c $(SRCDIR)/print.c $(SRCDIR)/format.c $(SRCDIR)/subprimitive.c $(SRCDIR)/drivers/ide.c $(SRCDIR)/block_device.c $(SRCDIR)/ide_subprimitive.c $(LISP_COMPILED) $(TESTDIR)/script_test.c
TEST_BIN_SCRIPT = $(BUILD_TMPDIR)/script_test

TEST_SRC_STREAM = $(SRCDIR)/stream.c $(TESTDIR)/stream_test.c
TEST_BIN_STREAM = $(BUILD_TMPDIR)/stream_test

# [M2-T1 / #193] load.c が FAT 経路で os_make_stream(stream_lisp.c)を呼ぶように
# なったので stream_lisp.c をリンクする。mount.c は以前から入っている
TEST_SRC_LOAD = $(TEST_COMMON_SRC) $(SRCDIR)/process.c $(SRCDIR)/za.c $(SRCDIR)/eval.c $(SRCDIR)/reader.c $(SRCDIR)/stream.c $(SRCDIR)/mount.c $(SRCDIR)/stream_lisp.c $(SRCDIR)/print.c $(SRCDIR)/load.c $(TESTDIR)/load_test.c
TEST_BIN_LOAD = $(BUILD_TMPDIR)/load_test

TEST_SRC_STREAM_LISP = $(TEST_COMMON_SRC) $(SRCDIR)/process.c $(SRCDIR)/reader.c $(SRCDIR)/stream.c $(SRCDIR)/mount.c $(SRCDIR)/stream_lisp.c $(SRCDIR)/za.c $(SRCDIR)/eval.c $(TESTDIR)/stream_lisp_test.c
TEST_BIN_STREAM_LISP = $(BUILD_TMPDIR)/stream_lisp_test

TEST_SRC_FORMAT = $(TEST_COMMON_SRC) $(SRCDIR)/process.c $(SRCDIR)/reader.c $(SRCDIR)/stream.c $(SRCDIR)/mount.c $(SRCDIR)/stream_lisp.c $(SRCDIR)/print.c $(SRCDIR)/format.c $(SRCDIR)/za.c $(SRCDIR)/eval.c $(TESTDIR)/format_test.c
TEST_BIN_FORMAT = $(BUILD_TMPDIR)/format_test

# interrupt.c/kernel.cはリンクせず、clock_test.cがget_tick_counter/
# kernel_get_boot_epoch_secondsをテスト用固定値で置き換える
TEST_SRC_CLOCK = $(TEST_COMMON_SRC) $(SRCDIR)/process.c $(SRCDIR)/clock.c $(SRCDIR)/za.c $(SRCDIR)/eval.c $(SRCDIR)/reader.c $(SRCDIR)/stream.c $(SRCDIR)/mount.c $(TESTDIR)/clock_test.c
TEST_BIN_CLOCK = $(BUILD_TMPDIR)/clock_test

TEST_SRC_P9 = $(SRCDIR)/p9.c $(TESTDIR)/p9_test.c
TEST_BIN_P9 = $(BUILD_TMPDIR)/p9_test

# virtio9p_test.cが独自にos_transport_virtio9p_instance()をfake定義するため、
# 本物のtransport_virtio9p.cはリンクしない
TEST_SRC_VIRTIO9P = $(SRCDIR)/p9.c $(SRCDIR)/virtio9p.c $(TESTDIR)/virtio9p_test.c
TEST_BIN_VIRTIO9P = $(BUILD_TMPDIR)/virtio9p_test

TEST_SRC_LISP_COMPILED = $(TEST_COMMON_SRC) $(SRCDIR)/process.c $(SRCDIR)/za.c $(SRCDIR)/eval.c $(SRCDIR)/reader.c $(SRCDIR)/stream.c $(SRCDIR)/mount.c $(SRCDIR)/stream_lisp.c $(SRCDIR)/format.c $(SRCDIR)/print.c $(SRCDIR)/subprimitive.c $(SRCDIR)/drivers/ide.c $(SRCDIR)/block_device.c $(SRCDIR)/ide_subprimitive.c $(LISP_COMPILED) $(LISP_COMPILED_FIXTURE) $(TESTDIR)/lisp_compiled_test.c
TEST_BIN_LISP_COMPILED = $(BUILD_TMPDIR)/lisp_compiled_test

# interrupt.cはリンクせず、ide_test.cが独自にinb/outb/inw/outwをfake定義して
# レジスタ操作の順序・値を検証する(subprimitive_test.cと同じ方針)
TEST_SRC_IDE = $(TEST_COMMON_SRC) $(SRCDIR)/process.c $(SRCDIR)/za.c $(SRCDIR)/eval.c $(SRCDIR)/reader.c $(SRCDIR)/stream.c $(SRCDIR)/mount.c $(SRCDIR)/drivers/ide.c $(SRCDIR)/block_device.c $(SRCDIR)/ide_subprimitive.c $(TESTDIR)/ide_test.c
TEST_BIN_IDE = $(BUILD_TMPDIR)/ide_test

# framebuffer.cもランタイムに依存しない(contentの確保は呼び出し側の責任)ので
# 単体でリンクできる。履歴リングと表示窓の境界条件を検証する
TEST_SRC_FRAMEBUFFER = $(SRCDIR)/framebuffer.c $(TESTDIR)/framebuffer_test.c
TEST_BIN_FRAMEBUFFER = $(BUILD_TMPDIR)/framebuffer_test

# [#216] keymap.cはハードウェアに触らない「キーの判定だけ」なので、
# framebuffer.c と同じく単体でリンクできる。**interrupt.c はリンクしない**
# (GDT/IDT/TSS と手書きアセンブラを抱えていて母艦では動かない)。
# これがキーの取り扱いに初めて付いた試験である(それまで 0 件)
TEST_SRC_KEYMAP = $(SRCDIR)/keymap.c $(TESTDIR)/keymap_test.c
TEST_BIN_KEYMAP = $(BUILD_TMPDIR)/keymap_test

# disasm.cはランタイムに依存しない純粋なデコーダ(Lispからの入口はdisasm_lisp.c側)
# なので、stream_testと同じく単体でリンクしてバイト列を直接食わせて検証できる
TEST_SRC_DISASM = $(SRCDIR)/disasm.c $(TESTDIR)/disasm_test.c
TEST_BIN_DISASM = $(BUILD_TMPDIR)/disasm_test

TEST_SRC_MOUNT = $(TEST_COMMON_SRC) $(SRCDIR)/process.c $(SRCDIR)/za.c $(SRCDIR)/eval.c $(SRCDIR)/reader.c $(SRCDIR)/stream.c $(SRCDIR)/mount.c $(TESTDIR)/mount_test.c
TEST_BIN_MOUNT = $(BUILD_TMPDIR)/mount_test


.PHONY: all setup image transpile embed-lisp check-defdynamic-safe check-defdynamic-safe-self-test check-no-double-init-load check-no-double-init-load-self-test check-small-heap-knob test-qemu-no-9p test-qemu-no-9p-run test-qemu-no-embedded-init boot-cost test-qemu-m1-cost print-embed-lisp-src check-embedded-lisp-src check-embedded-lisp-src-self-test build compile run test test-qemu test-qemu-all clean check-eval-error-budget check-eval-error-budget-self-test check-test-count-ratchet-self-test check-test-count-witness check-test-file-wiring check-test-file-wiring-self-test print-test-file-wiring check-pass-line check-pass-line-self-test check-load-abort-line-self-test print-test-count-roster test-qemu-all-stages check-bench-jit-sync check-estimator check-jit-bail-lines check-pr-claims check-pr-claims-self-test check-macro-order-self-test test-qemu-bench-jit test-qemu-bench-interp test-qemu-jit-bench test-qemu-interp-bench test-qemu-macro-parity test-qemu-for-gc-stress test-qemu-stack-guard-gc test-qemu-load-gc-stress test-qemu-load-disk test-qemu-heap-exhaustion jit-frame-breakdown let-histogram print-build-flag-signature print-qemu-mem print-transpile-src aot-identity-save aot-identity-check aot-identity-positive-control aot-identity-self-test jit-identity-save jit-identity-check jit-identity-show jit-identity-self-test jit-reorder-check jit-reorder-self-test test-qemu-declare-audit test-qemu-alloc-audit test-qemu-alloc-breakdown test-qemu-fb-scroll-instcount test-qemu-vram-cost-probe test-qemu-boot-alloc-used test-qemu-compare-single test-qemu-compare-fixnum test-qemu-inline-muldiv test-qemu-safety3 check-qemu-retry-self-test check-frame-access-entries check-frame-access-entries-self-test

all: build


image:
	docker build --build-arg USER_UID="$$(id -u)" --build-arg USER_GID="$$(id -g)" -t isiki-builder .

# ros(roswell)はイメージのENTRYPOINTが/usr/local/bin/sbclのため、
# --entrypoint bashで明示的に上書きしないと引数がsbclへ直接渡ってしまう。
# imageターゲットでホストのUID/GIDと同じbuilderユーザーを作成し、
# そのユーザーにroswellをインストール済みのため、--userを指定しても
# $HOMEが正しく解決され動作する。$(TRANSPILE_LISP_SRC)への依存により、
# トランスパイラ自体または入力Lispファイルが変更された時だけ再生成される
# (以前はphonyなtranspileへの無条件依存だったため、buildをファイル依存化しても
# lisp_compiled.cが毎回再生成されmtimeが更新され続け、結局$(TARGET)/
# BOOT_FAT32_IMGが常に再ビルドされてしまっていた)。
$(LISP_COMPILED): $(TRANSPILE_LISP_SRC)
	docker run --rm --user "$$(id -u):$$(id -g)" --entrypoint bash -v "$(PWD)":/workspace isiki-builder \
		-c 'ros run --load src/lisp/transpile.lisp --eval "(main-or-die)" --quit'

# (main)は$(LISP_COMPILED)と$(LISP_COMPILED_FIXTURE)を1回の実行で両方生成するが、
# 独立したルールにしているため、両方が古い状態から`make test`のように両方を
# 要求するターゲットを叩くと(main)が2回走ることがある(生成内容は毎回supersedeで
# 上書きするため冪等、無駄ではあるが壊れはしない)。GNU Make 4.3+のグループ
# ターゲット(&:)を使えば1回にできるが、古いmake(例: macOS標準の3.81)との
# 互換性を優先しここでは使わない
$(LISP_COMPILED_FIXTURE): $(TRANSPILE_LISP_SRC)
	docker run --rm --user "$$(id -u):$$(id -g)" --entrypoint bash -v "$(PWD)":/workspace isiki-builder \
		-c 'ros run --load src/lisp/transpile.lisp --eval "(main-or-die)" --quit'

transpile: $(LISP_COMPILED) $(LISP_COMPILED_FIXTURE)

# [同梱] src/lisp/*.lisp をCのバイト配列へ変換する(docs/plans/local-load-and-core-image.md M1-T1)。
# **無条件には作り直さない。** $(LISP_COMPILED)と同じ「入力ファイルへのファイル依存」に
# する(phonyなターゲットへ依存させると生成物のmtimeが毎回動き、$(TARGET)と
# BOOT_FAT32_IMGが常に再ビルドされる。Makefile:231付近に経緯がある実際に踏んだ形)。
# 生成器自身も依存に入れる(出力の形を変えたら作り直す)。
# ホスト側のpython3で走るのでdocker/roswellは要らない(gen_disasm_symtab.shと同じ作法)
$(INIT_LISP_SRC): $(INIT_LISP_EMBED_SRC) tools/gen_embedded_lisp.py
	@python3 tools/gen_embedded_lisp.py --output $@

embed-lisp: $(INIT_LISP_SRC)

# 同梱対象の一覧をMakefileから直接受け取る口(print-transpile-srcと同じ用途)
print-embed-lisp-src:
	@echo '$(INIT_LISP_EMBED_SRC)'

# [検査] 生成物の配列の長さが`wc -c`と一致することを**機械で**確かめる。
# コンパイル時の_Static_assertは生成物の内部矛盾しか見られないので、
# 「入力を変えたのに再生成されていない」(= 生成物が古い)はこちらで捕まえる。
# 中身まで突き合わせるので、長さが変わらない書き換えも見える
check-embedded-lisp-src: $(INIT_LISP_SRC)
	@python3 tools/gen_embedded_lisp.py --check $(INIT_LISP_SRC)

# [検出器の陽性対照] 規則 8。壊した生成物をわざと食わせて、上の検査が
# **本当に落ちること**を確かめる。試していない検出器は働かない
check-embedded-lisp-src-self-test:
	@python3 tools/gen_embedded_lisp.py --self-test

# $(TARGET)をファイル依存(SRC/HDR)で追跡することで、BOOT_FAT32_IMG(後述)が
# 「実際にソース/ヘッダが変更された時だけ」再生成されるようにする土台になる
# (buildをphonyのままにしていると、buildを経由するあらゆる後続ターゲットが
# 常に再実行されてしまう)。
# [シンボル解決] 逆アセンブル用のシンボル表は**2 パス**で作る
# (documents/disasm-symbols.md §3)。
#
#   1. 空のテーブルでリンク      → アドレスが確定する
#   2. nm で抽出してテーブル生成
#   3. テーブルを含めて再リンク
#   4. **再抽出して 1 と照合**   → ずれていたらビルドを止める
#
# 実測では .rdata が 80KB 増えても .text のシンボルは 1 つも動かなかった
# (.text が最初のセクションで、テーブルは .rdata へ載るため)。
# それでも 4 を入れてあるのは、**将来リンカの挙動が変わったときに、
# 黙って古いテーブルを積んだイメージができるのを防ぐ**ためである。
DISASM_SYMTAB = $(SRCDIR)/disasm_symtab.c
KERNEL_LINK = docker run --rm --user "$$(id -u):$$(id -g)" --entrypoint x86_64-w64-mingw32-gcc -v "$(PWD)":/workspace isiki-builder \
		-nostdlib -mno-red-zone -O1 -shared \
		-mno-stack-arg-probe \
		-DISIKIOS_BUILD_HASH=\"$(GIT_HASH)\" \
		-DISIKIOS_BUILD_DATE=\"$(BUILD_DATE)\" \
		$(GC_DEBUG_FLAGS) $(ALIGN_AUDIT_FLAGS) $(JIT_DUMP_FLAGS) $(NO_EMBEDDED_INIT_FLAGS) $(BOOT_SMOKE_FLAGS) $(EXTRA_CFLAGS) \
		-Wl,--subsystem,10 \
		-Wl,--entry,EfiMain \
		-o $(TARGET) $(SRC)
NM_IN_DOCKER = docker run --rm --user "$$(id -u):$$(id -g)" --entrypoint x86_64-w64-mingw32-nm -v "$(PWD)":/workspace isiki-builder
OBJDUMP_IN_DOCKER = docker run --rm --user "$$(id -u):$$(id -g)" --entrypoint x86_64-w64-mingw32-objdump -v "$(PWD)":/workspace isiki-builder

$(TARGET): $(SRC_NO_SYMTAB) $(HDR) $(GC_DEBUG_STAMP)
	mkdir -p esp_dir/EFI/BOOT $(BUILD_TMPDIR)
	@echo '/* placeholder */' > $(DISASM_SYMTAB)
	@printf '#include "runtime.h"\n#include "disasm_symtab.h"\n' >> $(DISASM_SYMTAB)
	@printf 'const UINT64 g_disasm_link_image_base = 0;\nconst UINT64 g_disasm_sym_count = 0;\n' >> $(DISASM_SYMTAB)
	@printf 'const UINT64 g_disasm_sym_addr[1] = {0};\nconst UINT32 g_disasm_sym_name_off[1] = {0};\nconst char g_disasm_sym_names[1] = {0};\n' >> $(DISASM_SYMTAB)
	$(KERNEL_LINK)
	@$(NM_IN_DOCKER) $(TARGET) > $(BUILD_TMPDIR)/nm_pass1.txt
	@$(OBJDUMP_IN_DOCKER) -p $(TARGET) | awk '/^ImageBase/ { print $$2 }' > $(BUILD_TMPDIR)/imagebase.txt
	@sh tools/gen_disasm_symtab.sh $(BUILD_TMPDIR)/nm_pass1.txt "$$(cat $(BUILD_TMPDIR)/imagebase.txt)" > $(DISASM_SYMTAB)
	$(KERNEL_LINK)
	@$(NM_IN_DOCKER) $(TARGET) > $(BUILD_TMPDIR)/nm_pass2.txt
	@sh tools/check_disasm_symtab.sh $(BUILD_TMPDIR)/nm_pass1.txt $(BUILD_TMPDIR)/nm_pass2.txt

# [測定の落とし穴] `build`は以前 $(TARGET)(= esp_dir/.../BOOTX64.EFI)だけを作って
# いた。QEMUが実際に起動するのは $(BOOT_FAT32_IMG) の中にコピーされたEFIなので、
# `make build` の後に手でqemuを起動すると**古いカーネルを測ってしまう**。
# しかもEFIとイメージのmtimeが同じ秒に収まると make は「最新」と判断して
# 作り直さないため、`make images/boot_fat32.img` を明示しても取りこぼす。
# 実測で、cc_carインライン化の可否を2回とも誤判定しかけた。
# buildにイメージまで含めて、`make build`だけで起動可能な状態が揃うようにする。
build: $(TARGET)

# ファイル単体のコンパイルチェック用。リンクは行わず、生成した .o は tmp/ に捨てる
compile: $(OBJ)

$(BUILD_TMPDIR):
	mkdir -p $(BUILD_TMPDIR)

$(BUILD_TMPDIR)/%.o: $(SRCDIR)/%.c $(HDR) | $(BUILD_TMPDIR)
	mkdir -p $(dir $@)
	docker run --rm --user "$$(id -u):$$(id -g)" --entrypoint x86_64-w64-mingw32-gcc -v "$(PWD)":/workspace isiki-builder \
		-nostdlib -mno-red-zone -O1 -c \
		-Wall -Wextra \
		-mno-stack-arg-probe \
		$(GC_DEBUG_FLAGS) $(ALIGN_AUDIT_FLAGS) $(JIT_DUMP_FLAGS) $(NO_EMBEDDED_INIT_FLAGS) $(BOOT_SMOKE_FLAGS) \
		-DISIKIOS_BUILD_HASH=\"$(GIT_HASH)\" \
		-DISIKIOS_BUILD_DATE=\"$(BUILD_DATE)\" \
		-o $@ $<

# EVAL-ERROR を「値として返す」箇所の残数を予算と突き合わせる(計器)。
# 上限を超えても下回っても落ちる ratchet。詳しくは tools/check_eval_error_budget.py
# と documents/error-unwind-survey.md §A-4 / §7-5。
# **潰し漏れは静かに残る**(戻り値の形が変わるだけでテストの無い経路は誰も気づかない)ので、
# 減らす作業を始める前に数える仕掛けを置く
check-eval-error-budget:
	@python3 tools/check_eval_error_budget.py

# [検出器の陽性対照] 2026-10-30: この検出器は --self-test を持っていたのに、
# **make も CI もそれを呼んでいなかった**(検出器の棚卸しで見つけた。
# documents/records-and-measurement-rules.md「棚卸し: 検出器と陽性対照」)。
# 規則 8 のとおり、試していない検出器は働かない。
.PHONY: check-eval-error-budget-self-test
check-eval-error-budget-self-test:
	@python3 tools/check_eval_error_budget.py --self-test

# [#204 / T3] **段ごとの試験件数の名簿**の照合器。本体は 1 周のログを食うので
# QEMU が要る(test-qemu-all の最後と CI の最後で走る)。ここで make test に
# 入れるのは**自己試験のほう**で、合成したログで陽性/陰性対照を見る(規則 8)。
# 名簿自身の筋(知らない読み取り方が無いか・段の重複が無いか)もここで落ちる。
.PHONY: check-test-count-ratchet-self-test
check-test-count-ratchet-self-test:
	@python3 tools/check_test_count_ratchet.py --self-test

# [#203 / T2] **証人の出どころ。ログを見ないので QEMU が要らない。**
#
# 名簿(FILES)は段ごとに「どのファイルが何件出すか」を持っている。ここで見るのは
#
#   1. 内訳の和 + 出口の検査 2 件 × 本数 + 台本自身 = 段の合計(COUNTS)
#   2. 台本が `isiki-test-load` で読むファイルの並びが名簿と一致すること
#   3. 試験ファイルを**素の `load`** で読んでいないこと
#
# **いままで「証人があるか」は人が数えていた**(census §3 の列)。
# 試験ファイルを足して素の load で読むと、縮んでも**どのファイルか言えない**段が
# 1 つ増える —— それが #203 で埋めた穴なので、**増やせないようにする。**
# 1 周 12 分を待たずに落ちるのがこの検査の値である
.PHONY: check-test-count-witness
check-test-count-witness:
	@python3 tools/check_test_count_ratchet.py --witness

# ファイル単位の名簿そのものを見る(段の合計は内訳から**導出して出す**。規則 13)
.PHONY: print-test-count-files
print-test-count-files:
	@python3 tools/check_test_count_ratchet.py --files

# [#208] **試験台本の配線。起動を要さない静的検査である。**
#
# 埋める穴: `Makefile` にも継続的検査にもどこにも書かれていない試験台本が
# **6 本(46 件)**あった。文書に手順だけが残っていて、**一度も走っていない。**
# 「落ちない検査は検出器ではない」の別の形である。
#
# さらに元の報告は 7 本で、**1 本は誤検出だった**
# (`test/lisp/qemu_boot_diag_m12_host.lisp` は `test/c/script_test.c` が読んでいる)。
# 数え上げの道具が**起点を Makefile と CI の 2 経路しか見ていなかった**のが原因で、
# **誤検出も計器を殺す**ので、起点の種類を名簿にして**知らない起点では落とす**形にした。
#
# 見るのは 3 つ:
#
#   1. `git ls-files test` の**全部**が名簿に載っていること(載っていなければ落ちる)
#   2. 名簿にある行の実物があること(無ければ落ちる)
#   3. 名簿の「どこから走る」が**実物の木から導出できる**こと
#      (「意図して未配線」と書いたのに実は走っている場合も落ちる)
#
# 「意図して未配線」には**理由と日付**を必ず書く。空なら落ちる
# (**理由の無い例外は、ただの穴である**)
.PHONY: check-test-file-wiring
check-test-file-wiring:
	@python3 tools/check_test_count_ratchet.py --wiring

# 上の検査自身の陽性対照・陰性対照(規則 8)。**対照に使う木はその場で合成する**
# (いまの木には「意図して未配線」が 1 本も無いので、実物だけでは陽性対照が取れない)
.PHONY: check-test-file-wiring-self-test
check-test-file-wiring-self-test:
	@python3 tools/check_test_count_ratchet.py --wiring-self-test

# 配線の名簿の初期値を**実物の木から導出して刷る**(手で書かないため。規則 13)
.PHONY: print-test-file-wiring
print-test-file-wiring:
	@python3 tools/check_test_count_ratchet.py --wiring-derive

# [#205 / T4] **合否の一行そのものが信用できるか**を見る。
# 件数の照合(段ごとの名簿)は上の check_test_count_ratchet.py の仕事で、
# こちらは「一行を書く箇所の在庫」と「集計を減らす代入の在庫」を固定する。
# **増えたら落ちる。減っても落ちる**(規則 16)。
# 判定そのもの(--verify)は test-qemu と run_qemu_milestone.sh が呼ぶ
.PHONY: check-pass-line check-pass-line-self-test
check-pass-line:
	@python3 tools/check_pass_line.py

# --self-test は規則 8 の陽性対照。**偽造の 3 形それぞれに対照があり、
# 対象外の印を外すと落ちる**ことまで確かめる(印を付けただけでは
# 効いていると言えないため)
check-pass-line-self-test:
	@python3 tools/check_pass_line.py --self-test

# [#197] **陽性対照。この段は落ちるのが正しい。**
# 読み込みの打ち切りが実機で母艦へ出ることを 1 段で確かめる。
# **test-qemu-all には入れない**(落ちる段を 1 周に混ぜない)。
# 合否の一行は通り、そのあとで打ち切りの判定が落ちる = 「合否の一行だけを
# 見ていたら気づけなかった」ことの対照である。記録は
# documents/load-abort-visibility.md §3
.PHONY: test-qemu-load-abort-positive
test-qemu-load-abort-positive:
	$(MAKE) test-qemu-milestone MILESTONE=test/lisp/qemu_boot_load_abort_positive.lisp

# [#197] **読み込みの打ち切りが母艦に残っているか**を見る。件数の照合(#204)でも
# 合否の一行(#205)でもなく、**読み込まれなかった最上位の式の数**を見る。
# 判定そのもの(--verify)は test-qemu / run_qemu_milestone.sh / test-qemu-no-9p-run が
# 呼ぶ。ここで make test に入れるのは自己試験のほうで、合成したログで対照を見る(規則 8)
.PHONY: check-load-abort-line-self-test
check-load-abort-line-self-test:
	@python3 tools/check_load_abort_line.py --self-test

# 名簿そのものを見る(段の数と合計は**導出して出す**。規則 13)
.PHONY: print-test-count-roster
print-test-count-roster:
	@python3 tools/check_test_count_ratchet.py --list

# [性能測定] src/lisp/bench_jit.lisp と src/lisp/bench_interp.lisp が
# 真実源(src/lisp/bench_aot.lisp)から生成したものと一致していることを固定する。
# ベンチ本体の S 式が経路ごとに食い違うと、経路の命令数を比べた数字に
# 意味が無くなる。**陽性対照(手書きの %%bench-interp-loopcost が真実源の
# let* の逐語の写しであること)も同じスクリプトが見る。**
# 数秒で終わるホスト側の検査なので make test の前提に入れてある
check-bench-jit-sync:
	@tools/bench/check_bench_jit_sync.sh

# [性能測定] **推定量の検査。**QEMU を起動しないので make test の前提に入れてある。
# 真の値が分かっている行(c/for = 4.000。逆アセンブルで確定)を 5 回測った
# 固定資料に対して、既定の推定量が真値に入ること(陰性対照)と、
# **min 系の推定量が落ちること**(陽性対照)を見る。
# documents/performance-measurement.md「推定量を校正点で決めた」節
check-estimator:
	@tools/bench/check_estimator.sh

# [診断] JIT が容量上限でコンパイルを断念した「行番号」の期待値を、za.c の
# 注記(`ZA_BAIL_LINE(); /* [診断] 容量上限 <定数> */`)と照合する。
# 診断は __LINE__ を記録するので、za.c に 1 行入れただけで境界テストの
# 期待値が全部ずれる。QEMU を回さないと分からないのでは遅い(1 回 8 分)ので、
# ホスト側・1 秒で落ちるようにして make test の前提に入れてある。
# --self-test は規則 8 の陽性対照(za.c を 1 行ずらして検出器が落ちることを見る)
check-jit-bail-lines:
	@python3 tools/check_jit_bail_lines.py
	@python3 tools/check_jit_bail_lines.py --self-test

# [規則 15] **PR 本文が「成果物」として挙げたものが、マージ後の木に実在するか。**
# PR #113 の本文は 3 件、含んでいないものを成果として書いていた(整理コミットが
# 別ブランチに取り残されていた)。気づいたのは **1 か月後、使おうとしたとき**。
#
#   make check-pr-claims PR=113            本文を今の木と突き合わせる(gh が要る)
#   make check-pr-claims PR=113 AT=33cc8b3 指定リビジョンの木と突き合わせる
#
# **make test に入れてあるのは自己試験のほうだけ。** 本文の突き合わせは gh
# (= ネットワーク)が要るので、マージ後に人が 1 回走らせる形にしてある。
# 自己試験は**履歴そのもの**を使う(#113 の本文 × 回収前/回収後の木)ので、
# 「当時の事故を捕まえられたか」をそのまま確かめられる
check-pr-claims:
	@python3 tools/check_pr_claims.py $(PR) $(if $(AT),--at $(AT),)

# [規則 15] 上の検出器の自己試験(規則 8)。QEMU もネットワークも要らない
check-pr-claims-self-test:
	@python3 tools/check_pr_claims.py --self-test

# [同一性] 「生成物が 1 文字も変わらない」を測れる形にする 2 つの手順。
#
# **変えていないことは、git diff には出ない。** AOT 生成物は .gitignore 済みの
# ビルド生成物で git に 1 バイトも入っていないし、JIT の出力はそもそも
# 実行時にしか存在しない。どちらも「黙って変わっても誰も気づかない」形
# (documents/pitfalls.md 原則6)なので、基準を退避してから比べる口を置く。
#
# 下の 2 つのヘルパは、その口がビルドの印と生成器の入力を**Makefile から
# 直接**受け取るためにある。スクリプト側に書き写すと、Makefile を直したときに
# 黙って食い違う(BUILD_FLAG_SIGNATURE は Makefile:91 付近が唯一の真実源)
# QEMU のメモリ量を計測の記録へ埋めるための口(規則 9: 設定値は出力に埋める)
print-qemu-mem:
	@echo '$(QEMU_MEM)'

print-build-flag-signature:
	@echo '$(BUILD_FLAG_SIGNATURE)'

print-transpile-src:
	@echo '$(TRANSPILE_LISP_SRC)'

# [同一性/AOT] $(LISP_COMPILED) と $(LISP_COMPILED_FIXTURE) が 1 文字も
# 変わっていないことを、**生成しなおして byte 比較**して確かめる。
# ゲストは要らない(実測 1 回 0.86 秒、2 ファイルは 1 回の生成で両方出る)。
#
#   make aot-identity-save    変更前に基準を退避する
#   make aot-identity-check   生成しなおして基準と比べる(同一 0 / 相違 1 / 不成立 2)
#
# **check は生成物を消してから生成しなおし、byte 一致したら mtime を戻す。**
# 消さないとファイル依存で生成器が動かず、戻さないとカーネルと
# BOOT_FAT32_IMG がまるごと作り直される(詳しくは tools/aot_identity.sh の冒頭)
aot-identity-save:
	@tools/aot_identity.sh save

aot-identity-check:
	@tools/aot_identity.sh check

# [規則 8] **本物の生成器**で陽性対照を取る。自己試験(下)は偽の生成器で経路を
# 通すだけなので、「本物の生成物の 1 バイトの差を捕まえられる」ことは別に示す。
# 生成器を動かしたうえで出てきた生成物の先頭 1 バイトを書き換えて check を走らせ、
# 相違(1)で落ちること、そのまま生成しなおせば同一(0)に戻ることの両方を見る。
# docker が要る(生成を 3 回ほど回す。実測 1 回 0.86 秒)が、ゲストは要らない
aot-identity-positive-control:
	@tools/aot_identity.sh positive-control

# [規則 8] 上の検出器の自己試験。偽の生成器を使うので docker も QEMU も要らない。
# 陽性対照: 1 文字変える / 長さを変える / ビルドの印が違う基準と比べる /
#           基準が無い / positive-control 自体 / 入力が変わった・変わっていない
#           の切り分け。
# 陰性対照: 同じものを生成すれば同一になること、空白の有無だけでは「違う設定」と
#           判定しないこと、そして **mtime が戻っていること**
#           (戻っていなければカーネルがまるごと作り直される)。
#           生成器が実際に呼ばれたことを呼び出し回数で確かめてから mtime を見る
#           — **走っていないのに mtime が同じ、では何も確かめていない**
aot-identity-self-test:
	@tools/aot_identity.sh self-test

# [同一性/JIT] JIT が出力した機械語が、全関数で 1 バイトも変わっていないことを
# JIT_DUMP ビルドのシリアル出力([JITDUMP] 行)で確かめる。
# **QEMU を 1 回起動する**(JIT_DUMP=1 は別ビルドなのでカーネルも作り直される)。
#
#   make jit-identity-save    変更前に基準を取る
#   make jit-identity-check   同じ条件で流して基準と比べる(同一 0 / 相違 1 / 不成立 2)
#   make jit-identity-show    何が走るかだけを見る(QEMU を起動しない)
#
# MILESTONE / QEMU_MEM は基準に記録され、違っていれば比べずに止まる
# (ダンプ行は関数名を持たないので、突き合わせは出現順。条件が同じでなければ
#  順序そのものが保証できない)
jit-identity-save:
	@tools/jit_dump_identity.sh save

jit-identity-check:
	@tools/jit_dump_identity.sh check

# [同一性/JIT] 空運転。**1 回 10 分近い QEMU 起動を払う前に**、ビルドの印と
# 打つコマンドと記録する条件を見る。make -n ではここまで追えない
# (src/c/disasm_symtab.c が生成物で -n からは作られないため make が先に止まる。
#  これは既存の挙動で、このターゲットとは無関係)
jit-identity-show:
	@tools/jit_dump_identity.sh show

# [規則 8] 上の検出器の自己試験。合成したシリアルログを食わせるので
# **ビルドも QEMU も要らない**。陽性対照の 1 つは
# 「印に -DISIKIOS_JIT_DUMP が無ければ止まる」= **0 行同士を「一致」と
# 言わせない**ことで、これが無いと計器が死んでいるのに緑が出る
jit-identity-self-test:
	@tools/jit_dump_identity.sh self-test

# [案 d 第 2 段] **並べ替えだけ**であることの判定。
# 素のハッシュは変位の値が変わるぶん必ず落ちる(実測: 1340 関数すべてで hash 不一致、
# size/maskedbytes は 0 件)。だから**変位を伏せたハッシュ**で見る。
# 理由と実測は tools/check_jit_dump_reorder.py の冒頭。
# 基準は make jit-identity-save が残すシリアルログをそのまま使う。
jit-reorder-check:
	@test -f tmp/identity/jit/save.serial.txt || { \
	  echo "ERROR: 基準が無い。並べ替える**前**の木で make jit-identity-save"; exit 2; }
	@$(MAKE) test-qemu-milestone JIT_DUMP=1 MILESTONE=test/lisp/qemu_boot_test.lisp \
	  QEMU_EXTRA_FLAGS="-serial file:$(PWD)/tmp/identity/jit/reorder.serial.txt" >/dev/null
	@python3 tools/check_jit_dump_reorder.py \
	  tmp/identity/jit/save.serial.txt tmp/identity/jit/reorder.serial.txt

jit-reorder-self-test:
	@python3 tools/check_jit_dump_reorder.py --self-test

# [D6] 監査ビルド(ISIKIOS_DECLARE_AUDIT)で**インライン展開が抑止されていること**を見る。
# 既存の監査は型特化した C 関数の入口で値を見るので、展開して呼び出しが消えると
# **safety 0 で壊れるまさにその場合だけ監査が何も見なくなる**。
# 抑止を誰も見ていなければ D6 は守られているか分からないので、専用の口を置く。
# **別ビルドになる**(ビルドの印が変わるので作り直しが走る)。
# [規則 8] 再試行の仕組み自身の自己試験。**4 経路すべてを意図的に発火させる**
# (結果が無い / 結果があって失敗 / 1 回目で成功 / 2 回目で成功)。
# **「結果があって失敗」で再試行しないこと**が肝心で、ここが壊れると
# 本物の失敗を再試行で隠す仕組みになってしまう。QEMU は起動しない(秒で終わる)。
.PHONY: check-qemu-retry-self-test
check-qemu-retry-self-test:
	@tools/run_qemu_milestone.sh --self-test

.PHONY: test-qemu-declare-audit
test-qemu-declare-audit:
	$(MAKE) test-qemu-milestone EXTRA_CFLAGS=-DISIKIOS_DECLARE_AUDIT \
	  MILESTONE=test/lisp/qemu_boot_declare_audit.lisp

# [計器] 確保の理由別の数え上げ(M8-T1。documents/heap-allocation-reasons.md)。
# ALLOC_AUDIT のビルドで、理由ごとの確保量と回数を Lisp から読めるようにする。
#
# **既定ビルドには 1 命令も入らない**(runtime.h のマクロが ((void)0) に畳まれ、
# 組み込み関数も登録されない)。既定の組み込み数を変えないので
# test/c/runtime_test.c の SMALL_HEAP_SIZE(余裕 5KB 未満)の再調整が要らない。
#
# ここで見るのは 3 つ:
#   1. 理由の番号が実際にその理由を指していること(物を作って縛る)
#   2. 合計が %%HEAP-USED-BYTES と一致すること(二重計上していない)
#   3. **未分類の桶が 0 であること**(数え漏れが無い)
# 3 が検出器である。理由を置かずに確保する経路を足すと、ここが落ちる。
#
# EXTRA_CFLAGS 経由にしているのは declare-audit と同じ理由(既に
# BUILD_FLAG_SIGNATURE に入っているので、付け外しで古いバイナリを測る事故を防げる)
test-qemu-alloc-audit:
	$(MAKE) test-qemu-milestone EXTRA_CFLAGS=-DISIKIOS_ALLOC_AUDIT \
	  MILESTONE=test/lisp/qemu_boot_alloc_audit.lisp

# [計器] インタプリタ for の 1 反復あたりの確保を理由別に出す(M8-T2)。
# **絶対値は事前に導けない**(測る行為そのものが確保する)ので、
# n=100 と n=200 の差を 100 で割って 1 反復あたりを出す。
# 内訳の主張(対 64 + 脱出の印 32 = 96)はこの試験が固定する
test-qemu-alloc-breakdown:
	$(MAKE) test-qemu-milestone EXTRA_CFLAGS=-DISIKIOS_ALLOC_AUDIT \
	  MILESTONE=test/lisp/qemu_boot_alloc_breakdown.lisp

# [計器] アプリの中核(pager-run / inspect-run)が JIT に乗っているかと、
# 1 反復あたりの確保量(勾配法)。宣言は
# docs/investigation/perf-jit-coverage.predictions.md(**測る前にコミットした**)。
#
# ここで見るのは 3 つ:
#   1. %%za-compiled-p が T であること(= 逐次解釈へ落ちていない)
#   2. 1 行 / 1 手あたりの確保量と対の個数(n と 2n の差を n で割る)
#   3. 陽性対照(対 1000 個 = 16000 byte 前後)が出ること
#
# **test-qemu-all には入れない。** 閾値を置かない計測だからで、振る舞いのほうは
# qemu_boot_app_pager.lisp / qemu_boot_app_inspect.lisp が常設で見ている
.PHONY: test-qemu-app-jit-alloc
test-qemu-app-jit-alloc:
	$(MAKE) test-qemu-milestone EXTRA_CFLAGS=-DISIKIOS_ALLOC_AUDIT \
	  MILESTONE=test/lisp/qemu_boot_app_jit_alloc.lisp

# [案 d 第 3 段] フレーム内の番地参照が **3 入口だけ**を通っていることの検査。
# 寸法は jit_emit_rsp_disp32 で数えた最高水位で決まるので、**3 入口を迂回されると
# 水位に穴が開き、足りない寸法で確保して実行時に静かにスタックが壊れる**。
.PHONY: check-frame-access-entries check-frame-access-entries-self-test
check-frame-access-entries:
	@python3 tools/check_frame_access_entries.py

check-frame-access-entries-self-test:
	@python3 tools/check_frame_access_entries.py --self-test

# ネイティブgccでビルドし、そのままコンテナ内で実行するユニットテスト
# マクロの前方参照検査(tools/check_macro_forward_refs.py)。
# **マクロ定義より前で使われたマクロは展開されず、関数呼び出しになる。**
# その名前の関数は存在しないので EVAL-ERROR が**値として**返り、制御転送では
# ないので黙って流れて捨てられる。エラーにならないので気づけない。
# とくに defun は JIT が定義時にコンパイルするので call が焼き込まれる。
# 静的検査で一瞬で終わるので make test の先頭に置く
# (実際に踏んだ: documents/inline-arith.md §8-1)
.PHONY: check-macro-order
check-macro-order:
	@python3 tools/check_macro_forward_refs.py

# [規則 8] 上の検出器の自己試験。**試していない検出器は働かない。**
# 一時ファイル(tempfile)に「定義より前で使っている資料」を作って検出器にかけ、
# 陽性対照 = 前方参照が報告されること、陰性対照 = 正しい順なら 0 件であること
# を確かめる。QEMU もネットワークも要らないので make test に入れてある
check-macro-order-self-test:
	@python3 tools/check_macro_forward_refs.py --self-test

# [#187] 共有される大域状態の初期宣言が「既存値があれば書き戻す」安全な形で
# そろっていることを見る。defdynamicは**無条件に上書きする仕様**なので、
# 素の初期値を書くと起動前半に機械語化された層が書き込んだ登録を無言で消す
# (#47/#48の真因)。同梱で読み込みが**毎回**走るようになったので、
# 露出が「試験のときだけ」から「毎回」に変わった。詳しくは
# tools/check_defdynamic_safe.py の冒頭。--list で一覧が出る
check-defdynamic-safe:
	@python3 tools/check_defdynamic_safe.py

# [規則 8] 上の検出器の自己試験。陽性 6 件(素のnil・素の初期値・別名を読む等)が
# 落ち、陰性 3 件(2つの安全形と複数行の形)が通ることを確かめる
check-defdynamic-safe-self-test:
	@python3 tools/check_defdynamic_safe.py --self-test

# [#184 / R8] 同梱済みのソース(init.lisp / disassemble.lisp)を
# 試験や計測のドライバが**もう一度load していない**ことを見る。
# 二重読み込みは黙って通る(マクロ31個が再定義され、JITしたコードページは
# 解放されないのでImmobilized Spaceを恒久的に二重消費するだけで、
# 試験は合格のまま出てくる)。**だから人は気づけない**
check-no-double-init-load:
	@python3 tools/check_no_double_init_load.py

# [規則 8] 上の検出器の自己試験。boot-entryのloadと、生成器がechoするloadの
# 両方を検出できること、コメントの中のものは拾わないことを確かめる
check-no-double-init-load-self-test:
	@python3 tools/check_no_double_init_load.py --self-test

# ====== [規則 8] SMALL_HEAP_SIZE のつまみが本当に効くことの陽性対照 ======
# **「既定の 85KB で通った」だけでは、つまみが死んでいても同じ結果になる。**
# 窓の余裕は 5KB 未満で、下側へ外すと **os_panic がユニット試験では無限ループに
# なるためハングとして現れる**(test/c/runtime_test.c の掃引記録)。
# そこで **意図的に下側へ外した値でビルドして、打ち切られることを確かめる**。
#
# **timeout はコンテナの中で効かせる**(`timeout N docker run ...` は docker
# クライアントしか殺さず、ハングしたコンテナが生き残る。既知の罠)。
# 打ち切り = exit 124 を**期待する**ので、124 以外なら落とす。
#
# make test には入れない(わざと 1 分ハングさせる段なので)。M1-T6 の記録用。
SMALL_HEAP_KNOB_SIZE ?= 80000
SMALL_HEAP_KNOB_TIMEOUT ?= 60
check-small-heap-knob: | $(BUILD_TMPDIR)
	@echo '[陽性対照] SMALL_HEAP_SIZE=$(SMALL_HEAP_KNOB_SIZE) で runtime_test をビルドして走らせる。'
	@echo '           **ハング(timeout の exit 124)を期待する。** 通ってしまったら'
	@echo '           つまみが効いていないか、窓が動いている。'
	docker run --rm --user "$$(id -u):$$(id -g)" --entrypoint gcc -v "$(PWD)":/workspace isiki-builder \
		-std=c11 -Wall -Wextra \
		-DISIKIOS_UNIT_TEST -DSMALL_HEAP_SIZE=$(SMALL_HEAP_KNOB_SIZE) \
		-I$(SRCDIR) \
		-o $(BUILD_TMPDIR)/runtime_test_knob $(TEST_SRC_RUNTIME) -lm
	@rc=0; docker run --rm --user "$$(id -u):$$(id -g)" --entrypoint timeout \
		-v "$(PWD)":/workspace isiki-builder \
		$(SMALL_HEAP_KNOB_TIMEOUT) /workspace/$(BUILD_TMPDIR)/runtime_test_knob > $(BUILD_TMPDIR)/small_heap_knob.log 2>&1 || rc=$$?; \
	tail -3 $(BUILD_TMPDIR)/small_heap_knob.log; \
	if [ "$$rc" = 124 ]; then \
		echo '[陽性対照] 発火: $(SMALL_HEAP_KNOB_SIZE) byte では $(SMALL_HEAP_KNOB_TIMEOUT) 秒で打ち切られた(ハング)。'; \
		echo '           **つまみは生きており、窓の下端は既定の 85KB より上にある。**'; \
	else \
		echo "ERROR: exit=$$rc。打ち切り(124)を期待していた。" >&2; \
		echo '  つまみが効いていないか、窓が下へ広がっている。掃引し直すこと。' >&2; \
		exit 1; \
	fi

test: check-macro-order check-macro-order-self-test check-defdynamic-safe check-defdynamic-safe-self-test check-no-double-init-load check-no-double-init-load-self-test check-embedded-lisp-src check-embedded-lisp-src-self-test check-eval-error-budget check-eval-error-budget-self-test check-test-count-ratchet-self-test check-test-count-witness check-test-file-wiring check-test-file-wiring-self-test check-pass-line check-pass-line-self-test check-load-abort-line-self-test check-bench-jit-sync check-estimator check-jit-bail-lines check-pr-claims-self-test aot-identity-self-test jit-identity-self-test jit-reorder-self-test check-frame-access-entries check-frame-access-entries-self-test check-qemu-retry-self-test $(TEST_SRC_RUNTIME) $(TEST_SRC_LISP) $(TEST_SRC_PROCESS) $(TEST_SRC_READER) $(TEST_SRC_EVAL) $(TEST_SRC_PRINT) $(TEST_SRC_REPL) $(TEST_SRC_SUBPRIMITIVE) $(TEST_SRC_SCRIPT) $(TEST_SRC_STREAM) $(TEST_SRC_LOAD) $(TEST_SRC_STREAM_LISP) $(TEST_SRC_FORMAT) $(TEST_SRC_P9) $(TEST_SRC_VIRTIO9P) $(TEST_SRC_CLOCK) $(TEST_SRC_LISP_COMPILED) $(TEST_SRC_IDE) $(TEST_SRC_MOUNT) $(TEST_SRC_DISASM) $(TEST_SRC_FRAMEBUFFER) $(TEST_SRC_KEYMAP) $(HDR) | $(BUILD_TMPDIR)
	docker run --rm --user "$$(id -u):$$(id -g)" --entrypoint gcc -v "$(PWD)":/workspace isiki-builder \
		-std=c11 -Wall -Wextra \
		-DISIKIOS_UNIT_TEST $(ALIGN_AUDIT_FLAGS) $(SMALL_HEAP_FLAGS) $(HEAP_EXHAUSTION_FLAGS) \
		-I$(SRCDIR) \
		-o $(TEST_BIN_RUNTIME) $(TEST_SRC_RUNTIME) -lm
	docker run --rm --user "$$(id -u):$$(id -g)" --entrypoint gcc -v "$(PWD)":/workspace isiki-builder \
		-std=c11 -Wall -Wextra \
		-DISIKIOS_UNIT_TEST $(ALIGN_AUDIT_FLAGS) \
		-I$(SRCDIR) \
		-o $(TEST_BIN_LISP) $(TEST_SRC_LISP) -lm
	docker run --rm --user "$$(id -u):$$(id -g)" --entrypoint gcc -v "$(PWD)":/workspace isiki-builder \
		-std=c11 -Wall -Wextra \
		-DISIKIOS_UNIT_TEST $(ALIGN_AUDIT_FLAGS) \
		-I$(SRCDIR) \
		-o $(TEST_BIN_PROCESS) $(TEST_SRC_PROCESS) -lm
	docker run --rm --user "$$(id -u):$$(id -g)" --entrypoint gcc -v "$(PWD)":/workspace isiki-builder \
		-std=c11 -Wall -Wextra \
		-DISIKIOS_UNIT_TEST $(ALIGN_AUDIT_FLAGS) \
		-I$(SRCDIR) \
		-o $(TEST_BIN_READER) $(TEST_SRC_READER) -lm
	docker run --rm --user "$$(id -u):$$(id -g)" --entrypoint gcc -v "$(PWD)":/workspace isiki-builder \
		-std=c11 -Wall -Wextra \
		-DISIKIOS_UNIT_TEST $(ALIGN_AUDIT_FLAGS) \
		-I$(SRCDIR) \
		-o $(TEST_BIN_EVAL) $(TEST_SRC_EVAL) -lm
	docker run --rm --user "$$(id -u):$$(id -g)" --entrypoint gcc -v "$(PWD)":/workspace isiki-builder \
		-std=c11 -Wall -Wextra \
		-DISIKIOS_UNIT_TEST $(ALIGN_AUDIT_FLAGS) \
		-I$(SRCDIR) \
		-o $(TEST_BIN_PRINT) $(TEST_SRC_PRINT) -lm
	docker run --rm --user "$$(id -u):$$(id -g)" --entrypoint gcc -v "$(PWD)":/workspace isiki-builder \
		-std=c11 -Wall -Wextra \
		-DISIKIOS_UNIT_TEST $(ALIGN_AUDIT_FLAGS) \
		-I$(SRCDIR) \
		-o $(TEST_BIN_REPL) $(TEST_SRC_REPL) -lm
	docker run --rm --user "$$(id -u):$$(id -g)" --entrypoint gcc -v "$(PWD)":/workspace isiki-builder \
		-std=c11 -Wall -Wextra \
		-DISIKIOS_UNIT_TEST $(ALIGN_AUDIT_FLAGS) \
		-I$(SRCDIR) \
		-o $(TEST_BIN_SUBPRIMITIVE) $(TEST_SRC_SUBPRIMITIVE) -lm
	docker run --rm --user "$$(id -u):$$(id -g)" --entrypoint gcc -v "$(PWD)":/workspace isiki-builder \
		-std=c11 -Wall -Wextra \
		-DISIKIOS_UNIT_TEST $(ALIGN_AUDIT_FLAGS) \
		-I$(SRCDIR) \
		-o $(TEST_BIN_SCRIPT) $(TEST_SRC_SCRIPT) -lm
	docker run --rm --user "$$(id -u):$$(id -g)" --entrypoint gcc -v "$(PWD)":/workspace isiki-builder \
		-std=c11 -Wall -Wextra \
		-DISIKIOS_UNIT_TEST $(ALIGN_AUDIT_FLAGS) \
		-I$(SRCDIR) \
		-o $(TEST_BIN_STREAM) $(TEST_SRC_STREAM)
	docker run --rm --user "$$(id -u):$$(id -g)" --entrypoint gcc -v "$(PWD)":/workspace isiki-builder \
		-std=c11 -Wall -Wextra \
		-DISIKIOS_UNIT_TEST $(ALIGN_AUDIT_FLAGS) \
		-I$(SRCDIR) \
		-o $(TEST_BIN_LOAD) $(TEST_SRC_LOAD) -lm
	docker run --rm --user "$$(id -u):$$(id -g)" --entrypoint gcc -v "$(PWD)":/workspace isiki-builder \
		-std=c11 -Wall -Wextra \
		-DISIKIOS_UNIT_TEST $(ALIGN_AUDIT_FLAGS) \
		-I$(SRCDIR) \
		-o $(TEST_BIN_STREAM_LISP) $(TEST_SRC_STREAM_LISP) -lm
	docker run --rm --user "$$(id -u):$$(id -g)" --entrypoint gcc -v "$(PWD)":/workspace isiki-builder \
		-std=c11 -Wall -Wextra \
		-DISIKIOS_UNIT_TEST $(ALIGN_AUDIT_FLAGS) \
		-I$(SRCDIR) \
		-o $(TEST_BIN_FORMAT) $(TEST_SRC_FORMAT) -lm
	docker run --rm --user "$$(id -u):$$(id -g)" --entrypoint gcc -v "$(PWD)":/workspace isiki-builder \
		-std=c11 -Wall -Wextra \
		-DISIKIOS_UNIT_TEST $(ALIGN_AUDIT_FLAGS) \
		-I$(SRCDIR) \
		-o $(TEST_BIN_CLOCK) $(TEST_SRC_CLOCK) -lm
	docker run --rm --user "$$(id -u):$$(id -g)" --entrypoint gcc -v "$(PWD)":/workspace isiki-builder \
		-std=c11 -Wall -Wextra \
		-DISIKIOS_UNIT_TEST $(ALIGN_AUDIT_FLAGS) \
		-I$(SRCDIR) \
		-o $(TEST_BIN_P9) $(TEST_SRC_P9)
	docker run --rm --user "$$(id -u):$$(id -g)" --entrypoint gcc -v "$(PWD)":/workspace isiki-builder \
		-std=c11 -Wall -Wextra \
		-DISIKIOS_UNIT_TEST $(ALIGN_AUDIT_FLAGS) \
		-I$(SRCDIR) \
		-o $(TEST_BIN_VIRTIO9P) $(TEST_SRC_VIRTIO9P)
	docker run --rm --user "$$(id -u):$$(id -g)" --entrypoint gcc -v "$(PWD)":/workspace isiki-builder \
		-std=c11 -Wall -Wextra \
		-DISIKIOS_UNIT_TEST $(ALIGN_AUDIT_FLAGS) \
		-I$(SRCDIR) \
		-o $(TEST_BIN_LISP_COMPILED) $(TEST_SRC_LISP_COMPILED) -lm
	docker run --rm --user "$$(id -u):$$(id -g)" --entrypoint gcc -v "$(PWD)":/workspace isiki-builder \
		-std=c11 -Wall -Wextra \
		-DISIKIOS_UNIT_TEST $(ALIGN_AUDIT_FLAGS) \
		-I$(SRCDIR) \
		-o $(TEST_BIN_IDE) $(TEST_SRC_IDE) -lm
	docker run --rm --user "$$(id -u):$$(id -g)" --entrypoint gcc -v "$(PWD)":/workspace isiki-builder \
		-std=c11 -Wall -Wextra \
		-DISIKIOS_UNIT_TEST $(ALIGN_AUDIT_FLAGS) \
		-I$(SRCDIR) \
		-o $(TEST_BIN_MOUNT) $(TEST_SRC_MOUNT) -lm
	docker run --rm --user "$$(id -u):$$(id -g)" --entrypoint gcc -v "$(PWD)":/workspace isiki-builder \
		-std=c11 -Wall -Wextra \
		-DISIKIOS_UNIT_TEST \
		-I$(SRCDIR) \
		-o $(TEST_BIN_DISASM) $(TEST_SRC_DISASM)
	docker run --rm --user "$$(id -u):$$(id -g)" --entrypoint gcc -v "$(PWD)":/workspace isiki-builder \
		-std=c11 -Wall -Wextra \
		-DISIKIOS_UNIT_TEST \
		-I$(SRCDIR) \
		-o $(TEST_BIN_FRAMEBUFFER) $(TEST_SRC_FRAMEBUFFER)
	docker run --rm --user "$$(id -u):$$(id -g)" --entrypoint gcc -v "$(PWD)":/workspace isiki-builder \
		-std=c11 -Wall -Wextra \
		-DISIKIOS_UNIT_TEST \
		-I$(SRCDIR) \
		-o $(TEST_BIN_KEYMAP) $(TEST_SRC_KEYMAP)
	docker run --rm --user "$$(id -u):$$(id -g)" --entrypoint /workspace/$(TEST_BIN_RUNTIME) -v "$(PWD)":/workspace isiki-builder
	docker run --rm --user "$$(id -u):$$(id -g)" --entrypoint /workspace/$(TEST_BIN_LISP) -v "$(PWD)":/workspace isiki-builder
	docker run --rm --user "$$(id -u):$$(id -g)" --entrypoint /workspace/$(TEST_BIN_PROCESS) -v "$(PWD)":/workspace isiki-builder
	docker run --rm --user "$$(id -u):$$(id -g)" --entrypoint /workspace/$(TEST_BIN_READER) -v "$(PWD)":/workspace isiki-builder
	docker run --rm --user "$$(id -u):$$(id -g)" --entrypoint /workspace/$(TEST_BIN_EVAL) -v "$(PWD)":/workspace isiki-builder
	docker run --rm --user "$$(id -u):$$(id -g)" --entrypoint /workspace/$(TEST_BIN_PRINT) -v "$(PWD)":/workspace isiki-builder
	docker run --rm --user "$$(id -u):$$(id -g)" --entrypoint /workspace/$(TEST_BIN_REPL) -v "$(PWD)":/workspace isiki-builder
	docker run --rm --user "$$(id -u):$$(id -g)" --entrypoint /workspace/$(TEST_BIN_SUBPRIMITIVE) -v "$(PWD)":/workspace isiki-builder
	docker run --rm --user "$$(id -u):$$(id -g)" --entrypoint /workspace/$(TEST_BIN_SCRIPT) -v "$(PWD)":/workspace isiki-builder
	docker run --rm --user "$$(id -u):$$(id -g)" --entrypoint /workspace/$(TEST_BIN_STREAM) -v "$(PWD)":/workspace isiki-builder
	docker run --rm --user "$$(id -u):$$(id -g)" --entrypoint /workspace/$(TEST_BIN_LOAD) -v "$(PWD)":/workspace isiki-builder
	docker run --rm --user "$$(id -u):$$(id -g)" --entrypoint /workspace/$(TEST_BIN_STREAM_LISP) -v "$(PWD)":/workspace isiki-builder
	docker run --rm --user "$$(id -u):$$(id -g)" --entrypoint /workspace/$(TEST_BIN_FORMAT) -v "$(PWD)":/workspace isiki-builder
	docker run --rm --user "$$(id -u):$$(id -g)" --entrypoint /workspace/$(TEST_BIN_CLOCK) -v "$(PWD)":/workspace isiki-builder
	docker run --rm --user "$$(id -u):$$(id -g)" --entrypoint /workspace/$(TEST_BIN_P9) -v "$(PWD)":/workspace isiki-builder
	docker run --rm --user "$$(id -u):$$(id -g)" --entrypoint /workspace/$(TEST_BIN_VIRTIO9P) -v "$(PWD)":/workspace isiki-builder
	docker run --rm --user "$$(id -u):$$(id -g)" --entrypoint /workspace/$(TEST_BIN_LISP_COMPILED) -v "$(PWD)":/workspace isiki-builder
	docker run --rm --user "$$(id -u):$$(id -g)" --entrypoint /workspace/$(TEST_BIN_IDE) -v "$(PWD)":/workspace isiki-builder
	docker run --rm --user "$$(id -u):$$(id -g)" --entrypoint /workspace/$(TEST_BIN_MOUNT) -v "$(PWD)":/workspace isiki-builder
	docker run --rm --user "$$(id -u):$$(id -g)" --entrypoint /workspace/$(TEST_BIN_DISASM) -v "$(PWD)":/workspace isiki-builder
	docker run --rm --user "$$(id -u):$$(id -g)" --entrypoint /workspace/$(TEST_BIN_FRAMEBUFFER) -v "$(PWD)":/workspace isiki-builder
	docker run --rm --user "$$(id -u):$$(id -g)" --entrypoint /workspace/$(TEST_BIN_KEYMAP) -v "$(PWD)":/workspace isiki-builder

clean:
	rm -rf esp_dir $(BUILD_TMPDIR) $(IMAGES_DIR)
	rm -f .qemu-test-trigger test-results.txt qemu.log $(LISP_COMPILED) $(LISP_COMPILED_FIXTURE) $(INIT_LISP_SRC)

# IDE/ATA PIO動作確認用の使い捨てディスクイメージ。qemu-imgはCI環境で未保証の
# パッケージのため使わず、dd/printfのみで作成する。先頭にIDE_TEST_MAGICを書き込み、
# read-sectorでのセクタ0読み込み確認に使う。Secondaryチャネル(bus=1,unit=0)の
# masterとして明示的にアタッチする(Primaryチャネルは起動用のBOOT_FAT32_IMG
# (images/boot_fat32.img)が占有する)
IDE_DISK_IMG = $(BUILD_TMPDIR)/ide_disk.img
IDE_TEST_MAGIC = ISIKIOS-IDE-TEST-SECTOR0-MAGIC!

$(IDE_DISK_IMG): | $(BUILD_TMPDIR)
	dd if=/dev/zero of=$@ bs=1M count=16 2>/dev/null
	printf '%s' '$(IDE_TEST_MAGIC)' | dd of=$@ conv=notrunc bs=1 seek=0 2>/dev/null

# FAT16読み書き実装(documents/fs.md FAT16-M0(2)/FAT16-M2/FAT16-M3/FAT16-M4)用の
# 使い捨てテストイメージ。mkfs.vfat -F 16でFAT16フォーマットした後、loopマウント
# して既知内容のテストファイル(空のHELLO.TXT、"Hello from FAT16!"を書いたTEST.LSP、
# "0123456789"を250回(2500byte、クラスタサイズ2048byteを超えるので2クラスタに
# 分割される)繰り返したBIG.TXT、"A"を2048回(ちょうど1クラスタ)繰り返した
# WRITE1.TXT(FAT16-M6書き込みテスト専用、他のテストは読み込み専用のまま変更しない
# ため書き込み対象はこのファイルのみに限定する)を配置する。DELETED.TXTは
# 最後に作成してからrmする
# ことでルートディレクトリエントリの先頭バイトが0xE5(削除済みマーカー)になった
# 状態を作る(FAT16-M2の削除済みエントリスキップ確認用)。DELETED.TXTを最後に
# 作る/消すのは、それより前に作るとカーネルのvfatドライバが後続ファイル作成時に
# 空いた0xE5スロットを再利用してしまい(実機確認済み)、削除済みマーカーが
# 消えてしまうため。loopマウントはCAP_SYS_ADMIN相当の権限を要するため、この
# ルールのみ--privilegedでdocker run する(他のビルド用ルールは
# --user "$(id -u):$(id -g)"で非rootのまま)。
#
# umount後、ホスト側でFATテーブル(1本目、reserved-sectors=4なのでLBA4=バイト
# オフセット2048から開始)にクラスタ40→41→44→終端という非連続なチェインを直接
# dd/printfで書き込む(FAT16-M3のfat16-cluster-chain確認用)。クラスタ40/41/44は
# mkfs.vfat後は未使用(0x0000)で、TEST.LSP/BIG.TXT/WRITE1.TXT/SUBDIR以下が使う
# クラスタ(概ね3〜9番台、xxd -g1で目視確認済み)とは十分な余裕を持って重複しない
# ため、実ファイル/ディレクトリの内容を破壊せずに合成チェインを作れる
# (FAT16-M7aでSUBDIR以下を追加した際、元は10/11/14を使っていたが実クラスタ使用と
# 衝突したため、余裕を持って40/41/44へ変更した)。オフセットは
# reserved-sectors*bytes-per-sector(2048) + cluster-no*2で計算した固定値
# (2128/2130/2136)、値はLE u16(41=0x2900/44=0x2C00/終端=0xFFFF)。printfの
# エスケープは\xHH(16進)ではなく\0NNN(8進、POSIX printfが規定する形式)を使う。
# \xHHはbash等の拡張でしかなく、GitHub Actions runner(Ubuntu)のmakeレシピが使う
# /bin/sh=dashのprintf組み込みでは解釈されず、リテラル文字列"\x0b\x00"がそのまま
# 出力されてしまう(ddのcount=2はその先頭2byte、つまり'\','x'=0x5C,0x78を書き込む
# ことになり、意図した値と全く異なるゴミがFATに書かれる)。macOSの/bin/sh(bash)では
# \xHHが解釈されるため、ここはローカルとCIで結果が分かれる典型的なシェル差異だった。
FAT16_DISK_IMG = $(BUILD_TMPDIR)/fat16_test.img
FAT16_TEST_STRING = Hello from FAT16!

$(FAT16_DISK_IMG): | $(BUILD_TMPDIR)
	dd if=/dev/zero of=$@ bs=1M count=16 2>/dev/null
	docker run --rm --privileged --entrypoint bash -v "$(PWD)":/workspace -w /workspace isiki-builder \
		-c 'set -e; \
			mkfs.vfat -F 16 $@; \
			mkdir -p /mnt/fat16_test; \
			mount -o loop $@ /mnt/fat16_test; \
			touch /mnt/fat16_test/HELLO.TXT; \
			printf "%s\n" "$(FAT16_TEST_STRING)" > /mnt/fat16_test/TEST.LSP; \
			printf "0123456789%.0s" {1..250} > /mnt/fat16_test/BIG.TXT; \
			printf "A%.0s" {1..2048} > /mnt/fat16_test/WRITE1.TXT; \
			mkdir /mnt/fat16_test/SUBDIR; \
			printf "nested file content" > /mnt/fat16_test/SUBDIR/NESTED.TXT; \
			mkdir /mnt/fat16_test/SUBDIR/DEEPER; \
			touch /mnt/fat16_test/SUBDIR/DEEPER/DEEP.TXT; \
			printf "will be deleted" > /mnt/fat16_test/DELETED.TXT; \
			rm /mnt/fat16_test/DELETED.TXT; \
			umount /mnt/fat16_test'
	printf '\051\000' | dd of=$@ bs=1 seek=2128 count=2 conv=notrunc 2>/dev/null
	printf '\054\000' | dd of=$@ bs=1 seek=2130 count=2 conv=notrunc 2>/dev/null
	printf '\377\377' | dd of=$@ bs=1 seek=2136 count=2 conv=notrunc 2>/dev/null

# FAT32読み書き実装用の使い捨てテストイメージ。FAT16_DISK_IMGと同じ構成・同じ理由
# (loopマウントでの内容配置、DELETED.TXTを最後に作成/削除して0xE5マーカーを作る、
# --privilegedでのみdocker runする)だが、以下の点がFAT16と異なる:
#   - イメージサイズは40MB(16MBだとmkfs.vfat -F 32が「クラスタ数が
#     推奨最小値未満」というwarningを出すため、実測で確認した安全マージン)。
#   - このフォーマットではsectors-per-cluster=1(512byte/cluster、FAT16は4=2048byte)
#     になるため、512byteを超えるファイルは自動的に複数クラスタへ分割される。
#     BIG.TXTは1000byte("0123456789"を100回)で3クラスタに、WRITE1.TXTは
#     512byte("A"を512回)でちょうど1クラスタになるようサイズを合わせている。
#   - FATエントリが4byte/entry(FAT16は2byte)のため、後述の合成チェイン用オフセット
#     計算がcluster-no*4になる。
#
# umount後、ホスト側でFATテーブル(1本目、reserved-sectors=32なのでバイトオフセット
# 32*512=16384から開始)にクラスタ40→41→44→終端という非連続なチェインを直接
# dd/printfで書き込む(fat32-cluster-chain確認用)。クラスタ40/41/44はmkfs.vfat後は
# 未使用で、TEST.LSP/BIG.TXT/WRITE1.TXT/SUBDIR以下が使う実クラスタとは十分な余裕を
# 持って重複しない(xxd -g1で目視確認済み)。オフセットは16384 + cluster-no*4で計算
# した固定値(16544/16548/16560)、値はLE u32(41=0x00000029/44=0x0000002C/
# 終端=0x0FFFFFFF)。FAT16と同じ理由でエスケープは\xHHではなく\0NNN(8進)を使う。
FAT32_DISK_IMG = $(BUILD_TMPDIR)/fat32_test.img
FAT32_TEST_STRING = Hello from FAT32!

$(FAT32_DISK_IMG): | $(BUILD_TMPDIR)
	dd if=/dev/zero of=$@ bs=1M count=40 2>/dev/null
	docker run --rm --privileged --entrypoint bash -v "$(PWD)":/workspace -w /workspace isiki-builder \
		-c 'set -e; \
			mkfs.vfat -F 32 $@; \
			mkdir -p /mnt/fat32_test; \
			mount -o loop $@ /mnt/fat32_test; \
			touch /mnt/fat32_test/HELLO.TXT; \
			printf "%s\n" "$(FAT32_TEST_STRING)" > /mnt/fat32_test/TEST.LSP; \
			printf "0123456789%.0s" {1..100} > /mnt/fat32_test/BIG.TXT; \
			printf "A%.0s" {1..512} > /mnt/fat32_test/WRITE1.TXT; \
			printf "long name content" > /mnt/fat32_test/Long_File_Name.txt; \
			printf "x" > /mnt/fat32_test/This_Is_A_Very_Long_File_Name.txt; \
			mkdir /mnt/fat32_test/SUBDIR; \
			printf "nested file content" > /mnt/fat32_test/SUBDIR/NESTED.TXT; \
			mkdir /mnt/fat32_test/SUBDIR/DEEPER; \
			touch /mnt/fat32_test/SUBDIR/DEEPER/DEEP.TXT; \
			printf "will be deleted" > /mnt/fat32_test/DELETED.TXT; \
			rm /mnt/fat32_test/DELETED.TXT; \
			umount /mnt/fat32_test'
	printf '\051\000\000\000' | dd of=$@ bs=1 seek=16544 count=4 conv=notrunc 2>/dev/null
	printf '\054\000\000\000' | dd of=$@ bs=1 seek=16548 count=4 conv=notrunc 2>/dev/null
	printf '\377\377\377\017' | dd of=$@ bs=1 seek=16560 count=4 conv=notrunc 2>/dev/null

# src/lisp/partition.lisp(PART-M2)確認用、GPTで2パーティション(FAT16+FAT32)に
# 分割したディスクイメージ。パーティション1(FAT16、16MiB、開始セクタ2048=1MiB境界、
# FAT16_DISK_IMGと同じサイズ。8MiBではmkfs.vfat -F 16が総セクタ数の境界条件によって
# 「too small or too large filesystem」を不安定に報告することを実機確認したため避けた)・
# パーティション2(FAT32、40MiB、開始セクタ34816=17MiB境界、mkfs.vfat -F 32が
# 「クラスタ数が推奨最小値未満」を警告しない安全マージン、FAT32_DISK_IMGと同じ理由)。
# 各パーティションにTEST.LSPを1つだけ置き、%device-fat16-uuid/%device-fat32-uuidが
# パーティションハンドル経由でも機能することの確認に使う(ファイル読み込み自体の
# 確認はPART-M4でimages/boot_fat32.imgのESPを使う)。type GUIDはpartition.lispの
# GPT登録ロジックが特定のtypeでフィルタしない(全ゼロ=未使用スロットのみ判定)ため
# 汎用のLinux filesystem(8300)のままで良い。BOOT_FAT32_IMGと同様、sgdisk/losetupに
# CAP_SYS_ADMIN相当の権限を要するため--privilegedでdocker runする。
GPT_MULTI_DISK_IMG = $(BUILD_TMPDIR)/gpt_multi_test.img
GPT_MULTI_IMG_SIZE_MB = 64
GPT_MULTI_PART1_START_SECTOR = 2048
GPT_MULTI_PART2_START_SECTOR = 34816

$(GPT_MULTI_DISK_IMG): | $(BUILD_TMPDIR)
	dd if=/dev/zero of=$@ bs=1M count=$(GPT_MULTI_IMG_SIZE_MB) 2>/dev/null
	docker run --rm --privileged --entrypoint bash -v "$(PWD)":/workspace -w /workspace isiki-builder \
		-c 'set -e; \
			sgdisk -o $@; \
			sgdisk -n 1:$(GPT_MULTI_PART1_START_SECTOR):+16M -t 1:8300 -c 1:"ISIKI-P1" $@; \
			sgdisk -n 2:$(GPT_MULTI_PART2_START_SECTOR):+40M -t 2:8300 -c 2:"ISIKI-P2" $@; \
			LOOPDEV1=$$(losetup -o $$(($(GPT_MULTI_PART1_START_SECTOR)*512)) --sizelimit $$((16*1024*1024)) -f --show $@); \
			mkfs.vfat -F 16 $$LOOPDEV1; \
			mkdir -p /mnt/gpt_multi_p1; \
			mount $$LOOPDEV1 /mnt/gpt_multi_p1; \
			printf "%s\n" "Hello from GPT partition 1 (FAT16)!" > /mnt/gpt_multi_p1/TEST.LSP; \
			umount /mnt/gpt_multi_p1; \
			losetup -d $$LOOPDEV1; \
			LOOPDEV2=$$(losetup -o $$(($(GPT_MULTI_PART2_START_SECTOR)*512)) --sizelimit $$((40*1024*1024)) -f --show $@); \
			mkfs.vfat -F 32 $$LOOPDEV2; \
			mkdir -p /mnt/gpt_multi_p2; \
			mount $$LOOPDEV2 /mnt/gpt_multi_p2; \
			printf "%s\n" "Hello from GPT partition 2 (FAT32)!" > /mnt/gpt_multi_p2/TEST.LSP; \
			umount /mnt/gpt_multi_p2; \
			losetup -d $$LOOPDEV2'

# src/lisp/partition.lisp(PART-M3)確認用、レガシーMBR(DOSパーティションテーブル)で
# 2パーティション(FAT16+FAT32)に分割したディスクイメージ。サイズ・開始セクタ・
# ファイルシステムはGPT_MULTI_DISK_IMGと完全に同じレイアウトにして、GPT版・MBR版で
# パーティション検出以外の差異が出ないようにする。sgdisk(GPTのみ対応)ではなく
# sfdisk(util-linuxのfdiskパッケージ、Dockerfileへ追加)のスクリプト入力形式で
# MBRパーティションテーブルを作る。typeはFAT16(6)/W95 FAT32 LBA(c)を指定するが、
# partition.lispのMBR登録ロジックはtypeを0x00(未使用)/0xEE(GPTプロテクティブ)/
# 0x05・0x0F(拡張、スコープ外)以外は無条件に登録するため、typeの値自体は
# 検出結果に影響しない。losetup/mountはCAP_SYS_ADMIN相当の権限を要するため
# --privilegedでdocker runする。
MBR_MULTI_DISK_IMG = $(BUILD_TMPDIR)/mbr_multi_test.img
MBR_MULTI_IMG_SIZE_MB = 64
MBR_MULTI_PART1_START_SECTOR = 2048
MBR_MULTI_PART2_START_SECTOR = 34816

$(MBR_MULTI_DISK_IMG): | $(BUILD_TMPDIR)
	dd if=/dev/zero of=$@ bs=1M count=$(MBR_MULTI_IMG_SIZE_MB) 2>/dev/null
	docker run --rm --privileged --entrypoint bash -v "$(PWD)":/workspace -w /workspace isiki-builder \
		-c 'set -e; \
			printf "label: dos\nunit: sectors\nstart=$(MBR_MULTI_PART1_START_SECTOR), size=32768, type=6\nstart=$(MBR_MULTI_PART2_START_SECTOR), size=81920, type=c\n" | sfdisk $@; \
			LOOPDEV1=$$(losetup -o $$(($(MBR_MULTI_PART1_START_SECTOR)*512)) --sizelimit $$((16*1024*1024)) -f --show $@); \
			mkfs.vfat -F 16 $$LOOPDEV1; \
			mkdir -p /mnt/mbr_multi_p1; \
			mount $$LOOPDEV1 /mnt/mbr_multi_p1; \
			printf "%s\n" "Hello from MBR partition 1 (FAT16)!" > /mnt/mbr_multi_p1/TEST.LSP; \
			umount /mnt/mbr_multi_p1; \
			losetup -d $$LOOPDEV1; \
			LOOPDEV2=$$(losetup -o $$(($(MBR_MULTI_PART2_START_SECTOR)*512)) --sizelimit $$((40*1024*1024)) -f --show $@); \
			mkfs.vfat -F 32 $$LOOPDEV2; \
			mkdir -p /mnt/mbr_multi_p2; \
			mount $$LOOPDEV2 /mnt/mbr_multi_p2; \
			printf "%s\n" "Hello from MBR partition 2 (FAT32)!" > /mnt/mbr_multi_p2/TEST.LSP; \
			umount /mnt/mbr_multi_p2; \
			losetup -d $$LOOPDEV2'

# Primary IDE HDD(if=ide,bus=0,unit=0)から起動するための、実際にGPT+EFI System
# Partition(ESP)+FAT32でフォーマットした起動イメージ(documents/fat32.md
# FAT32-M9)。従来のQEMU vvfatドライバ(-drive format=raw,file=fat:rw:./esp_dir)は
# :floppy:を指定しない場合に内部で偽のMBRパーティションテーブルを合成しており、
# それによって初めてOVMFがfixed disk(removable=off)上のFATを認識してブート
# できていた。パーティションテーブルの無い生FAT32(FAT32_DISK_IMGと同じ構成)を
# そのままPrimary IDE HDDへアタッチしても、UEFI仕様上fixed diskはパーティション
# テーブルを要求するためOVMFがブートできない。そのため実機のUEFI起動メディアと
# 同じレイアウト(GPT + ESP用パーティション(タイプGUID C12A7328-...、sgdiskの
# type code EF00) + FAT32)を作る。
#
# パーティションは1MiB境界(セクタ2048、バイトオフセット1048576)から開始し、
# サイズは60MiB(バイト62914560)に固定する。イメージ全体は64MiBとし、末尾に
# 約3MiBの余裕(バックアップGPT用、規格上必要なのは末尾34セクタ=17KB程度)を
# 持たせている。パーティション部分だけをmkfs.vfat/mountの対象にするため、
# losetup -o <開始バイトオフセット> --sizelimit <サイズbyte>でパーティション専用の
# loopデバイスを作る(GPTパーティションテーブル自体はmkfs.vfatの対象に含めない)。
# ビルド済みのesp_dir/EFI/BOOT/BOOTX64.EFIをコピーするだけの内容。$(TARGET)
# ($(SRC)/$(HDR)に依存するファイルターゲット)と$(SRC)/$(HDR)自体を直接の依存に
# することで、ソース/ヘッダが実際に変更された時だけ再生成される(FAT16_DISK_IMG/
# FAT32_DISK_IMGはビルド結果と無関係な固定テストフィクスチャのためSRC/HDRに
# 依存しない、という違いがある)。tmp/はfat16_test.img/fat32_test.imgのような
# 使い捨てテストフィクスチャ用ディレクトリなので、ビルド成果物であるこのイメージは
# 区別してimages/(IMAGES_DIR)に置く。loopマウント/losetupはCAP_SYS_ADMIN相当の
# 権限を要するため、FAT16_DISK_IMG/FAT32_DISK_IMGと同様--privilegedでdocker runする。
BOOT_FAT32_IMG = $(IMAGES_DIR)/boot_fat32.img

# [測定の落とし穴] buildにブートイメージまで含める。
# QEMUが実際に起動するのは $(BOOT_FAT32_IMG) の中にコピーされたEFIであって
# $(TARGET) ではない。`make build` の後に手でqemuを起動すると**古いカーネルを
# 測ってしまう**。しかもEFIとイメージのmtimeが同じ秒に収まるとmakeは「最新」と
# 判断するので、`make images/boot_fat32.img` を明示しても取りこぼす。
# 実測で、cc_carインライン化の可否を2回とも誤判定しかけた
# (documents/performance-measurement.md「測定の落とし穴」参照)。
#
# この行は $(BOOT_FAT32_IMG) の定義より**後**に書く必要がある。
# 前置き部の `build: $(TARGET)` に足すと、prerequisiteはルール読み込み時に
# 展開されるため空になり、黙って効かない(実際に一度踏んだ)。
build: $(BOOT_FAT32_IMG)
BOOT_FAT32_IMG_SIZE_MB = 64
BOOT_FAT32_PART_SIZE_MB = 60
BOOT_FAT32_PART_START_BYTES = 1048576
BOOT_FAT32_PART_SIZE_BYTES = 62914560

$(IMAGES_DIR):
	mkdir -p $(IMAGES_DIR)

$(BOOT_FAT32_IMG): $(TARGET) $(SRC) $(HDR) | $(IMAGES_DIR)
	dd if=/dev/zero of=$@ bs=1M count=$(BOOT_FAT32_IMG_SIZE_MB) 2>/dev/null
	docker run --rm --privileged --entrypoint bash -v "$(PWD)":/workspace -w /workspace isiki-builder \
		-c 'set -e; \
			sgdisk -o $@; \
			sgdisk -n 1:2048:+$(BOOT_FAT32_PART_SIZE_MB)M -t 1:EF00 -c 1:"EFI System" $@; \
			LOOPDEV=$$(losetup -o $(BOOT_FAT32_PART_START_BYTES) --sizelimit $(BOOT_FAT32_PART_SIZE_BYTES) -f --show $@); \
			mkfs.vfat -F 32 $$LOOPDEV; \
			mkdir -p /mnt/boot_fat32; \
			mount $$LOOPDEV /mnt/boot_fat32; \
			mkdir -p /mnt/boot_fat32/EFI/BOOT; \
			cp esp_dir/EFI/BOOT/BOOTX64.EFI /mnt/boot_fat32/EFI/BOOT/BOOTX64.EFI; \
			umount /mnt/boot_fat32; \
			losetup -d $$LOOPDEV'

# ====================== [M2-T3 / #195] アプリ専用のディスク ======================
# **アプリ(apps/*.lisp)を入れるだけの FAT32 ディスク。** 置き場所の決定(D2b):
#   - データ用ディスク(QEMU_DISK_IMG)は**9P を外した起動に付いていない**ので、
#     アプリが要る場所で使えない
#   - 起動用の ESP($(BOOT_FAT32_IMG))は $(TARGET)/$(SRC)/$(HDR) 依存なので
#     **ソースを触るたび作り直される** -> アプリだけ入れ替えられない。
#     これは M2 が解消しようとしている結合そのものである
#   - したがって**専用に 1 枚足す。** 依存は apps/*.lisp だけで、
#     **カーネルの再ビルドから独立している**
#
# **FAT32 を選ぶのは `.lisp` を使うため。** 拡張子が 4 文字なので旧方式(FAT16)の
# 8.3 名に収まらない(既存の FAT16 フィクスチャが TEST.LSP なのはこの制約)。
# サイズ 40MB は FAT32_DISK_IMG と同じ理由(16MB だと mkfs.vfat -F 32 が
# 「クラスタ数が推奨最小値未満」を警告する実測値)。
#
# **接続は Primary の slave(bus=0,unit=1)に固定する。** ここに置く理由:
#   - **どの構成でも装置の名前が "ide-primary-slave" で変わらない。**
#     探査順は secondary-master -> secondary-slave -> primary-master -> primary-slave で、
#     検出できたものだけを詰めて blk0,blk1,... と振る(block_device.c)ので、
#     **blk 番号は構成で動く。名前引き(%device-named、src/lisp/device.lisp)で吸収する**
#   - 同じチャネルに master(起動ディスク)が必ず居る
#
# 中身はホスト側で cp して焼き込む(既存の作法。PERF_READ_* と同じ理由で、
# **ゲスト内で書いてから読む形にすると書き込みの遅さを踏む**)。
# loop マウントは権限が要るのでこのルールも --privileged で docker run する。
#
# [#217] **ディレクトリ 1 つ($(APP_DISK_SUBDIR))を焼き込む。**
# ファイラの完了条件に「ディレクトリに入る / 親へ戻る」があり、
# **入れる先が 1 つも無いとそれを機械で確かめられない**(apps/*.lisp は平らに
# 並ぶだけなのでディレクトリが存在しない)。
#
# ほかに 3 つの道があったが、どれも採らなかった:
#   - **ゲスト内で mkdir する** … 円盤へ書くことになる。この 1 枚は
#     **すべての QEMU 起動に付く共有のフィクスチャ**なので、書くと次の周の
#     一覧が変わる(= 試験が前回の実行に依存する)。おまけに #199(上書き保存の
#     壊れ)と同じ層を踏む
#   - **tmp/fat32_test.img を使う**(SUBDIR/DEEPER を持っている) …
#     test/lisp/fat32_test.lisp が**同じ円盤へ書く**(NEWDIR / BIGWR.TXT など)ので、
#     一覧の期待値が「その段が先に走ったか」で変わる
#   - **ディレクトリを読む口を差し替えられるようにする** … 試験のために
#     アプリに継ぎ目を増やすことになる。実物の FAT を読む経路が試験から外れる
#
# **読むだけのフィクスチャなら、どの周でも同じものが見える。**
# cp より**先**に作るのは、一覧の先頭(FAT の項目は作成順に並ぶ)に来るようにして、
# 試験が「apps/*.lisp が増えても動かない位置」で入れるようにするためである。
APP_DISK_SUBDIR = NOTES
APP_DISK_IMG = $(IMAGES_DIR)/app_fat32.img
APP_DISK_IMG_SIZE_MB = 40
APP_LISP_SRC := $(wildcard apps/*.lisp)

# 一覧が空になったら止める(#180 の歯止めと同じ形)。空のイメージを黙って配ると
# 「アプリが読めない」が試験の失敗としてしか出ず、原因が分かりにくい
ifeq ($(strip $(APP_LISP_SRC)),)
$(error apps/*.lisp が1つも見つからない。アプリ専用ディスクへ焼くものが無い)
endif

# [測定の落とし穴 / BOOT_FAT32_IMG と同じ理由] build にアプリのディスクまで含める。
# この行は $(APP_DISK_IMG) の定義より**後**に書く必要がある
build: $(APP_DISK_IMG)

$(APP_DISK_IMG): $(APP_LISP_SRC) | $(IMAGES_DIR)
	dd if=/dev/zero of=$@ bs=1M count=$(APP_DISK_IMG_SIZE_MB) 2>/dev/null
	docker run --rm --privileged --entrypoint bash -v "$(PWD)":/workspace -w /workspace isiki-builder \
		-c 'set -e; \
			mkfs.vfat -F 32 $@; \
			mkdir -p /mnt/app_fat32; \
			mount -o loop $@ /mnt/app_fat32; \
			mkdir /mnt/app_fat32/$(APP_DISK_SUBDIR); \
			printf "alpha\nbeta\n" > /mnt/app_fat32/$(APP_DISK_SUBDIR)/NOTE.TXT; \
			cp $(APP_LISP_SRC) /mnt/app_fat32/; \
			umount /mnt/app_fat32'

# Secondaryチャネル(bus=1,unit=0)にアタッチするディスクイメージ。IDE milestone(既存)
# はIDE_DISK_IMG(素の16MBイメージ+magic文字列)、FAT16milestone(documents/fs.md)は
# FAT16_DISK_IMGを、test-qemu-milestone呼び出し時にQEMU_DISK_IMG=...で上書きして
# 使う。既定値はIDE_DISK_IMGなので既存ターゲットの挙動は変わらない。
QEMU_DISK_IMG = $(IDE_DISK_IMG)

# run/debug(対話的なQEMU起動)はfat16.lisp/ide.lispを手元で試せるよう、既定で
# FAT16フォーマット済みのFAT16_DISK_IMGをアタッチする。QEMU_DISK_IMGとは別の変数に
# しているのは、test-qemu/test-qemu-milestoneの既定値(IDE_DISK_IMG、IDE milestoneの
# magic文字列前提)に影響を与えないため。`make run RUN_DISK_IMG=...`で個別に
# 上書きできる。FAT32を試す場合は`make run RUN_DISK_IMG=tmp/fat32_test.img`
# (FAT32_DISK_IMGの実体、無ければ自動生成される)。
RUN_DISK_IMG ?= $(FAT16_DISK_IMG)

run: $(RUN_DISK_IMG) $(BOOT_FAT32_IMG) $(APP_DISK_IMG)
	qemu-system-x86_64 \
		-m $(QEMU_MEM) \
		-drive if=pflash,format=raw,readonly=on,file=$(OVMF_CODE) \
		-drive id=hd_boot,file=$(BOOT_FAT32_IMG),format=raw,if=ide,bus=0,unit=0 \
		-drive id=hd_app,file=$(APP_DISK_IMG),format=raw,if=ide,bus=0,unit=1 \
		-drive id=hd0,file=$(RUN_DISK_IMG),format=raw,if=ide,bus=1,unit=0 \
		-fsdev local,id=fsdev9p,path=$(PWD),security_model=none,readonly=off \
		-device virtio-9p-pci,fsdev=fsdev9p,mount_tag=hostshare

debug: $(RUN_DISK_IMG) $(BOOT_FAT32_IMG) $(APP_DISK_IMG)
	qemu-system-x86_64 \
		-m $(QEMU_MEM) \
		-drive if=pflash,format=raw,readonly=on,file=$(OVMF_CODE) \
		-drive id=hd_boot,file=$(BOOT_FAT32_IMG),format=raw,if=ide,bus=0,unit=0 \
		-drive id=hd_app,file=$(APP_DISK_IMG),format=raw,if=ide,bus=0,unit=1 \
		-drive id=hd0,file=$(RUN_DISK_IMG),format=raw,if=ide,bus=1,unit=0 \
		-fsdev local,id=fsdev9p,path=$(PWD),security_model=none,readonly=off \
		-device virtio-9p-pci,fsdev=fsdev9p,mount_tag=hostshare \
		-monitor stdio -serial null \
		-d cpu_reset,int -D qemu.log


# ============== [M1/M2の本番の判定] 9Pの無い起動 ==============
# **-fsdev / -device virtio-9p-pci を外したQEMUで立ち上がり、(let ((x 1)) x) が
# 通ること。** これがM1の完了条件そのものである(G2。
# docs/plans/local-load-and-core-image.md)。
# **M2-T3(#195)から、ここで「ディスクのアプリが読める」ことも判定する。**
#
# 判定の中身は src/c/kernel.c の run_boot_smoke(BOOT_SMOKE=1 のビルドだけに入る)。
# **9Pが無いと従来の試験の仕組みが3つとも使えない**ので、ここだけ形が違う:
#   .qemu-test-trigger が開けない / 台本がホスト共有にある / test-results.txt が9P経由
# (cc_load 自体は M2-T1 でディスクも読めるようになったが、**どの台本を読むかを
#  決める引き金のファイルがホスト共有にある**ので、台本の指定はできないままである)
# 残る線はシリアルだけなので、-serial file: で受けてホスト側でgrepする。
#
# **陰性対照はゲスト側に内蔵してある**(1件目の 9p-absent)。9Pを付けたまま
# 走らせると落ちるので、「9Pが無くても動く」を確かめない形には倒れない。
test-qemu-no-9p:
	$(MAKE) BOOT_SMOKE=1 test-qemu-no-9p-run

# 9Pを外した素のQEMU。IDEのデータディスク(QEMU_DISK_IMG)は渡さない。
# **アプリ専用ディスク($(APP_DISK_IMG))だけは渡す。** M2-T3(#195)で
# 「9Pが無くてもディスクのアプリが読める」ことをここで判定するようになったため
# (付けないとアプリが読めず、M2 の本番の判定が置けない)。
# 判定の件数は src/c/kernel.c の run_boot_smoke が出す。
#
# [#204 / T3] **件数の基準値はここに書かない。** 以前はこのレシピの grep が
# 「8 passed, 0 failed」と件数まで直書きしていて、**件数を保守している場所が
# 2 つ**(ここと名簿)になってしまう。基準値は
# tools/check_test_count_ratchet.py の COUNTS 1 箇所に寄せ、ここからは
# その照合器を 1 段ぶんの形(--stage)で呼ぶ。
# **件数を増やしたら名簿のほうを直すこと**(照合器が落ちて数字を教える)。
# なおこの段は `[no9p] ok` を 1 件 1 行で出す形で、合否の一行は出ない。
# **`isiki tests:` だけを探す検査はこの段を黙って飛ばす**ので、
# 名簿では読み取り方を `no9p` として明示している
test-qemu-no-9p-run: build $(BOOT_FAT32_IMG) $(APP_DISK_IMG)
	mkdir -p $(BUILD_TMPDIR)
	rm -f $(BUILD_TMPDIR)/no9p.serial.txt
	qemu-system-x86_64 \
		-m $(QEMU_MEM) \
		-display none \
		-drive if=pflash,format=raw,readonly=on,file=$(OVMF_CODE) \
		-drive id=hd_boot,file=$(BOOT_FAT32_IMG),format=raw,if=ide,bus=0,unit=0 \
		-drive id=hd_app,file=$(APP_DISK_IMG),format=raw,if=ide,bus=0,unit=1 \
		-serial file:$(PWD)/$(BUILD_TMPDIR)/no9p.serial.txt \
		-no-reboot
	@echo '--- シリアル出力 ---'
	cat $(BUILD_TMPDIR)/no9p.serial.txt
	@python3 tools/check_load_abort_line.py --verify $(BUILD_TMPDIR)/no9p.serial.txt
	@python3 tools/check_test_count_ratchet.py --stage test-qemu-no-9p-run \
		--log $(BUILD_TMPDIR)/no9p.serial.txt || \
		{ echo 'ERROR: 9Pを外した起動の判定が名簿と合っていない(内訳は上の行)。' >&2; \
		  echo '  出力が1行も無いなら、立ち上がる前に止まっている(boot errorはPANIC行がシリアルへ出る)。' >&2; \
		  echo '  件数の基準値は tools/check_test_count_ratchet.py の COUNTS にある。' >&2; \
		  exit 1; }

# [設計判断L5] 同梱を**外した**ビルドで、基盤ライブラリ未読込の状態そのものを
# 要件とする試験を走らせる。この試験(qemu_boot_no_init_signal.lisp)は
# 「条件クラスが1つも無い状態でsignalしても戻ってくること」を見るもので、
# 同梱を無条件にすると前提から崩れる。**これが同梱を外せる口を設けた理由である。**
# 判定結果は9P経由のtest-results.txtなので、こちらは9Pを付けたまま走らせる
test-qemu-no-embedded-init:
	$(MAKE) NO_EMBEDDED_INIT=1 test-qemu-milestone MILESTONE=test/lisp/qemu_boot_no_init_signal.lisp

# ============ [M1-T6 / issue #185] 同梱を起動ごとに読む費用を測る ============
# **これは計測であって合否の判定ではない。合格線は決めない**(決定 D5 / D6。
# docs/plans/local-load-and-core-image.md)。記録は documents/boot-embedded-init-cost.md。
#
# 同梱あり / 同梱なし(NO_EMBEDDED_INIT=1 = 陽性対照)を**順に**走らせて表に組む。
# QEMU は直列なので並行させない。両者はビルドフラグが違うが、フラグは
# BUILD_FLAG_SIGNATURE に入っているので make が自動で作り直す。
#
# **test-qemu-all には入れない。** 閾値を置かない計測なので、常時走らせても
# 落ちる形が無い(落ちない検査は検出器ではない)。台本自身の不変条件
# (使用量 < 総量)だけは test-qemu-m1-cost で単発に確かめられる。
boot-cost:
	tools/boot_cost_report.sh

# 同梱ありの側だけを単発で走らせる(台本の不変条件の確認用)
test-qemu-m1-cost:
	$(MAKE) test-qemu-milestone MILESTONE=test/lisp/qemu_boot_m1_cost.lisp

# isiki_test.lispをQEMU上で全自動実行し、test-results.txtの結果でpass/failを判定する。
# .qemu-test-triggerの存在をkernel.cが検知し、qemu_boot_test.lispをloadしてから
# ResetSystemでQEMUを電源断する
test-qemu: build $(QEMU_DISK_IMG) $(BOOT_FAT32_IMG) $(APP_DISK_IMG)
	mkdir -p $(BUILD_TMPDIR)
	rm -f .qemu-test-trigger test-results.txt $(QEMU_SERIAL_LOG)
	touch .qemu-test-trigger
	qemu-system-x86_64 \
		-m $(QEMU_MEM) \
		-display none \
		-drive if=pflash,format=raw,readonly=on,file=$(OVMF_CODE) \
		-drive id=hd_boot,file=$(BOOT_FAT32_IMG),format=raw,if=ide,bus=0,unit=0 \
		-drive id=hd_app,file=$(APP_DISK_IMG),format=raw,if=ide,bus=0,unit=1 \
		-drive id=hd0,file=$(QEMU_DISK_IMG),format=raw,if=ide,bus=1,unit=0 \
		-fsdev local,id=fsdev9p,path=$(PWD),security_model=none,readonly=off \
		-device virtio-9p-pci,fsdev=fsdev9p,mount_tag=hostshare \
		$(QEMU_SERIAL_FLAG) \
		-no-reboot
	rm -f .qemu-test-trigger
	test -f test-results.txt
	cat test-results.txt
# [#205 / T4] **部分一致をやめた。** 以前はここが `grep -q " 0 failed"` で、
# **成果物のどこかにその文字列があれば合格**だった(本物の合否の一行が
# 「5 failed」でも、別の行にその文字列があれば通る)。判定は
# tools/check_pass_line.py の 1 箇所に寄せた。**判定の口が 3 つに分かれていたのが
# 穴の元**なので、run_qemu_milestone.sh と同じ者を呼ぶ
	python3 tools/check_pass_line.py --verify test-results.txt
# [#197] **読み込みの打ち切りが 1 件も無かったこと。** 合否の一行は「走った検査」の
# 話で、**読まれなかった式**は見ていない。行が無ければ落ちる(0 件でも出る行である)
	python3 tools/check_load_abort_line.py --verify $(QEMU_SERIAL_LOG)

# test-qemu(デフォルトのqemu_boot_test.lisp)はdevice.lisp/ide.lisp/fat16.lispを
# loadしないため、IDE/FAT16milestoneはtest-qemuだけでは検証されない。この3つを
# 順に実行してまとめて検証する(いずれかが失敗すればmakeはそこで停止する)。
# fat16_test.lispはディスク上にファイルを作成・書き込みする破壊的なテストのため、
# 前回実行分のディスクイメージが残っているとpristineな状態を前提にしたアサーション
# (ディレクトリ一覧やファイル内容の期待値)が失敗する。毎回作り直すため事前にrmする。
#
# [P0〜P6] test-qemu-error-escape-gcはGC_DEBUGビルドでエラー脱出を流し、
# g_gc_lifo_violations == 0 を確認する。通常ビルドではこのカウンタが存在しないため
# test-qemuには含められず、ここで別ビルドとして回す。
#
# [P4 / 設計判断L5] qemu_boot_no_init_signal.lispは**基盤ライブラリ未読込の状態
# そのものを要件とする**唯一のboot-entryで、条件クラスが1つも無い状態でsignalしても
# 戻ってくることを見る。基盤ライブラリはカーネルへ同梱されて**起動ごとに必ず読まれる**
# ようになったので、この試験だけは同梱を外したビルド(NO_EMBEDDED_INIT=1)で走らせる。
# それが test-qemu-no-embedded-init である。
# なお他のmilestoneの先頭にあった(load "src/lisp/init.lisp")は決定D2で全部外した
# (同梱と併せると二重読み込みになる。tools/check_no_double_init_load.pyが見張っている)。
#
# [P1] qemu_boot_fat_callback_transfer.lispは**必ずqemu_boot_m6_fat16.lispより後**に
# 置くこと。FAT16イメージのルートへP1BASE.TXT等を作るので、先に走らせると
# fat16_test.lispのルートディレクトリ一覧のアサーションが落ちる
#
# [M2-T3 / #195] **$(APP_DISK_IMG) は rm しない。** 依存が apps/*.lisp だけなので、
# アプリを触っていなければ作り直す必要が無い(**アプリだけ入れ替えられる**という
# この専用ディスクの目的そのもの)。他のフィクスチャを rm するのは、破壊的な試験が
# 書き込んだ跡が次回の期待値を壊すためで、アプリのディスクは誰も書き込まない
#
# [#204 / T3] **1 周の出力を切らずにログへ落とし、最後に件数の名簿と突き合わせる。**
# 段がまるごと走らなくても、合否の一行が出ないだけで誰も気づかなかった(#208)。
# 名簿(tools/check_test_count_ratchet.py の COUNTS)に無い段・名簿より減った段・
# 増えた段のどれでも落ちる。**段を回す所(test-qemu-all-stages)と包む所を
# 分けてあるのは、ログを 1 本にまとめるため**で、段の並びは従来どおりである。
# `tail` で切らないこと —— 切ると段を見落とす(T1 で実際に起きた)。
QEMU_ALL_LOG = $(BUILD_TMPDIR)/qemu-all.log

test-qemu-all:
	rm -f $(IDE_DISK_IMG) $(FAT16_DISK_IMG) $(FAT32_DISK_IMG) $(BOOT_FAT32_IMG) $(GPT_MULTI_DISK_IMG) $(MBR_MULTI_DISK_IMG)
	mkdir -p $(BUILD_TMPDIR)
	rm -f $(QEMU_ALL_LOG)
	tools/qemu_stage_log.sh $(QEMU_ALL_LOG) - $(MAKE) test-qemu-all-stages
	@python3 tools/check_test_count_ratchet.py --round all --log $(QEMU_ALL_LOG)

# 段の並び。**ここに段を足したら名簿にも足すこと**(足さないと照合器が落ちる)
#
# **レシピの中にコメント行(行頭 `#`)を書かないこと。** GNU make は読み飛ばすが、
# `tools/census_test_counts.py` の `where_it_runs` はレシピを「タブで始まる行の
# 連続」として読むので、行頭 `#` でレシピが**途中で終わったと判断され、
# それ以降の段が「どこからも走らない」に化ける**(#208 の誤検出とまったく同じ族)。
# 説明はこの位置に書く。
#
# [#208] 末尾の 6 本は「**どこからも走らなかった台本**」である。
# `Makefile` と継続的検査の**全 686 コミットのどの時点にも登録されたことがない**
# (= 外されたのではなく、一度も書かれなかった)。文書に手順だけが残っていて、
# 書いた人は守られているつもりだった。**落ちない検査は検出器ではない。**
#
# 6 本とも「量の記録は手のまま / 合否だけ自動の周回に入れる」形で足せる。
# 命令数の 2 段構えの**1 回目は普通の 1 段と同じ**(`test-qemu-instcount-gate` の
# パス 1 = プラグイン指定なしの `test-qemu-milestone`)で、印の通過回数は
# ゲスト側の C が数える(`src/c/bench_subprimitive.c`)から、
# **補助部品(版管理外のプラグイン)が無くても合否は出る。**
#
# 並びは**安いものから**(落ちたときに早く分かる)。1 段あたりの実測/見込み:
#   instcount_gate_check 10 秒 ★ / abi_bench 秒 ★ / inline_phase3 1 分 ★ /
#   inline_phase0 1〜2 分 / inline_phase0b 90 秒 / declare_bench 82 秒
#   (★ = 2026-11-09 時点で単一段を走らせていないもの)
#
# **「消す」と決まっていた 4 本のうち 3 本は消さなかった。** 合否の項目が
# 常時走る段で覆われていなかったからである(消すと検出器が減る)。
# 1 本ごとの判断と根拠は documents/never-run-stages-decisions.md。
#
# [#215] **ページャの段(qemu_boot_app_pager.lisp)は load-disk の直後に置く。**
# どちらもアプリ専用の円盤(APP_DISK_IMG。**どの起動にも付く**)しか要らないので
# QEMU_DISK_IMG の上書きは要らず、順序の制約も無い。並べたのは
# 「/app から読む」仲間を隣に置いて、片方が落ちたときに原因の切り分けを
# 短くするためである。**CI でも走る**(ci.yml 側にも段がある)。
#
# [#214] **inspect の段(qemu_boot_app_inspect.lisp)はページャの直後に置く。**
# 要るものは同じ(アプリ専用の円盤だけ)で QEMU_DISK_IMG の上書きは要らず、
# 順序の制約も無い。「/app から読む」仲間を 3 段続けて並べたのは、
# 片方が落ちたときに「円盤が読めないのか、アプリが壊れているのか」の
# 切り分けを短くするためである。**CI でも走る**(ci.yml 側にも段がある。
# #214 の完了条件が「文字列入力ストリームを渡した試験が CI で走る」なので、
# test-qemu-all だけでは足りない)。
#
# [#216] **端末の土台の段(qemu_boot_term.lisp)は inspect の直後に置く。**
# 要るのはホスト共有だけ(アプリ専用の円盤も使わない)で QEMU_DISK_IMG の
# 上書きは要らず、順序の制約も無い。並べたのは、この段が
# 「ページャ・inspect が使う土台」を見ているので、その 2 つの隣にあると
# **落ちたときに「土台か、アプリか」を段の順で切り分けられる**からである。
# **CI でも走る**(ci.yml 側にも段がある。#216 の完了条件に
# 「試験を #204 の名簿に入れ(all と ci の両方)」があるため)。
#
# [#218] **エディタの段(qemu_boot_app_editor.lisp)はファイラの直後に置く。**
# 要るものはファイラと同じ(アプリ専用の円盤だけ)で QEMU_DISK_IMG の上書きは
# 要らない。ファイラの**後**に置いたのは、エディタが #216 の口に加えて
# **保存の経路(#199)**まで使う唯一のアプリで、落ちたときに
# 「土台か、ファイラか、エディタか」を段の順で切り分けられるからである。
# **CI でも走る**(ci.yml 側にも段がある。#218 の完了条件に
# 「文字列入力ストリームを渡した試験が CI で走る」があるため)。
# この段は**円盤へ書かない**(保存の試験は母艦共有の /9p/tmp/ を使う。
# アプリ専用の円盤は段をまたいで共有されるので、1 件でも足すとファイラが落ちる)。
#
# [#217] **ファイラの段(qemu_boot_app_filer.lisp)は端末の土台の直後に置く。**
# 要るものはページャ・inspect と同じ(アプリ専用の円盤だけ)で QEMU_DISK_IMG の
# 上書きは要らず、順序の制約も無い。土台の**後**に置いたのは、ファイラが
# #216 の口(位置指定・1 マス読み・素の入力)をすべて使う唯一のアプリで、
# **落ちたときに「土台か、ファイラか」を段の順で切り分けられる**からである。
# **CI でも走る**(ci.yml 側にも段がある。#217 の完了条件に
# 「文字列入力ストリームを渡した試験が CI で走る」があるため)。
test-qemu-all-stages:
	$(MAKE) test-qemu
	$(MAKE) test-qemu-no-embedded-init
	$(MAKE) test-qemu-no-9p
	$(MAKE) test-qemu-load-disk
	$(MAKE) test-qemu-milestone MILESTONE=test/lisp/qemu_boot_app_pager.lisp
	$(MAKE) test-qemu-milestone MILESTONE=test/lisp/qemu_boot_app_inspect.lisp
	$(MAKE) test-qemu-milestone MILESTONE=test/lisp/qemu_boot_term.lisp
	$(MAKE) test-qemu-milestone MILESTONE=test/lisp/qemu_boot_app_filer.lisp
	$(MAKE) test-qemu-milestone MILESTONE=test/lisp/qemu_boot_app_editor.lisp
	$(MAKE) test-qemu-error-escape-gc
	$(MAKE) test-qemu-milestone MILESTONE=test/lisp/qemu_boot_m5_ide.lisp
	$(MAKE) test-qemu-milestone MILESTONE=test/lisp/qemu_boot_m6_fat16.lisp QEMU_DISK_IMG=tmp/fat16_test.img
	$(MAKE) test-qemu-milestone MILESTONE=test/lisp/qemu_boot_fat_callback_transfer.lisp QEMU_DISK_IMG=tmp/fat16_test.img
	$(MAKE) test-qemu-load-gc-stress
	$(MAKE) test-qemu-milestone MILESTONE=test/lisp/qemu_boot_fat32.lisp QEMU_DISK_IMG=tmp/fat32_test.img
	$(MAKE) test-qemu-milestone MILESTONE=test/lisp/qemu_boot_fat32_primary_boot.lisp
	$(MAKE) test-qemu-milestone MILESTONE=test/lisp/qemu_boot_partition.lisp QEMU_DISK_IMG=tmp/gpt_multi_test.img
	$(MAKE) test-qemu-milestone MILESTONE=test/lisp/qemu_boot_partition.lisp QEMU_DISK_IMG=tmp/mbr_multi_test.img
	$(MAKE) test-qemu-bench-jit
	$(MAKE) test-qemu-bench-interp
	$(MAKE) test-qemu-milestone MILESTONE=test/lisp/qemu_boot_for_semantics.lisp
	$(MAKE) test-qemu-milestone MILESTONE=test/lisp/qemu_boot_jit_frame.lisp
	$(MAKE) test-qemu-milestone MILESTONE=test/lisp/qemu_boot_jit_limits.lisp
	$(MAKE) test-qemu-milestone MILESTONE=test/lisp/qemu_boot_stack_guard.lisp
	$(MAKE) test-qemu-heap-exhaustion
	$(MAKE) test-qemu-compare-single
	$(MAKE) test-qemu-compare-fixnum
	$(MAKE) test-qemu-inline-muldiv
	$(MAKE) test-qemu-safety3
	$(MAKE) test-qemu-milestone MILESTONE=test/lisp/qemu_boot_instcount_gate_check.lisp
	$(MAKE) test-qemu-milestone MILESTONE=test/lisp/qemu_boot_abi_bench.lisp
	$(MAKE) test-qemu-milestone MILESTONE=test/lisp/qemu_boot_inline_phase3.lisp
	$(MAKE) test-qemu-milestone MILESTONE=test/lisp/qemu_boot_inline_phase0.lisp
	$(MAKE) test-qemu-milestone MILESTONE=test/lisp/qemu_boot_inline_phase0b.lisp
	$(MAKE) test-qemu-milestone MILESTONE=test/lisp/qemu_boot_declare_bench.lisp

# [可用性/#110] ヒープ枯渇が <storage-exhausted> になることを見る
# (M8-T5/T6。documents/heap-exhaustion.md)。**専用の milestone にしてある**理由:
# 枯渇の試験が万一ヒープを壊した場合に、5000 件超ある通しの試験を道連れにしない
# (スタックガード(qemu_boot_stack_guard.lisp)と同じ扱い)。
test-qemu-heap-exhaustion:
	$(MAKE) test-qemu-milestone MILESTONE=test/lisp/qemu_boot_heap_exhaustion.lisp

# [#128 / M7] 型特化した比較(single)。**NaN の意味論が中心である**
# (特化版は number_compare4 の 4 値を飛ばして C の比較演算子を直に使う。
#  4 値の論理は IEEE に合わせて作られたものなので一致する、と導いたうえで試験を置く)。
# documents/compare-type-specialized.md
test-qemu-compare-single:
	$(MAKE) test-qemu-milestone MILESTONE=test/lisp/qemu_boot_compare_single.lisp

# [#128 / M7] 型特化した比較(fixnum)。**符号の組み合わせ 4 通りが中心である**
# (fixnum は符号＋絶対値で、宣言は非負を意味しない)
test-qemu-compare-fixnum:
	$(MAKE) test-qemu-milestone MILESTONE=test/lisp/qemu_boot_compare_fixnum.lisp

# [#128 / M7-T1] `*` `/` のインライン展開。**桁あふれとゼロ除算が中心である**
# (桁あふれは上位 64bit と bit63 の両方を見る / ゼロ除算の検査を外すと #DE で止まる)
test-qemu-inline-muldiv:
	$(MAKE) test-qemu-milestone MILESTONE=test/lisp/qemu_boot_inline_muldiv.lisp

# [#148] safety 3 で宣言した型を検証する。**嘘を捕まえたあとも試験が続く**ことが要点
# (既存の監査は別ビルドで os_panic するので、外から見ると QEMU の無反応と
#  区別が付かない)。documents/safety3-verify.md
test-qemu-safety3:
	$(MAKE) test-qemu-milestone MILESTONE=test/lisp/qemu_boot_safety3.lisp

# za_test.lisp(拡張1/4/6)のGC誘発を伴う大量ループ(N=50000)をローカルでのみ実行する。
# GitHub ActionsはKVM無しでQEMUがTCG(ソフトウェアエミュレーション)にフォールバック
# するため、この負荷テストはCIのmilestone 2(qemu_boot_m2_za.lisp)からは外してある
test-qemu-stress:
	$(MAKE) test-qemu-milestone MILESTONE=test/lisp/qemu_boot_m2_za_stress.lisp

# [性能測定] documents/performance-measurement.md「read-file-into-vector-native」
# 参照。READ-FILE-INTO-VECTOR-NATIVE(mount.c、命令数計測実験専用のFAT16
# ルート直下限定・素のC実装)がread-file-into-vectorと完全に同じ結果を返す
# ことを、0byte・クラスタサイズ未満・ちょうど1クラスタ・複数クラスタに
# またがるサイズの各パターンで確認する。test-qemu-allには含めない(実験専用
# プリミティブの検証であり、CIで恒常的に検証すべき正式APIではないため)
test-qemu-read-file-native:
	$(MAKE) test-qemu-milestone MILESTONE=test/lisp/qemu_boot_read_file_native.lisp QEMU_DISK_IMG=tmp/fat16_test.img

# [ファイルI/O]#52(M9): カーネル自身のブートバイナリ(約1.76MB)の読み込み(#41)と
# 65536byte超の書き込み(#39)を実データ規模で検証する。test-qemu-stressと同じ理由
# (KVM無しのQEMU/TCGでは1MB超のファイルI/Oが現実的な時間で終わらない)でローカル
# 専用とし、test-qemu-all/CIには含めない。fat16_test.lisp/fat32_test.lispは
# ディスクを共有しないため、それぞれ専用のディスクイメージを使う
# (QEMU_DISK_IMGを上書きしなければFAT16_DISK_IMGとFAT32_DISK_IMGが衝突する)。
test-qemu-perf:
	rm -f $(FAT16_DISK_IMG) $(FAT32_DISK_IMG)
	$(MAKE) test-qemu-milestone MILESTONE=test/lisp/qemu_boot_perf_fat16.lisp QEMU_DISK_IMG=tmp/fat16_test.img
	$(MAKE) test-qemu-milestone MILESTONE=test/lisp/qemu_boot_perf_fat32.lisp QEMU_DISK_IMG=tmp/fat32_test.img

# [性能測定] test-qemu-perfは#39(書き込み)と#41(読み込み)を同居させており、
# documents/performance-measurement.mdの調査(残り約14.4億命令のホットスポット
# 再探索)で「書き込み側には未解明の遅さ・再現する劣化がある」ことが判明した
# ため、読み込み単体の計測にはこのノイズを排除する必要がある。そのため、
# ゲスト内での書き込み・テストデータ生成を一切行わず、ホスト側で事前に
# mkfs.vfat+mount+cpして焼き込んだファイル(100KB/1MB/2MB、i mod 256の
# 決定論的パターン)をread-file-into-vectorで読むだけの専用ディスクイメージ・
# マイルストーンを用意する(documents/performance-measurement.mdで確立した
# 「ホスト側事前書き込み」手法の恒久化)。サイズはFAT16_DISK_IMG/FAT32_DISK_IMGと
# 同じ理由(FAT32はmkfs.vfat -F 32のクラスタ数警告を避けるための実測済み安全
# マージン)でFAT16=16MB/FAT32=40MBとする。
PERF_READ_SIZE_100K = 100000
PERF_READ_SIZE_1M = 1000000
PERF_READ_SIZE_2M = 2000000
PERF_READ_DATA_100K = $(BUILD_TMPDIR)/perf_read_100k.bin
PERF_READ_DATA_1M = $(BUILD_TMPDIR)/perf_read_1m.bin
PERF_READ_DATA_2M = $(BUILD_TMPDIR)/perf_read_2m.bin

# ホスト側でi mod 256を反復する決定論的パターンのバイナリを生成する
# (docker/gcc本体には依存しないため、isiki-builderコンテナ外・ホストの
# python3で直接生成する)。ゲスト側(perf_read_fat16_test.lisp/
# perf_read_fat32_test.lisp)は同じi mod 256パターンで期待値を再計算して照合する
$(PERF_READ_DATA_100K): | $(BUILD_TMPDIR)
	python3 -c "open('$@', 'wb').write(bytes([i % 256 for i in range($(PERF_READ_SIZE_100K))]))"

$(PERF_READ_DATA_1M): | $(BUILD_TMPDIR)
	python3 -c "open('$@', 'wb').write(bytes([i % 256 for i in range($(PERF_READ_SIZE_1M))]))"

$(PERF_READ_DATA_2M): | $(BUILD_TMPDIR)
	python3 -c "open('$@', 'wb').write(bytes([i % 256 for i in range($(PERF_READ_SIZE_2M))]))"

PERF_READ_FAT16_IMG = $(BUILD_TMPDIR)/perf_read_fat16.img

$(PERF_READ_FAT16_IMG): $(PERF_READ_DATA_100K) $(PERF_READ_DATA_1M) $(PERF_READ_DATA_2M) | $(BUILD_TMPDIR)
	dd if=/dev/zero of=$@ bs=1M count=16 2>/dev/null
	docker run --rm --privileged --entrypoint bash -v "$(PWD)":/workspace -w /workspace isiki-builder \
		-c 'set -e; \
			mkfs.vfat -F 16 $@; \
			mkdir -p /mnt/perf_read_fat16; \
			mount -o loop $@ /mnt/perf_read_fat16; \
			cp $(PERF_READ_DATA_100K) /mnt/perf_read_fat16/READ100K.BIN; \
			cp $(PERF_READ_DATA_1M) /mnt/perf_read_fat16/READ1M.BIN; \
			cp $(PERF_READ_DATA_2M) /mnt/perf_read_fat16/READ2M.BIN; \
			umount /mnt/perf_read_fat16'

PERF_READ_FAT32_IMG = $(BUILD_TMPDIR)/perf_read_fat32.img

$(PERF_READ_FAT32_IMG): $(PERF_READ_DATA_100K) $(PERF_READ_DATA_1M) $(PERF_READ_DATA_2M) | $(BUILD_TMPDIR)
	dd if=/dev/zero of=$@ bs=1M count=40 2>/dev/null
	docker run --rm --privileged --entrypoint bash -v "$(PWD)":/workspace -w /workspace isiki-builder \
		-c 'set -e; \
			mkfs.vfat -F 32 $@; \
			mkdir -p /mnt/perf_read_fat32; \
			mount -o loop $@ /mnt/perf_read_fat32; \
			cp $(PERF_READ_DATA_100K) /mnt/perf_read_fat32/READ100K.BIN; \
			cp $(PERF_READ_DATA_1M) /mnt/perf_read_fat32/READ1M.BIN; \
			cp $(PERF_READ_DATA_2M) /mnt/perf_read_fat32/READ2M.BIN; \
			umount /mnt/perf_read_fat32'

# 使い方: make test-qemu-perf-read。test-qemu-perfと同じくローカル専用
# (KVM無しのQEMU/TCGでは1MB超のファイルI/Oが現実的な時間で終わらないため)
# だが、書き込みを一切含まないため、test-qemu-perfよりも明確に短時間で完走する
test-qemu-perf-read: $(PERF_READ_FAT16_IMG) $(PERF_READ_FAT32_IMG)
	$(MAKE) test-qemu-milestone MILESTONE=test/lisp/qemu_boot_perf_read_fat16.lisp QEMU_DISK_IMG=$(PERF_READ_FAT16_IMG)
	$(MAKE) test-qemu-milestone MILESTONE=test/lisp/qemu_boot_perf_read_fat32.lisp QEMU_DISK_IMG=$(PERF_READ_FAT32_IMG)

# test-qemuと同様だが、MILESTONE変数(boot-entryスクリプトのパス)を
# .qemu-test-triggerの内容として書き込み、指定したmilestoneのみを実行する
# (GitHub Actions側でハングと正常進行の区別をつけるためのmilestone分割用)
# QEMU起動コマンドへ追加で渡す任意のフラグ。test-qemu-instcount/
# test-qemu-icountが命令数計測プラグイン・-icountを差し込むのに使う
# (documents/performance-measurement.md参照)。通常のtest-qemu-milestone
# 単体実行では空のままで既存の振る舞いを変えない
QEMU_EXTRA_FLAGS ?=

# [#197] **直列線の受け先を既定で母艦のファイルへ落とす。**
# 読み込みの打ち切りの件数と理由はゲストが直列線へ出す(src/c/load.c /
# src/c/kernel.c)。既定では -serial が付いていないので**母艦から読めなかった**
# (documents/load-abort-visibility.md)。
#
# **QEMU_EXTRA_FLAGS に -serial があるときは足さない。** 足すとゲストが書く COM1 が
# こちらのファイルへ行き、呼び出し側(jit-identity / 計測プローブ / 文書の手順)が
# 掴むのは ttyS1 = **黙って空のログ**になる。空のログを「一致」や「0 件」と
# 読ませるのは、いま塞いでいる穴とまったく同じ族である。
QEMU_SERIAL_LOG ?= $(BUILD_TMPDIR)/serial.txt
QEMU_SERIAL_FLAG = $(if $(findstring -serial,$(QEMU_EXTRA_FLAGS)),,-serial file:$(PWD)/$(QEMU_SERIAL_LOG))
# 判定に使うログ。自前の -serial を渡された周では**判定できないので空にする**
# (「見ていない」を「0 件」と言わない)
LOAD_ABORT_LOG = $(if $(QEMU_SERIAL_FLAG),$(QEMU_SERIAL_LOG),)

# [GC監査] 塗り潰し(GC_PAINT=1)下で試験を流すための実行ターゲット。
# test-qemu-milestoneとの違いは3点だけで、いずれも監査に必須のもの:
#   1. AUDIT_TIMEOUT秒でQEMU自体をtimeoutで打ち切る(makeを殺すとQEMUが孤児に
#      なるため、timeoutはQEMUに直接かける)。打ち切りは終了コード124で分かる。
#   2. " 0 failed" の検証をしない。監査では失敗も結果であり、ホスト側の
#      ドライバ(tools/bench/run_paint_audit.sh)が分類する。
#   3. QEMUの終了コードを$(BUILD_TMPDIR)/qemu-exit.txtへ残す。タイムアウトと
#      試験失敗を区別するのに使う(混同すると実在しないバグを追うことになる)。
# test-results.txtは9p越しにホストのファイルへ直接書かれるため、ゲストが
# ハングしてもそこまでの逐次出力は残る
AUDIT_TIMEOUT ?= 1800

# [性能測定] AOTのletインライナが発火していることを生成コードで確認する。
# 発火しなくなってもエラーにならずテストも通り、命令数だけが戻る(原則6の形)ため、
# 生成コードを直接見るテストとして常時回す
test-inline-expansion: $(LISP_COMPILED)
	tools/bench/check_inline_expansion.sh

# [P0〜P6 の回帰] エラー脱出を GC_DEBUG ビルドで流し、shadow stack の LIFO 規律が
# 破れていないこと(g_gc_lifo_violations == 0)を確認する。
#
# **フェーズごとに手で確認していただけだと、将来の変更で静かに破れる。**
# g_gc_lifo_violations は GC_DEBUG ビルドにしか無いカウンタで、破れても
# エラーにならず数が増えるだけ(pitfalls 原則6)なので、常設のテストで見張る。
# GC_DEBUG は通常ビルドと別のビルドスタンプになるため、test-qemu とは別ターゲットにする。
test-qemu-error-escape-gc:
	$(MAKE) GC_DEBUG=1 test-qemu-milestone MILESTONE=test/lisp/qemu_boot_error_escape_gc.lisp

test-qemu-audit-run: build $(QEMU_DISK_IMG) $(BOOT_FAT32_IMG) $(APP_DISK_IMG)
	mkdir -p $(BUILD_TMPDIR)
	test -n "$(MILESTONE)"
	rm -f .qemu-test-trigger test-results.txt $(BUILD_TMPDIR)/qemu-exit.txt
	echo "$(MILESTONE)" > .qemu-test-trigger
	ec=0; timeout -k 10 $(AUDIT_TIMEOUT) qemu-system-x86_64 \
		-m $(QEMU_MEM) \
		-display none \
		-drive if=pflash,format=raw,readonly=on,file=$(OVMF_CODE) \
		-drive id=hd_boot,file=$(BOOT_FAT32_IMG),format=raw,if=ide,bus=0,unit=0 \
		-drive id=hd_app,file=$(APP_DISK_IMG),format=raw,if=ide,bus=0,unit=1 \
		-drive id=hd0,file=$(QEMU_DISK_IMG),format=raw,if=ide,bus=1,unit=0 \
		-fsdev local,id=fsdev9p,path=$(PWD),security_model=none,readonly=off \
		-device virtio-9p-pci,fsdev=fsdev9p,mount_tag=hostshare \
		$(QEMU_EXTRA_FLAGS) \
		-no-reboot || ec=$$?; \
		echo $$ec > $(BUILD_TMPDIR)/qemu-exit.txt
	rm -f .qemu-test-trigger

# [flake] **「結果が無い」を「テストが失敗した」と区別し、結果が無いときだけ 1 回再試行する。**
# ゲストが test-results.txt を書く前に終わると、以前は `test -f` で落ちて
# **本物の失敗と区別が付かなかった**。同じ形の flake が 3 件記録されている
# (2026-10-02 / 2026-10-29 / 2026-11-01。**後ろの 2 件は同じ qemu_boot_partition**)。
# documents/records-and-measurement-rules.md「付録: QEMU 実行の flake 記録」。
#
# **結果があって失敗している場合は再試行しない**(失敗の隠蔽をしない)。
# 再試行したときは [FLAKE] を 1 行出し、tmp/qemu_flakes.txt に追記する。
# **QEMU のオプションはここが唯一の真実源**で、スクリプトはコマンド行を受け取るだけ。
test-qemu-milestone: build $(QEMU_DISK_IMG) $(BOOT_FAT32_IMG) $(APP_DISK_IMG)
	mkdir -p $(BUILD_TMPDIR)
	test -n "$(MILESTONE)"
	@LOAD_ABORT_LOG="$(LOAD_ABORT_LOG)" tools/run_qemu_milestone.sh "$(MILESTONE)" 'qemu-system-x86_64 \
		-m $(QEMU_MEM) \
		-display none \
		-drive if=pflash,format=raw,readonly=on,file=$(OVMF_CODE) \
		-drive id=hd_boot,file=$(BOOT_FAT32_IMG),format=raw,if=ide,bus=0,unit=0 \
		-drive id=hd_app,file=$(APP_DISK_IMG),format=raw,if=ide,bus=0,unit=1 \
		-drive id=hd0,file=$(QEMU_DISK_IMG),format=raw,if=ide,bus=1,unit=0 \
		-fsdev local,id=fsdev9p,path=$(PWD),security_model=none,readonly=off \
		-device virtio-9p-pci,fsdev=fsdev9p,mount_tag=hostshare \
		$(QEMU_SERIAL_FLAG) \
		$(QEMU_EXTRA_FLAGS) \
		-no-reboot'

# 命令数ベースの性能計測基盤(documents/performance-measurement.md参照)。
# ゲストが実際に実行した命令数を、ホストの実行速度・スケジューリング
# ノイズと無関係にカウントするTCGプラグイン(tools/plugins/
# isiki_instcount.c)。プラグイン本体はisiki-builderコンテナ内で
# (QEMU_VERSION_FOR_PLUGINに対応する)qemu-plugin.hを取得してビルドする
# (ソースからの再ビルドを前提とし、.soはgit管理対象外)。stderrへ
# `[isiki_instcount] total_insns=<N>` の形式で報告する。
INSTCOUNT_PLUGIN = tools/plugins/isiki_instcount.so
# タイマー割り込み1回あたりの命令数。ゲート区間の中で割り込みが入ると、その
# ハンドラの命令も数えてしまうので差し引く。**実測で求めた値**で、同じ区間を
# 違う tick 数で 4 回測って傾きを取ったところ 4 回とも 914.0 だった
# (documents/performance-measurement.md「手法1の改良案」)。ハンドラを
# 変更したら測り直すこと
ISR_INSNS_PER_TICK ?= 914

$(INSTCOUNT_PLUGIN): tools/plugins/isiki_instcount.c
	docker run --rm --entrypoint bash -v "$(PWD)":/workspace -w /workspace isiki-builder -c '\
		set -e; \
		apt-get update -qq; \
		apt-get install -y -qq libglib2.0-dev pkg-config curl >/dev/null; \
		mkdir -p tools/plugins/build; \
		curl -sL https://raw.githubusercontent.com/qemu/qemu/v$(QEMU_VERSION_FOR_PLUGIN)/include/qemu/qemu-plugin.h -o tools/plugins/build/qemu-plugin.h; \
		gcc -shared -fPIC -Wall -Wextra -O2 -Itools/plugins/build $$(pkg-config --cflags glib-2.0) -o $(INSTCOUNT_PLUGIN) tools/plugins/isiki_instcount.c $$(pkg-config --libs glib-2.0)'

# [性能測定] 構文別ベンチマークスイート(documents/performance-measurement.md
# 「構文別ベンチマークスイート」節)。src/c/bench_subprimitive.cの素のC実装と
# src/lisp/bench_aot.lispの同等Lispコード(AOTトランスパイル済み)を、構文
# カテゴリごとに1対1で命令数比較する。ケースごとに別々のQEMU起動が必要
# (total_insnsはブート全体の合計しか得られないため)なので起動を分ける。
# **既定で 3 回繰り返す**(BENCH_REPEAT=3)ので 121 回起動し、
# **実測 約 50 分**(2026-10-02。C 版の N を 200,000,000 にしたぶん伸びた)。
# test-qemu-perf等と同じくローカル専用でCIには含めない。
# **AOT経路とC実装しか測らない。**JIT経路は test-qemu-jit-bench。
#
# **測定前に 2 つのゲートを通す。**どちらが落ちても測定値を 1 つも出さない:
#   ゲート1 Lisp 側のアサーション(" 0 failed" の grep で落ちる)
#   ゲート2 **os_eval 区間の命令数の N に対する傾きが 0 であること**
#           (反復ごとにインタプリタへ落ちていたら、その数字は AOT でも C でもない)
# transpile.lisp/生成コードを変更した後に再実行して、構文単位の改善/退行を追う
# [性能測定] **C 版の N は 10,000,000 では足りなかった。**
# 1 ブートあたり 11〜31M 命令のぶれ(ホスト時間に依存するポーリング回数の差)を
# 2N で割った 1.4〜2.6 命令/単位が、C の値そのもの(4〜17)と同じ桁になり、
# 校正点 c/for(真値 4.000。逆アセンブルで確定)が 2.44 と出ていた。
# 200,000,000 なら 0.03〜0.08 まで下がり、実測で median が 3.9996 になる。
# cons だけは N に比例して cons を確保するので上げられない(GC が支配的になる)。
# documents/performance-measurement.md「推定量を校正点で決めた」節
BENCH_N_C ?= 200000000
BENCH_N_C_CONS ?= 10000000
BENCH_N_AOT ?= 1000000

test-qemu-construct-bench: $(INSTCOUNT_PLUGIN) build
	BENCH_N_C=$(BENCH_N_C) BENCH_N_C_CONS=$(BENCH_N_C_CONS) BENCH_N_AOT=$(BENCH_N_AOT) tools/bench/run_construct_bench.sh

# [性能測定] JIT 経路の構文別ベンチマーク(documents/performance-measurement.md
# 「JIT 経路の基準値」節)。**test-qemu-construct-bench は AOT 経路と C 実装しか
# 測っていない。** defun した関数(型特化・インライン・declaim が効く経路)は
# こちらで測る。同じ N・同じ傾き法で AOT 版も測るので、AOT と JIT の差が
# そのまま出る。6 カテゴリ x 2 経路 x 2 点 x **3 回**(BENCH_REPEAT の既定)
# + ウォームアップで 73 起動、**実測 約 14 分**(2026-10-02、KVM 無しの TCG)。
# test-qemu-perf 等と同じくローカル専用。
#
# **測定の前に 2 つのゲートを通す。**どちらが落ちても測定値を 1 つも出さない:
#   ゲート1 %%za-compiled-p が T であること(test/lisp/bench_jit_guard.lisp)
#   ゲート2 **os_eval 区間の命令数の N に対する傾きが 0 であること**
#           (%%za-compiled-p が T でも、本体が全部ネイティブで走るとは限らない)
# ゲート2 の陽性対照:
#   BENCH_PATHS=jit BENCH_CASES=evalfall BENCH_REPEAT=1 BENCH_NO_CHECK=1 \
#     make test-qemu-jit-bench        -> ゲート2 が落ちる
#
# **記録する推定量は 3 回の最小値(min3)。試行回数を変えたら記録値は全部無効に
# なる**(最小値は回数を増やすと系統的に下がる)。推定量は出力に 3 つとも出る
# (documents/performance-measurement.md「推定量を『3 回の最小値』にした」)
BENCH_N_JIT ?= 1000000

test-qemu-jit-bench: $(INSTCOUNT_PLUGIN) build
	BENCH_N=$(BENCH_N_JIT) tools/bench/run_jit_bench.sh

# [性能測定] **解釈実行(インタプリタ)経路**の構文別ベンチマーク
# (documents/performance-measurement.md「解釈実行の経路の基準値」節)。
# **test-qemu-construct-bench(c / aot)と test-qemu-jit-bench(aot / jit)は
# 解釈実行の経路を 1 行も測っていない。** したがって解釈実行に費用を足しても、
# 記録された基準値は 1 つも動かない。M8-T4/T5 でヒープ枯渇の検査を評価の
# 入口に置くと、その費用はここにしか現れない。
# 3 カテゴリ x 2 点 x **3 回**(BENCH_REPEAT の既定)+ ウォームアップで 19 起動。
# test-qemu-perf 等と同じくローカル専用。
#
# **N は他経路より 1 桁小さい**(既定 100,000 対 1,000,000)。
# 解釈実行は AOT/JIT より 1〜2 桁遅いので、同じ N では測定時間が爆発する。
# **したがってこの行を c / aot / jit の行と比べてはいけない**
# (N が違う傾きは比較できない。check_bench_baseline.py が n 列を照合する)。
# 用途は「解釈実行の経路の中での前後比較」だけである。
#
# **ゲートは JIT 側の逆向きである。**どちらが落ちても測定値を 1 つも出さない:
#   ゲート1 %%za-compiled-p が **NIL** であること(test/lisp/bench_interp_guard.lisp)
#   ゲート2 **os_eval 区間の命令数の N に対する傾きが 0 でないこと**
#           (解釈実行なら仕事はすべて os_eval の中で起きる。0 なら
#            それは解釈実行ではない)
# 陽性対照(解釈実行に費用を足すと値が動くこと。規則 8):
#   BENCH_CASES="loop loopcost" BENCH_REPEAT=1 BENCH_NO_CHECK=1 \
#     make test-qemu-interp-bench
BENCH_N_INTERP ?= 100000

test-qemu-interp-bench: $(INSTCOUNT_PLUGIN) build
	BENCH_N=$(BENCH_N_INTERP) tools/bench/run_interp_bench.sh

# [性能測定] JIT 経路のベンチの正当性テスト(数秒)。
#   - 測定対象が JIT に乗っていること(%%za-compiled-p)
#   - AOT 版と同じ計算をしていること
#   - JIT 化を確認するゲートの**陰性対照と陽性対照**(規則 8)
# 計測と違い短時間で終わるので test-qemu-all に入れてある
test-qemu-bench-jit:
	$(MAKE) test-qemu-milestone MILESTONE=test/lisp/qemu_boot_bench_jit.lisp

# [性能測定] 解釈実行の経路のベンチの正当性テスト(数秒)。
#   - 測定対象が**インタプリタで走っている**こと(%%za-compiled-p が NIL。
#     JIT 側の逆向き)
#   - AOT 版と同じ計算をしていること
#   - ゲートの**陰性対照と陽性対照**(規則 8)
#   - 1 反復あたりの確保量が出ること(#interp-alloc-per-iter の行)
# 計測と違い短時間で終わるので test-qemu-all に入れてある
test-qemu-bench-interp:
	$(MAKE) test-qemu-milestone MILESTONE=test/lisp/qemu_boot_bench_interp.lisp

# [二重定義マクロの照合] src/lisp/init.lisp の defmacro と src/lisp/transpile.lisp の
# *macro-expanders* が、同じフォームを同じ形に展開するかを突き合わせる。
# **transpile.lisp:721 のコメントは for/while について「同じ展開規則」と書いていて、
# それが嘘になっていた**(for だけ片方が作り直されていた)。2 つの実装が同じで
# あると主張して、照合するものが何も無かった。
# host 側(roswell で transpile.lisp の展開関数を呼ぶ)と guest 側(QEMU で
# init.lisp の macroexpand-1 を呼ぶ)の両方を回すので QEMU を 1 回起動する。
# 判定は tools/macro_parity_expected.tsv(same / cosmetic / DIVERGENT)。
# documents/for-expansion.md §3
test-qemu-macro-parity:
	tools/check_macro_parity.sh

# [調査] JIT 生成コードのスタックフレーム(ZA_FRAME_TOTAL)の内訳。
# **ZA_FRAME_TOTAL は JIT 関数すべてのフレームで、再帰深さの上限をそのまま決める**
# (256KB / 7480 = 35 段)。za.c からフレームレイアウトの #define を切り出して
# プリプロセッサに計算させる(手計算しない)。QEMU もビルドも要らない。
# 定数を上書きした試算もできる: python3 tools/jit_frame_breakdown.py DEPTH=8 LOCALS=8
# documents/jit-frame-survey.md §2
jit-frame-breakdown:
	@python3 tools/jit_frame_breakdown.py

# [調査] let / let* の束縛数(幅)と入れ子段数(深さ)のヒストグラム。
# **ソース上の let ではなくマクロ展開後の IIFE 形を数える**(JIT が判定する対象)。
# host 側(roswell)で全 Lisp ソースを macroexpand-all する。QEMU は要らない。
# documents/jit-frame-survey.md §3
let-histogram:
	docker run --rm --user "$$(id -u):$$(id -g)" --entrypoint bash -v "$(PWD)":/workspace isiki-builder \
		-c 'ros run --load tools/let_histogram.lisp --quit' 2>&1 | grep -E '^(IIFE|SKIP|FILE)'

# [M2-T3 / #195] **ディスク(アプリ専用のFAT32)に置いた `.lisp` を load できること、
# およびパスの契約**(相対 = ホスト共有 / 絶対 = マウント表 / 解決できなければ通知)。
# アプリのディスクは**どの QEMU 起動にも**付くので QEMU_DISK_IMG の上書きは要らない。
# **9Pの無い起動での判定は test-qemu-no-9p 側にある**(アプリが要るのはそちらで、
# ここは「ホスト共有が有るときも絶対パスで読める」「相対が無傷」の側を見る)
test-qemu-load-disk:
	$(MAKE) test-qemu-milestone MILESTONE=test/lisp/qemu_boot_load_disk.lisp

# [GCデバッグ / M2-T0 / #196] **記憶域の整理を強制しても、ディスク経由の
# 読み取り・読み込みが壊れないことを確かめる。** 直すより先にこれで壊れることを
# 見てから直した(規則 8 の陽性対照)。docs/investigation/m2-load-from-disk.logic.md §6。
# **GC_DEBUG=1 を自分で渡す。** 渡し忘れると %%DIAG-GC-STRESS が無く
# 「GC を強制したつもりで強制していない」まま通るので、
# test/lisp/gc_debug_guard.lisp が通常ビルドで落とす。
# FAT16 の試験用イメージへ材料(GCSTRES.LSP)をゲスト内で書いてから読むので、
# **test-qemu-all では qemu_boot_m6_fat16.lisp より後に置くこと**
# (先に走らせると fat16_test.lisp のルート一覧の期待値が落ちる)。
# **ディスク経由の load は #195 で経路ができたので、#196 の申し送りどおり
# この段へ足した**(材料は apps/load-gc-stress.lisp。アプリ専用ディスクは
# どの起動にも付くので、こちらはホスト側で焼き込んだものをそのまま読む)。
# 題材は小さく保っている(%%DIAG-GC-STRESS 1 は確保ごとに GC するので非常に遅い)。
#
# **イメージを毎回作り直す。** そうしないと、2 回目以降の実行で
# 既にある GCSTRES.LSP に対する open-output-file が "cannot resolve file" で失敗し、
# **試験本体は 1 つのトップレベルフォームなので以後の節が全部飛ぶ。**
# しかも打ち切りの理由は画面バッファにしか出ない(#197)ので、
# **"0 failed" のまま #count が 19 から 3 へ落ちるだけ**になる(実際に踏んだ。
# pristine な main でも同じで、PR #198 以降ずっとこの形だった)。
# 作り直せば段が「繰り返し走らせても同じ」になる。
# 直前の m6_fat16 より後に置く制約は**残る**(この段が書いた GCSTRES.LSP が
# 先にあると fat16_test.lisp のルート一覧の期待値が落ちる)
test-qemu-load-gc-stress:
	rm -f $(FAT16_DISK_IMG)
	$(MAKE) test-qemu-milestone GC_DEBUG=1 MILESTONE=test/lisp/qemu_boot_load_gc_stress.lisp QEMU_DISK_IMG=tmp/fat16_test.img

# [GCデバッグ] GC を強制しても for の結果が壊れないことを確かめる
# (documents/for-expansion.md §1)。**GC_DEBUG=1 を自分で渡す。**
# 渡し忘れると %%DIAG-GC-STRESS が無く「GC を強制したつもりで強制していない」
# まま全部通るので、test/lisp/gc_debug_guard.lisp が通常ビルドで落とす。
# %%DIAG-GC-STRESS=1(確保ごとに GC)を含むので **約 8 分**かかる。
# test-qemu-all には入れない(通常ビルドでは意味を持たない)
test-qemu-for-gc-stress:
	$(MAKE) test-qemu-milestone GC_DEBUG=1 MILESTONE=test/lisp/qemu_boot_for_gc_stress.lisp

# [GCデバッグ] **深い再帰から一気に巻き戻しても GC ルートの LIFO が壊れないこと。**
# issue #110 / documents/stack-guard.md §6-2。<storage-exhausted> は深さ 27 付近で
# signal されるので、そこからトップレベルまで戻る過程で GC_PROTECT の cleanup が
# 一気に大量に走る。**GC_DEBUG=1 を自分で渡す。** 渡し忘れると
# %%DIAG-GC-STRESS が無く「GC を強制したつもりで強制していない」まま通るので、
# test/lisp/gc_debug_guard.lisp が通常ビルドで落とす。
# test-qemu-all には入れない(通常ビルドでは意味を持たない)
test-qemu-stack-guard-gc:
	$(MAKE) test-qemu-milestone GC_DEBUG=1 MILESTONE=test/lisp/qemu_boot_stack_guard_gc.lisp

# [性能測定] Phase1の受け入れ条件(documents/performance-measurement.md
# 「letのImmobilized Spaceリーク」節)。クロージャ生成が実行回数に比例して
# Immobilized Space(4MB固定・GC非対象)を消費しないことを回帰として確認する。
# 修正前はループ内の5変数let*が約24,300反復でOSを永久停止させていた
test-qemu-imm-leak:
	$(MAKE) test-qemu-milestone MILESTONE=test/lisp/qemu_boot_imm_leak.lisp

# [性能測定] forマクロの展開形変更(ループ本体のlet廃止)の意味論回帰テスト。
# 並列束縛・step省略・入れ子・GC併走を確認する
test-qemu-for-expansion:
	$(MAKE) test-qemu-milestone MILESTONE=test/lisp/qemu_boot_for_expansion.lisp

# 構文別ベンチマークのC版/AOT版が同じ計算をしていることの確認(比に意味を
# 持たせる前提条件)。計測と違い数秒で終わるため単独で実行できる
test-qemu-bench-construct-check:
	$(MAKE) test-qemu-milestone MILESTONE=test/lisp/qemu_boot_bench_construct.lisp

# [性能測定] float の型昇格(c-1)の効果。documents/float-contagion.md 6章。
# single-float はタグ0x4の即値なので結果を包むヒープ確保が要らない。
# double は MAGIC_FLOAT の instance なので1演算ごとに確保する。その差を測る。
# 同一ブート内で single/double/mixed/fixnum を2往復し、bytes/call と ticks を
# test-results.txt へ出す(確保量だけは回帰アサーションにしてある)
test-qemu-float-contagion-bench:
	$(MAKE) test-qemu-milestone MILESTONE=test/lisp/qemu_boot_float_contagion_bench.lisp

# 使い方: make test-qemu-instcount MILESTONE=test/lisp/qemu_boot_xxx.lisp
# [QEMU_DISK_IMG=...]。既存のtest-qemu-milestoneと同じ引数を受け付ける
test-qemu-instcount: $(INSTCOUNT_PLUGIN)
	$(MAKE) test-qemu-milestone QEMU_EXTRA_FLAGS="-plugin file=$(INSTCOUNT_PLUGIN)"

# ゲート版(documents/performance-measurement.md「手法1の改良案」)。
# **2パスで走る。** ロード先のアドレスはディスク構成でも変わるので、
# 同じQEMUコマンドラインでまず実行時アドレスを取り(パス1)、それを
# gate_start=/gate_end= に渡して測る(パス2)。
#
# MILESTONE の Lisp は、どこかで
#   (format *isiki-test-stream* "#gate ~A~%" (%%gate-plugin-args))
# を出力すること。パス1はその1行だけを取りに行く。
#
# 使い方: make test-qemu-instcount-gate MILESTONE=test/lisp/qemu_boot_xxx.lisp
test-qemu-instcount-gate: $(INSTCOUNT_PLUGIN)
	@test -n "$(MILESTONE)" || { echo "ERROR: MILESTONE= を指定すること"; exit 1; }
	@echo "=== パス1: ゲートの実行時アドレスを取る(プラグイン無し) ==="
	$(MAKE) test-qemu-milestone MILESTONE=$(MILESTONE)
	@GATE_ARGS=$$(sed -n 's/^#gate //p' test-results.txt | head -1); \
	 test -n "$$GATE_ARGS" || { echo "ERROR: test-results.txt に #gate 行が無い"; exit 1; }; \
	 echo "=== パス2: gate=$$GATE_ARGS ==="; \
	 $(MAKE) test-qemu-milestone MILESTONE=$(MILESTONE) \
	   QEMU_EXTRA_FLAGS="-plugin file=$(INSTCOUNT_PLUGIN),$$GATE_ARGS" 2>&1 | tee tmp/instcount-gate.out
	@echo ""
	@echo "=== 区間ごとの命令数(割り込み補正つき) ==="
	@echo "補正後 = insns - $(ISR_INSNS_PER_TICK) * ticks"
	@echo "  ISR_INSNS_PER_TICK はタイマー割り込み1回あたりの命令数。区間の中で"
	@echo "  割り込みが入るとそのハンドラの命令も数えてしまうので差し引く"
	@echo "  (documents/performance-measurement.md「手法1の改良案」§割り込みの補正)"
	@awk -v isr=$(ISR_INSNS_PER_TICK) '\
	  BEGIN { k=0; j=0 }   # **未初期化のまま添字に使うと ins[""] を引く**(awk の添字は文字列) \
	  FNR==NR { if ($$0 ~ /^\[isiki_instcount\] SEG [0-9]+ insns=/) { v=$$0; sub(/.*insns=/,"",v); ins[k++]=v } next } \
	  /^#seg / { label=$$2; ticks=0; \
	             for (i=1;i<=NF;i++) { if ($$i ~ /^ticks=/) { t=$$i; sub(/^ticks=/,"",t); ticks=t } } \
	             if (hdr==0) { printf "%-18s %14s %6s %14s\n","label","insns","ticks","corrected"; hdr=1 } \
	             printf "%-18s %14d %6d %14d\n", label, ins[j], ticks, ins[j]-isr*ticks; j++ }' \
	  tmp/instcount-gate.out test-results.txt

# [性能測定] 画面の巻き上げ 1 回あたりの命令数
# (documents/framebuffer-scroll-cost.md)。**比較用の計測専用で、閾値は置かない
# ので test-qemu-all には入れない。** 巻き上げを N 回起こす区間を、画面が
# 「まっさら/半分/全桁」の 3 通りで測り、直す前と直した後を比べる。
# 命令数が要るときは test-qemu-instcount-gate に MILESTONE として渡すこと:
#   make test-qemu-instcount-gate MILESTONE=test/lisp/qemu_boot_fb_scroll_instcount.lisp
# このターゲット単体はプラグイン無しで走り、**巻き上げの見た目が変わって
# いないこと**(格子を term-read-cell で読み返す検査)だけを見る
test-qemu-fb-scroll-instcount:
	$(MAKE) test-qemu-milestone MILESTONE=test/lisp/qemu_boot_fb_scroll_instcount.lisp

# [性能測定] **VRAM への書き/読みは、ふつうのメモリより実時間で遅いのか**
# (documents/vram-cost-probe.md)。影バッファを作る前にその前提を確かめる台本で、
# **この 1 本だけは実時間を主要な計器に使う**(規則 9 の例外。宣言は上記文書)。
# 比較用の計測専用で閾値は置かないので test-qemu-all には入れない。
# このターゲット単体はプラグイン無しで走り、**時間とばらつき**を出す。
# 命令数が要るときは test-qemu-instcount-gate に MILESTONE として渡すこと:
#   make test-qemu-instcount-gate MILESTONE=test/lisp/qemu_boot_vram_cost_probe.lisp
test-qemu-vram-cost-probe:
	$(MAKE) test-qemu-milestone EXTRA_CFLAGS=-DISIKIOS_VRAM_PROBE \
	  MILESTONE=test/lisp/qemu_boot_vram_cost_probe.lisp

# [検出器] **boot allocator が起動時に取った延べバイト数**に上限を置く。
# VRAM の計器(上)は画面 1 面ぶん 4,096,000 バイトを取るので、
# **既定ビルドでそれが戻ってきていないこと**をここが見張る
# (台本の冒頭に経緯がある)。既定ビルドで走らせること —— つまり
# EXTRA_CFLAGS を渡さない。**数字そのものも #boot-alloc の行に出る**
test-qemu-boot-alloc-used:
	$(MAKE) test-qemu-milestone MILESTONE=test/lisp/qemu_boot_boot_alloc_used.lisp

# 決定論的実行モード(-icount)での計測(documents/performance-measurement.md
# 参照)。1命令ごとに仮想時間を進めるため、ホストの実行速度と無関係に常に
# 同じ結果が再現される。ただしI/Oが絡む大きなワークロード(IDE PIO読み込み等)
# は実時間で非常に遅くなる(実測: 通常運転なら数秒で終わるN=1,000,000の
# JITループが3分強かかった)ため、小規模な決定論的A/B比較に用途を限定する
# こと。マルチスレッドTCGと非互換なのでaccelも合わせて上書きする
ICOUNT_SHIFT ?= 7

# 使い方: make test-qemu-icount MILESTONE=test/lisp/qemu_boot_xxx.lisp
# [QEMU_DISK_IMG=...] [ICOUNT_SHIFT=N]
test-qemu-icount:
	$(MAKE) test-qemu-milestone QEMU_EXTRA_FLAGS="-accel tcg,thread=single -icount shift=$(ICOUNT_SHIFT)"
