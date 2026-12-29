#ifndef _VRAM_PROBE_H_
#define _VRAM_PROBE_H_

#include "types.h"
#include "framebuffer.h"

/*
 * [計測専用] VRAM への書き/読みが、ふつうのメモリ(システム RAM)に対して
 * **実時間で**どれだけ遅いのかを測る計器。
 *
 * 何のために要るか: `documents/vram-cost-probe.md`。
 * 影バッファ(system RAM の影へ描き、変わった矩形だけ VRAM へ流す)の前提は
 * 「VRAM への書きが RAM より実時間で遅い」ことだが、**そこは未検証**である。
 * 命令数ではキャッシュ RAM への書きと VRAM への書きを区別できないので、
 * **この計器だけは実時間を主要な計器に使う**(規則 9 の例外。宣言は上記文書)。
 *
 * **登録は os_bootstrap の後の層で行う**(terminal.h と同じ理由。#216)。
 * 小さいヒープの試験は os_bootstrap しか呼ばないので、SMALL_HEAP_SIZE の
 * 掃引し直しが要らない。
 *
 * ## ISIKIOS_VRAM_PROBE を立てたときだけ中身がある
 *
 * **既定のビルドでは 1 バイトも取らず、組み込み関数も 1 つも増えない**
 * (下の 2 つが空の関数になる)。影バッファは作らないと決めたので、
 * 計器のために boot allocator から 4,096,000 バイトを取り続ける理由が無い。
 * 消さずに残しているのは、**実機で測り直す必要が残っている**ためである
 * (TCG はキャッシュ属性を模擬しないので、実機では答えが変わりうる)。
 *
 * 切り替えは ISIKIOS_ALLOC_AUDIT と同じ EXTRA_CFLAGS 経由:
 *
 *     make test-qemu-vram-cost-probe
 *
 * EXTRA_CFLAGS は BUILD_FLAG_SIGNATURE に入っているので、**付け外ししたのに
 * 古いバイナリを測る事故**が起きない。
 */

/**
 * 比較用の RAM 領域を boot allocator から確保し、画面の寸法を控える。
 *
 * **os_boot_alloc_finalize より前に呼ぶこと。** 以後は boot allocator が
 * 使えなくなる(runtime.h の注記)。確保する大きさは VRAM と**同じ**
 * (height * pixels_per_scanline * 4 バイト)で、1280x800 なら 4,096,000 バイト。
 * 影バッファを本当に作ったときの memory の費用そのものなので、
 * ここで取っておくのは予行でもある。
 *
 * 取れなかった場合は何もしない(計器が 0 を返すので、台本側が気づく)。
 *
 * **ISIKIOS_VRAM_PROBE が無ければ何もしない**(1 バイトも取らない)。
 *
 * @param fb 物理フレームバッファ(initialize_virtual_buffers の戻り値)
 */
void os_vram_probe_reserve(frame_buffer *fb);

/**
 * 計器の組み込み関数を登録する。os_bootstrap より**後**に呼ぶこと。
 *
 * **ISIKIOS_VRAM_PROBE が無ければ何もしない**(組み込み関数は 1 つも増えない)。
 */
void os_register_vram_probe(void);

#endif
