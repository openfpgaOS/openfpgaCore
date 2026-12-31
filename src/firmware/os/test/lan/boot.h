/* Pockets that look at boot what is on the port, alone, together, and while others play. */
static int *var(int i, const char *n) { return (int *)dlsym(u[i].lib, n); }
static int found(int i) { return *var(i, "whole_found"); }
static int sure(int i) { return *var(i, "whole_sure"); }
static void prepare(int choice) { for (int i = 0; i < cfg.units; i++) { *var(i, "whole_boot") = 1; *var(i, "whole_choice") = choice; } }
static void again(int i) { u[i].want = 0; run(300); u[i].want = 1; run(2300); }
int main(int argc, char **argv)
{
    int from = argc > 1 ? atoi(argv[1]) : 1, to = argc > 2 ? atoi(argv[2]) : from;
    setvbuf(stdout, 0, _IONBF, 0);
#ifdef ON_AIR
    for (int s = from; s <= to; s++) for (int n = 1; n <= 4; n++) {
        whole = 1; fresh(n, s); whole = 0; prepare(0); run(2300);
        for (int i = 0; i < n; i++) CHECK(found(i) == 4 && sure(i));
        air.absent = 1; again(0); CHECK(found(0) == 0); air.absent = 0;
        if (n < 2) continue;
        prepare(4); for (int i = 0; i < n; i++) u[i].want = 0;
        run(300); for (int i = 0; i < n; i++) { u[i].want = 1; run(700); }
        printf("%d Pockets, seed %d: from the boot to the game in %u ms\n", n, s, join_ms(40000)); CHECK(all_on());
        for (int i = 0; i < n; i++) CHECK(found(i) == 4);
        CHECK(!violations);
    }
#else
    for (int s = from; s <= to; s++) for (int w = GBA; w <= GB; w++) {
        whole = 1; setup(2, w, s); whole = 0; cfg.chain = 1; prepare(0); u[1].want = 0; run(2300);
        printf("%s cable, seed %d: first plug, the other one off: %d %d;", w ? "GB " : "GBA", s, found(0), sure(0));
        CHECK(found(0) == (w ? 0 : 3)); CHECK(!sure(0) || w);
        u[1].want = 1; run(2300); printf(" second plug, the other one on: %d %d;", found(1), sure(1)); CHECK(found(1) == 3);
        cfg.plugged = 0; again(0); printf(" no cable: %d;", found(0)); CHECK(found(0) == 0); cfg.plugged = 1;
        u[0].want = u[1].want = 0; run(200); u[0].want = u[1].want = 1; run(2300); printf(" both at once: %d %d and %d %d;", found(0), sure(0), found(1), sure(1)); CHECK(found(1) == 3 && (w || found(0) == 3));
        prepare(3); u[0].want = u[1].want = 0; run(200); u[0].want = u[1].want = 1; run(2300);
        printf(" then the game in %u ms;", join_ms(20000)); CHECK(all_on());
        for (int k = 0; k < 2; k++) { again(k); printf(" boots during the game: %d %d, back in %u ms;", found(k), sure(k), join_ms(20000)); CHECK(found(k) == 3 || w); CHECK(all_on()); }      /* a crossed cable is mostly seen, not always */
        puts("");
    }
#endif
    printf("=== Results: %d passed, %d failed ===\n", pass, fail);
    return fail != 0;
}
