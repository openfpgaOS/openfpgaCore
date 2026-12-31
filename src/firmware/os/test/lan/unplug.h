/* The adapter or the cable of one Pocket is pulled out during a game and put back:
 * the same addresses and sockets go on. */
static int st(int i) { cur = &u[i]; u[i].in_isr = 1; int s = u[i].state(); u[i].in_isr = 0; return s; }
int main(int argc, char **argv)
{
    static const uint32_t gone[] = { 100, 1000, 3000, 8000, 30000 };
    int from = argc > 1 ? atoi(argv[1]) : 1, to = argc > 2 ? atoi(argv[2]) : from, worst = 0;
    setvbuf(stdout, 0, _IONBF, 0);
#ifdef ON_AIR
    for (int s = from; s <= to; s++) for (int n = 2; n <= 4; n++) {
        whole = 1; fresh(n, s); whole = 0;
        for (int i = 0; i < n; i++) *(int *)dlsym(u[i].lib, "whole_choice") = 4;
        uint32_t j = join_ms(40000); CHECK(all_on()); (void)j; run(3000);
        for (int g = 0; g < 5; g++) for (int kind = 0; kind < 3; kind++) {     /* the host of the radio, another one, all */
            uint32_t ip[4], mask = 0; int sock[4], h = 0;
            for (int i = 0; i < n; i++) { ip[i] = u[i].ip(); sock[i] = u[i].sock; if (ad[i].hosting) h = i; }
            for (int i = 0; i < n; i++) if (kind == 2 || (kind == 0 ? i == h : i == (h + 1) % n)) mask |= 1u << i;
            air.absent = mask;
            for (int i = 0; i < n; i++) if (mask >> i & 1) { ad_reset(i); ad[i].sd_from = 0; }
            run(gone[g]); int seen = st(__builtin_ctz(mask));
            for (int i = 0; i < n; i++) if (mask >> i & 1) { ad_reset(i); ad[i].sd_from = 0; }
            air.absent = 0; j = join_ms(60000); if ((int)j > worst) worst = (int)j;
            printf("%d Pockets, seed %d, %s for %5u ms: back after %5u ms (state meanwhile %d)\n", n, s, kind == 2 ? "all        " : kind ? "a client   " : "the host   ", gone[g], j, seen);
            CHECK(all_on()); for (int i = 0; i < n; i++) CHECK(u[i].ip() == ip[i] && u[i].sock == sock[i]);
            run(2000); zero(); run(3000); if (!arrived(1)) report("  not all arrived", 3000); CHECK(arrived(0.8)); for (int i = 0; i < n; i++) CHECK(!u[i].wrong);
        }
        CHECK(!violations);
    }
#else
    for (int s = from; s <= to; s++) for (int w = GBA; w <= GB; w++) {
        whole = 1; setup(2, w, s); whole = 0; cfg.chain = 1;
        for (int i = 0; i < 2; i++) *(int *)dlsym(u[i].lib, "whole_choice") = 3;
        uint32_t j = join_ms(40000); CHECK(all_on()); run(3000);
        for (int g = 0; g < 5; g++) {
            uint32_t ip[2] = { u[0].ip(), u[1].ip() }; int sock[2] = { u[0].sock, u[1].sock };
            cfg.plugged = 0; run(gone[g]); int seen = st(0); cfg.plugged = 1; j = join_ms(60000); if ((int)j > worst) worst = (int)j;
            printf("%s cable, seed %d, pulled out for %5u ms: back after %5u ms (state meanwhile %d)\n", w ? "GB " : "GBA", s, gone[g], j, seen);
            CHECK(all_on()); for (int i = 0; i < 2; i++) CHECK(u[i].ip() == ip[i] && u[i].sock == sock[i]);
            run(1000); zero(); run(3000); CHECK(arrived(1)); CHECK(!u[0].wrong && !u[1].wrong);
        }
    }
#endif
    printf("longest %d ms\n=== Results: %d passed, %d failed ===\n", worst, pass, fail);
    return fail != 0;
}
