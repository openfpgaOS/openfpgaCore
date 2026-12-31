//------------------------------------------------------------------------------
// SPDX-License-Identifier: Apache-2.0
// SPDX-FileType: SOURCE
// SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
//------------------------------------------------------------------------------

/* One word both ways, highest bit first. The clock rests high, bits change on its fall and the console takes ours on
 * its rise. Right after the last rise the console's line goes high for "not ready", so its bit is read before the rise.
 * The chip's SPI block reads later than that: with it the last bit of every word was 1.
 * An interrupt in between only makes the clock longer.
 * Needs: CLOCK(level), OUT(level), IN(), HALF() to wait for half a bit. */
static inline __attribute__((always_inline)) uint32_t exchange(uint32_t word)
{
    for (int i = 0; i < 32; i++) {
        OUT(word >> 31);
        CLOCK(0);
        HALF();
        word = word << 1 | (uint32_t)IN();
        CLOCK(1);
        HALF();
    }
    return word;
}
