//------------------------------------------------------------------------------
// SPDX-License-Identifier: Apache-2.0
// SPDX-FileType: SOURCE
// SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
//------------------------------------------------------------------------------

/*
 * CRAM0 is shared: the bridge's writes are dropped while the CPU owns it, and
 * CPU accesses fail while the bridge owns it.  Check that saves and async file
 * reads never overlap, using the real file.c and save.c.
 *
 * The model advances on every register access.  CRAM0 is mapped at its target
 * address and unmapped from the CPU while the bridge owns it, so a misplaced
 * CPU access is caught and counted.
 */

#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

#include "build/file.c"
#include "build/save.c"

/* ---- bridge model --------------------------------------------------- */

#define CELLS 64
static struct { uint32_t addr; uint32_t value; } cells[CELLS];
static uint64_t now;                    /* cycles */
static uint8_t *cram0;                  /* bridge's view, never protected */
static int cpu_mapped, cpu_violations;
static int dma_active, dma_hang;
static uint32_t dma_src, dma_dst, dma_left, dma_dropped;
static uint32_t status = DS_STATUS_READY | DS_STATUS_WR_IDLE, status_shown;

static volatile uint32_t *cell(uint32_t addr) {
    for (int i = 0; i < CELLS; i++) {
        if (cells[i].addr == addr || cells[i].addr == 0) {
            cells[i].addr = addr;
            return &cells[i].value;
        }
    }
    abort();
}

#define ADDR_OF(reg) ({ capture = 1; (void)(reg); capture = 0; captured; })
static int capture;
static uint32_t captured;

static uint8_t file_byte(uint32_t off) { return (uint8_t)(off * 7u + (off >> 8) + 3u); }

static uint32_t a_status, a_command, a_offset, a_bridge, a_length, a_mode, a_lo, a_hi;

static void map_cpu(int on) {
    if (on == cpu_mapped)
        return;
    mprotect((void *)(uintptr_t)CRAM0_BASE, CRAM_SIZE, on ? PROT_READ | PROT_WRITE : PROT_NONE);
    cpu_mapped = on;
}

static void on_segv(int sig, siginfo_t *si, void *ctx) {
    (void)sig; (void)ctx;
    uintptr_t a = (uintptr_t)si->si_addr;
    if (a < CRAM0_BASE || a >= CRAM0_BASE + CRAM_SIZE) {
        static const char msg[] = "unexpected fault\n";
        (void)!write(2, msg, sizeof msg - 1);
        _exit(2);
    }
    if (*cell(a_mode) != CRAM0_MODE_CPU)
        cpu_violations++;
    map_cpu(1);
}

volatile uint32_t *mock_reg(uint32_t addr) {
    static volatile uint32_t scratch;
    if (capture) { captured = addr; return &scratch; }

    now += 20;
    int cpu_owns = *cell(a_mode) == CRAM0_MODE_CPU;
    map_cpu(cpu_owns);

    if (*cell(a_status) != status_shown)        /* software wrote it: W1C */
        status &= ~(*cell(a_status) & DS_STATUS_IRQ_PENDING);

    if (*cell(a_command)) {
        *cell(a_command) = 0;
        status &= ~(DS_STATUS_ACK | DS_STATUS_DONE | DS_STATUS_READY | DS_STATUS_WR_IDLE);
        status |= DS_STATUS_ACK;
        dma_active = 1;
        dma_src = *cell(a_offset);
        dma_dst = *cell(a_bridge) - CRAM0_BRIDGE;
        dma_left = *cell(a_length);
        dma_dropped = 0;
    }
    if (dma_active && !dma_hang) {
        for (int i = 0; i < 16 && dma_left; i++, dma_left--) {
            if (cpu_owns) dma_dropped++;
            else cram0[dma_dst] = file_byte(dma_src);
            dma_dst++; dma_src++;
        }
        if (!dma_left) {
            dma_active = 0;
            status |= DS_STATUS_DONE | DS_STATUS_READY | DS_STATUS_WR_IDLE | DS_STATUS_IRQ_PENDING;
        }
    }
    *cell(a_status) = status_shown = status;
    *cell(a_lo) = (uint32_t)now;
    *cell(a_hi) = (uint32_t)(now >> 32);
    return cell(addr);
}

/* ---- stubs ---------------------------------------------------------- */

uint32_t g_cpu_freq_hz = 100000000u;

const of_disk_driver_t *of_disk_active(void) { return &of_disk_bridge; }
int of_disk_read(uint32_t s, uint32_t o, void *d, uint32_t n) { return bridge_read_impl(s, o, d, n); }
void of_term_printf(const char *fmt, ...) { (void)fmt; }
void of_cache_flush_dcache(void) {}
void of_timer_delay_us(uint32_t us) { now += us * 100u; }

/* ---- tests ---------------------------------------------------------- */

#define LEN   8192u
#define SAVE  4096u
static uint8_t *dest = (uint8_t *)0x10100000;
static uint8_t save_in[SAVE], save_out[SAVE];
static int failures, callbacks, callback_result;

#define CHECK(c) do { if (!(c)) { failures++; printf("  FAIL line %d: %s\n", __LINE__, #c); } } while (0)

static void done_cb(int token, int result) { (void)token; callbacks++; callback_result = result; }

static int dest_ok(uint32_t off) {
    for (uint32_t i = 0; i < LEN; i++)
        if (dest[i] != file_byte(off + i)) return 0;
    return 1;
}

static void begin(const char *name, int timer) {
    printf("%s\n", name);
    memset(&async_state, 0, sizeof async_state);
    bridge_warmed = 1;
    dma_active = dma_hang = 0;
    status = DS_STATUS_READY | DS_STATUS_WR_IDLE;
    cpu_violations = callbacks = 0;
    callback_result = 99;
    memset(dest, 0, LEN);
    TIMER_CTRL = timer ? TIMER_CTRL_ENABLE : 0;
    of_save_init();
}

static void save_round_trip(void) {
    CHECK(of_nvslot_write(10, save_in, 0, SAVE) == (int)SAVE);
    memset(save_out, 0, SAVE);
    CHECK(of_nvslot_read(10, save_out, 0, SAVE) == (int)SAVE);
    CHECK(!memcmp(save_in, save_out, SAVE));
}

static void finish_async(void) {
    for (int i = 0; i < 100000 && async_state.active; i++)
        of_file_async_tick();
    CHECK(!async_state.active);
}

int main(void) {
    int fd = memfd_create("cram0", 0);
    if (fd < 0 || ftruncate(fd, CRAM_SIZE)) return 2;
    cram0 = mmap(0, CRAM_SIZE, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    void *cpu = mmap((void *)(uintptr_t)CRAM0_BASE, CRAM_SIZE, PROT_NONE,
                     MAP_SHARED | MAP_FIXED_NOREPLACE, fd, 0);
    void *sdram = mmap((void *)0x10000000, 0x200000, PROT_READ | PROT_WRITE,
                       MAP_PRIVATE | MAP_ANONYMOUS | MAP_FIXED_NOREPLACE, -1, 0);
    if (cram0 == MAP_FAILED || cpu == MAP_FAILED || sdram == MAP_FAILED) return 2;
    struct sigaction sa = { .sa_sigaction = on_segv, .sa_flags = SA_SIGINFO };
    sigaction(SIGSEGV, &sa, 0);

    a_status = ADDR_OF(DS_STATUS);      a_command = ADDR_OF(DS_COMMAND);
    a_offset = ADDR_OF(DS_SLOT_OFFSET); a_bridge = ADDR_OF(DS_BRIDGE_ADDR);
    a_length = ADDR_OF(DS_LENGTH);      a_mode = ADDR_OF(CRAM0_MODE);
    a_lo = ADDR_OF(SYS_CYCLE_LO);       a_hi = ADDR_OF(SYS_CYCLE_HI);
    for (uint32_t i = 0; i < SAVE; i++) save_in[i] = (uint8_t)(i * 13u + 5u);

    for (int timer = 0; timer < 2; timer++) {
        begin(timer ? "save while a read is in flight (timer on)"
                    : "save while a read is in flight (timer off)", timer);
        CHECK(of_file_read_async(4, 512, dest, LEN, done_cb) >= 0);
        CHECK(dma_active || *cell(a_command));
        save_round_trip();
        finish_async();
        CHECK(dma_dropped == 0);
        CHECK(callbacks == 1 && callback_result == 0);
        CHECK(dest_ok(512));
        CHECK(of_file_async_poll() == 1);       /* completion still reported */
        CHECK(of_file_async_poll() == 0);
        CHECK(cpu_violations == 0);
    }

    begin("save open across a read, closed before its copy", 1);
    of_save_begin_cpu();
    CHECK(of_file_read_async(4, 1024, dest, LEN, done_cb) >= 0);
    while (async_state.active && !async_state.copy_pending)
        of_file_async_tick();
    CHECK(async_state.copy_pending);
    of_save_end_cpu();                          /* bridge owns CRAM0 again */
    finish_async();
    CHECK(callbacks == 1 && dest_ok(1024));
    CHECK(cpu_violations == 0);
    CHECK(CRAM0_MODE == CRAM0_MODE_BRIDGE);     /* borrowed and returned */

    begin("normal read while a copy is pending", 1);
    CHECK(of_file_read_async(4, 2048, dest, LEN, done_cb) >= 0);
    while (async_state.active && !async_state.copy_pending)
        of_file_async_tick();
    {
        uint8_t *other = dest + LEN;
        CHECK(of_file_read(4, 64, other, 256) == 0);
        int ok = 1;
        for (uint32_t i = 0; i < 256; i++) ok &= other[i] == file_byte(64 + i);
        CHECK(ok);
    }
    CHECK(callbacks == 1 && dest_ok(2048));
    CHECK(cpu_violations == 0);

    begin("read that never finishes", 1);
    CHECK(of_file_read_async(4, 0, dest, LEN, done_cb) >= 0);
    dma_hang = 1;
    uint64_t t0 = now;
    save_round_trip();
    CHECK(now - t0 < 3ull * 100000000ull);      /* bounded: about two seconds */
    CHECK(callbacks == 1 && callback_result == OF_ERR_TIMEOUT);
    dma_hang = 0;                               /* the host answers late */
    for (int i = 0; i < 10000; i++) of_file_async_tick();
    of_file_async_irq_service();
    CHECK(callbacks == 1);
    CHECK(cpu_violations == 0);

    begin("shutdown wipe does not wait", 1);
    CHECK(of_file_read_async(4, 0, dest, LEN, done_cb) >= 0);
    dma_hang = 1;
    t0 = now;
    of_save_security_wipe();
    CHECK(now - t0 < 100000u);

    printf(failures ? "%d FAILED\n" : "all passed\n", failures);
    return failures != 0;
}
