/* SPDX-License-Identifier: Apache-2.0 */
/* Host test of input.c: keyboards, mice and pads in any slot of the dock. run_input_test.sh builds it. */
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>
#include "input.h"
#include "regs.h"
#include "snac.h"
#include "analogizer.h"
#include "ps2.h"

static of_analogizer_state_t az;
void of_analogizer_refresh(void) {}
const of_analogizer_state_t *of_analogizer_get_state(void) { return &az; }
int snac_is_active(void) { return 0; }
void snac_irq_ack(void) {}
void snac_poll_if_due(uint32_t us) { (void)us; }
snac_controller_t snac_read_state(int p) { (void)p; return (snac_controller_t){0}; }
uint32_t of_timer_get_ms(void) { return 0; }
static int ps2_on, ps2_reports; static uint32_t pk[3], pm[3];
int ps2_service(uint32_t now) { (void)now; if (!ps2_reports) return 0; ps2_reports--; pm[0]++; return 1; }
void ps2_tick(uint32_t now) { (void)now; }
int ps2_active(void) { return ps2_on; }
int ps2_slot(int p, uint32_t *k, uint32_t *j, uint32_t *t) {
    uint32_t *w = p == 2 ? pk : pm;
    if (!ps2_on) return 0;
    *k = w[0]; *j = w[1]; *t = w[2]; return 1;
}
extern of_input_state_t of_input_states[];
static int ok, bad;
static void check(int c, const char *w, int a, int b) { if (c) ok++; else { bad++; printf("FAIL %s (%d, %d)\n", w, a, b); } }
static void slot(int n, uint32_t k, uint32_t j, uint32_t t) { INPUT_SLOT_KEY(n) = k; INPUT_SLOT_JOY(n) = j; INPUT_SLOT_TRIG(n) = t; }
static void fresh(void) {
    for (int i = 0; i < 4; i++) { slot(i, 0, 0, 0); INPUT_SLOT_INFO(i) = INPUT_SLOT_INFO_PRESENT | ((i & 1) ? 0 : INPUT_SLOT_INFO_IRQ_EN); }
    INPUT_IRQ_MASK = 5; INPUT_STATUS = INPUT_STATUS_FIFO_EMPTY;
    of_input_init(); of_input_poll(); of_mouse_state_t m; of_input_read_mouse_state(&m);
}
#define KB(mod) (0x40000000u | (mod))
#define MS(n)   (0x50000000u | (n))
static int down(int u) { return of_input_get_keyboard_state()->keys[u >> 5] >> (u & 31) & 1; }

int main(void) {
    if (mmap((void *)0x40000000ul, 0x100000, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_FIXED, -1, 0) == MAP_FAILED) return 2;
    of_mouse_state_t m;
    for (int a = 0; a < 4; a++) for (int b = 0; b < 4; b++) if (a != b) {       /* keyboard in a, mouse in b, a pad in the next free slot */
        int c = 0; while (c == a || c == b) c++;
        fresh();
        slot(a, KB(2), 0x1A000000, 0); slot(b, MS(1), 0, 0); slot(c, 0x20000010, 0, 0); of_input_poll(); of_input_read_mouse_state(&m);
        slot(b, MS(2), 1 << 16 | 5, 0xFD); of_input_poll(); of_input_read_mouse_state(&m);
        check(of_input_get_keyboard_state()->present && down(0x1A) && of_input_get_keyboard_state()->modifiers == 2, "keyboard", a, b);
        check(m.present && m.dx == 5 && m.dy == -3 && m.buttons == 1 && m.buttons_pressed == 1, "mouse", a, b);
        check(of_input_states[0].buttons == 0x10 && of_input_states[1].buttons == 0, "pad is player 1", a, b);
        of_input_poll(); of_input_read_mouse_state(&m); check(m.dx == 0 && m.buttons == 1 && !m.buttons_pressed, "a report counts once", a, b);
        slot(b, MS(3), 0x0404, 0); INPUT_STATUS = INPUT_STATUS_PENDING; INPUT_FIFO_DATA1 = 0x01000000u | (uint32_t)b << 16; of_input_irq_service();
        INPUT_STATUS = INPUT_STATUS_FIFO_EMPTY; slot(b, MS(4), 0x0101, 0); of_input_poll(); of_input_read_mouse_state(&m);
        check(m.dx == 10 && !m.buttons && m.buttons_released == 1, "interrupt and poll", a, b);
        slot(a, 0, 0, 0); of_input_poll(); check(!of_input_get_keyboard_state()->present && !down(0x1A), "keyboard gone", a, b);
        slot(b, 0, 0, 0); of_input_poll(); of_input_read_mouse_state(&m); check(!m.present && m.dx == 0, "mouse gone", a, b);
    }
    fresh();                                                                    /* a keyboard with two parts, a mouse with a keyboard part */
    slot(0, KB(1), 0x04050607, 0x0809); slot(1, KB(0x20), 0x0A040000, 0); slot(2, KB(0), 0, 0); slot(3, MS(1), 0, 0); of_input_poll();
    const of_keyboard_state_t *k = of_input_get_keyboard_state();
    check(k->modifiers == 0x21 && down(4) && down(9) && down(10) && k->report_keys[5] == 9 && k->keys_pressed[0] == 0x7F0, "several keyboards", 0, 0);
    slot(0, KB(0), 0x04000000, 0); of_input_poll(); check(down(4) && !down(9) && k->keys_released[0] == 0x3E0, "one of them lets go", 0, 0);
    check(of_input_states[0].buttons == 0 && of_input_states[1].buttons == 0, "keyboards press no pad buttons", 0, 0);
    fresh(); slot(0, 0x30000001, 0x80808080, 0); slot(1, 0x20000002, 0, 0); of_input_poll();
    check(of_input_states[0].buttons == 1 && of_input_states[1].buttons == 2, "two pads as before", 0, 0);
    fresh(); slot(1, 0x20000002, 0, 0); of_input_poll(); check(!of_input_states[0].buttons && of_input_states[1].buttons == 2, "only player 2 as before", 0, 0);
    fresh(); ps2_on = 1; pk[0] = KB(1); pk[1] = 0x1A000000; pm[0] = MS(0); pm[1] = 0x0102;       /* PS/2 and dock together */
    slot(2, KB(2), 0x04000000, 0); slot(3, MS(1), 0, 0); of_input_poll(); of_input_read_mouse_state(&m);
    ps2_reports = 3; slot(3, MS(2), 10, 0); of_input_poll(); of_input_read_mouse_state(&m);
    check(k->modifiers == 3 && down(0x1A) && down(4) && m.dx == 19, "PS/2 and dock at once", m.dx, 0);
    printf("=== Results: %d passed, %d failed ===\n", ok, bad);
    return bad != 0;
}
