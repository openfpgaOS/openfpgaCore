/*
 * test_mem.c -- host tests for what the OS does when an app runs out of memory:
 *
 *   - the loan zone: sys_mmap2 borrows from the OS file read cache;
 *   - the file cache with part of its storage lent out;
 *   - discardable blocks (api/of_mem.h, of_mem_cache_*);
 *   - OF_MEMORY_FID_INFO.
 *
 * Like test_mmap.c this runs the REAL code, lifted out of kernel/syscall.c by
 * extract.sh (allocator) and extract_cache.sh (file cache), at the target's
 * own addresses.
 *
 * Built twice:
 *   test_mem        the working tree
 *   test_mem_base   -DBASELINE, the allocator of a released OS (Makefile,
 *                   BASE_REV), for the before/after numbers.  The baseline
 *                   runs the scenarios that need no new call: [2] and [3].
 *
 * The shape of the failure in [2] is the one reported from the Pocket for
 * Quake II; the numbers that are given and the ones that are this test's own
 * construction are named there.  The traffic of [3] is synthetic.
 */
#define _GNU_SOURCE
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <errno.h>

#undef ENOMEM
#undef EINVAL
#undef EFAULT
#undef EIO
#define ENOMEM 12
#define EINVAL 22
#define EFAULT 14
#define EIO    5

/* ---- the machine ------------------------------------------------------- */

/* Pocket memory map (targets/pocket/target_platform.h). */
#define SDRAM_APP_BASE   0x10400000u
#define APP_ARENA_TOP    0x13A00000u    /* bottom of the app stack, no SoundFont */
#define FILE_CACHE_BASE  0x13B00000u
#define FILE_CACHE_SIZE  (4u * 1024u * 1024u)
#define FILE_CACHE_BLOCK_SIZE (32u * 1024u)
#define HOST_MAP_END     (FILE_CACHE_BASE + FILE_CACHE_SIZE)

/* End of the program image of the Quake II build that was at hand
 * (quake2-network.elf: .bss ends at 0x1106df78).  The arena of that game is
 * what lies between this and APP_ARENA_TOP: 41.57 MB. */
#define Q2_BRK           0x1106DF78u

/* A page for the app's discardable-block handles: the OS writes to them and
 * wants them inside SDRAM. */
#define HANDLE_PAGE      0x10380000u
#define HANDLE_PAGE_SIZE 0x00010000u

static uintptr_t current_brk;
static uintptr_t brk_base;
static uintptr_t mmap_bottom;

static int g_kernel_lines;
static int g_show_kernel;
#define of_term_printf(...) do { g_kernel_lines++; if (g_show_kernel) printf("    [kernel] " __VA_ARGS__); } while (0)

/* The allocator zeroes every region it hands out.  The stress runs allocate
 * hundreds of GB in total; they switch the zeroing of app memory off, and
 * only that (the tables are still cleared). */
static int g_skip_zero;
static void *host_memset(void *p, int v, size_t n)
{
    uintptr_t a = (uintptr_t)p;
    if (g_skip_zero && a >= SDRAM_APP_BASE && a < HOST_MAP_END)
        return p;
    return memset(p, v, n);
}
#define memset(p, v, n) host_memset((p), (v), (n))

#ifdef BASELINE
#include "extracted_base.inc"
#else
/* ---- the real file cache, with a file system behind it ------------------ */

#define OF_MEM_TYPES_ONLY
#include "../../../../api/of_mem.h"
#define OF_ERR_INVALID_PARAM (-3)

/* A file's content is a function of slot and offset, so every read can be
 * checked. */
static uint8_t file_byte(uint32_t slot, uint32_t off)
{
    uint32_t x = slot * 2654435761u + off * 40503u + (off >> 11);
    return (uint8_t)(x ^ (x >> 9));
}
#define FAKE_FILE_SIZE (48u * 1024u * 1024u)
static long g_file_reads, g_flush_calls;
static unsigned long g_flush_bytes;

static int of_file_read(uint32_t slot, uint32_t off, void *dst, uint32_t len)
{
    uint8_t *d = dst;
    g_file_reads++;
    for (uint32_t i = 0; i < len; i++)
        d[i] = file_byte(slot, off + i);
    return 0;
}
static int64_t of_file_size64(uint32_t slot) { (void)slot; return FAKE_FILE_SIZE; }
static void of_cache_flush_range(void *addr, uint32_t size)
{
    (void)addr;
    g_flush_calls++;
    g_flush_bytes += size;
}

#include "extracted_cache.inc"
#include "extracted.inc"
#endif

/* ---- helpers ------------------------------------------------------------ */

static int g_fail;
#define CHECK(c, ...) do { if (!(c)) { g_fail++; printf("  CHECK FAILED (line %d): ", __LINE__); printf(__VA_ARGS__); printf("\n"); } } while (0)

static void os_reset(uintptr_t brk, uintptr_t top)
{
    memset(mmap_slots, 0, sizeof mmap_slots);
    mmap_slots_used = 0;
    mmap_slots_hi = 0;
    mmap_zone_reset();
#ifndef BASELINE
    mmap_loan_reset();
    mmap_purge_reset();
    mmap_stats_reset();
    memset(io_cache, 0, sizeof io_cache);
    io_lru_counter = 0;
#endif
    brk_base = current_brk = brk;
    mmap_bottom = top;
}

static void *xmmap(unsigned long n)
{
    long r = sys_mmap2(0, (long)n, 0, 0, -1, 0);
    return r < 0 ? NULL : (void *)(uintptr_t)r;
}
static void xmunmap(void *p) { sys_munmap((long)(uintptr_t)p, 0); }

#define PG(n) (((unsigned long)(n) + 4095ul) & ~4095ul)
#define KB(n) ((unsigned long)(n) / 1024ul)

/* The test's own count of what is free in the arena (not the OS's). */
static void arena_census(unsigned long *total, unsigned long *largest)
{
    uintptr_t lo = mmap_low_top ? mmap_low_top : PG(current_brk);
    unsigned long gap = mmap_bottom > lo ? (unsigned long)(mmap_bottom - lo) : 0;
    unsigned long sum = gap, max = gap;
    for (int i = 0; i < MMAP_SLOTS; i++) {
        if (!mmap_slots[i].base || !mmap_slots[i].free)
            continue;
        if (mmap_slots[i].base >= FILE_CACHE_BASE)
            continue;                       /* borrowed memory is not the arena's */
        sum += mmap_slots[i].len;
        if (mmap_slots[i].len > max)
            max = mmap_slots[i].len;
    }
    *total = sum;
    *largest = max;
}

static unsigned long loan_now(void)
{
#ifdef BASELINE
    return 0;
#else
    return mmap_loan_top ? (unsigned long)(mmap_loan_top - FILE_CACHE_BASE) : 0;
#endif
}

static uint64_t rng_s;
static void rng_seed(uint64_t s) { rng_s = s * 0x9E3779B97F4A7C15ull + 0x1234567ull; }
static uint32_t rng(void)
{
    rng_s ^= rng_s << 13; rng_s ^= rng_s >> 7; rng_s ^= rng_s << 17;
    return (uint32_t)(rng_s >> 16);
}
static unsigned long rng_range(unsigned long lo, unsigned long hi) { return lo + rng() % (hi - lo + 1); }

/* ---- [1] the loan zone -------------------------------------------------- */
#ifndef BASELINE
static void test_loan_basics(void)
{
    printf("[1] loan zone: borrow from the file cache, give back\n");
    os_reset(Q2_BRK, APP_ARENA_TOP);
    unsigned long limit = (unsigned long)io_cache_loan_limit();
    printf("  file cache %lu KB, lends at most %lu KB, keeps %lu KB\n",
           KB(FILE_CACHE_SIZE), KB(limit), KB(FILE_CACHE_SIZE - limit));
    CHECK(limit == FILE_CACHE_SIZE - 512u * 1024u, "limit %lu", limit);

    /* Use the arena up: 1 MB regions, then single pages for the rest. */
    static void *fill[512]; int nfill = 0, nbig = 0;
    for (unsigned long n = 1u << 20; n >= 4096; n = n > 4096 ? 4096 : 0) {
        while (nfill < 512) {
            void *p = xmmap(n);
            if (!p || (uintptr_t)p >= FILE_CACHE_BASE) { if (p) xmunmap(p); break; }
            fill[nfill++] = p;
        }
        if (n > 4096) nbig = nfill;
    }
    unsigned long total, largest;
    arena_census(&total, &largest);
    printf("  arena filled with %d x 1 MB and %d pages, %lu KB left in it\n", nbig, nfill - nbig, KB(total));
    CHECK(total == 0, "arena not full");
    CHECK(loan_now() == 0, "loan after probing: %lu", loan_now());
    CHECK(io_cache_lo == 0, "cache floor %d", io_cache_lo);

    /* Now requests come from the loan zone, lowest address first. */
    unsigned char *a = xmmap(700 * 1024), *b = xmmap(1500 * 1024), *c = xmmap(1200 * 1024);
    CHECK(a && b && c, "three borrowed regions: %p %p %p", (void *)a, (void *)b, (void *)c);
    CHECK((uintptr_t)a == FILE_CACHE_BASE, "first borrowed region at %p", (void *)a);
    CHECK(loan_now() == PG(700 * 1024) + PG(1500 * 1024) + PG(1200 * 1024), "loan %lu", loan_now());
    CHECK(io_cache_lo == (int)((loan_now() + FILE_CACHE_BLOCK_SIZE - 1) / FILE_CACHE_BLOCK_SIZE),
          "cache floor %d for a loan of %lu", io_cache_lo, loan_now());
    printf("  3 regions borrowed: %lu KB, cache floor at entry %d of %d\n",
           KB(loan_now()), io_cache_lo, IO_CACHE_ENTRIES);

    /* More than the cache may lend is refused, and nothing changes. */
    unsigned long before = loan_now();
    void *d = xmmap(limit - before + 4096);
    CHECK(!d, "a request over the limit was served");
    CHECK(loan_now() == before, "a refused request changed the loan");
    /* Exactly the rest is served. */
    d = xmmap(limit - before);
    CHECK(d != NULL, "the rest of the loan was refused");
    CHECK(loan_now() == limit, "loan %lu, limit %lu", loan_now(), limit);
    CHECK(IO_CACHE_ENTRIES - io_cache_lo == IO_CACHE_MIN_ENTRIES, "cache keeps %d entries", IO_CACHE_ENTRIES - io_cache_lo);
    CHECK(!xmmap(4096), "a page beyond the limit was served");
    xmunmap(d);
    CHECK(loan_now() == before, "the top region did not go back: %lu", loan_now());

    /* A freed region in the middle stays borrowed (it is not at the edge)
     * and is used again before more is borrowed. */
    xmunmap(b);
    CHECK(loan_now() == before, "loan changed on a free in the middle");
    unsigned char *b2 = xmmap(900 * 1024);
    CHECK(b2 == b, "the hole in the loan was not reused: %p vs %p", (void *)b2, (void *)b);
    CHECK(loan_now() == before, "reuse of the hole borrowed more");

    /* Memory of the arena comes first again as soon as there is some. */
    xmunmap(fill[0]);
    void *e = xmmap(512 * 1024);
    CHECK(e && (uintptr_t)e < FILE_CACHE_BASE, "arena memory was not preferred: %p", e);

    /* Everything back: loan 0, cache whole, the returned lines flushed. */
    long flushes = g_flush_calls;
    xmunmap(e); xmunmap(a); xmunmap(b2); xmunmap(c);
    CHECK(loan_now() == 0 && io_cache_lo == 0, "loan %lu, floor %d after freeing all", loan_now(), io_cache_lo);
    CHECK(g_flush_calls > flushes, "returned memory was not flushed from the data cache");
    while (nfill > 1) xmunmap(fill[--nfill]);
    CHECK(mmap_slots_used == 0, "%d slots left", mmap_slots_used);
    CHECK(mmap_live_bytes == 0, "live bytes %lu after freeing all", (unsigned long)mmap_live_bytes);
    printf("  all freed: loan %lu KB, cache floor %d, %d slots in use\n", KB(loan_now()), io_cache_lo, mmap_slots_used);
}

/* An app that changes levels: the room its huge blocks have taken at once
 * before is kept, small requests that would enter it go to the loan.  An app that never frees a huge block
 * does not touch the file cache while its arena has room. */
static void test_loan_reserve(void)
{
    printf("[1b] the gap is kept for the next level\n");
    os_reset(Q2_BRK, APP_ARENA_TOP);
    static void *small[64]; int ns = 0;
    unsigned long total, largest;
    void *hunk = xmmap(10u << 20);          /* a level ...                 */
    void *mapf = xmmap(3u << 20);           /* ... and its map file, at once */
    /* fill until 6 MB are left */
    for (;;) {
        arena_census(&total, &largest);
        if (largest < (7u << 20)) break;
        small[ns++] = xmmap(1u << 20);
    }
    CHECK(loan_now() == 0, "an app that never freed a huge block borrowed %lu KB", KB(loan_now()));
    xmunmap(mapf);                          /* the map file is done */
    arena_census(&total, &largest);
    printf("  10 MB level held, 3 MB map file freed, %lu KB left in one piece; now 1 MB blocks:", KB(largest));
    int from_arena = 0, from_loan = 0;
    for (int i = 0; i < 12 && from_loan < 3; i++) {
        void *p = xmmap(1u << 20);
        CHECK(p != NULL, "1 MB refused");
        if ((uintptr_t)p >= FILE_CACHE_BASE) from_loan++;
        else { from_arena++; CHECK(from_loan == 0, "arena used after the loan began"); }
        small[ns++] = p;
    }
    arena_census(&total, &largest);
    printf(" %d from the arena, %d from the loan\n", from_arena, from_loan);
    /* The room below the mark is used in full first: no borrowing while the
     * small blocks fit beside everything the huge blocks ever took. */
    CHECK(from_arena >= 5 && from_loan == 3, "expected the arena up to the mark, then 3 from the loan");
    CHECK(largest >= (3u << 20), "the room of the map file fell to %lu KB", KB(largest));
    void *mapf2 = xmmap(3u << 20);          /* the next level's map file */
    CHECK(mapf2 && (uintptr_t)mapf2 < FILE_CACHE_BASE, "the next map file did not fit");
    xmunmap(hunk);
    void *hunk2 = xmmap(10u << 20);
    CHECK(hunk2 && (uintptr_t)hunk2 < FILE_CACHE_BASE, "the next 10 MB level did not fit");
    printf("  next map file and level: %s\n", mapf2 && hunk2 ? "fit" : "REFUSED");
    xmunmap(mapf2); xmunmap(hunk2);
    while (ns) xmunmap(small[--ns]);
    CHECK(mmap_slots_used == 0 && loan_now() == 0, "left over");
}
#endif

/* ---- [2] the failure shape ---------------------------------------------- */

/* Lay the arena out as a sequence of pieces without a gap between them, each
 * LIVE or a HOLE.  Everything is allocated in chunks below MMAP_HUGE, so the
 * low zone takes them in order and they sit next to each other; then the
 * holes are freed.  The last piece ends at the top of the arena. */
#define MAX_CHUNKS 2048
static void *lay_chunks[MAX_CHUNKS]; static char lay_hole[MAX_CHUNKS]; static int lay_n;

static void lay_piece(unsigned long len, int hole)
{
    while (len) {
        unsigned long n = len > (1ul << 20) ? (1ul << 20) : len;
        void *p = xmmap(n);
        if (!p) { CHECK(0, "layout: no room for a %lu KB chunk", KB(n)); return; }
        lay_chunks[lay_n] = p; lay_hole[lay_n] = (char)hole; lay_n++;
        len -= n;
    }
}
static void lay_free_holes(void)
{
    for (int i = 0; i < lay_n; i++)
        if (lay_hole[i]) { xmunmap(lay_chunks[i]); lay_chunks[i] = NULL; }
}

#define REQ_BYTES   (2283ul * 1024ul)   /* given: the request that failed        */
#define HOLE_MAX    (2148ul * 1024ul)   /* given: the largest free piece          */
#define HELD_BYTES  (35736ul * 1024ul)  /* given: "about 34.9 MB" held (34.9 MB = 35,738 KB; whole pages) */

/* full == 0: the game holds HELD_BYTES and the rest of the 41.57 MB arena is
 *            free in pieces, the largest HOLE_MAX (the other holes are this
 *            test's choice: as few and as large as fit under that).
 * full == 1: the arena is full except for one hole of HOLE_MAX. */
static int failure_shape(int full)
{
    os_reset(Q2_BRK, APP_ARENA_TOP);
    lay_n = 0;
    /* The first region of the low zone leaves the break its 16 KB. */
    unsigned long arena = APP_ARENA_TOP - PG(Q2_BRK) - 16384ul;
    unsigned long free_total = full ? HOLE_MAX : arena - HELD_BYTES;
    unsigned long hole[32]; int nholes = 0;
    unsigned long other = free_total - HOLE_MAX;
    unsigned long cap = HOLE_MAX - 256ul * 1024ul;          /* the others are smaller */
    hole[nholes++] = HOLE_MAX;
    while (other && nholes < 32) {
        unsigned long n = other > cap ? cap : other;
        hole[nholes++] = n;
        other -= n;
    }
    { unsigned long t = hole[0]; hole[0] = hole[nholes / 2]; hole[nholes / 2] = t; }
    unsigned long live_total = arena - free_total;
    unsigned long live_each = (live_total / (unsigned long)(nholes + 1)) & ~4095ul;
    unsigned long live_left = live_total;
    for (int h = 0; h < nholes; h++) {
        lay_piece(live_each, 0); live_left -= live_each;
        lay_piece(hole[h], 1);
    }
    lay_piece(live_left, 0);
    lay_free_holes();

    unsigned long total, largest;
    arena_census(&total, &largest);
    printf("  arena %lu KB: game holds %lu KB, free %lu KB in %d pieces, largest %lu KB\n",
           KB(arena), KB(arena - total), KB(total), nholes, KB(largest));
    CHECK(largest == HOLE_MAX, "layout: largest free piece is %lu KB", KB(largest));
    CHECK(total == free_total, "layout: free %lu KB, wanted %lu KB", KB(total), KB(free_total));

    g_show_kernel = 1;
    void *p = xmmap(REQ_BYTES);
    g_show_kernel = 0;
    printf("  request %lu KB -> %s", KB(REQ_BYTES), p ? "served" : "REFUSED (ENOMEM)");
    if (p)
        printf(" at %08lx%s, file cache now %lu KB", (unsigned long)(uintptr_t)p,
               (uintptr_t)p >= FILE_CACHE_BASE ? " (borrowed)" : "",
               KB(FILE_CACHE_SIZE - loan_now()));
    printf("\n");
#ifndef BASELINE
    if (p) {
        /* How much more the game could take before the next refusal. */
        unsigned long more = 0; static void *q[1024]; int nq = 0;
        while (nq < 1024 && (q[nq] = xmmap(64 * 1024)) != NULL) { more += 64 * 1024; nq++; }
        printf("  after that, %lu KB more in 64 KB blocks before a refusal\n", KB(more));
        while (nq) xmunmap(q[--nq]);
        /* The level change ends: the block goes, the cache has its memory back. */
        xmunmap(p);
        CHECK(loan_now() == 0 && io_cache_lo == 0, "the loan did not end: %lu KB", KB(loan_now()));
        printf("  block freed: loan %lu KB, file cache %lu KB again\n", KB(loan_now()), KB(FILE_CACHE_SIZE - loan_now()));
        p = (void *)1;
    }
#endif
    return p != NULL;
}

/* ---- [3] level changes -------------------------------------------------- */

/* A game that loads the next level before it frees the last one:
 *
 *   per level   one hunk, 60 small regions (allocator groups), 12 assets
 *   on a change the new level is loaded first; then the old hunk and its
 *               small regions go; of the old assets half are freed and half
 *               stay cached
 *   cached      assets are freed by the game two levels later.  In the
 *               DISCARD runs (new OS only) the assets are discardable blocks
 *               and the cached ones are unpinned, so the OS may take them
 *               earlier than the game frees them; nothing else differs.
 *
 * `scale` multiplies every size and so sets how full the arena gets.  A run
 * ends at the first refused request: that is where the game would stop.
 * Synthetic: the sizes are chosen to be of the order Quake II uses (a hunk of
 * about 10 MB) and are not a trace of it. */
#define LV_SMALL  60
#define LV_ASSET  12
#define LV_LEVELS 30
#define LV_KEEP   3            /* levels whose leftovers are remembered */
#ifndef LV_SCALE_LO
#define LV_SCALE_LO 60
#define LV_SCALE_HI 95
#endif

typedef struct {
    void *hunk;
    void *small[LV_SMALL];
    void *asset[LV_ASSET];      /* PLAIN: the block.  DISCARD: unused */
    int   cached[LV_ASSET];
} level_t;

#ifndef BASELINE
static of_mem_cache_t *g_handles;   /* LV_KEEP+1 levels x LV_ASSET, in SDRAM */
#endif

static unsigned long sz(unsigned long lo_kb, unsigned long hi_kb, unsigned scale_pct)
{
    unsigned long kb = rng_range(lo_kb, hi_kb) * scale_pct / 100;
    return (kb < 4 ? 4 : kb) * 1024ul;
}

/* Returns the number of levels loaded before the first refusal (LV_LEVELS:
 * none), and the peak loan through *loan_peak. */
static uintptr_t g_levels_top = APP_ARENA_TOP;

static int run_levels(uint64_t seed, unsigned scale_pct, int discard, unsigned long *loan_peak)
{
    static level_t lv[LV_LEVELS + 1];
    memset(lv, 0, sizeof lv);
    os_reset(Q2_BRK, g_levels_top);
    rng_seed(seed);
    *loan_peak = 0;
#ifdef BASELINE
    (void)discard;
#else
    for (int i = 0; i < (LV_KEEP + 1) * LV_ASSET; i++) g_handles[i].data = NULL;
#endif
    int l;
    for (l = 1; l <= LV_LEVELS; l++) {
        level_t *n = &lv[l], *o = &lv[l - 1];
        /* the new level */
        if (!(n->hunk = xmmap(sz(7500, 10500, scale_pct)))) break;
        int ok = 1;
        for (int i = 0; i < LV_SMALL && ok; i++)
            ok = (n->small[i] = xmmap(sz(4, 96, scale_pct))) != NULL;
        for (int i = 0; i < LV_ASSET && ok; i++) {
            unsigned long len = sz(128, 1200, scale_pct);
#ifndef BASELINE
            if (discard) {
                of_mem_cache_t *h = &g_handles[(l % (LV_KEEP + 1)) * LV_ASSET + i];
                ok = sys_mem_cache_alloc(&h->data, (uint32_t)len) > 0;
                continue;
            }
#endif
            ok = (n->asset[i] = xmmap(len)) != NULL;
        }
        if (!ok) break;
        if (loan_now() > *loan_peak) *loan_peak = loan_now();
        /* the old level */
        if (o->hunk) xmunmap(o->hunk);
        for (int i = 0; i < LV_SMALL; i++) if (o->small[i]) xmunmap(o->small[i]);
        for (int i = 0; i < LV_ASSET; i++) {
            int keep = rng() & 1;
#ifndef BASELINE
            if (discard) {
                of_mem_cache_t *h = &g_handles[((l - 1) % (LV_KEEP + 1)) * LV_ASSET + i];
                if (l == 1) continue;
                if (keep) sys_mem_cache_unpin(&h->data);    /* the OS may take it */
                else      sys_mem_cache_free(&h->data);
                continue;
            }
#endif
            if (!o->asset[i]) continue;
            if (keep) o->cached[i] = 1;
            else { xmunmap(o->asset[i]); o->asset[i] = NULL; }
        }
        /* cached assets of two levels ago: the game frees them */
        if (!discard && l >= 3) {
            level_t *oo = &lv[l - 2];
            for (int i = 0; i < LV_ASSET; i++)
                if (oo->asset[i]) { xmunmap(oo->asset[i]); oo->asset[i] = NULL; }
        }
#ifndef BASELINE
        if (discard && l >= 3)      /* the same, for what the OS has left of them */
            for (int i = 0; i < LV_ASSET; i++)
                sys_mem_cache_free(&g_handles[((l - 2) % (LV_KEEP + 1)) * LV_ASSET + i].data);
#endif
    }
    return l - 1;
}

static void levels_row(unsigned scale, int discard, int seeds)
{
    int dead = 0, first_sum = 0; unsigned long peak = 0; unsigned long purged = 0;
    for (int s = 1; s <= seeds; s++) {
        unsigned long lp;
        int done = run_levels((uint64_t)s, scale, discard, &lp);
        if (done < LV_LEVELS) { dead++; first_sum += done; }
        if (lp > peak) peak = lp;
#ifndef BASELINE
        purged += mmap_purge_count;
#endif
    }
    printf("  %3d of %d", dead, seeds);
    if (dead) printf(" (after %4.1f levels)", (double)first_sum / dead); else printf("                    ");
#ifndef BASELINE
    if (discard) printf(", %5lu discarded", purged); else printf(", loan up to %4lu KB", KB(peak));
#else
    (void)purged;
#endif
}

static void test_levels(void)
{
    enum { SEEDS = 200 };
    printf("[3] level changes, %d runs of %d levels at each load (synthetic traffic)\n", SEEDS, LV_LEVELS);
    printf("    runs that end in a refused request, and the level they reach on average\n");
#ifdef BASELINE
    printf("  %-5s  %-32s  %-32s\n", "load", "arena as it is", "arena 3584 KB larger (*)");
#else
    printf("  %-5s  %-52s  %-32s\n", "load", "assets ordinary blocks", "assets discardable blocks");
#endif
    g_skip_zero = 1;
    for (unsigned scale = LV_SCALE_LO; scale <= LV_SCALE_HI; scale += 5) {
        printf("  %3u%% ", scale);
        levels_row(scale, 0, SEEDS);
#ifdef BASELINE
        g_levels_top = APP_ARENA_TOP + 3584ul * 1024ul;
        printf("  ");
        levels_row(scale, 0, SEEDS);
        g_levels_top = APP_ARENA_TOP;
#else
        printf("  ");
        levels_row(scale, 1, SEEDS);
#endif
        printf("\n");
    }
#ifdef BASELINE
    printf("  (*) what the file cache can lend, as if it lay next to the arena: the most a loan could ever do\n");
#endif
    g_skip_zero = 0;
}

#ifndef BASELINE
/* ---- [4] the file cache with a loan -------------------------------------- */

static void read_and_check(uint32_t slot, uint32_t off, uint32_t len)
{
    static uint8_t buf[200 * 1024];
    if (len > sizeof buf) len = sizeof buf;
    int rc = slot_read_cached(slot, off, buf, len);
    CHECK(rc == 0, "read slot %u off %u len %u: rc %d", slot, off, len, rc);
    for (uint32_t i = 0; i < len; i++)
        if (buf[i] != file_byte(slot, off + i)) { CHECK(0, "wrong file data at slot %u off %u", slot, off + i); break; }
}

static void test_cache_with_loan(void)
{
    printf("[4] file reads while the cache lends and gets back memory\n");
    os_reset(APP_ARENA_TOP, APP_ARENA_TOP);              /* no arena at all: every region is borrowed */
    rng_seed(77);
    struct { unsigned char *p; unsigned long len; unsigned char tag; } blk[64];
    int nb = 0; long steps = 20000, hits0 = g_file_reads, fl0 = g_flush_calls;
    unsigned long flb0 = g_flush_bytes;
    int max_lo = 0, min_entries = IO_CACHE_ENTRIES;
    for (long s = 0; s < steps; s++) {
        uint32_t r = rng() % 100;
        if (r < 60) {
            /* a read: mostly near a few hot places, sometimes anywhere */
            uint32_t slot = 2 + rng() % 3;
            uint32_t off = (rng() % 4) ? (rng() % 8) * 300000u + rng() % 150000u : rng() % (FAKE_FILE_SIZE - 300000u);
            read_and_check(slot, off, 1 + rng() % 150000u);
        } else if (r < 82 && nb < 64) {
            unsigned long len = rng_range(4096, 900 * 1024);
            unsigned char *p = xmmap(len);
            if (!p) continue;
            CHECK((uintptr_t)p >= FILE_CACHE_BASE && (uintptr_t)p + len <= FILE_CACHE_BASE + io_cache_loan_limit(),
                  "borrowed region %p + %lu outside what the cache lends", (void *)p, len);
            for (unsigned long k = 0; k < len; k += 257)
                if (p[k]) { CHECK(0, "borrowed region not zero"); break; }
            blk[nb].p = p; blk[nb].len = len; blk[nb].tag = (unsigned char)rng();
            for (unsigned long k = 0; k < len; k += 257) p[k] = (unsigned char)(blk[nb].tag + k);
            nb++;
        } else if (nb) {
            int i = (int)(rng() % (uint32_t)nb);
            for (unsigned long k = 0; k < blk[i].len; k += 257)
                if (blk[i].p[k] != (unsigned char)(blk[i].tag + k)) { CHECK(0, "the cache wrote into lent memory (block %d)", i); break; }
            xmunmap(blk[i].p);
            blk[i] = blk[--nb];
        }
        if (io_cache_lo > max_lo) max_lo = io_cache_lo;
        if (IO_CACHE_ENTRIES - io_cache_lo < min_entries) min_entries = IO_CACHE_ENTRIES - io_cache_lo;
        /* no cache entry in use below the floor, and none maps lent memory */
        if ((s & 255) == 0)
            CHECK((uintptr_t)FILE_CACHE_BASE + (uintptr_t)io_cache_lo * FILE_CACHE_BLOCK_SIZE >= (mmap_loan_top ? mmap_loan_top : FILE_CACHE_BASE),
                  "cache floor below the loan");
    }
    for (int i = 0; i < nb; i++) {
        for (unsigned long k = 0; k < blk[i].len; k += 257)
            if (blk[i].p[k] != (unsigned char)(blk[i].tag + k)) { CHECK(0, "the cache wrote into lent memory (block %d)", i); break; }
        xmunmap(blk[i].p);
    }
    CHECK(loan_now() == 0 && io_cache_lo == 0, "loan %lu / floor %d at the end", loan_now(), io_cache_lo);
    CHECK(min_entries >= IO_CACHE_MIN_ENTRIES, "cache went down to %d entries", min_entries);
    read_and_check(2, 12345, 150000);
    printf("  %ld steps, %ld block reads from the card, cache floor up to entry %d (never fewer than %d entries left),\n"
           "  %ld flushes of returned memory (%lu KB); every byte read was right\n",
           steps, g_file_reads - hits0, max_lo, min_entries, g_flush_calls - fl0, KB(g_flush_bytes - flb0));
}

/* ---- [5] discardable blocks ---------------------------------------------- */

static void test_discardable(void)
{
    printf("[5] discardable blocks\n");
    os_reset(Q2_BRK, APP_ARENA_TOP);
    of_mem_cache_t *h = g_handles;
    for (int i = 0; i < 48; i++) h[i].data = NULL;
    struct of_mem_info mi;

    /* 30 blocks of 1 MB, each with its own content; unpin in the order
     * 0, 1, 2, ... except 5 and 6, which stay pinned. */
    for (int i = 0; i < 30; i++) {
        long r = sys_mem_cache_alloc(&h[i].data, 1u << 20);
        CHECK(r > 0 && h[i].data == (void *)(uintptr_t)r, "alloc %d: %ld", i, r);
        memset(h[i].data, 0x40 + i, 1u << 20);
    }
    for (int i = 0; i < 30; i++)
        if (i != 5 && i != 6) sys_mem_cache_unpin(&h[i].data);
    CHECK(sys_mem_info(&mi, sizeof mi) == 0, "info");
    CHECK(mi.discardable_bytes == 28u << 20, "discardable %u", mi.discardable_bytes);
    CHECK(mi.mapped_bytes == 30u << 20, "mapped %u", mi.mapped_bytes);

    /* A request for more than exists, cache and discardable blocks included,
     * is refused without discarding anything (the Half-Life probe). */
    CHECK(!xmmap(64u << 20), "64 MB was served");
    CHECK(mmap_purge_count == 0, "the probe discarded %u blocks", mmap_purge_count);
    for (int i = 0; i < 30; i++) CHECK(h[i].data != NULL, "block %d gone after the probe", i);

    /* Take what is left of the arena and of the file cache's loan. */
    void *big = xmmap((unsigned long)mi.free_largest);
    CHECK(big != NULL, "the largest free piece (%u KB) was refused", mi.free_largest / 1024);
    void *lent = xmmap((unsigned long)io_cache_loan_limit());
    CHECK(lent && (uintptr_t)lent == FILE_CACHE_BASE, "the whole loan: %p", lent);
    CHECK(mmap_purge_count == 0, "discarding began before the memory was used up");
    uint32_t purged0 = mmap_purge_count;

    /* Now 3 MB more: three of the unpinned blocks must go, oldest first. */
    void *more = xmmap(3u << 20);
    CHECK(more != NULL, "3 MB with 28 MB discardable was refused");
    printf("  3 MB asked with the arena and the loan used up: %u blocks discarded\n", mmap_purge_count - purged0);
    CHECK(mmap_purge_count - purged0 == 3, "%u blocks discarded for 3 MB", mmap_purge_count - purged0);
    CHECK(h[5].data && h[6].data, "a pinned block was discarded");
    CHECK(((unsigned char *)h[5].data)[777] == 0x45 && ((unsigned char *)h[6].data)[777] == 0x46, "pinned content damaged");
    int gone = 0, first_alive = -1;
    for (int i = 0; i < 30; i++) {
        if (!h[i].data) gone++;
        else if (first_alive < 0 && i != 5 && i != 6) first_alive = i;
    }
    /* oldest first: the discarded ones are exactly the lowest unpinned indices */
    for (int i = 0; i < first_alive; i++)
        CHECK(i == 5 || i == 6 || !h[i].data, "block %d survived although younger ones were discarded", i);
    for (int i = first_alive; i < 30; i++)
        CHECK(h[i].data != NULL, "block %d discarded out of order", i);
    CHECK(gone == (int)(mmap_purge_count - purged0), "%d handles cleared, %u discarded", gone, mmap_purge_count - purged0);
    printf("  discarded: blocks 0..%d except the pinned 5 and 6; survivors keep their content\n", first_alive - 1);
    for (int i = first_alive; i < 30; i++)
        CHECK(((unsigned char *)h[i].data)[4242] == 0x40 + i, "content of block %d", i);

    /* pin: a survivor comes back, a discarded one does not */
    CHECK(sys_mem_cache_pin(&h[29].data) == (long)(uintptr_t)h[29].data, "pin of a survivor");
    CHECK(sys_mem_cache_pin(&h[0].data) == 0, "pin of a discarded block");
    /* a pinned block now survives any pressure */
    void *more2 = xmmap(20u << 20);
    CHECK(more2 != NULL, "20 MB with 24 MB discardable");
    CHECK(h[29].data && h[5].data && h[6].data, "a pinned block was discarded under pressure");
    CHECK(((unsigned char *)h[29].data)[99] == 0x40 + 29, "pinned content");
    /* a stale handle value cannot reach another block: the handle is NULL */
    CHECK(sys_mem_cache_unpin(&h[0].data) == 0 && sys_mem_cache_free(&h[0].data) == 0, "calls on a discarded handle");

    /* alloc on a handle that holds a block replaces it */
    void *old = h[29].data;
    long r = sys_mem_cache_alloc(&h[29].data, 8192);
    CHECK(r > 0 && mmap_region_len((uintptr_t)r) == 8192, "re-alloc");
    (void)old;

    /* bad handles */
    static void *host_word;
    CHECK(sys_mem_cache_alloc(&host_word, 4096) == OF_ERR_INVALID_PARAM, "a handle outside SDRAM was accepted");
    CHECK(sys_mem_cache_alloc(&h[40].data, 0) == OF_ERR_INVALID_PARAM, "size 0 was accepted");

    /* free everything; nothing may be left */
    for (int i = 0; i < 48; i++) sys_mem_cache_free(&h[i].data);
    xmunmap(big); xmunmap(lent); xmunmap(more); xmunmap(more2);
    CHECK(mmap_slots_used == 0 && mmap_purge_hi == 0 && loan_now() == 0 && mmap_live_bytes == 0,
          "left over: %d slots, %d entries, loan %lu, live %lu", mmap_slots_used, mmap_purge_hi, loan_now(), (unsigned long)mmap_live_bytes);

    /* the table: MMAP_PURGE_MAX blocks, then 0 */
    of_mem_cache_t *many = (of_mem_cache_t *)(uintptr_t)(HANDLE_PAGE + 0x8000);
    int n = 0;
    for (; n < MMAP_PURGE_MAX + 4; n++) {
        many[n].data = NULL;
        if (sys_mem_cache_alloc(&many[n].data, 4096) <= 0) break;
    }
    CHECK(n == MMAP_PURGE_MAX, "%d blocks at a time, table holds %d", n, MMAP_PURGE_MAX);
    for (int i = 0; i < n; i++) sys_mem_cache_free(&many[i].data);
    CHECK(mmap_slots_used == 0 && mmap_purge_hi == 0, "left over after the table test");
    printf("  pin/unpin/free, bad handles and the %d-block table: as specified\n", MMAP_PURGE_MAX);
}

/* ---- [6] OF_MEMORY_FID_INFO ---------------------------------------------- */

static void test_info(void)
{
    printf("[6] memory info\n");
    os_reset(Q2_BRK, APP_ARENA_TOP);
    struct of_mem_info mi;
    void *a = xmmap(5u << 20), *b = xmmap(300 * 1024), *c = xmmap(700 * 1024);
    xmunmap(b);
    CHECK(!xmmap(100u << 20), "100 MB served");
    CHECK(sys_mem_info(&mi, sizeof mi) == 0, "info");
    unsigned long total, largest;
    arena_census(&total, &largest);
    CHECK(mi.size == sizeof mi, "size %u", mi.size);
    CHECK(mi.heap_base == Q2_BRK && mi.heap_top == APP_ARENA_TOP && mi.brk == Q2_BRK, "bounds %x %x %x", mi.heap_base, mi.heap_top, mi.brk);
    CHECK(mi.mapped_bytes == (5u << 20) + PG(700 * 1024), "mapped %u", mi.mapped_bytes);
    CHECK(mi.mapped_peak == (5u << 20) + PG(300 * 1024) + PG(700 * 1024), "peak %u", mi.mapped_peak);
    CHECK(mi.free_bytes == total && mi.free_largest == largest, "free %u/%u, test counts %lu/%lu", mi.free_bytes, mi.free_largest, total, largest);
    CHECK(mi.loan_bytes == 0 && mi.loan_avail == io_cache_loan_limit(), "loan %u avail %u", mi.loan_bytes, mi.loan_avail);
    CHECK(mi.fail_count == 1 && mi.fail_last == 100u << 20, "fail %u last %u", mi.fail_count, mi.fail_last);
    CHECK(mi.regions_used == 3 && mi.regions_max == MMAP_SLOTS, "regions %u of %u", mi.regions_used, mi.regions_max);
    /* an older app with a shorter struct gets only what it has room for */
    uint32_t small[4] = { 0, 0, 0xAAAAAAAAu, 0xBBBBBBBBu };
    CHECK(sys_mem_info((struct of_mem_info *)small, 8) == 0 && small[0] == 8 && small[1] == Q2_BRK && small[2] == 0xAAAAAAAAu,
          "short struct: %x %x %x", small[0], small[1], small[2]);
    CHECK(sys_mem_info(NULL, sizeof mi) == OF_ERR_INVALID_PARAM, "NULL accepted");
    printf("  held %u KB (peak %u KB), free %u KB, largest piece %u KB, cache can lend %u KB, %u refused (last %u KB)\n",
           mi.mapped_bytes / 1024, mi.mapped_peak / 1024, mi.free_bytes / 1024, mi.free_largest / 1024,
           mi.loan_avail / 1024, mi.fail_count, mi.fail_last / 1024);
    xmunmap(a); xmunmap(c);
}

/* ---- [7] random traffic over arena, loan and discardable blocks ----------- */

#define RND_MAX 700
static struct { unsigned char *p; unsigned long len; unsigned char tag; int handle; } rb[RND_MAX];
static int rn;

static unsigned long rnd_len(void)
{
    uint32_t r = rng() % 100;
    if (r < 70) return 4096 + rng() % (60 * 1024);
    if (r < 95) return 64 * 1024 + rng() % (900 * 1024);
    return 2 * 1024 * 1024 + rng() % (6 * 1024 * 1024);
}
static void rb_fill(int i) { for (unsigned long k = 0; k < rb[i].len; k += 509) rb[i].p[k] = (unsigned char)(rb[i].tag + k); }
static int rb_ok(int i)
{
    for (unsigned long k = 0; k < rb[i].len; k += 509)
        if (rb[i].p[k] != (unsigned char)(rb[i].tag + k)) return 0;
    return 1;
}
static void rb_layout(void)
{
    uintptr_t loan_end = FILE_CACHE_BASE + io_cache_loan_limit();
    for (int i = 0; i < rn; i++) {
        uintptr_t a = (uintptr_t)rb[i].p, e = a + rb[i].len;
        int in_arena = a >= current_brk && e <= APP_ARENA_TOP;
        int in_loan = a >= FILE_CACHE_BASE && e <= loan_end && e <= mmap_loan_top;
        CHECK(in_arena || in_loan, "block %d at %lx+%lu is neither in the arena nor in the loan", i, (unsigned long)a, rb[i].len);
        if (in_loan)
            CHECK(e <= FILE_CACHE_BASE + (uintptr_t)io_cache_lo * FILE_CACHE_BLOCK_SIZE, "block %d above the cache floor", i);
    }
    for (int i = 0; i < rn; i++)
        for (int j = i + 1; j < rn; j++) {
            uintptr_t a = (uintptr_t)rb[i].p, b = (uintptr_t)rb[j].p;
            CHECK(a + rb[i].len <= b || b + rb[j].len <= a, "blocks %d and %d overlap", i, j);
        }
}

static void test_random(long steps)
{
    printf("[7] random mmap / munmap / mremap / discardable blocks, with file reads, contents and layout checked\n");
    os_reset(Q2_BRK, APP_ARENA_TOP);
    rng_seed(4711);
    of_mem_cache_t *h = g_handles;     /* handle k belongs to the block with rb[].handle == k */
    static int handle_used[256];
    memset(handle_used, 0, sizeof handle_used);
    for (int i = 0; i < 256; i++) h[i].data = NULL;
    long refused = 0, borrowed = 0, discarded_seen = 0, moved = 0;
    unsigned long loan_peak = 0;
    rn = 0;
    for (long s = 0; s < steps; s++) {
        uint32_t r = rng() % 100;
        if (rn < RND_MAX && (r < 40 || rn < 20)) {
            unsigned long len = rnd_len();
            unsigned char *p = xmmap(len);
            if (!p) { refused++; continue; }
            if ((uintptr_t)p >= FILE_CACHE_BASE) borrowed++;
            for (unsigned long k = 0; k < len; k += 509) if (p[k]) { CHECK(0, "fresh block not zero"); break; }
            rb[rn].p = p; rb[rn].len = len; rb[rn].tag = (unsigned char)rng(); rb[rn].handle = -1;
            rb_fill(rn); rn++;
        } else if (rn < RND_MAX && r < 50) {
            int k = -1;
            for (int i = 0; i < 256; i++) if (!handle_used[i]) { k = i; break; }
            if (k < 0) continue;
            unsigned long len = 16 * 1024 + rng() % (700 * 1024);
            long q = sys_mem_cache_alloc(&h[k].data, (uint32_t)len);
            if (q <= 0) { refused++; continue; }
            handle_used[k] = 1;
            rb[rn].p = (unsigned char *)(uintptr_t)q; rb[rn].len = len; rb[rn].tag = (unsigned char)rng(); rb[rn].handle = k;
            rb_fill(rn); rn++;
            if (rng() % 4) sys_mem_cache_unpin(&h[k].data);      /* most are left to the OS */
        } else if (r < 80 && rn) {
            int i = (int)(rng() % (uint32_t)rn);
            CHECK(rb_ok(i), "content of block %d damaged", i);
            if (rb[i].handle >= 0) { sys_mem_cache_free(&h[rb[i].handle].data); handle_used[rb[i].handle] = 0; }
            else xmunmap(rb[i].p);
            rb[i] = rb[--rn];
        } else if (r < 90 && rn) {
            int i = (int)(rng() % (uint32_t)rn);
            if (rb[i].handle >= 0) continue;
            unsigned long nl = rnd_len(), ol = rb[i].len;
            long q = sys_mremap((long)(uintptr_t)rb[i].p, (long)ol, (long)nl, 1);
            if (q < 0) { refused++; CHECK(rb_ok(i), "block %d damaged by a refused mremap", i); continue; }
            if ((unsigned char *)(uintptr_t)q != rb[i].p) moved++;
            rb[i].p = (unsigned char *)(uintptr_t)q;
            unsigned long keep = ol < nl ? ol : nl;
            rb[i].len = keep; CHECK(rb_ok(i), "block %d damaged by mremap", i);
            rb[i].len = nl; rb_fill(i);
        } else {
            read_and_check(2 + rng() % 2, (rng() % 6) * 400000u + rng() % 100000u, 1 + rng() % 90000u);
        }
        /* blocks the OS discarded in this step: their handles are NULL now */
        for (int i = 0; i < rn; i++)
            if (rb[i].handle >= 0 && !h[rb[i].handle].data) {
                handle_used[rb[i].handle] = 0;
                rb[i] = rb[--rn]; i--; discarded_seen++;
            }
        if (loan_now() > loan_peak) loan_peak = loan_now();
        if ((s & 127) == 0) rb_layout();
    }
    rb_layout();
    for (int i = 0; i < rn; i++) CHECK(rb_ok(i), "content of block %d at the end", i);
    printf("  %ld steps: %d live at the end, %ld refused, %ld served from the loan (peak %lu KB), %ld discarded, %ld moved by mremap\n",
           steps, rn, refused, borrowed, KB(loan_peak), discarded_seen, moved);
    CHECK(borrowed > 0 && discarded_seen > 0, "the run did not reach the loan or the discarding");
    while (rn) {
        rn--;
        if (rb[rn].handle >= 0) sys_mem_cache_free(&h[rb[rn].handle].data); else xmunmap(rb[rn].p);
    }
    for (int i = 0; i < 256; i++) sys_mem_cache_free(&h[i].data);
    CHECK(mmap_slots_used == 0, "%d slots left after freeing everything", mmap_slots_used);
    CHECK(mmap_bottom == APP_ARENA_TOP && !mmap_low_top && !mmap_loan_top && io_cache_lo == 0, "zones or loan did not return to empty");
    CHECK(mmap_live_bytes == 0 && mmap_purge_hi == 0, "live %lu, %d discardable entries left", (unsigned long)mmap_live_bytes, mmap_purge_hi);
    read_and_check(3, 1000000, 100000);
}
#endif /* !BASELINE */

int main(void)
{
    void *m = mmap((void *)(uintptr_t)SDRAM_APP_BASE, HOST_MAP_END - SDRAM_APP_BASE,
                   PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_FIXED_NOREPLACE, -1, 0);
    void *hp = mmap((void *)(uintptr_t)HANDLE_PAGE, HANDLE_PAGE_SIZE,
                    PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_FIXED_NOREPLACE, -1, 0);
    if (m != (void *)(uintptr_t)SDRAM_APP_BASE || hp != (void *)(uintptr_t)HANDLE_PAGE) {
        fprintf(stderr, "could not map the SDRAM window (%s)\n", strerror(errno));
        return 77;
    }
#ifdef BASELINE
    printf("openfpgaOS app memory tests -- BASELINE allocator (%s)\n\n", BASELINE);
#else
    g_handles = (of_mem_cache_t *)(uintptr_t)HANDLE_PAGE;
    printf("openfpgaOS app memory tests -- working tree\n\n");
    test_loan_basics();
    test_loan_reserve();
    printf("\n");
#endif

    printf("[2] the reported failure: %lu KB asked, largest free piece %lu KB\n", KB(REQ_BYTES), KB(HOLE_MAX));
    printf(" a) the game holds about 34.9 MB of Quake II's 41.57 MB arena, the rest is free in pieces\n");
    int ra = failure_shape(0);
    printf(" b) the arena is full except for that one piece\n");
    int rb_ = failure_shape(1);
#ifdef BASELINE
    CHECK(!ra && !rb_, "the baseline served the request: the layout is not the reported one");
#else
    CHECK(ra && rb_, "the request was refused");
#endif
    printf("\n");

    test_levels();
#ifndef BASELINE
    printf("\n");
    test_cache_with_loan();
    printf("\n");
    test_discardable();
    printf("\n");
    test_info();
    printf("\n");
    test_random(150000);
#endif

    if (g_fail) {
        printf("\nFAIL: %d check(s) failed.\n", g_fail);
        return 1;
    }
    printf("\nPASS\n");
    return 0;
}
