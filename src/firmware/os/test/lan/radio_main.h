static uint32_t worst(void) { uint32_t m = 0; for (int i = 0; i < 4; i++) for (int k = 0; k < 4; k++) if (u[i].lat_max[k] > m) m = u[i].lat_max[k]; return m; }
static void fresh(int n, int s) { setup(n, GBA, s); memset(ad, 0, sizeof(ad)); violations = 0; air.us = 1500; air.jitter = 1000; air.loss = 0; air.think = 30; air.absent = air.away = 0; app.down_us = 33333; app.up_us = 33333; }
int main(int argc, char **argv)
{
    uint32_t j, from = argc > 1 ? (uint32_t)atoi(argv[1]) : 1, to = argc > 2 ? (uint32_t)atoi(argv[2]) : from; int part = argc > 3 ? atoi(argv[3]) : 7;
    setvbuf(stdout, 0, _IONBF, 0);
    for (uint32_t s = from; s <= to; s++) for (int n = 2; n <= 4; n++) if (part & 1 << (n - 2)) {
        char t[80]; int h;
        fresh(n, (int)s); j = join_ms(20000); snprintf(t, sizeof(t), "%d Pockets, seed %u: connected after %u ms", n, s, j); CHECK(all_on());
        run(5000); CHECK(all_on()); zero(); run(5000); report(t, 5000); CHECK(arrived(1)); CHECK(worst() < 100000);
        for (h = 0; h < n; h++) { app.host = h; run(13000); zero(); run(3000); CHECK(arrived(1)); CHECK(worst() < 100000); } report(" the last one has the server", 3000);
        app.all = 1; app.up_us = 150000; run(2000); zero(); run(3000); app.all = 0; app.up_us = 33333; report(" players speak to everybody", 3000); CHECK(arrived(1)); CHECK(worst() < 150000);
        app.host = 0; run(13000); air.loss = 20; zero(); run(5000); report(" one packet in five is lost", 5000); CHECK(arrived(1));
        air.loss = 0; air.us = 5000; air.jitter = 4000; zero(); run(5000); report(" slow air", 5000); CHECK(arrived(n < 4 ? 0.9 : 0.5));
        air.us = 1500; air.jitter = 1000; cfg.irqs_off = 3000; run(1000); zero(); run(3000); report(" interrupts off for up to 8 ms", 3000); CHECK(arrived(n < 4 ? 1 : 0.9)); cfg.irqs_off = 0;
        app.down = 1400; app.down_us = 20000; zero(); run(4000); report(" far too much", 4000); app.down = 100; app.down_us = 33333; run(3000); CHECK(!u[0].wrong && !u[1].wrong);
        for (h = 0; h < 2; h++) {       /* one of them is the host of the radio */
            u[h].want = 0; run(5000); u[h].want = 1; for (int i = 0; i < n; i++) u[i].last[h] = 0; j = join_ms(30000); printf(" game %d restarted: %u ms\n", h, j); CHECK(all_on());
            run(13000); zero(); run(2000); CHECK(arrived(1));
        }
        air.away = 2; run(6000); air.away = 0; j = join_ms(30000); printf(" out of range and back: %u ms\n", j); CHECK(all_on()); run(13000); zero(); run(2000); CHECK(arrived(1));
        for (int i = 0; i < n; i++) CHECK(!u[i].wrong);
        CHECK(!violations);
        whole = 1; fresh(n, (int)s); whole = 0; j = join_ms(40000); printf(" the whole thing, from no ChisLink over no cable to the adapter: %u ms\n", j); CHECK(all_on()); run(13000); zero(); run(3000); CHECK(arrived(1)); CHECK(!violations);
        if (n > 2) continue;
        fresh(1, (int)s); air.absent = 1; run(3000); cur = &u[0]; CHECK(u[0].state() == RADIO_NOTHING);
        fresh(1, (int)s); run(3000); cur = &u[0]; CHECK(u[0].state() == RADIO_ALONE); CHECK(!violations);
    }
    printf("=== Results: %d passed, %d failed ===\n", pass, fail);
    return fail != 0;
}
