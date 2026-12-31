/* Wireless adapters, word by word, as the documentation of gba-link-connection
 * describes them: a buffer of one packet each way, the data of a client travels
 * when the host sends, clients do not hear each other.  How fast the radio
 * really is, nobody has written down; air.* are guesses that the tests vary. */
static struct { uint32_t us, jitter, loss, think, absent, away; } air = { 1500, 1000, 0, 30, 0, 0 };
typedef struct {
    T sd_from, last_word, busy_t; int logged, slow_ok, step, st, cmd, len, got, nans, sent;
    uint32_t arg[40], ans[80], out;
    int hosting, searching, connected, trying, slot; uint32_t id, host, bc[6]; T from, gone;
    uint32_t tx[24], txlen, rx[24], rxlen, crx[4][4], crxlen[4]; T fly_at[4]; int fly[4];
} adapter;
static adapter ad[4];
static uint32_t violations;
static void violation(const char *w) { if (!violations++) printf("  protocol: %s\n", w); }
static int near(int a, int b) { return !(air.away & (1u << a | 1u << b)); }
static adapter *host_of(int i) { for (int j = 0; j < cfg.units; j++) if (ad[j].hosting && ad[j].id == ad[i].host && near(i, j)) return &ad[j]; return 0; }
static void ad_reset(int i) { T s = ad[i].sd_from; memset(&ad[i], 0, sizeof(ad[i])); ad[i].sd_from = s; for (int j = 0; j < 4; j++) u[j].id = j; }

static void fly(int h, T t)             /* host h: what arrives until t */
{
    adapter *a = &ad[h];
    for (int i = 0; i < cfg.units; i++) {
        adapter *c = &ad[i];
        if (!a->fly[i] || a->fly_at[i] > t) continue;
        a->fly[i] = 0;
        if (!c->connected || host_of(i) != a) continue;
        memcpy(c->rx, a->tx, sizeof(c->rx)); c->rxlen = a->txlen;
        if (c->txlen) { memcpy(a->crx[c->slot], c->tx, 16); a->crxlen[c->slot] = c->txlen; c->txlen = 0; }
    }
}
static void hw_run(T to) { for (int i = 0; i < cfg.units; i++) if (ad[i].hosting) fly(i, to); hw_t = to; }

static int ad_command(int i, uint32_t *w)       /* words of the answer, -1: refused */
{
    adapter *a = &ad[i]; int n = 0; T t = u[i].t;
    switch (a->cmd) {
    case 0x10: case 0x17: return 0;
    case 0x16: if (a->len != 6) violation("name"); memcpy(a->bc, a->arg, 24); return 0;
    case 0x19: a->hosting = 1; a->id = rnd() & 0xffff; a->from = t; return 0;
    case 0x1a:
        if (!a->hosting) return -1;
        if (t - a->from < 1 * MS) { violation("asks for clients too early"); return -1; }
        return 0;
    case 0x1c: if (a->hosting || a->connected) return -1; a->searching = 1; a->from = t; return 0;
    case 0x1d: case 0x1e:
        if (!a->searching) return -1;
        for (int j = 0; j < cfg.units; j++) if (ad[j].hosting && near(i, j) && t - a->from > 100 * MS && t - ad[j].from > 50 * MS) {
            uint32_t used = 0;
            for (int k = 0; k < cfg.units; k++) used += ad[k].connected && ad[k].host == ad[j].id;
            w[n++] = used << 16 | ad[j].id; memcpy(w + n, ad[j].bc, 24); n += 6;
        }
        if (a->cmd == 0x1e) a->searching = 0;
        return n;
    case 0x1f: a->host = a->arg[0]; a->trying = 1; a->from = t; return 0;
    case 0x20: case 0x21:
        if (a->trying && !a->connected && t - a->from > 200 * MS && host_of(i)) {
            int s, k;
            for (s = 0; s < 3; s++) { for (k = 0; k < cfg.units; k++) if (ad[k].connected && ad[k].host == a->host && ad[k].slot == s) break; if (k == cfg.units) break; }
            if (s < 3) { a->connected = 1; a->slot = s; a->id = rnd() & 0xffff; }
        }
        w[0] = a->connected ? (uint32_t)a->slot << 16 | a->id : 0x01000000u; return 1;
    case 0x24:
        if (!a->hosting && !a->connected) return -1;
        {
            uint32_t l = a->hosting ? a->arg[0] & 127 : a->arg[0] >> (8 + 5 * a->slot) & 31;
            if (l > (a->hosting ? 87u : 16u) || (int)(l + 3) / 4 != a->len - 1) { violation("length of a packet"); return -1; }
            if (a->hosting) fly(i, t);
            a->txlen = l; memcpy(a->tx, a->arg + 1, sizeof(a->tx));
            if (a->hosting) for (int c = 0; c < cfg.units; c++) {
                int tries = 1;
                a->fly[c] = 0;
                while (tries < 4 && air.loss && rnd() % 100 < air.loss) tries++;
                if (tries < 4) { a->fly[c] = 1; a->fly_at[c] = t + (air.us * (T)tries + rnd() % (air.jitter + 1)) * US; }
            }
        }
        return 0;
    case 0x26:
        if (a->hosting) {
            uint8_t b[64]; uint32_t l = 0; w[0] = 0;
            fly(i, t);
            for (int c = 0; c < 4; c++) { memcpy(b + l, a->crx[c], a->crxlen[c]); l += a->crxlen[c]; w[0] |= a->crxlen[c] << (8 + 5 * c); a->crxlen[c] = 0; }
            memcpy(w + 1, b, l); return l ? 1 + (int)(l + 3) / 4 : 0;
        }
        if (!a->rxlen) return 0;
        n = 1 + (int)(a->rxlen + 3) / 4; w[0] = a->rxlen; memcpy(w + 1, a->rx, a->rxlen); a->rxlen = 0; return n;
    case 0x30: return a->hosting ? 0 : -1;
    }
    violation("unknown command"); return -1;
}
static uint32_t ad_word(int i, uint32_t w)      /* what comes back while w goes out */
{
    static const uint16_t part[11] = { 0x494E, 0x494E, 0x494E, 0x544E, 0x544E, 0x4E45, 0x4E45, 0x4F44, 0x4F44, 0x8001 };
    adapter *a = &ad[i]; uint32_t back = a->out;
    if (!a->logged) {
        if (u[i].speed) violation("login too fast");
        if (u[i].t - a->last_word < 1 * MS) violation("login without a pause");
        a->last_word = u[i].t;
        if (!a->slow_ok) return 0xffffffffu;
        if (a->step < 10 && (w & 0xffff) == part[a->step]) a->step++;
        a->out = (uint32_t)part[a->step] << 16 | (uint16_t)~w;
        if (a->step == 10) { a->logged = 1; a->out = 0x80000000u; }
        return back;
    }
    if (a->sent < a->nans) { if (w != 0x80000000u) violation("speaks instead of listening"); a->out = a->sent + 1 < a->nans ? a->ans[++a->sent] : (a->nans = 0, 0x80000000u); return back; }
    if (a->st == 0) { if (w >> 16 != 0x9966) { violation("no command"); return back; } a->cmd = w & 0xff; a->len = w >> 8 & 0xff; a->got = 0; a->st = 1; }
    else a->arg[a->got++ % 40] = w;
    if (a->got == a->len) {
        int n = ad_command(i, a->ans + 1);
        a->st = 0; a->sent = 0;
        if (n < 0) { a->ans[0] = 0x996601EEu; a->ans[1] = 1; n = 1; } else a->ans[0] = 0x99660080u | (uint32_t)n << 8 | (uint32_t)a->cmd;
        a->nans = n + 1; a->out = a->ans[0];
    }
    return back;
}
static void spend(T ns);
uint32_t link_status(void)
{
    spend(100);
    return (uint32_t)(cur->enable | cur->master << 2 | !cur->armed << 4 | cur->ready << 5 | 0x13 << 8 | (air.absent >> cur->id & 1) << 10 | (cur->armed ? 32 : 0) << 16);
}
void link_ctrl(uint32_t b)
{
    unit *p = cur; adapter *a = &ad[p->id]; spend(100);
    int sd = (b & 0x203) == 0x201;
    if (b & 2) { p->armed = p->ready = 0; p->enable = 0; }
    else { p->enable = b & 1; p->master = b >> 2 & 1; p->speed = b >> 6 & 3; p->chain = b >> 11 & 1; }
    if (sd && !a->sd_from) a->sd_from = p->t;
    if (!sd && a->sd_from) { int ok = p->t - a->sd_from >= 50 * MS; a->sd_from = 0; if (ok) { ad_reset(p->id); a->slow_ok = 1; } else violation("reset too short"); }
}
void link_give(uint32_t w)
{
    unit *p = cur; adapter *a = &ad[p->id]; spend(100);
    if (!p->master) { if (p->enable && !p->armed) { p->armed = 1; p->ready = 0; p->toggle = ~(T)0; } return; }     /* cable.c listens, nobody makes a clock */
    if (!p->enable || p->armed) { violation("word while one is under way"); return; }
    if (a->logged && !p->chain) violation("no ready signals");
    p->armed = 1; p->ready = 0;
    if (air.absent >> p->id & 1) { p->shift = 0xffffffffu; p->toggle = p->chain ? ~(T)0 : p->t + 125 * US; return; }
    p->toggle = p->t + (p->speed ? 16 : 125) * US + (T)(p->chain ? 5 + rnd() % (2 * air.think) : 0) * US;
    p->shift = ad_word(p->id, w);
}
