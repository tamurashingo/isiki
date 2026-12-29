#include "vram_probe.h"
#include "runtime.h"
#include "interrupt.h"
#include "lisp.h"

#ifdef ISIKIOS_VRAM_PROBE

/* [計測専用] 設計の理由は vram_probe.h と documents/vram-cost-probe.md に書いてある。
 *
 * ## この計器が守らなければならないこと
 *
 * 1. **VRAM と RAM でループの本体が同じ関数であること。**
 *    別々に書くと -O1 が別々の命令列を出しうるので、「命令数は同じなのに
 *    時間だけ違う」という主張そのものが崩れる。`volatile UINT32 *` を
 *    引数で受けて noinline/noclone にしてあるのはそのためである
 *    (noclone が無いと GCC が呼び出し元ごとに特殊化した複製を作りうる)。
 * 2. **TSC を読む前に書きを外へ出し切ること。** 実機では VRAM への書きは
 *    書き合わせバッファに溜まりうるので、mfence を挟まないと
 *    「書いた時間」ではなく「命令を出した時間」を測ることになる。
 * 3. **区間の中で割り込みを止めること。** TSC は止まらないので、
 *    スケジューラが別プロセスへ渡っていった時間まで数えてしまう。
 *    PIT の tick は止まるが、実時間への換算は別に取る較正で行う。
 */

/** 物理フレームバッファの先頭(GOP の FrameBufferBase) */
static volatile UINT32 *g_probe_vram = 0;
/** 比較用の RAM 領域(boot allocator から。VRAM と同じ大きさ) */
static volatile UINT32 *g_probe_ram = 0;
/** 1 面ぶんの語数(= height * pixels_per_scanline)。これを超える n は切り詰める */
static UINT64 g_probe_words = 0;
/** 1 行あたりの語数(pixels_per_scanline)。字形の並びの飛び幅 */
static UINT32 g_probe_stride = 0;
/** 桁数・行数(字形の並びの折り返し) */
static UINT32 g_probe_cols = 0;
static UINT32 g_probe_rows = 0;

/** 読みの結果の捨て場。volatile にしておかないと -O1 が読みごと消す */
static volatile UINT64 g_probe_sink = 0;

void os_vram_probe_reserve(frame_buffer *fb) {
    UINT64 words = (UINT64)fb->height * (UINT64)fb->pixels_per_scanline;
    /* **os_boot_alloc_try を使う**(os_boot_alloc は枯渇時に停止する)。
       計器のために起動しなくなるのは本末転倒なので、取れなければ黙って諦める */
    void *p = os_boot_alloc_try(words * 4, 64);
    if (p == 0) {
        return;
    }
    g_probe_vram = fb->buffer;
    g_probe_ram = (volatile UINT32 *)p;
    g_probe_words = words;
    g_probe_stride = fb->pixels_per_scanline;
    g_probe_cols = fb->cols;
    g_probe_rows = fb->rows;
}

/**
 * TSC を読む。**前の書きを外へ出し切ってから読む。**
 * mfence はストアバッファと書き合わせバッファを流し、lfence は
 * rdtsc が前へ追い越すのを止める(Intel の推奨する並び)。
 */
static inline UINT64 probe_tsc(void) {
    UINT32 lo = 0, hi = 0;
    __asm__ __volatile__("mfence\n\tlfence\n\trdtsc"
                          : "=a"(lo), "=d"(hi)
                          :
                          : "memory");
    return ((UINT64)hi << 32) | (UINT64)lo;
}

/** 割り込みを止め、止める前の RFLAGS を返す */
static inline UINT64 probe_irq_save(void) {
    UINT64 flags = 0;
    __asm__ __volatile__("pushfq\n\tpopq %0\n\tcli" : "=r"(flags) : : "memory");
    return flags;
}

/** probe_irq_save が返した RFLAGS を戻す */
static inline void probe_irq_restore(UINT64 flags) {
    __asm__ __volatile__("pushq %0\n\tpopfq" : : "r"(flags) : "memory", "cc");
}

/* --- ループの本体。**VRAM と RAM で同じ実体が走る** --- */

static UINT64 __attribute__((noinline, noclone, used))
probe_fill_linear(volatile UINT32 *p, UINT64 n, UINT32 val) {
    UINT64 i = 0;
    while (i < n) {
        p[i] = val;
        i = i + 1;
    }
    return i;
}

static UINT64 __attribute__((noinline, noclone, used))
probe_read_linear(volatile UINT32 *p, UINT64 n) {
    UINT64 acc = 0;
    UINT64 i = 0;
    while (i < n) {
        acc = acc + (UINT64)p[i];
        i = i + 1;
    }
    return acc;
}

/**
 * **字形の並び**で書く。1 マスにつき 8 画素 x 16 行で、行をまたぐたびに
 * stride ぶん飛ぶ —— `framebuffer.c` の `draw_char` とまったく同じ順序である。
 *
 * これを測る理由: 影バッファの利得は「VRAM が遅いこと」だけでは出ない。
 * いまの描き直しはこの並びで書いており、影を使えば VRAM へは線形の memcpy
 * 1 本になる。**つまり差し引きで得になるかどうかは、この並びと線形の差が
 * RAM の 1 往復を上回るかで決まる**(documents/vram-cost-probe.md 判定 C)。
 *
 * 行が画面を超えたら先頭へ戻す(n を 1 面より大きく渡されても範囲外を
 * 書かないため。呼び出し側でも切り詰めているので通常は起きない)。
 */
static UINT64 __attribute__((noinline, noclone, used))
probe_fill_glyph(volatile UINT32 *p, UINT64 n, UINT32 stride,
                                UINT32 cols, UINT32 rows, UINT32 val) {
    UINT64 written = 0;
    UINT32 cell_row = 0;
    while (written < n) {
        UINT32 cell_col = 0;
        while (cell_col < cols && written < n) {
            UINT64 origin = (UINT64)cell_row * VBUF_GLYPH_HEIGHT * (UINT64)stride
                             + (UINT64)cell_col * VBUF_GLYPH_WIDTH;
            UINT32 y = 0;
            while (y < VBUF_GLYPH_HEIGHT) {
                volatile UINT32 *row = p + origin + (UINT64)y * (UINT64)stride;
                UINT32 x = 0;
                while (x < VBUF_GLYPH_WIDTH) {
                    row[x] = val;
                    x = x + 1;
                }
                y = y + 1;
            }
            written = written + (VBUF_GLYPH_WIDTH * VBUF_GLYPH_HEIGHT);
            cell_col = cell_col + 1;
        }
        cell_row = cell_row + 1;
        if (cell_row >= rows) {
            cell_row = 0;
        }
    }
    return written;
}

/**
 * 組み込み関数 %%VRAM-PROBE。(kind n) を受け、n 語ぶんの操作にかかった
 * TSC の差を返す。kind は
 *   0 = VRAM 線形書き / 1 = RAM 線形書き
 *   2 = VRAM 線形読み / 3 = RAM 線形読み
 *   4 = VRAM 字形書き / 5 = RAM 字形書き
 * で、**偶数が VRAM、奇数が RAM**(同じ case ラベルを共有するので、
 * 分岐の形まで VRAM と RAM で同一になる)。
 *
 * 領域が取れていなければ 0 を返す。**台本はこれを見て落ちること。**
 */
static lisp_val_t cc_vram_probe(lisp_val_t args, lisp_val_t env) {
    (void)env;
    if (g_probe_vram == 0 || g_probe_ram == 0) {
        return os_make_fixnum(0);
    }
    lisp_val_t kind_val = cc_car(args);
    lisp_val_t n_val = cc_car(cc_cdr(args));
    if ((kind_val & TAG_MASK) != TAG_FIXNUM || (n_val & TAG_MASK) != TAG_FIXNUM) {
        return os_make_fixnum(0);
    }
    UINT64 kind = os_fixnum_magnitude(kind_val);
    UINT64 n = os_fixnum_magnitude(n_val);
    if (n > g_probe_words) {
        n = g_probe_words;
    }
    /* **番地の決定は区間の外。** 中に入れると VRAM と RAM で分岐が割れる */
    volatile UINT32 *p = (kind & 1ULL) ? g_probe_ram : g_probe_vram;
    UINT32 stride = g_probe_stride;
    UINT32 cols = g_probe_cols;
    UINT32 rows = g_probe_rows;

    UINT64 flags = probe_irq_save();
    UINT64 t0 = probe_tsc();
    switch (kind) {
    case 0:
    case 1:
        probe_fill_linear(p, n, VBUF_COLOR_BG);
        break;
    case 2:
    case 3:
        g_probe_sink = probe_read_linear(p, n);
        break;
    case 4:
    case 5:
        probe_fill_glyph(p, n, stride, cols, rows, VBUF_COLOR_BG);
        break;
    default:
        break;
    }
    UINT64 t1 = probe_tsc();
    probe_irq_restore(flags);
    return os_make_fixnum(t1 - t0);
}

/**
 * 組み込み関数 %%VRAM-PROBE-INFO。(1 面の語数 1 行の語数 桁数 行数) を返す。
 * 解像度は起動時に GOP から得た実行時の値なので、**記録に残して
 * 導出と突き合わせられるようにする**(qemu_boot_fb_scroll_instcount.lisp と同じ作法)。
 *
 * **確保を 4 回する。** 1 つめを後ろの確保を跨いで保護する
 * (C の引数評価順に依存した入れ子は書かない。pitfalls 原則 4)。
 * fixnum は即値なので確保しない(cons だけが確保する)。
 */
static lisp_val_t cc_vram_probe_info(lisp_val_t args, lisp_val_t env) {
    (void)args;
    (void)env;
    lisp_val_t t3 = os_make_cons(os_make_fixnum(g_probe_rows), nil);
    GC_PROTECT(t3);
    lisp_val_t t2 = os_make_cons(os_make_fixnum(g_probe_cols), t3);
    GC_PROTECT(t2);
    lisp_val_t t1 = os_make_cons(os_make_fixnum(g_probe_stride), t2);
    GC_PROTECT(t1);
    return os_make_cons(os_make_fixnum(g_probe_words), t1);
}

/**
 * 組み込み関数 %%VRAM-PROBE-TSC-PER-TICK。PIT の tick k 回ぶんの TSC を数えて
 * 1 tick あたりの TSC を返す。**TSC から ms への換算はこの較正を通してしか
 * 書かない**(1 tick = 10ms。clock.c の TICKS_PER_SECOND = 100)。
 *
 * **割り込みを止めない。** PIT が入らないと tick が進まないためで、
 * ここだけは計器自身が割り込みに依存している。
 * 最初に tick の端まで待つのは、1 tick 目が端数になるのを避けるためである。
 */
static lisp_val_t cc_vram_probe_tsc_per_tick(lisp_val_t args, lisp_val_t env) {
    (void)env;
    UINT64 k = 20;
    lisp_val_t k_val = cc_car(args);
    if ((k_val & TAG_MASK) == TAG_FIXNUM && os_fixnum_magnitude(k_val) > 0) {
        k = os_fixnum_magnitude(k_val);
    }
    UINT64 edge = get_tick_counter();
    while (get_tick_counter() == edge) {
        /* tick の端まで待つ。get_tick_counter は別 TU の関数呼び出しなので
           (LTO は使っていない)、-O1 でもこのループは消えない */
    }
    UINT64 base = get_tick_counter();
    UINT64 t0 = probe_tsc();
    while ((get_tick_counter() - base) < k) {
    }
    UINT64 t1 = probe_tsc();
    return os_make_fixnum((t1 - t0) / k);
}

void os_register_vram_probe(void) {
    os_set_function(os_make_symbol("%%VRAM-PROBE"),
                     os_make_native_function((lisp_addr_t)(void *)cc_vram_probe), global_environment);
    os_set_function(os_make_symbol("%%VRAM-PROBE-INFO"),
                     os_make_native_function((lisp_addr_t)(void *)cc_vram_probe_info), global_environment);
    os_set_function(os_make_symbol("%%VRAM-PROBE-TSC-PER-TICK"),
                     os_make_native_function((lisp_addr_t)(void *)cc_vram_probe_tsc_per_tick), global_environment);
}

#else  /* ISIKIOS_VRAM_PROBE */

/* [既定のビルド] **1 バイトも取らず、組み込み関数も 1 つも増やさない。**
 *
 * 影バッファは作らないと決めた(documents/vram-cost-probe.md の結論)ので、
 * 計器が既定で boot allocator から 4,096,000 バイトを取り続ける理由が無い。
 * **それでも消さずに残してあるのは 2 つの理由からである:**
 *   1. **実機では測り直す必要が残っている。** TCG はゲストのキャッシュ属性
 *      (UC / WC / WB)を模擬しないので、実機では答えが変わりうる。
 *      そのとき計器が無いと作り直しになる
 *   2. この測定は**設計の方向を 1 つ閉じた記録**として価値がある
 *
 * 切り替えは ISIKIOS_ALLOC_AUDIT と同じ作法(EXTRA_CFLAGS 経由):
 *   make test-qemu-vram-cost-probe
 *   make test-qemu-instcount-gate EXTRA_CFLAGS=-DISIKIOS_VRAM_PROBE \
 *     MILESTONE=test/lisp/qemu_boot_vram_cost_probe.lisp
 *
 * EXTRA_CFLAGS は BUILD_FLAG_SIGNATURE に入っているので、**付け外ししたのに
 * 古いバイナリを測る事故**が起きない(declare-audit / alloc-audit と同じ理由)。
 *
 * 既定で 1 バイトも取らないことは `test/lisp/qemu_boot_boot_alloc_used.lisp` が
 * 見張っている(**上限を置いた検出器**なので、同じ族の確保が戻ってきたら落ちる)。
 */

void os_vram_probe_reserve(frame_buffer *fb) {
    (void)fb;
}

void os_register_vram_probe(void) {
}

#endif  /* ISIKIOS_VRAM_PROBE */
