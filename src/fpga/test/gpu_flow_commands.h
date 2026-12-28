// SPDX-License-Identifier: Apache-2.0

// The os30 commands of GPU_STATUS bits 23 and 25 against the commands that were there before them. Every round builds one
// random scene and draws it twice, the old and the new way. Colour and depth must be the same, word by word.
//   short    0x6A and 0x6C with 0x6B against 0x5D; one 0x5B with several triangles against one each; vertex slots that stay
//            while a CPU triangle (0x4E) is drawn
//   factor   0x59 with the depth factor of 0x50 against 0x56 with that depth
//   palette  textures with one byte per texel and a palette (0x6D) against the same textures with 16 bits; 0x60 with one
//            word against three
// And one random list of commands three times, because the GPU prepares rows and triangles beside the pixels of the ones
// before (INCLUDE_ROW_FLOW, INCLUDE_TRI_AHEAD):
//   ahead    command by command with the GPU idle in between, in one piece, and in pieces with pauses
static const int FLOW_W = 160, FLOW_H = 96;
static const uint32_t FLOW_Z = 0x00200000u, FLOW_BYTES = FLOW_W * FLOW_H * 2, FLOW_BACK = 0x5a5a5a5au;

// The ring holds 4,096 words: let the GPU catch up before more than 3,000 wait here.
static void flow_room(size_t words) {
    if (pending_stream.size() + words > 3000) submit_and_wait(5000000);
}

static uint64_t flow_sum;                       // of all pictures: the same for all builds that draw the same
static const std::vector<const char *> FLOW_WAYS = {"the old way", "the new way"};
// The other way to wait for the end: until the status register says that nothing is left to do.
static bool flow_wait_idle() {
    gpu_kick(); tick(8);
    for (int t = 0; t < 1000000; ++t, tick()) if (!(mmio_read(REG_STATUS) & 1)) return true;
    return false;
}
template <class Scene>
static bool flow_compare(const char *name, int round, uint32_t noise, long &painted, Scene scene,
                         const std::vector<const char *> &ways = FLOW_WAYS, bool depth_too = true, int width = FLOW_W) {
    std::vector<std::vector<uint32_t>> got(ways.size());
    char why[200];
    for (int way = 0; way < (int)ways.size(); ++way) {
        RcfRandom r{noise | 1ull};
        gpu_init();
        for (uint32_t a = 0; a < FLOW_BYTES; a += 4) {
            sdram_write((FB_BASE_BYTE + a) >> 2, FLOW_BACK);
            sdram_write((FLOW_Z + a) >> 2, noise & 1 ? r() : 0);
        }
        scene(way);
        if (!(way == 2 ? flow_wait_idle() : submit_and_wait(1000000))) {
            snprintf(why, sizeof why, "timeout, round %d, %s", round, ways[way]);
            check_fail(name, why); return false;
        }
        for (uint32_t base : {FB_BASE_BYTE, FLOW_Z})
            for (uint32_t a = 0; a < FLOW_BYTES && (depth_too || base != FLOW_Z); a += 4) got[way].push_back(sdram_read((base + a) >> 2));
    }
    for (uint32_t i = 0; i < got[0].size(); ++i) {
        const uint32_t k = i % (FLOW_BYTES / 4);
        for (size_t way = 1; way < ways.size(); ++way) if (got[0][i] != got[way][i]) {
            snprintf(why, sizeof why, "round %d: %s at x=%u, y=%u is %08x %s, %08x %s", round,
                     i == k ? "colour" : "depth", k * 2 % width, k * 2 / width, got[0][i], ways[0], got[way][i], ways[way]);
            check_fail(name, why); return false;
        }
        painted += i == k && got.back()[i] != FLOW_BACK;
        flow_sum = (flow_sum ^ got[0][i]) * 0x100000001B3ull;
    }
    return true;
}

static ParamSpanListWire flow_surface(uint32_t tex, int w, int h, int z_mode) {
    ParamSpanListWire p = make_vert_tri_surface();
    p.fb_major_step = FLOW_W * 2; p.fb_minor_step = 2;
    p.tex_addr = tex; p.tex_width = w; p.tex_w_mask = w - 1; p.tex_h_mask = h - 1;
    p.flags = SPAN_PERSP | (1u << 7);
    p.z_mode = z_mode; p.z_base = FLOW_Z; p.z_major_step = FLOW_W * 2; p.z_minor_step = 2;
    p.subpix_y = 1;
    return p;
}

struct FlowCpuTriangle { int16_t x[3], y[3]; int32_t s[3], t[3], zi[3], depth[3]; uint16_t rgb[3]; };
static FlowCpuTriangle flow_cpu_triangle(RcfRandom &r, int size, int width = FLOW_W, int height = FLOW_H) {
    FlowCpuTriangle c;
    const int cx = r.in(0, width * 16 - 1), cy = r.in(0, height * 16 - 1);
    for (int k = 0; k < 3; ++k) {
        c.x[k] = (int16_t)std::max(0, std::min(width * 16 - 1, cx + r.in(-size, size)));
        c.y[k] = (int16_t)std::max(0, std::min(height * 16 - 1, cy + r.in(-size, size)));
        c.s[k] = r.in(-0x400000, 0x400000); c.t[k] = r.in(-0x400000, 0x400000);
        c.zi[k] = r.in(0x4000, 0x20000); c.depth[k] = r.in(1, 0x7fffff) << r.in(0, 7);
        c.rgb[k] = (uint16_t)r();
    }
    if (r.in(0, 5) == 0) c.zi[1] = c.zi[2] = c.zi[0];       // no perspective, but not 1.0 either
    return c;
}
static void flow_draw_cpu(const FlowCpuTriangle &c) {
    flow_room(18);
    emit_draw_vert_tri_rgb_raw(c.x, c.y, c.s, c.t, c.zi, c.rgb, c.depth);
}

struct FlowVertex { int32_t x, y, z, s, t; uint16_t rgb; };
struct FlowBatch {
    std::vector<FlowVertex> v;
    std::vector<uint32_t> triangles;
    std::vector<int> order;                 // 0x6C names its slots, so the vertices can come in any order
    std::vector<int> pieces;                // triangles per 0x5B
    bool fine, keep_st, st_first, cpu, factor;
    FlowCpuTriangle between;
};
static FlowBatch flow_batch(RcfRandom &r, int limit, int spread_max, int scale) {
    FlowBatch b;
    const int n = r.in(1, 32), many = r.in(0, 9) == 0, m = many ? r.in(40, 200) : r.in(1, 12);
    const int spread = many ? spread_max / 6 : r.in(spread_max / 8, spread_max);
    const int off = r.in(0, 3) ? std::min(limit - spread, limit / 8) : limit - spread;      // mostly near the middle of the view
    int32_t c[3];
    for (int32_t &x : c) x = r.in(-off, off);
    for (int k = 0; k < n; ++k) {
        FlowVertex v;
        v.x = (c[0] + r.in(-spread, spread)) * scale + r.in(0, scale - 1);
        v.y = (c[1] + r.in(-spread, spread)) * scale + r.in(0, scale - 1);
        v.z = (c[2] + r.in(-spread, spread)) * scale + r.in(0, scale - 1);
        v.s = r.in(-0x200000, 0x200000); v.t = r.in(-0x200000, 0x200000);
        v.rgb = (uint16_t)r();
        b.v.push_back(v); b.order.insert(b.order.begin() + r.in(0, k), k);
    }
    for (int k = 0; k < m; ++k)
        b.triangles.push_back(r.in(0, n - 1) | r.in(0, n - 1) << 5 | r.in(0, n - 1) << 10 | r.in(0, 9) % 4 << 15);
    for (int left = m; left; left -= b.pieces.back()) b.pieces.push_back(r.in(1, std::min(left, 127)));
    b.fine = r.in(0, 1); b.keep_st = r.in(0, 2) == 0; b.st_first = r.in(0, 1); b.cpu = r.in(0, 3) == 0; b.factor = r.in(0, 2);
    b.between = flow_cpu_triangle(r, 300);
    return b;
}
static void flow_triangles(const FlowBatch &b, bool together) {
    size_t at = 0;
    for (int piece : together ? b.pieces : std::vector<int>(b.triangles.size(), 1)) {
        flow_room(piece + 1);
        ring_cmd(0x5B, piece);
        while (piece--) ring_write(b.triangles[at++]);
    }
}
// The object state takes the middle and the scale of y in 1/16 pixel, because the surface has subpix_y.
static void flow_matrix(RcfRandom &r, int32_t M[20], int one, int near_z, int far_z) {
    std::fill(M, M + 20, 0);
    for (int row = 0; row < 3; ++row) {
        for (int k = 0; k < 3; ++k) M[row * 4 + k] = r.in(-(one / 7 * 4), one / 7 * 4);
        M[row * 4 + 3] = row == 2 ? 256 * r.in(near_z, far_z) : 256 * r.in(-15, 15);
    }
}

static void test_flow_short(int rounds, uint32_t seed) {
    printf("TEST flow_short rounds=%d seed=%u\n", rounds, seed);
    long painted = 0, kept = 0, triangles = 0;
    for (int round = 0; round < rounds; ++round) {
        RcfRandom r{(uint64_t)seed * 0x9E3779B97F4A7C15ull + (uint64_t)round * 0xD1B54A32D192ED03ull + 3};
        for (int i = 0; i < 8; ++i) r();
        int32_t M[20], xs = r.in(300, 1200), ys = r.in(300, 1200);
        flow_matrix(r, M, 1 << 22, 240, 600);               // positions up to 128 units, times 4/7 in each of three products
        std::vector<FlowBatch> batches;
        int32_t st[32][2]; size_t known = 0;                // what the slots hold
        for (int n = r.in(1, 5); n; --n) {
            FlowBatch b = flow_batch(r, 126, 40, 256);
            b.keep_st &= b.v.size() <= known;
            for (size_t k = 0; k < b.v.size(); ++k)
                if (b.keep_st) { b.v[k].s = st[k][0]; b.v[k].t = st[k][1]; }
                else { st[k][0] = b.v[k].s; st[k][1] = b.v[k].t; }
            known = std::max(known, b.v.size()); kept += b.keep_st; triangles += b.triangles.size();
            batches.push_back(b);
        }
        uint16_t texels[64];
        for (uint16_t &x : texels) x = (uint16_t)r();
        const int z_mode = r.in(0, 3);
        if (!flow_compare("flow_short", round, r(), painted, [&](int way) {
            for (int k = 0; k < 64; ++k) sdram_write_u16_le(TEX_BASE_BYTE + 2 * k, texels[k]);
            emit_set_tri_state_raw(flow_surface(TEX_BASE_BYTE, 8, 8, z_mode), 0, FLOW_W, 0, FLOW_H);
            // Without a depth buffer the depth factor changes nothing: it must not move the corners.
            emit_set_object_state_raw(M, FLOW_W / 2, FLOW_H / 2 * 16, xs, ys * 16, 1024, 3u | (uint32_t)(way && z_mode == 0) << 31);
            for (const FlowBatch &b : batches) {
                const uint32_t n = b.v.size();
                flow_room(6 * n + 2);
                if (!way) {
                    if (b.cpu) flow_draw_cpu(b.between);
                    ring_cmd(0x5D, 6 * n);
                    for (uint32_t k = 0; k < n; ++k) {
                        const FlowVertex &v = b.v[k];
                        for (uint32_t w : {(uint32_t)v.rgb << 16 | k, (uint32_t)v.x, (uint32_t)v.y, (uint32_t)v.z, (uint32_t)v.s, (uint32_t)v.t})
                            ring_write(w);
                    }
                    flow_triangles(b, false);
                    continue;
                }
                auto coordinates = [&]() {
                    ring_cmd(0x6B, 2 * n);
                    for (const FlowVertex &v : b.v) { ring_write(v.s); ring_write(v.t); }
                };
                if (!b.keep_st && b.st_first) coordinates();
                if (b.fine) {
                    ring_cmd(0x6C, 4 * n);
                    for (int k : b.order) {
                        const FlowVertex &v = b.v[k];
                        for (uint32_t w : {(uint32_t)v.rgb << 16 | k, (uint32_t)v.x, (uint32_t)v.y, (uint32_t)v.z}) ring_write(w);
                    }
                } else {
                    ring_cmd(0x6A, 2 * n);
                    for (const FlowVertex &v : b.v) {
                        ring_write((uint32_t)(uint16_t)v.y << 16 | (uint16_t)v.x);
                        ring_write((uint32_t)v.rgb << 16 | (uint16_t)v.z);
                    }
                }
                if (!b.keep_st && !b.st_first) coordinates();
                if (b.cpu) flow_draw_cpu(b.between);
                flow_triangles(b, true);
            }
        })) return;
    }
    printf("  triangles=%ld, batches with kept texture coordinates=%ld, words drawn=%ld\n", triangles, kept, painted);
    if (painted > 100L * rounds) check_pass("flow_short"); else check_fail("flow_short", "nothing drawn");
}

static void test_flow_factor(int rounds, uint32_t seed) {
    printf("TEST flow_factor rounds=%d seed=%u\n", rounds, seed);
    long painted = 0, full = 0, scaled = 0;
    for (int round = 0; round < rounds; ++round) {
        RcfRandom r{(uint64_t)seed * 0x9E3779B97F4A7C15ull + (uint64_t)round * 0xD1B54A32D192ED03ull + 5};
        for (int i = 0; i < 8; ++i) r();
        int32_t M[20], xs = r.in(100, 500), ys = r.in(100, 500);
        flow_matrix(r, M, 1 << 24, 125, r.in(0, 1) ? 180 : 500);    // whole units here
        std::vector<FlowBatch> batches;
        for (int n = r.in(1, 5); n; --n) batches.push_back(flow_batch(r, 70, 40, 1));
        uint16_t texels[64];
        for (uint16_t &x : texels) x = (uint16_t)r();
        if (!flow_compare("flow_factor", round, r(), painted, [&](int way) {
            for (int k = 0; k < 64; ++k) sdram_write_u16_le(TEX_BASE_BYTE + 2 * k, texels[k]);
            emit_set_tri_state_raw(flow_surface(TEX_BASE_BYTE, 8, 8, 3), 0, FLOW_W, 0, FLOW_H);
            for (const FlowBatch &b : batches) {
                flow_room(9 * b.v.size() + 27);
                emit_set_object_state_raw(M, FLOW_W / 2, FLOW_H / 2 * 16, xs, ys * 16, 256, 3u | (uint32_t)(way && b.factor) << 31);
                if (way) ring_cmd(0x59, 5 * b.v.size());
                for (size_t k = 0; k < b.v.size(); ++k) {
                    const FlowVertex &v = b.v[k];
                    if (way) {
                        ring_write(k); ring_write((uint32_t)(uint16_t)v.y << 16 | (uint16_t)v.x);
                        ring_write((uint32_t)v.rgb << 16 | (uint16_t)v.z); ring_write(v.s); ring_write(v.t);
                        continue;
                    }
                    int32_t c[3];
                    for (int row = 0; row < 3; ++row)
                        c[row] = (int32_t)(((int64_t)M[row * 4] * v.x + (int64_t)M[row * 4 + 1] * v.y + (int64_t)M[row * 4 + 2] * v.z) >> 16) + M[row * 4 + 3];
                    uint32_t depth = (uint32_t)((1ull << 38) / (uint32_t)std::max(c[2], 256));
                    if (b.factor) { full += depth > 0x7fffff; ++scaled; depth = std::min(depth, 0x7fffffu) << 8; }
                    emit_load_vert_clip_raw(k, c[0], c[1], c[2], v.s, v.t, v.rgb, depth);
                }
                flow_triangles(b, false);
            }
        })) return;
    }
    printf("  corners with the factor=%ld, at its limit=%ld, words drawn=%ld\n", scaled, full, painted);
    if (painted > 100L * rounds && full && full < scaled) check_pass("flow_factor"); else check_fail("flow_factor", "nothing tested");
}

static void test_flow_palette(int rounds, uint32_t seed) {
    printf("TEST flow_palette rounds=%d seed=%u\n", rounds, seed);
    long painted = 0, loads = 0, words = 0, draws = 0, short_states = 0;
    for (int round = 0; round < rounds; ++round) {
        RcfRandom r{(uint64_t)seed * 0x9E3779B97F4A7C15ull + (uint64_t)round * 0xD1B54A32D192ED03ull + 7};
        for (int i = 0; i < 8; ++i) r();
        // Up to three textures, each with one or more sets of colours. The old way needs a copy for every set.
        struct Texture { int w, h, first; uint32_t at; std::vector<uint8_t> index; };
        struct Look { int texture; uint32_t at; std::vector<uint16_t> colour; };
        struct Draw { int look, z_mode; bool bytes, blend, key; uint8_t alpha; uint32_t state, tint; FlowCpuTriangle c; };
        std::vector<Texture> textures; std::vector<Look> looks; std::vector<Draw> list;
        uint32_t next = TEX_BASE_BYTE;
        for (int n = r.in(1, 3); n; --n) {
            Texture t; const int colours = 32 << r.in(0, 3);
            t.w = 8 << r.in(0, 3); t.h = 8 << r.in(0, 3); t.first = colours * r.in(0, 512 / colours - 1);
            t.at = next + r.in(0, 15); next = (t.at + t.w * t.h + 3) & ~3u;
            for (int k = 0; k < t.w * t.h; ++k) t.index.push_back(r.in(0, colours - 1));
            for (int sets = r.in(1, 3), k = 0; k < sets; ++k) {
                Look l; l.texture = textures.size(); l.at = next; next += 2 * t.w * t.h;
                if (k) l.colour = looks.back().colour; else l.colour.resize(colours);
                const int a = k ? r.in(0, colours - 1) : 0, b = k ? r.in(a, colours - 1) : colours - 1;
                for (int i = a; i <= b; ++i) l.colour[i] = r.in(0, 7) ? (uint16_t)r() : 0;      // 0 is the texel that a key leaves out
                looks.push_back(l);
            }
            textures.push_back(t);
        }
        const uint32_t tints[2][2] = {{r() & 0x3fff1fffu, r() & 0x00ff1fffu}, {r() & 0x3fff1fffu, r() & 0x00ff1fffu}};
        for (int n = r.in(3, 14); n; --n) {
            Draw d; d.look = r.in(0, (int)looks.size() - 1); d.bytes = r.in(0, 4); d.blend = r.in(0, 2) == 0; d.key = r.in(0, 3) == 0;
            d.z_mode = r.in(0, 3); d.alpha = (uint8_t)r(); d.tint = r.in(0, 1);
            const uint32_t depth_function[3] = {1, 3, 7};
            d.state = d.alpha << 8 | 0x80u | (r.in(0, 3) == 0 ? 0x40u : 0) | depth_function[r.in(0, 2)] << 3 | (d.blend ? r.in(1, 5) : 0);
            d.c = flow_cpu_triangle(r, r.in(60, 900));
            list.push_back(d);
        }
        draws += list.size();
        if (!flow_compare("flow_palette", round, r(), painted, [&](int way) {
            for (const Texture &t : textures)
                for (size_t k = 0; k < t.index.size(); ++k) sdram_write_byte(t.at + k, t.index[k]);
            for (const Look &l : looks)
                for (size_t k = 0; k < textures[l.texture].index.size(); ++k)
                    sdram_write_u16_le(l.at + 2 * k, l.colour[textures[l.texture].index[k]]);
            std::vector<int> held(512, -1);                 // the colours the GPU holds, -1: not known
            int tint = -1;
            for (const Draw &d : list) {
                const Look &l = looks[d.look]; const Texture &t = textures[l.texture];
                flow_room(200);
                ParamSpanListWire p = flow_surface(l.at, t.w, t.h, d.z_mode);
                if (way && d.bytes) {
                    int a = 512, b = -1;                    // the pairs of colours that differ
                    for (int k = 0; k < (int)l.colour.size(); ++k)
                        if (held[t.first + k] != l.colour[k]) { a = std::min(a, k / 2); b = k / 2; }
                    if (b >= a) {
                        ring_cmd(0x6D, b - a + 2); ring_write(t.first / 2 + a);
                        for (int k = a; k <= b; ++k) ring_write((uint32_t)l.colour[2 * k + 1] << 16 | l.colour[2 * k]);
                        for (int k = 2 * a; k < 2 * b + 2; ++k) held[t.first + k] = l.colour[k];
                        ++loads; words += b - a + 1;
                    }
                    p.tex_addr = t.at; p.attr_mode |= 4; p.colormap_id = t.first / 32;
                }
                p.flags |= (d.blend ? 2u : 0) | (d.key ? 4u : 0); p.const_alpha = d.alpha;
                if (way && tint == (int)d.tint) { ring_cmd(0x60, 1); ring_write(d.state); ++short_states; }
                else { ring_cmd(0x60, 3); ring_write(d.state); ring_write(tints[d.tint][0]); ring_write(tints[d.tint][1]); tint = d.tint; }
                emit_set_tri_state_raw(p, 0, FLOW_W, 0, FLOW_H);
                flow_draw_cpu(d.c);
            }
        })) return;
    }
    printf("  draws=%ld, palette loads=%ld with %ld pairs, short states=%ld, words drawn=%ld\n", draws, loads, words, short_states, painted);
    if (painted > 100L * rounds && loads && short_states) check_pass("flow_palette"); else check_fail("flow_palette", "nothing tested");
}

// Everything a triangle depends on changes between the triangles: whatever the GPU takes up beside the pixels must not
// reach the ones before. Textures lie in the SDRAM or in the fast texture memory (route bit); there they change, too.
// expected: the sum of the pictures of a GPU without INCLUDE_ROW_FLOW and INCLUDE_TRI_AHEAD, or 0.
static void test_flow_ahead(int rounds, uint32_t seed, uint64_t expected) {
    printf("TEST flow_ahead rounds=%d seed=%u\n", rounds, seed);
    static const uint32_t LIGHT = 0x00300000u, ALPHA = 0x00380000u;     // a wild coordinate stays inside free memory
    static const int LIGHT_BITS = 5;
    long painted = 0, commands = 0, triangles = 0; uint64_t clocks[3] = {};
    for (int round = 0; round < rounds; ++round) {
        RcfRandom r{(uint64_t)seed * 0x9E3779B97F4A7C15ull + (uint64_t)round * 0xD1B54A32D192ED03ull + 11};
        for (int i = 0; i < 8; ++i) r();
        const bool fast_memory = r.in(0, 2), marked = r.in(0, 2) == 0, wide = r.in(0, 2) == 0;
        const int W = wide ? 2 * FLOW_W : FLOW_W, H = wide ? FLOW_H / 2 : FLOW_H;       // the same memory; rows of more than 255 pixels
        std::vector<std::vector<uint32_t>> list;          // an empty one: the CPU changes the memory (touched), after a fence
        std::vector<std::vector<std::pair<uint32_t, uint32_t>>> touched;
        auto add = [&](auto emit) { pending_stream.clear(); emit(); list.push_back(pending_stream); pending_stream.clear(); };

        // Three textures, the last one with one byte per texel, a plane of alpha for each of them and one lightmap
        struct Texture { int w, h; uint32_t at, words; };
        Texture tex[3]; uint32_t next = TEX_BASE_BYTE;
        for (int k = 0; k < 3; ++k) {
            tex[k].w = 8 << r.in(0, 2); tex[k].h = 8 << r.in(0, 2);
            tex[k].at = next; tex[k].words = tex[k].w * tex[k].h / (k == 2 ? 4 : 2); next += tex[k].words * 4 + 4 * r.in(0, 9);
        }
        std::vector<std::pair<uint32_t, std::vector<uint32_t>>> store;
        auto texels = [&](int n, bool bytes) {
            std::vector<uint32_t> w;
            for (int k = 0; k < n; ++k) w.push_back(bytes ? r() : (r.in(0, 7) ? r() & 0xffffu : 0) | (r.in(0, 7) ? r() << 16 : 0));   // 0 is the key
            return w;
        };
        for (int k = 0; k < 3; ++k) {
            store.push_back({tex[k].at, texels(tex[k].words, k == 2)});
            store.push_back({ALPHA + 0x4000u * k, texels(tex[k].w * tex[k].h / 4, true)});
        }
        store.push_back({LIGHT, texels(1 << (2 * LIGHT_BITS - 1), false)});

        // What the next surface state says
        int z_mode = 3, unit = 0, texture = 0, clip[4] = {0, W, 0, H};
        bool blend = false, key = false, extension = false; uint8_t alpha = 255;
        auto surface = [&]() {
            const Texture &t = tex[texture];
            ParamSpanListWire p = flow_surface(t.at, t.w, t.h, z_mode);
            p.fb_major_step = p.z_major_step = 2 * W;
            p.flags |= (unit ? 1u : 0) | (blend ? 2u : 0) | (key ? 4u : 0); p.const_alpha = alpha;
            if (texture == 2) { p.attr_mode |= 4; p.colormap_id = r.in(0, 7); }     // 256 of the 512 colours
            add([&] { emit_set_tri_state_raw(p, clip[0], clip[1], clip[2], clip[3]); });
        };
        auto new_surface = [&]() {
            if (r.in(0, 1)) texture = r.in(0, 2);
            if (r.in(0, 1)) z_mode = r.in(0, 9) ? r.in(0, 3) : 3;
            blend = r.in(0, 2) == 0; key = r.in(0, 3) == 0; alpha = (uint8_t)r();
            const bool small = r.in(0, 4) == 0;
            const int w = small ? r.in(1, 60) : W, h = small ? r.in(1, 40) : H;
            clip[0] = r.in(0, W - w); clip[1] = clip[0] + w; clip[2] = r.in(0, H - h); clip[3] = clip[2] + h;
            surface();
        };
        auto fragment = [&](bool first = false) {
            extension = unit || r.in(0, 9);               // a surface with a second texture needs it: the pipe waits for that texel
            const uint32_t state = (r() & 0xff00u) | (extension ? 0x80u : 0) | (r.in(0, 3) == 0 ? 0x40u : 0)
                                 | (r.in(0, 2) ? 3 : r.in(0, 7)) << 3 | (r.in(0, 1) ? 0 : r.in(1, 5));
            const bool alone = !first && r.in(0, 1); const uint32_t a = r() & 0x3fff1fffu, b = r() & 0x00ff1fffu;
            add([&] { ring_cmd(0x60, alone ? 1 : 3); ring_write(state); if (!alone) { ring_write(a); ring_write(b); } });
        };
        auto second_texture = [&]() {                     // none, the lightmap or a plane of alpha
            if (unit && r.in(0, 1)) {                     // the same one, from another place or with another limit
                const uint32_t moved = (r() & 0x00070007u) + 0x00400040u, plane = ALPHA + 0x4000u * r.in(0, 2);
                const uint32_t control = (r.in(0, 1) ? 1u << 19 : 0) | 4u << 16 | 1u << 20 | (uint32_t)r.in(0, 40000);
                if (unit == 1) add([&] { ring_cmd(0x66, 3); ring_write(LIGHT); ring_write(moved); ring_write(0x80u | r.in(1, 3) << 4 | LIGHT_BITS); });
                else add([&] { ring_cmd(0x63, 2); ring_write(plane); ring_write(control); });
                return;
            }
            unit = r.in(0, 2);
            if (unit && !extension) fragment();
            const uint32_t moved = (r() & 0x00070007u) + 0x00400040u, shift = r.in(1, 3);
            const uint32_t control = (r.in(0, 1) ? 1u << 19 : 0) | 4u << 16 | (unit == 2 ? 1u << 20 : 0) | (uint32_t)r.in(0, 40000);
            const uint32_t plane = ALPHA + 0x4000u * texture;
            add([&] { ring_cmd(0x66, 3); ring_write(LIGHT); ring_write(moved); ring_write((unit == 1 ? 0x80u : 0) | shift << 4 | LIGHT_BITS); });
            add([&] { ring_cmd(0x63, 2); ring_write(plane); ring_write(unit == 2 ? control : r.in(0, 1) ? 0 : control); });
            surface();
        };
        auto object = [&]() {
            int32_t M[20]; const int32_t xs = r.in(300, 1200), ys = r.in(300, 1200);
            flow_matrix(r, M, 1 << 22, 240, 600);
            add([&] { emit_set_object_state_raw(M, W / 2, H / 2 * 16, xs, ys * 16, 1024, 3u | (uint32_t)(r.in(0, 3) == 0) << 31); });
        };
        auto vertices = [&](bool all) {
            const int kind = all ? 0 : r.in(0, 4), n = all ? 32 : kind == 4 ? 1 : r.in(1, 32), wide[4] = {1, 5, 15, 40}, spread = wide[r.in(0, 3)];
            const bool whole = kind == 3; const int scale = whole ? 4 : 256;           // 0x59 takes positions without a fraction
            int32_t c[3]; for (int32_t &x : c) x = r.in(-60, 60);
            auto place = [&](int row) { return (uint32_t)((c[row] + r.in(-spread, spread)) * scale + r.in(0, scale - 1)); };
            auto coordinate = [&]() { return (uint32_t)r.in(-0x200000, 0x200000); };
            const int first = kind == 1 ? 0 : r.in(0, 31);
            add([&] {
                switch (kind) {
                case 0: ring_cmd(0x5D, 6 * n); break;
                case 1: ring_cmd(0x6A, 2 * n); break;
                case 2: ring_cmd(0x6C, 4 * n); break;
                case 3: ring_cmd(0x59, 5 * n); break;
                }
                for (int k = 0; k < n; ++k) {
                    const uint32_t slot = (first + k) & 31, rgb = r() << 16;
                    switch (kind) {
                    case 0: ring_write(rgb | slot); for (int row = 0; row < 3; ++row) ring_write(place(row)); ring_write(coordinate()); ring_write(coordinate()); break;
                    case 1: ring_write(place(1) << 16 | (place(0) & 0xffffu)); ring_write(rgb | (place(2) & 0xffffu)); break;
                    case 2: ring_write(rgb | slot); for (int row = 0; row < 3; ++row) ring_write(place(row)); break;
                    case 3: ring_write(slot); ring_write(place(1) << 16 | (place(0) & 0xffffu)); ring_write(rgb | (place(2) & 0xffffu));
                            ring_write(coordinate()); ring_write(coordinate()); break;
                    case 4: emit_load_vert_clip_raw(slot, r.in(-20000, 20000), r.in(-20000, 20000), r.in(20000, 90000), (int32_t)coordinate(),
                                                    (int32_t)coordinate(), (uint16_t)r(), (uint32_t)r.in(1, 0x7fffff) << r.in(0, 7)); break;
                    }
                }
            });
        };
        auto draw = [&]() {
            if (r.in(0, 2) == 0) {
                const int sizes[6] = {5, 40, 200, 600, 1500, 6000};
                FlowCpuTriangle c = flow_cpu_triangle(r, sizes[r.in(0, 5)], W, H);
                if (r.in(0, 2) == 0) {                    // a needle: no pixel in its first rows, so they come long after its set-up
                    const int x = 16 * r.in(8, W - 8) + r.in(0, 15), y = 16 * r.in(0, H / 2) + r.in(0, 15), h = 16 * r.in(10, H / 2 - 2);
                    c.x[0] = (int16_t)x; c.x[1] = (int16_t)(x + r.in(4, 60)); c.x[2] = (int16_t)(x - r.in(0, 20));
                    c.y[0] = (int16_t)y; c.y[1] = c.y[2] = (int16_t)(y + h);
                }
                add([&] { flow_draw_cpu(c); }); ++triangles; return;
            }
            const int n = r.in(0, 3) ? r.in(1, 5) : r.in(6, 40);
            add([&] {
                ring_cmd(0x5B, n);
                for (int k = 0; k < n; ++k) ring_write(r.in(0, 31) | r.in(0, 31) << 5 | r.in(0, 31) << 10 | r.in(0, 9) % 4 << 15);
            });
            triangles += n;
        };
        // The GPU must not know the pixels of a triangle any more when the CPU has changed them since.
        auto touch = [&]() {
            if (r.in(0, 3)) {                             // a surface that reads them all: a depth test and blending, nothing cut off
                z_mode = r.in(0, 2) ? 2 : 3; blend = r.in(0, 2) != 0; key = false; clip[0] = clip[2] = 0; clip[1] = W; clip[3] = H;
                surface(); fragment();
            }
            FlowCpuTriangle c = flow_cpu_triangle(r, r.in(8, 20), W, H), again = c;
            int x = std::max(0, std::min(W - 8, c.x[0] / 16 - 4)) & ~1, y = std::max(0, std::min(H - 4, c.y[0] / 16 - 2));
            if (r.in(0, 3)) {                             // one row, eight pixels: the line of memory that the GPU read last
                const int width = r.in(0, 1) ? 60 : 120, right = 32 * r.in(0, 2);  // two or four pixels; the second time also further
                x &= ~7;                                                            // right, on words that were read but not written
                for (int k = 0; k < 3; ++k) { c.x[k] = (int16_t)(16 * x + (k == 1 ? width : 1)); c.y[k] = (int16_t)(16 * y + (k == 2 ? 17 : 1)); }
                again = c;
                for (int k = 0; k < 3; ++k) again.x[k] += right;
            }
            add([&] { flow_draw_cpu(c); });
            list.push_back({}); touched.push_back({});
            for (int row = y; row < y + 4; ++row) for (int k = x; k < x + 8; k += 2) for (uint32_t base : {FB_BASE_BYTE, FLOW_Z})
                touched.back().push_back({(base + (row * W + k) * 2) >> 2, r()});
            add([&] { flow_draw_cpu(again); });
            triangles += 2;
        };
        auto palette = [&](bool all) {
            const int first = all ? 0 : r.in(0, 255), n = all ? 256 : r.in(1, std::min(40, 256 - first));
            add([&] { ring_cmd(0x6D, n + 1); ring_write(first); for (int k = 0; k < n; ++k) ring_write(r() & (r.in(0, 7) ? 0xffffffffu : 0xffff0000u)); });
        };

        if (r.in(0, 3) == 0) draw();                      // nothing to draw on yet: nothing happens
        new_surface(); object(); vertices(true); palette(true); fragment(true);  // corners count only behind a surface state
        for (int n = r.in(20, 70); n; --n) {
            const int what = r.in(0, 99);
            if (what < 42) draw();
            else if (what < 45) touch();
            else if (what < 60) vertices(false);
            else if (what < 64) {                         // new coordinates for the vertices from slot 0 on
                const int count = r.in(1, 32);
                add([&] { ring_cmd(0x6B, 2 * count); for (int k = 0; k < 2 * count; ++k) ring_write((uint32_t)r.in(-0x200000, 0x200000)); });
            } else if (what < 74) new_surface();
            else if (what < 80) fragment();
            else if (what < 84) second_texture();
            else if (what < 86) object();
            else if (what < 89) palette(false);
            else if (what < 92) {                         // an offset for the depth, or none
                const int factors[6] = {1, -1, 2, -2, 4, -4}, factor = factors[r.in(0, 5)], units = r.in(-1, 1) * (1 << r.in(0, 24));
                if (r.in(0, 2)) add([&] { ring_cmd(0x64, 2); ring_write((uint32_t)factor); ring_write((uint32_t)units); });
                else add([&] { ring_cmd(0x62, 1); ring_write(0); });
            } else if (what < 95) {                       // a clear of a part, or of the whole depth buffer
                const bool whole = r.in(0, 2) == 0, colour = !whole && r.in(0, 1);
                const int w = whole ? W : r.in(1, W), h = whole ? H : r.in(1, H);
                const uint32_t x = r.in(0, W - w), y = r.in(0, H - h), value = r.in(0, 1) ? 0 : r() & 255;
                const uint32_t at = (colour ? FB_BASE_BYTE : FLOW_Z) + (y * W + x) * 2; const bool by_buffer = r.in(0, 1);
                if (by_buffer) add([&] { cmd_set_fb(FB_BASE_BYTE, W * 2); });
                add([&] { rcf_clear(at, w * 2, h, by_buffer ? 0 : W * 2, (uint8_t)value, whole && marked); });
            } else if (what < 97) {                       // other texels; the address word's bit 31 empties the texture cache
                const Texture &t = tex[r.in(0, 2)]; const int count = r.in(1, std::min<int>(t.words, 40)), first = r.in(0, t.words - count);
                const std::vector<uint32_t> w = texels(count, false);
                add([&] { ring_cmd(0x67, count + 1); ring_write((t.at + 4 * first) | 1u << 31); for (uint32_t x : w) ring_write(x); });
            } else if (what < 98) {
                const uint32_t token = next_fence_token++;
                add([&] { ring_cmd(0x02, 1); ring_write(token); });
            } else {                                      // an unknown command, or a triangle of the wrong length
                const int count = r.in(0, 12), code = r.in(0, 1) ? 0x70 : 0x4E;
                add([&] { ring_cmd(code, count); for (int k = 0; k < count; ++k) ring_write(r()); });
            }
        }
        commands += list.size();
        // Marked clears leave lines without new pixels as they are: then only the colours are compared.
        const uint32_t noise = r(), pauses = r();
        if (!flow_compare("flow_ahead", round, noise, painted, [&](int way) {
            mmio_write(14, fast_memory);
            for (const auto &part : store) {
                const std::vector<uint32_t> &w = part.second;
                for (size_t k = 0; k < w.size(); ++k) sdram_write((part.first >> 2) + k, w[k]);
                flow_room(w.size() + 2);
                ring_cmd(0x67, w.size() + 1); ring_write(part.first | 1u << 31);
                for (uint32_t x : w) ring_write(x);
            }
            if (!submit_and_wait(1000000)) return;
            RcfRandom p{pauses | 1ull};
            const uint64_t start = sim_time;
            size_t sent = 0, touches = 0;                 // words since the ring was empty
            for (const std::vector<uint32_t> &command : list) {
                if (command.empty()) {
                    if (!submit_and_wait(1000000)) return;
                    for (const auto &word : touched[touches]) sdram_write(word.first, word.second);
                    ++touches; sent = 0; continue;
                }
                if ((sent += command.size()) > 3000 || way == 0) {
                    if (!submit_and_wait(1000000)) return;
                    sent = command.size();
                }
                pending_stream.insert(pending_stream.end(), command.begin(), command.end());
                if (way == 2 && p.in(0, 2) == 0) { gpu_kick(); tick(p.in(0, 3) ? p.in(0, 60) : p.in(0, 1500)); }
            }
            if (way == 2 ? flow_wait_idle() : submit_and_wait(1000000)) clocks[way] += (sim_time - start) / 2;
        }, {"command by command", "in one piece", "in pieces"}, !marked, W)) return;
    }
    printf("  commands=%ld, triangles=%ld, words drawn=%ld, sum of the pictures=%016llx\n  clocks=%llu command by command, %llu in one piece, %llu in pieces\n",
           commands, triangles, painted, (unsigned long long)flow_sum, (unsigned long long)clocks[0], (unsigned long long)clocks[1], (unsigned long long)clocks[2]);
    if (painted <= 100L * rounds) check_fail("flow_ahead", "nothing drawn");
    else if (expected && flow_sum != expected) check_fail("flow_ahead", "the pictures are not those of the GPU before (flow_sum)");
    else check_pass("flow_ahead");
}

// Blended triangles that follow each other without a pause, each one beginning where the last row of the one before ends: the
// new pixel reads a place that the old one is just writing. Drawn one at a time, in one piece and in pieces.
static void test_flow_over(int rounds, uint32_t seed) {
    printf("TEST flow_over rounds=%d seed=%u\n", rounds, seed);
    long painted = 0, triangles = 0; uint64_t clocks[3] = {};
    for (int round = 0; round < rounds; ++round) {
        RcfRandom r{(uint64_t)seed * 0x9E3779B97F4A7C15ull + (uint64_t)round * 0xD1B54A32D192ED03ull + 77};
        for (int i = 0; i < 8; ++i) r();
        const bool fast_memory = r.in(0, 2);
        std::vector<uint32_t> texels; for (int k = 0; k < 32; ++k) texels.push_back(r() | 0x00210021u);
        ParamSpanListWire p = flow_surface(TEX_BASE_BYTE, 8, 8, r.in(0, 2) ? 0 : r.in(1, 3));
        const bool light = r.in(0, 1);                    // a lightmap: the pipe also stands still for its texels
        const uint32_t moved = (r() & 0x00070007u) + 0x00400040u, shift = r.in(0, 2);
        std::vector<uint32_t> lights; for (int k = 0; k < 512; ++k) lights.push_back(r());
        p.flags |= light ? 3u : 2u; p.const_alpha = (uint8_t)r();
        const uint32_t state = (r() & 0xff00u) | (light || r.in(0, 3) ? 0x80u : 0) | (r.in(0, 2) ? 3 : 7) << 3 | r.in(0, 5);
        std::vector<FlowCpuTriangle> list;
        for (int chain = 0; chain < 40; ++chain) {
            int x = r.in(24, FLOW_W - 24), y = r.in(20, FLOW_H - 40);     // where the triangle before ended
            for (int n = r.in(2, 5); n; --n) {
                FlowCpuTriangle c = flow_cpu_triangle(r, 10);
                const int left = 16 * (x + r.in(-3, 3)) + r.in(0, 15), top = 16 * y + r.in(-10, 10), wide = r.in(4, 90), high = r.in(12, 60);
                const int down = r.in(0, 2);
                // a flat edge above, a flat edge below, or a narrow one with both ends pointed
                c.x[0] = (int16_t)left; c.y[0] = (int16_t)top;
                c.x[1] = (int16_t)(left + (down ? wide : r.in(-30, 30))); c.y[1] = (int16_t)(down == 1 ? top : top + high);
                c.x[2] = (int16_t)(down ? left + r.in(0, wide) : c.x[1] - wide); c.y[2] = (int16_t)(top + high + (down ? r.in(0, 8) : 0));
                if (c.x[2] < 0) c.x[2] = 0;
                list.push_back(c);
                y = (top + high) / 16 + r.in(-1, 0); x = std::max(24, std::min(FLOW_W - 24, (down ? c.x[2] : c.x[1]) / 16));
                if (y > FLOW_H - 8) break;
            }
        }
        triangles += list.size();
        const uint32_t noise = r() | 1, pauses = r();
        if (!flow_compare("flow_over", round, noise, painted, [&](int way) {
            mmio_write(14, fast_memory);
            for (size_t k = 0; k < texels.size(); ++k) sdram_write((TEX_BASE_BYTE >> 2) + k, texels[k]);
            ring_cmd(0x67, texels.size() + 1); ring_write(TEX_BASE_BYTE | 1u << 31); for (uint32_t w : texels) ring_write(w);
            for (size_t k = 0; k < lights.size(); ++k) sdram_write((0x00300000u >> 2) + k, lights[k]);
            ring_cmd(0x67, lights.size() + 1); ring_write(0x00300000u | 1u << 31); for (uint32_t w : lights) ring_write(w);
            ring_cmd(0x60, 3); ring_write(state); ring_write(0); ring_write(0);
            ring_cmd(0x66, 3); ring_write(0x00300000u); ring_write(moved); ring_write((light ? 0x80u : 0) | shift << 4 | 5);
            emit_set_tri_state_raw(p, 0, FLOW_W, 0, FLOW_H);
            if (!submit_and_wait(1000000)) return;
            RcfRandom q{pauses | 1ull}; const uint64_t start = sim_time;
            for (const FlowCpuTriangle &c : list) {
                flow_draw_cpu(c);
                if (way == 0 && !submit_and_wait(1000000)) return;
                if (way == 2 && q.in(0, 4) == 0) { gpu_kick(); tick(q.in(0, 200)); }
            }
            if (way == 2 ? flow_wait_idle() : submit_and_wait(1000000)) clocks[way] += (sim_time - start) / 2;
        }, {"one at a time", "in one piece", "in pieces"})) return;
    }
    printf("  triangles=%ld, words drawn=%ld, sum of the pictures=%016llx\n  clocks=%llu one at a time, %llu in one piece, %llu in pieces\n",
           triangles, painted, (unsigned long long)flow_sum, (unsigned long long)clocks[0], (unsigned long long)clocks[1], (unsigned long long)clocks[2]);
    if (painted <= 100L * rounds) check_fail("flow_over", "nothing drawn"); else check_pass("flow_over");
}

// A new program resets the GPU (of_gpu_init, boot.c) as soon as the status register says that nothing is left to do. The
// pixels of the old one must have reached the memory by then, and the next pictures must come out as after a fence.
static void test_flow_reset(int rounds, uint32_t seed) {
    printf("TEST flow_reset rounds=%d seed=%u\n", rounds, seed);
    long painted = 0;
    for (int round = 0; round < rounds; ++round) {
        RcfRandom r{(uint64_t)seed * 0x9E3779B97F4A7C15ull + (uint64_t)round * 0xD1B54A32D192ED03ull + 13};
        for (int i = 0; i < 8; ++i) r();
        std::vector<FlowCpuTriangle> part[2];
        const int sizes[4] = {40, 200, 600, 1500};
        for (int k = 0; k < 2; ++k) for (int n = r.in(1, k ? 8 : 25); n; --n) part[k].push_back(flow_cpu_triangle(r, sizes[r.in(0, 3)]));
        const uint32_t noise = r() & ~1u, texel = r();
        const int apart = r.in(0, 1) ? 1 : r.in(2, 40), late = r.in(0, 40);      // clocks between two reads, and up to the reset
        if (!flow_compare("flow_reset", round, noise, painted, [&](int way) {
            for (int k = 0; k < 64; ++k) sdram_write((TEX_BASE_BYTE >> 2) + k, texel * (k + 1));
            for (int k = 0; k < 2; ++k) {
                if (k) for (uint32_t base : {FB_BASE_BYTE, FLOW_Z}) rcf_clear(base, FLOW_W * 2, FLOW_H, FLOW_W * 2, 0, false);
                ring_cmd(0x60, 3); ring_write(0xff00u | 0x80u | 3u << 3); ring_write(0); ring_write(0);
                emit_set_tri_state_raw(flow_surface(TEX_BASE_BYTE, 8, 16, 3), 0, FLOW_W, 0, FLOW_H);
                for (const FlowCpuTriangle &c : part[k]) flow_draw_cpu(c);
                if (k) return;
                if (way == 0) { if (!submit_and_wait(3000000)) return; }
                else {
                    gpu_kick(); tick(8);
                    int left = 3000000;
                    while ((mmio_read(REG_STATUS) & 1) && left > 0) { tick(apart); left -= apart; }
                    if (left <= 0) return;                // a GPU that is still at work must not be reset
                }
                tick(late); mmio_write(REG_CTRL, 6); tick(200);       // as of_gpu_init
                mmio_write(REG_CTRL, 4); mmio_write(REG_CTRL, 1);
                ring_wrptr = 0; mmio_write(REG_RING_WRPTR, 0);
                if (cpu_transport) mmio_write(REG_CTRL, 16);
            }
        }, {"after a fence", "after the status bit"})) return;
    }
    if (painted > 100L * rounds) check_pass("flow_reset"); else check_fail("flow_reset", "nothing drawn");
}

static void test_flow_commands(int rounds, uint32_t seed) {
    gpu_init();
    const uint32_t status = mmio_read(REG_STATUS);
    if (status >> 23 & 1) { test_flow_short(rounds, seed); test_flow_factor(rounds, seed); }
    else check_fail("flow_short", "GPU_STATUS bit 23 is 0");
    if (status >> 25 & 1) test_flow_palette(rounds, seed);
    else check_fail("flow_palette", "GPU_STATUS bit 25 is 0");
}
