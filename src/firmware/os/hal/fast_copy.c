//------------------------------------------------------------------------------
// SPDX-License-Identifier: Apache-2.0
// SPDX-FileType: SOURCE
// SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
//------------------------------------------------------------------------------

/*
 * The part of memcpy for pointers that are not both word-aligned.
 *
 * memcpy in fast_mem.S jumps here for 16 bytes or more.  Before, it copied
 * such a range one byte at a time, which costs four loads per word.  That
 * hurts most where a load is slow: the file layer copies every chunk out of
 * the uncached CRAM0 staging area, and a read() copies it out of the file
 * cache, to wherever the caller's buffer happens to start.
 *
 * Forward overlap with dest below src is allowed, as in fast_mem.S, because
 * memmove comes through memcpy for it: every load here is ahead of the
 * stores.
 *
 * Test: src/firmware/os/test/fast_mem (host and simulated CPU).
 */

#include <stdint.h>
#include <stddef.h>

void *memcpy(void *dst, const void *src, size_t n);

typedef uint32_t __attribute__((may_alias)) word_alias_t;

__attribute__((used, noinline))
void *memcpy_unaligned(void *dst, const void *src, size_t n) {
    uint8_t *d = (uint8_t *)dst;
    const uint8_t *s = (const uint8_t *)src;

    /* Callers pass 16 bytes or more, so the head (at most 3) fits. */
    while (((uintptr_t)d & 3u) && n) {
        *d++ = *s++;
        n--;
    }

    if (((uintptr_t)s & 3u) == 0) {
        if (n)
            memcpy(d, s, n);            /* both aligned: the word paths */
        return dst;
    }

    /* src is 1 to 3 bytes off.  Each dest word comes from two neighbouring
     * source words; both hold bytes of the range, so no word outside the
     * ones the range touches is read. */
    {
        unsigned down = (unsigned)((uintptr_t)s & 3u) * 8u;
        unsigned up = 32u - down;
        const word_alias_t *sw =
            (const word_alias_t *)((uintptr_t)s & ~(uintptr_t)3u);
        word_alias_t *dw = (word_alias_t *)d;
        size_t words = n >> 2;

        if (words) {
            uint32_t cur = *sw++;

            s += words << 2;
            n &= 3u;
            do {
                uint32_t next = *sw++;
                *dw++ = (cur >> down) | (next << up);
                cur = next;
            } while (--words);
            d = (uint8_t *)dw;
        }
    }

    while (n--)
        *d++ = *s++;
    return dst;
}
