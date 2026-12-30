//------------------------------------------------------------------------------
// SPDX-License-Identifier: Apache-2.0
// SPDX-FileType: SOURCE
// SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
//------------------------------------------------------------------------------

/*
 * openfpgaOS string functions for OS files that do not include musl's
 * string.h
 */

#ifndef OFOS_STRING_H
#define OFOS_STRING_H

#include <stdint.h>
#include <stddef.h>

/* memset, memcpy and memmove are the word-wise routines of hal/fast_mem.S.
 * This header used to define them again as byte loops, and every file that
 * included it got those instead: sys_mmap2 cleared a new heap one byte at a
 * time (3.7 s at the start of Half-Life), and so did sys_brk, the loader's
 * .bss clear and the copy out of the file cache on every read(). */
void *memset(void *s, int c, size_t n);
void *memcpy(void *dst, const void *src, size_t n);
void *memmove(void *dst, const void *src, size_t n);

static inline int memcmp(const void *a, const void *b, size_t n) {
    const uint8_t *pa = (const uint8_t *)a;
    const uint8_t *pb = (const uint8_t *)b;
    while (n--) {
        if (*pa != *pb) return *pa - *pb;
        pa++; pb++;
    }
    return 0;
}

static inline size_t strlen(const char *s) {
    const char *p = s;
    while (*p) p++;
    return (size_t)(p - s);
}

static inline char *strncpy(char *dst, const char *src, size_t n) {
    size_t i;
    for (i = 0; i < n && src[i]; i++)
        dst[i] = src[i];
    for (; i < n; i++)
        dst[i] = '\0';
    return dst;
}

#endif /* OFOS_STRING_H */
