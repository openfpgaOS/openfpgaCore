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
    char line[512];
    long nm = 0, nu = 0, fails = 0, traced_fails = 0;
    unsigned long peak = 0, cur = 0;
    while (fgets(line, sizeof line, f)) {
        char *p = strchr(line, '~');
        if (!p) continue;
        unsigned a, b, c, d;
        if (sscanf(p, "~T %x %x", &a, &b) == 2) {
            memset(mmap_slots, 0, sizeof mmap_slots);
            mmap_slots_used = 0; mmap_slots_hi = 0; mmap_zone_reset();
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
    if (verbose) arena_map();
    return fails ? 1 : 0;
}
