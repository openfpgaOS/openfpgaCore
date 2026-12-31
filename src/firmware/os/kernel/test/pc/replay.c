/*
 * replay.c -- replay a recorded session of app memory requests against the
 * real allocator (extracted.inc, see extract.sh).
 *
 * The trace comes from an os.bin built with -DOF_MMAP_TRACE, one line per
 * call on the console:
 *   ~T <mmap_bottom> <brk>         arena set up for the app
 *   ~M <len> <result> <bottom> <brk>   mmap; result is what the traced OS gave
 *   ~U <base>                      munmap
 * Lines may carry a prefix (the simulator writes "U[cycle] " first) and other
 * console text may sit before the '~' on the same line.
 *
 *   ./replay trace.txt [-v]
 *
 * Reports the first request that fails here, with a map of the arena, and at
 * the end the number of failures.  The traced addresses are only keys: each
 * block gets whatever address this allocator build hands out.
 */
#define _GNU_SOURCE
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>

#define ENOMEM 12
#define EINVAL 22
#define EFAULT 14
#define ARENA_BASE 0x10400000u
#define ARENA_SIZE 0x03c00000u

static uintptr_t current_brk;
static uintptr_t brk_base;
static uintptr_t mmap_bottom;
static int g_quiet = 1;
#define of_term_printf(...) do { if (!g_quiet) printf("  [kernel] " __VA_ARGS__); } while (0)

#include "host_stubs.h"
#include "extracted.inc"

#define MAXLIVE 16384
static struct { unsigned key; uintptr_t got; unsigned len; } live[MAXLIVE];
static int nlive;

static int cmp_slot(const void *a, const void *b)
{
    const mmap_slot_t *x = a, *y = b;
    return x->base < y->base ? -1 : x->base > y->base;
}

static void arena_map(void)
{
    static mmap_slot_t s[MMAP_SLOTS];
    int n = 0;
    for (int i = 0; i < MMAP_SLOTS; i++)
        if (mmap_slots[i].base)
            s[n++] = mmap_slots[i];
    qsort(s, n, sizeof s[0], cmp_slot);
    uintptr_t glo = mmap_low_top ? mmap_low_top : current_brk;
    printf("  brk %08lx, low zone %08lx..%08lx, high zone from %08lx, gap %lu KB, %d regions\n",
           (unsigned long)current_brk, (unsigned long)mmap_low_base, (unsigned long)mmap_low_top,
           (unsigned long)mmap_bottom, (unsigned long)(mmap_bottom - glo) / 1024, n);
    /* Print runs: big regions one by one, small live ones summed. */
    unsigned long small_live = 0, small_free = 0; int small_n = 0;
    for (int i = 0; i <= n; i++) {
        int big = i < n && s[i].len >= 512 * 1024;
        if ((big || i == n) && small_n) {
            printf("    ... %d small regions: %lu KB live, %lu KB free\n",
                   small_n, small_live / 1024, small_free / 1024);
            small_live = small_free = 0; small_n = 0;
        }
        if (i == n) break;
        if (big)
            printf("    %08lx %7lu KB %s\n", (unsigned long)s[i].base,
                   (unsigned long)s[i].len / 1024, s[i].free ? "free" : "LIVE");
        else {
            small_n++;
            if (s[i].free) small_free += s[i].len; else small_live += s[i].len;
        }
    }
}

int main(int argc, char **argv)
{
    if (argc < 2) { fprintf(stderr, "usage: replay trace.txt [-v]\n"); return 2; }
    int verbose = argc > 2;
    FILE *f = fopen(argv[1], "r");
    if (!f) { perror(argv[1]); return 2; }
    if (mmap((void *)(uintptr_t)ARENA_BASE, ARENA_SIZE, PROT_READ | PROT_WRITE,
             MAP_PRIVATE | MAP_ANONYMOUS | MAP_FIXED, -1, 0) == MAP_FAILED) {
        perror("mmap arena"); return 2;
    }
    /* REPLAY_LOAN=1: let the file cache lend what the OS lets it lend
     * (all but 512 KB of its 4 MB).  The arena mapping covers the cache. */
    if (getenv("REPLAY_LOAN"))
        host_loan_limit = HOST_LOAN_SIZE - 512u * 1024u;
    char line[512];
    long nm = 0, nu = 0, fails = 0, traced_fails = 0;
    unsigned long peak = 0, cur = 0, loan_calls = 0, loan_kb = 0, nlev = 0, nlent = 0;
    while (fgets(line, sizeof line, f)) {
        char *p = strchr(line, '~');
        if (!p) { if (host_loan_limit && !strncmp(line, "# level", 7)) { nlev++; if (host_loan_bytes) nlent++; if (getenv("REPLAY_LEVELS")) printf("%5lu KB lent at %s", (unsigned long)host_loan_bytes / 1024, line); } continue; }
        unsigned a, b, c, d;
        if (sscanf(p, "~T %x %x", &a, &b) == 2) {
            memset(mmap_slots, 0, sizeof mmap_slots);
            mmap_slots_used = 0; mmap_slots_hi = 0; mmap_zone_reset();
            mmap_loan_reset(); mmap_purge_reset(); mmap_stats_reset();
            mmap_bottom = a; brk_base = current_brk = b; nlive = 0; cur = 0;
#ifdef REPLAY_RESET
            REPLAY_RESET();
#endif
        } else if (sscanf(p, "~M %x %x %x %x", &a, &b, &c, &d) == 4) {
            nm++;
            if (!mmap_bottom) {     /* no ~T line: the first carve tells the top */
                mmap_bottom = ((int)b < 0 && (int)b > -4096) ? c : b + ((a + 4095u) & ~4095u);
                brk_base = current_brk = d;
            }
            if (d > current_brk) current_brk = d;      /* brk as the app had it */
            long r = sys_mmap2(0, (long)a, 0, 0, -1, 0);
            if ((int)b < 0 && (int)b > -4096) traced_fails++;
            if (r < 0) {
                fails++;
                if (fails == 1 || verbose) {
                    printf("FAIL #%ld: request %u KB (call %ld), live %lu KB\n",
                           fails, a / 1024, nm, cur / 1024);
                    g_quiet = 0; sys_mmap2(0, (long)a, 0, 0, -1, 0); g_quiet = 1;
                    arena_map();
                }
                continue;
            }
            if ((int)b < 0 && (int)b > -4096) continue;  /* traced OS failed, app saw NULL */
            if (nlive < MAXLIVE) { live[nlive].key = b; live[nlive].got = (uintptr_t)r; live[nlive].len = a; nlive++; }
            cur += a; if (cur > peak) peak = cur;
            if (host_loan_limit && mmap_in_loan((uintptr_t)r)) { loan_calls++; loan_kb += a / 1024; }
        } else if (sscanf(p, "~U %x", &a) == 1) {
            nu++;
            for (int i = nlive - 1; i >= 0; i--)
                if (live[i].key == a) {
                    sys_munmap((long)live[i].got, (long)live[i].len);
                    cur -= live[i].len;
                    live[i] = live[--nlive];
                    break;
                }
        }
    }
    printf("%ld mmap, %ld munmap, peak live %lu KB, failures here %ld (traced OS: %ld)\n",
           nm, nu, peak / 1024, fails, traced_fails);
    if (host_loan_limit)
        printf("borrowed from the file cache: peak %lu KB, now %lu KB, %lu requests (%lu KB) served from it\n",
               (unsigned long)mmap_loan_peak / 1024, (unsigned long)host_loan_bytes / 1024, loan_calls, loan_kb);
    if (host_loan_limit)
        printf("level changes that begin with memory lent: %lu of %lu\n", nlent, nlev);
    if (verbose) arena_map();
    return fails ? 1 : 0;
}
