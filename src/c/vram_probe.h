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
 * @param fb 物理フレームバッファ(initialize_virtual_buffers の戻り値)
 */
void os_vram_probe_reserve(frame_buffer *fb);

/**
 * 計器の組み込み関数を登録する。os_bootstrap より**後**に呼ぶこと。
 */
void os_register_vram_probe(void);

#endif
