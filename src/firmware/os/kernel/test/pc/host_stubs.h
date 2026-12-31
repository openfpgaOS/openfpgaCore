/*
 * host_stubs.h -- what extracted.inc needs from the rest of kernel/syscall.c
 * when a harness does not bring the real file cache along (test_mmap.c,
 * replay.c).  test_mem.c uses the real cache code instead (extracted_cache.inc).
 *
 * host_loan_limit is what the file cache is willing to lend.  It is 0 by
 * default: then the allocator has the arena alone, as before the loan zone
 * existed, and the older tests measure exactly what they always measured.
 */
#ifndef HOST_STUBS_H
#define HOST_STUBS_H

#define OF_MEM_TYPES_ONLY
#include "../../../../api/of_mem.h"

#define OF_ERR_INVALID_PARAM (-3)

#define HOST_LOAN_BASE 0x13B00000u      /* OF_TARGET_FILE_CACHE_BASE */
#define HOST_LOAN_SIZE 0x00400000u      /* OF_TARGET_FILE_CACHE_SIZE */

static uintptr_t host_loan_limit;
static uintptr_t host_loan_bytes;

static uintptr_t io_cache_loan_base(void)  { return HOST_LOAN_BASE; }
static uintptr_t io_cache_loan_limit(void) { return host_loan_limit; }
static void io_cache_set_loan(uintptr_t bytes) { host_loan_bytes = bytes; }

#endif
