//------------------------------------------------------------------------------
// SPDX-License-Identifier: Apache-2.0
// SPDX-FileType: SOURCE
// SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
//------------------------------------------------------------------------------

/* The link port (link_gba.v), seen from this program. */
#ifndef PORT_H
#define PORT_H
#include <stdint.h>

#ifdef HOST_TEST
uint32_t link_rd(int reg);
void     link_wr(int reg, uint32_t v);
uint32_t time_us(void);
#else
#include "of.h"
#define LINK_REG(n) (((volatile uint32_t *)0x4D000000)[n])
static inline uint32_t link_rd(int reg)             { return LINK_REG(reg); }
static inline void     link_wr(int reg, uint32_t v) { LINK_REG(reg) = v; }
static inline uint32_t time_us(void)                { return of_time_us(); }
#endif

enum { CTRL, TX, RX };
#define C_ENABLE  0x01u
#define C_RESET   0x02u
#define C_MASTER  0x04u
#define C_SD      0x08u         /* data on SD */
#define C_SPEAK   0x10u         /* this side drives SD */
#define S_RX      (1u << 5)
#define S_GBA     (1u << 8)
#define S_CABLE   (1u << 9)
#define S_SI      (1u << 10)
#define S_SD      (1u << 11)
#define S_LEFT(s) ((s) >> 16 & 63u)

static inline void wait_us(uint32_t us)
{
    uint32_t t0 = time_us();
    while (time_us() - t0 < us) { }
}
#endif
