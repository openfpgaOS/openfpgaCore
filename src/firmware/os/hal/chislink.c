//------------------------------------------------------------------------------
// SPDX-License-Identifier: Apache-2.0
// SPDX-FileType: SOURCE
// SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
//------------------------------------------------------------------------------

/*
 * openfpgaOS ChisLink driver, see chislink.h.
 *
 * The ChisLink clocks the link, the core only answers: we give a word, and when
 * it was exchanged for one of the ChisLink's (about 83 us later) the interrupt
 * brings that.  A command is a header of 4 words and a payload.  Then we give
 * NOPs until the response, header and payload, has come.  The ChisLink does one
 * command at a time and stops the clock while it works on it.
 *
 * With our own firmware in the ChisLink that is only the beginning: then both
 * sides push what they have, see chislink/push.h and "pushing" below.
 *
 * Four users share it.  next_command() picks one whenever the link is free:
 * the controller (a sequence of steps, pad_step), packets to send, a request
 * that an app waits for (request), and looking for packets.
 */

#include "chislink.h"

#ifdef HOST_TEST
#include "host_test.h"
#else
#include "regs.h"
#include "timer.h"
#include "../kernel/irq.h"
/* Policy of the shared machine timer (kernel/syscall.c). */
extern void of_os_timer_hold(void);
/* Only for differences: of_timer_get_us divides, too much for every word. */
static inline uint32_t link_clock(void)
{
    return SYS_CYCLE_LO;
}
#define LINK_CLOCKS(us) ((us) * (CPU_FREQ_HZ / 1000000u))
static inline void link_give(uint32_t word)
{
    LINK_TX_DATA = word;
}
static inline uint32_t irq_off(void)
{
    uint32_t was;
    __asm__ volatile("csrrci %0, mstatus, 0x8" : "=r"(was) :: "memory");
    return was & 0x8u;
}
static inline void irq_restore(uint32_t was)
{
    if (was)
        __asm__ volatile("csrrsi zero, mstatus, 0x8" ::: "memory");
}
#endif

#include "chislink/proto.h"
#include "chislink/push.h"
#include "of_input_types.h"

#define LINK_CTRL_ENABLE    1u
#define LINK_CTRL_RESET     2u
#define LINK_STATUS_GBA     (1u << 8)   /* link_gba.v, not link_lite.v */

/* Microseconds */
#define WORD_US       2000000   /* longest wait for a word: it also has its radio to look after */
#define WORD_HELLO_US 250000    /* just switched on, it offers a GBA a program first, slowly */
#define WORD_SLOW_US  12000000  /* the ChisLink connects, asks a name server, ... */
#define WORD_JOIN_US  30000000  /* it may not listen while it joins the Wi-Fi */
#define HOLD_US       45000000  /* the controller waits outside for that, at most this long */
#define FIRST_US      30000000  /* the Wi-Fi goes first, the controller waits at most this long */
#define STALL_US      8000      /* interrupts off for so long in a payload: it is not trusted */
#define RETRY_US      1000000   /* between two calls into nothing */
#define EMPTY_GAP_US  4000      /* after "no packet there", look again no sooner */
#define ASKED_US      1000000   /* look for packets only if the app wanted some lately */
#define PAD_GAP_US    4000      /* after "no report there" */
#define PAD_CALM_US   8000      /* the same, when nothing on the controller has moved for PAD_BUSY_US */
#define PAD_BUSY_US   100000
#define PAD_NEXT_US   7000      /* after a report: the next one takes 11.25 ms */
#define PAD_BEHIND_US 40000     /* always a report there for so long: old ones wait, get them all */
#define SCAN_GAP_US   8000      /* after a device or none: with many around there is always one */
#define SCAN_EVERY    160       /* in 0.625 ms. Beside the Wi-Fi, listen for controllers only now and then: */
#define SCAN_FOR      48        /* there is one radio, and packets would get lost. 30 of every 100 ms */
#define PAD_OLD_US    300000    /* no word of the controller: let go of all buttons */
#define PAIR_US       10000000
#define SHUN_US       60000000  /* leave a device alone that would not pair */

/* Instead of a CLP_STATUS_*: the link failed. */
#define ST_LOST    (-1)         /* a wrong word, or one too late */
#define ST_SILENT  (-2)         /* no word at all */
#define ST_GARBLED 0x100        /* only this answer is lost, the next command may work */

/* While the ChisLink works on a command it stops the clock, so NOPs that go on
 * mean that it knows nothing of the command.  The real one drops some while its
 * radio is busy: say it again. */
#define NOPS_MAX   32          /* 3 ms, then twice as long each time: it may only be late */
#define AGAIN_MAX  6
#define DRAIN_MAX  600          /* words, more than the longest answer has */
#define PUSH_REARM_US 10        /* the ChisLink needs that to see that it may be called */
#define PUSH_TRIES    3
#define PUSH_LOOK_US  100000    /* nothing to ask for: how often to look whether that is still so */

static uint8_t running;         /* the port is ours */
static uint8_t online;          /* the ChisLink answers */
static uint8_t heard;           /* a word came since the start, whatever it was */
static uint8_t hello_tries;
static uint8_t has_net, has_ble;
static uint32_t lost_at;
static uint32_t losses;
static uint32_t last_loss;      /* see of_wifi_info.lost */

/* ----------------------------------------------------------------- the link */

static enum { IDLE, COMMAND, WAIT, HEADER, DATA, DRAIN } state;
static uint32_t gives, gives_seen;      /* words given, and how many of them the tick knows of */
static uint32_t word_at;        /* when the tick first saw the last one */
static uint32_t none_at;        /* link_clock when there was no answer to it yet, seen by the tick */
static uint32_t word_limit;
static uint32_t cmd_header[4];
static const uint32_t *cmd_next, *cmd_payload;
static uint8_t again;           /* times this command was repeated */
static uint32_t drained;
static uint8_t answered;        /* it did the command, only the answer is lost */
static uint32_t slips;          /* commands repeated and answers lost */
static uint32_t odd_word;       /* the last one that did not belong */
static uint32_t cmd_left;       /* words of the header and payload, then of the response's */
static uint32_t header_left;
static uint32_t got;            /* words, or NOPs before the response */
static uint32_t rsp_header[4];
static uint32_t rsp_bytes;
static uint32_t *rsp;           /* where the response goes */
static uint32_t rsp_max;        /* words; more are dropped */
static uint32_t rsp_limit;      /* bytes; more are an error */
static uint16_t seq;
static enum { NOBODY, HELLO, PAD, SEND, REQUEST, LOOK, PUSH } user;

static uint8_t can_push;        /* the ChisLink offers it: how often to try */
static uint8_t offered;         /* it did since the start: later, a wrong bit must not hide it */
static uint8_t pushing;
static uint8_t fresh;           /* since the start it has not pushed yet: close the sockets of the game before */
static uint32_t cmd_at;

static void done(int status);
static void push_command(void);
static uint32_t idle_word(void);

static void give(uint32_t word)
{
    gives++;
    none_at = link_clock();
    link_give(word);
}

static void listen(void)
{
    give(clp_make_word(CLP_TYPE_NOP, CLP_CH_CONTROL, CLP_CTRL_NOP, 0));
}

static void command(int who, uint8_t channel, uint8_t opcode, const uint32_t *payload,
                    uint32_t bytes, uint32_t *response, uint32_t max, uint32_t limit)
{
    if (!++seq)
        seq = 1;
    user = who;
    cmd_header[0] = clp_make_word(CLP_TYPE_COMMAND, channel, opcode,
                                  channel == CLP_CH_CONTROL ? CLP_VERSION : 0);
    cmd_header[1] = bytes;
    cmd_header[2] = clp_make_seq_flags(seq, CLP_FLAG_NEEDS_ACK);
    cmd_header[3] = 0;
    cmd_next = cmd_payload = payload;
    again = 0;
    cmd_left = (bytes + 3) / 4;
    header_left = 3;
    rsp = response;
    rsp_max = max;
    rsp_limit = limit;
    rsp_bytes = 0;
    word_limit = who == REQUEST || (who == PAD && opcode != CLP_BLE_EVENT_NEXT &&
                                    opcode != CLP_BLE_CONN_INFO) ? WORD_SLOW_US :
                 who == HELLO ? WORD_HELLO_US : WORD_US;
    if (who == REQUEST && opcode == CLP_NET_STATUS)
        word_limit = WORD_JOIN_US;
    if (pushing) {
        push_command();
        return;
    }
    state = COMMAND;
    give(cmd_header[0]);
}

static void say_again(void)
{
    if (!++seq)
        seq = 1;
    cmd_header[2] = clp_make_seq_flags(seq, CLP_FLAG_NEEDS_ACK);
    cmd_next = cmd_payload;
    cmd_left = (cmd_header[1] + 3) / 4;
    header_left = 3;
    state = COMMAND;
    give(cmd_header[0]);
}

/* One word came in, the ChisLink waits for the next one. */
static void link_word(uint32_t word)
{
    uint8_t type = clp_word_type(word);

    switch (state) {
    case IDLE:
        return;

    case COMMAND:
        if (header_left) {
            give(cmd_header[4 - header_left--]);
            return;
        }
        if (cmd_left) {
            cmd_left--;
            give(*cmd_next++);
            return;
        }
        got = 0;
        state = WAIT;
        listen();
        return;

    case WAIT:
        if (clp_word_version(word) != CLP_VERSION || type == CLP_TYPE_NOP) {
            if (user == HELLO && got >= 8)
                break;
            if (++got > (uint32_t)NOPS_MAX << again) {
                if (again == AGAIN_MAX)
                    break;
                again++;
                slips++;
                say_again();
                return;
            }
            listen();
            return;
        }
        if (type == CLP_TYPE_ACK && !((word ^ cmd_header[0]) & (CLP_WORD_CHANNEL_MASK | CLP_WORD_OPCODE_MASK))) {
            done(clp_word_imm(word));
            return;
        }
        if (type != CLP_TYPE_RESPONSE) {
            odd_word = word;
            goto garbled;
        }
        rsp_header[0] = word;
        got = 1;
        state = HEADER;
        listen();
        return;

    case HEADER:
        rsp_header[got++] = word;
        if (got < 4) {
            listen();
            return;
        }
        if (((rsp_header[0] ^ cmd_header[0]) & (CLP_WORD_CHANNEL_MASK | CLP_WORD_OPCODE_MASK)) ||
            clp_seq_from_word(rsp_header[2]) != seq || rsp_header[1] > rsp_limit) {
            odd_word = rsp_header[0];
            goto garbled;
        }
        rsp_bytes = rsp_header[1];
        cmd_left = (rsp_bytes + 3) / 4;
        got = 0;
        if (!cmd_left) {
            done(clp_word_imm(rsp_header[0]));
            return;
        }
        state = DATA;
        listen();
        return;

    case DATA:
        /* Interrupts were off for long, during a file access for example.  The
         * ChisLink may have gone on without us.  Its own pauses are fine: the
         * tick saw then that there was no word. */
        if (user != HELLO && link_clock() - none_at > LINK_CLOCKS(STALL_US))
            goto garbled;
        if (got < rsp_max)
            rsp[got] = word;
        got++;
        if (--cmd_left) {
            listen();
            return;
        }
        done(clp_word_imm(rsp_header[0]));
        return;

    case DRAIN:
        /* The rest of it, until the ChisLink has nothing more to say. */
        got = word == clp_make_word(CLP_TYPE_NOP, CLP_CH_CONTROL, CLP_CTRL_NOP, 0) || !word ? got + 1 : 0;
        if (got >= 12) {
            if (answered || again == AGAIN_MAX) {
                done(ST_GARBLED);
            } else {
                again++;
                say_again();
            }
            return;
        }
        if (++drained > DRAIN_MAX)
            break;
        listen();
        return;
    }
    done(ST_LOST);
    return;

garbled:
    if (user == HELLO) {
        done(ST_LOST);
        return;
    }
    slips++;
    answered = state == DATA;
    rsp_bytes = 0;
    drained = got = 0;
    state = DRAIN;
    listen();
}

/* --------------------------------------------------------------- the sockets */

#define RING         8          /* packets, a power of two */
#define PACKET_WORDS ((OF_UDP_MAX + 3) / 4)

typedef struct {
    uint32_t bytes;             /* with ip and port */
    uint32_t words[2 + PACKET_WORDS];           /* ip, port, data */
} packet_in_t;

typedef struct {
    uint32_t bytes;
    uint32_t sum;                               /* of ip, port and data, see push.h */
    uint32_t words[3 + PACKET_WORDS];           /* socket, ip, port, data */
} packet_out_t;

/* Heads and tails count up for ever.  The interrupt writes the head of "in" and
 * the tail of "out", the app the others. */
typedef struct {
    uint32_t handle;            /* 0: free */
    volatile uint32_t head, tail;
    volatile uint32_t asked_at;
    uint32_t empty_at;
    volatile uint8_t asked, was_empty;
    packet_in_t in[RING];
} socket_t;

static socket_t sockets[OF_UDP_SOCKETS];
static packet_out_t out[RING];
static volatile uint32_t out_head, out_tail;
static uint32_t look_words[2];
static uint32_t look_turn;
static socket_t *looking;

static volatile uint8_t wifi_wanted;
static uint32_t wifi_at;        /* last status */
static uint8_t wifi_asked;
static volatile uint32_t join_seen, join_since;         /* an app waits for the Wi-Fi: last and first look */
static volatile uint8_t joining;
static uint8_t wifi_off;        /* the ChisLink said so */
static uint32_t wifi_words[15];
static uint8_t first;           /* 1: the Wi-Fi comes before any use of Bluetooth, 2: at it */
static uint32_t first_since;
static volatile uint32_t wifi_ip, wifi_gateway, wifi_error;

/* What an app waits for: open, close, name.  Also the Wi-Fi's status. */
static struct {
    volatile uint8_t state;     /* 0 free, 1 waits, 2 done */
    uint8_t opcode, wifi;
    uint32_t bytes;
    uint32_t words[33];
    volatile int status;
    uint32_t answer, answer_bytes;
} request;

/* ------------------------------------------------------------ the controller */

/* Input report of an Xbox Wireless Controller with Bluetooth LE (firmware 5.x),
 * 16 bytes: 0 left x, 2 left y, 4 right x, 6 right y (0 to 65535, down is
 * large), 8 left trigger, 10 right trigger (0 to 1023), 12 d-pad (0 none, 1 up,
 * clockwise to 8), 13 A B - X Y - LB RB, 14 - - view menu xbox L3 R3 -,
 * 15 share.  Buttons go by their letter: A is OF_BTN_A. */
#define UUID_HID         0x1812u
#define UUID_REPORT_MAP  0x2A4Bu
#define UUID_REPORT      0x2A4Du
#define UUID_CCCD        0x2902u
#define UUID_NOTIFY_PROP 0x10u
#define APPEARANCE_PAD   0x03C4u
#define EVENT_WORDS      ((CLP_BLE_EVENT_HEADER_BYTES + CLP_BLE_SCAN_DATA_MAX_BYTES + 3) / 4)

static struct {
    int step;                   /* where pad_step goes on */
    int status;                 /* of its last command */
    uint32_t due;               /* not before */
    uint8_t waiting;            /* due counts */
    uint8_t simple;             /* the older kind of pairing: the ChisLink does not remember
                                 * an Xbox controller then, so only the second try */
    uint8_t ready;              /* reports come */
    uint8_t gone;               /* pushed: it hung up */
    uint8_t held;               /* 1: makes room for the Wi-Fi, 2: did that in vain */
    uint8_t out;                /* the radio is free */
    uint8_t probe, tries;
    uint32_t conn;              /* the ChisLink's number for the connection */
    uint32_t from, end, value, since;
    uint32_t cmd[4];
    uint32_t rsp[EVENT_WORDS];
    uint8_t addr[8];
    struct { uint8_t addr[6], used; uint32_t at; } shun[4];
    uint8_t shun_next;
    uint32_t heard_at;
    uint32_t none_at, moved_at; /* last "no report there", last report */
    uint32_t reports;
    uint32_t buttons, pressed, released;
    int16_t axis[4];
    uint16_t trigger[2];
} pad;

static void pad_decode(const uint8_t *d, uint32_t len)
{
    static const uint8_t dirs[9] = {
        0, OF_BTN_UP, OF_BTN_UP | OF_BTN_RIGHT, OF_BTN_RIGHT, OF_BTN_RIGHT | OF_BTN_DOWN,
        OF_BTN_DOWN, OF_BTN_DOWN | OF_BTN_LEFT, OF_BTN_LEFT, OF_BTN_LEFT | OF_BTN_UP };
    static const uint16_t main_btn[8] = {
        OF_BTN_A, OF_BTN_B, 0, OF_BTN_X, OF_BTN_Y, 0, OF_BTN_L1, OF_BTN_R1 };
    static const uint16_t mid_btn[8] = {
        0, 0, OF_BTN_SELECT, OF_BTN_START, 0, OF_BTN_L3, OF_BTN_R3, 0 };
    uint32_t b;

    if (len < 15 || d[12] > 8)
        return;
    b = dirs[d[12]];
    for (int i = 0; i < 8; i++) {
        if (d[13] >> i & 1)
            b |= main_btn[i];
        if (d[14] >> i & 1)
            b |= mid_btn[i];
    }
    for (int i = 0; i < 4; i++)
        pad.axis[i] = (int16_t)((d[2 * i] | d[2 * i + 1] << 8) - 32768);
    for (int i = 0; i < 2; i++) {
        uint32_t t = (d[8 + 2 * i] | (uint32_t)d[9 + 2 * i] << 8) & 1023u;
        pad.trigger[i] = (uint16_t)(t << 5);
        if (t >= 256)
            b |= i ? OF_BTN_R2 : OF_BTN_L2;
    }
    pad.pressed |= b & ~pad.buttons;
    pad.released |= pad.buttons & ~b;
    pad.buttons = b;
    pad.reports++;
}

static void pad_let_go(void)
{
    pad.released |= pad.buttons;
    pad.buttons = 0;
    for (int i = 0; i < 4; i++)
        pad.axis[i] = 0;
    pad.trigger[0] = pad.trigger[1] = 0;
}

/* Is this advertisement one of a game controller? */
static int adv_is_pad(const uint8_t *d, uint32_t len)
{
    for (uint32_t i = 0; i + 1 < len && d[i]; i += d[i] + 1u) {
        uint32_t n = d[i], type = d[i + 1];

        if (i + 1 + n > len)
            break;
        if (type == 0x19 && n == 3 && (d[i + 2] | d[i + 3] << 8) == (int)APPEARANCE_PAD)
            return 1;
        if (type == 0x02 || type == 0x03)
            for (uint32_t k = 2; k + 1 <= n; k += 2)
                if ((d[i + k] | d[i + k + 1] << 8) == (int)UUID_HID)
                    return 1;
    }
    return 0;
}

static int same_addr(const uint8_t *a, const uint8_t *b)
{
    for (int i = 0; i < 6; i++)
        if (a[i] != b[i])
            return 0;
    return 1;
}

static int shunned(const uint8_t *addr, uint32_t now)
{
    for (int i = 0; i < 4; i++) {
        if (pad.shun[i].used && now - pad.shun[i].at > SHUN_US)
            pad.shun[i].used = 0;
        if (pad.shun[i].used && same_addr(pad.shun[i].addr, addr))
            return 1;
    }
    return 0;
}

static void shun(const uint8_t *addr, uint32_t now)
{
    int i = pad.shun_next++ & 3;

    for (int k = 0; k < 6; k++)
        pad.shun[i].addr[k] = addr[k];
    pad.shun[i].at = now;
    pad.shun[i].used = 1;
}

/* One radio for both: told to join the Wi-Fi with a controller connected, the
 * ChisLink did not get there, and may even stop answering.  So the controller
 * has to go until the Wi-Fi is on. */
static int join_needs_room(uint32_t now)
{
    return joining && wifi_off && !wifi_ip && now - join_seen < 1000000u && now - join_since < HOLD_US;
}

#define STEP_MAKE_ROOM 1        /* no line of a CMD or SLEEP */

static void pad_restart(void)
{
    pad.step = 0;
    pad.waiting = 0;
    pad.out = 0;
    if (pad.held == 1)
        pad.held = 0;
}

/* From switching the ChisLink on to the reports, one command after the other.
 * CMD gives one, returns and goes on behind it when the answer is there, with
 * pad.status and pad.rsp.  Returns 1 if there is a command on its way.  Local
 * variables do not survive a CMD or SLEEP. */
#define CMD(op, bytes) do { \
        pad.step = __LINE__; \
        command(PAD, CLP_CH_BLE, op, pad.cmd, bytes, pad.rsp, EVENT_WORDS, CLP_BLE_GATTS_VALUE_MAX_BYTES); \
        return 1; \
        case __LINE__:; \
    } while (0)
#define SLEEP(us) do { \
        pad.step = __LINE__; \
        pad.due = now + (us); \
        pad.waiting = 1; \
        return 0; \
        case __LINE__:; \
    } while (0)
#define OK(bytes) (pad.status == CLP_STATUS_OK && rsp_bytes_pad >= (bytes))

static uint32_t rsp_bytes_pad;

static int pad_step(uint32_t now)
{
    const uint8_t *event = (const uint8_t *)pad.rsp;
    uint32_t len = event[3];                    /* of the event's data */

    if (CLP_BLE_EVENT_HEADER_BYTES + len > rsp_bytes_pad)
        len = 0;

    switch (pad.step) {
    case STEP_MAKE_ROOM:
        pad.ready = 0;
        pad_let_go();
        CMD(CLP_BLE_SCAN_STOP, 0);
        if (pad.conn) {
            pad.cmd[0] = pad.conn;
            CMD(CLP_BLE_DISCONNECT, 4);
        }
        pad.conn = 0;
        pad.out = 1;
        while (join_needs_room(now))
            SLEEP(100000);
        pad.out = 0;
        pad.held = wifi_ip ? 0 : 2;
        goto scan;

    case 0:
    probe:
        /* The app before this one, or a link that was lost for a moment, may
         * have left a controller connected.  It does not advertise then. */
        for (pad.probe = 1; pad.probe <= 4; pad.probe++) {
            pad.cmd[0] = pad.probe;
            CMD(CLP_BLE_CONN_INFO, 4);
            if (!OK(CLP_BLE_CONN_INFO_RESPONSE_BYTES) || !(pad.rsp[0] & CLP_BLE_CONN_FLAG_CONNECTED))
                continue;
            if (pad.ready && pad.conn == pad.probe)
                goto reports;
            pad.conn = pad.probe;
            pad.addr[6] = event[24];
            for (int i = 0; i < 6; i++)
                pad.addr[i] = event[25 + i];
            if (pad.rsp[0] & CLP_BLE_CONN_FLAG_ENCRYPTED)
                goto describe;
            goto give_up;
        }

    scan:
        pad.ready = 0;
        pad.conn = 0;
        pad_let_go();
        pad.cmd[0] = 3u | (CLP_BLE_SECURITY_BOND | (pad.simple ? 0u : CLP_BLE_SECURITY_SC)) << 8 |
                     (CLP_BLE_SECURITY_KEY_DIST_ENC | CLP_BLE_SECURITY_KEY_DIST_ID) * 0x01010000u;
        pad.cmd[1] = 0;                         /* no keyboard and no screen; remember it */
        CMD(CLP_BLE_SECURITY_CONFIG, 8);
        pad.cmd[0] = 0;                         /* for ever */
        pad.cmd[1] = wifi_ip ? SCAN_EVERY : 0;       /* 0: the usual rhythm */
        pad.cmd[2] = wifi_ip ? SCAN_FOR : 0;
        pad.cmd[3] = CLP_BLE_SCAN_FLAG_ACTIVE;
        CMD(CLP_BLE_SCAN_START, 16);
        if (pad.status != CLP_STATUS_OK && pad.cmd[1]) {
            pad.cmd[1] = pad.cmd[2] = 0;
            CMD(CLP_BLE_SCAN_START, 16);
        }
        if (pad.status != CLP_STATUS_OK) {
            SLEEP(RETRY_US);
            goto scan;
        }
        for (;;) {
            pad.cmd[0] = CLP_BLE_SCAN_DATA_MAX_BYTES;
            CMD(CLP_BLE_EVENT_NEXT, 4);
            if (!OK(CLP_BLE_EVENT_HEADER_BYTES) || event[0] == CLP_BLE_EVENT_NONE) {
                SLEEP(SCAN_GAP_US);
                continue;
            }
            if (event[0] == CLP_BLE_EVENT_SCAN_COMPLETE)
                goto scan;
            if (event[0] == CLP_BLE_EVENT_SCAN_RESULT &&
                adv_is_pad(event + CLP_BLE_EVENT_HEADER_BYTES, len) && !shunned(event + 4, now))
                break;
            SLEEP(SCAN_GAP_US);
        }
        if (!same_addr(pad.addr, event + 4))
            pad.tries = 0;
        for (int i = 0; i < 6; i++)
            pad.addr[i] = event[4 + i];
        pad.addr[6] = event[2];
        pad.addr[7] = 0;
        CMD(CLP_BLE_SCAN_STOP, 0);
        pad.cmd[0] = pad.addr[0] | pad.addr[1] << 8 | pad.addr[2] << 16 | (uint32_t)pad.addr[3] << 24;
        pad.cmd[1] = pad.addr[4] | pad.addr[5] << 8 | pad.addr[6] << 16;
        CMD(CLP_BLE_CONNECT, 8);
        if (!OK(4) || !pad.rsp[0])
            goto give_up;
        pad.conn = pad.rsp[0];

        /* Pair, or prove that we are the one it was paired with. */
        pad.cmd[0] = pad.conn;
        pad.cmd[1] = 3u | 1u << 8;
        CMD(CLP_BLE_PAIR, 6);
        if (pad.status != CLP_STATUS_OK)
            goto refused;
        for (pad.since = now; ; ) {
            pad.cmd[0] = CLP_BLE_SCAN_DATA_MAX_BYTES;
            CMD(CLP_BLE_EVENT_NEXT, 4);
            /* A disconnect may be old news, of the connection before. */
            if (OK(CLP_BLE_EVENT_HEADER_BYTES) && event[0] != CLP_BLE_EVENT_NONE &&
                event[0] != CLP_BLE_EVENT_DISCONNECT)
                continue;
            pad.cmd[0] = pad.conn;
            CMD(CLP_BLE_CONN_INFO, 4);
            if (!OK(CLP_BLE_CONN_INFO_RESPONSE_BYTES) || !(pad.rsp[0] & CLP_BLE_CONN_FLAG_CONNECTED)) {
                pad.conn = 0;
                goto refused;
            }
            if (pad.rsp[0] & CLP_BLE_CONN_FLAG_ENCRYPTED)
                break;
            if (now - pad.since > PAIR_US)
                goto refused;
            SLEEP(50000);
        }

    describe:
        pad.cmd[0] = pad.conn;
        pad.cmd[1] = 1u | 0xFFFFu << 16;
        pad.cmd[2] = UUID_HID;
        CMD(CLP_BLE_GATT_FIND_SERVICE, 12);
        if (!OK(8) || !(pad.rsp[0] & 0xFFFFu))
            goto give_up;
        pad.from = pad.rsp[0] & 0xFFFFu;
        pad.end = pad.rsp[0] >> 16;

        /* It sends nothing before its description was read. */
        pad.cmd[1] = pad.from | pad.end << 16;
        pad.cmd[2] = UUID_REPORT_MAP;
        CMD(CLP_BLE_GATT_FIND_CHR, 12);
        if (!OK(12))
            goto give_up;
        pad.cmd[1] = pad.rsp[0] >> 16;
        pad.cmd[2] = CLP_BLE_GATTS_VALUE_MAX_BYTES;
        CMD(CLP_BLE_GATT_READ_LONG, 12);
        if (pad.status != CLP_STATUS_OK)
            goto give_up;

        /* The first report that it sends by itself. */
        for (;;) {
            pad.cmd[1] = pad.from | pad.end << 16;
            pad.cmd[2] = UUID_REPORT;
            CMD(CLP_BLE_GATT_FIND_CHR, 12);
            if (!OK(12) || !(pad.rsp[0] >> 16))
                goto give_up;
            pad.value = pad.rsp[0] >> 16;
            pad.from = pad.value + 1;
            if (pad.rsp[1] & UUID_NOTIFY_PROP)
                break;
            if (pad.from >= pad.end)
                goto give_up;
        }
        pad.cmd[1] = pad.value;
        pad.cmd[2] = 32;
        CMD(CLP_BLE_GATT_READ, 12);
        pad.cmd[1] = pad.value | pad.end << 16;
        pad.cmd[2] = UUID_CCCD;
        CMD(CLP_BLE_GATT_FIND_DESC, 12);
        if (!OK(8) || !(pad.rsp[0] & 0xFFFFu))
            goto give_up;
        pad.cmd[1] = pad.rsp[0] & 0xFFFFu;
        pad.cmd[2] = 1;                         /* notify */
        CMD(CLP_BLE_GATT_WRITE, 10);
        if (pad.status != CLP_STATUS_OK)
            goto give_up;
        pad.cmd[1] = pad.value;
        pad.cmd[2] = CLP_BLE_NOTIFY_ENABLE;
        CMD(CLP_BLE_GATT_NOTIFY, 12);
        if (pad.status != CLP_STATUS_OK)
            goto give_up;
        /* Reports every 50 ms are too slow to play with.  11.25 ms: at 7.5
         * the pauses were longer beside the Wi-Fi.  3 s of silence end the
         * connection. */
        pad.cmd[1] = 9u | 9u << 16;
        pad.cmd[2] = 300u << 16;
        CMD(CLP_BLE_CONN_UPDATE, 12);
        pad.ready = 1;
        pad.tries = 0;

    reports:
        pad.heard_at = pad.none_at = pad.moved_at = now;
        pad.gone = 0;
        while (pushing) {                       /* push_frame decodes them */
            SLEEP(PUSH_LOOK_US);
            if (pad.gone)
                goto probe;
        }
        for (;;) {
            pad.cmd[0] = CLP_BLE_SCAN_DATA_MAX_BYTES;
            CMD(CLP_BLE_EVENT_NEXT, 4);
            pad.heard_at = now;
            if (!OK(CLP_BLE_EVENT_HEADER_BYTES) || event[0] == CLP_BLE_EVENT_NONE) {
                pad.none_at = now;
                SLEEP(now - pad.moved_at < PAD_BUSY_US ? PAD_GAP_US : PAD_CALM_US);
                continue;
            }
            if (event[0] == CLP_BLE_EVENT_GATT_DATA && (event[4] | event[5] << 8) == (int)pad.value) {
                pad_decode(event + CLP_BLE_EVENT_HEADER_BYTES, len);
                pad.moved_at = now;
                if (now - pad.none_at < PAD_BEHIND_US)
                    SLEEP(PAD_NEXT_US);
                continue;
            }
            if (event[0] == CLP_BLE_EVENT_DISCONNECT)
                goto probe;                     /* if it is still there, that was old news */
        }

    refused:
        /* Controllers differ in the kind of pairing they accept. */
        pad.simple ^= 1;
    give_up:
        if (pad.conn) {
            pad.cmd[0] = pad.conn;
            CMD(CLP_BLE_DISCONNECT, 4);
        }
        if (++pad.tries >= 4) {
            shun(pad.addr, now);
            pad.tries = 0;
        }
        SLEEP(1000000);
        goto scan;
    }
    pad_restart();
    return 0;
}

int chislink_pad_read(chislink_pad_t *p)
{
    uint32_t irq = irq_off();
    int there = running && pad.ready;

    if (of_timer_get_us() - pad.heard_at > PAD_OLD_US)
        pad_let_go();
    p->buttons = pad.buttons;
    p->pressed = pad.pressed;
    p->released = pad.released;
    pad.pressed = pad.released = 0;
    p->lx = pad.axis[0];
    p->ly = pad.axis[1];
    p->rx = pad.axis[2];
    p->ry = pad.axis[3];
    p->lt = pad.trigger[0];
    p->rt = pad.trigger[1];
    irq_restore(irq);
    return there || p->released;
}

/* ---------------------------------------------------------- whose turn it is */

static int start_send(void)
{
    packet_out_t *o = &out[out_tail % RING];

    if (out_head == out_tail)
        return 0;
    command(SEND, CLP_CH_NET, CLP_NET_SENDTO, o->words, o->bytes, 0, 0, 64);
    return 1;
}

static int start_request(uint32_t now)
{
    if (request.state == 1) {
        request.wifi = 0;
        command(REQUEST, CLP_CH_NET, request.opcode, request.words, request.bytes,
                &request.answer, 1, 64);
        return 1;
    }
    /* Is it on?  Joins it when nothing is in the way. */
    if ((wifi_wanted || first) && has_net && (!wifi_asked || now - wifi_at > (wifi_ip ? 5000000u : 250000u))) {
        request.wifi = 1;
        /* First only ask: after another game it is on already. */
        wifi_words[0] = !has_ble || (first && wifi_asked) || (pad.out && join_needs_room(now)) ? CLP_NET_STATUS_CONNECT_IF_NEEDED : 0;
        wifi_asked = 1;
        command(REQUEST, CLP_CH_NET, CLP_NET_STATUS, wifi_words, 4, wifi_words, 15, 256);
        return 1;
    }
    return 0;
}

static int start_look(uint32_t now)
{
    for (int i = 0; i < OF_UDP_SOCKETS; i++) {
        socket_t *s = &sockets[look_turn++ % OF_UDP_SOCKETS];

        if (s->handle && s->asked && now - s->asked_at < ASKED_US && s->head - s->tail < RING &&
            !(s->was_empty && now - s->empty_at < EMPTY_GAP_US)) {
            looking = s;
            look_words[0] = s->handle;
            look_words[1] = OF_UDP_MAX;
            command(LOOK, CLP_CH_NET, CLP_NET_RECVFROM, look_words, 8,
                    s->in[s->head % RING].words, 2 + PACKET_WORDS, 8 + OF_UDP_MAX);
            return 1;
        }
    }
    return 0;
}

static int start_pad(uint32_t now)
{
    if (!has_ble)
        return 0;
    /* Once Bluetooth was used, the real ChisLink did not get onto the Wi-Fi any
     * more, not even with the controller gone again.  So the Wi-Fi goes first,
     * also when no app wants it yet. */
    if (first == 2 && !wifi_ip && now - first_since < FIRST_US)
        return 0;
    first = 0;
    if (!pad.held && join_needs_room(now)) {
        pad.held = 1;
        pad.step = STEP_MAKE_ROOM;
        pad.waiting = 0;
    }
    if (pad.waiting && (int32_t)(now - pad.due) < 0)
        return 0;
    pad.waiting = 0;
    return pad_step(now);
}

static void next_command(void)
{
    uint32_t now = of_timer_get_us();
    int pad_last = user == PAD, sent_last = user == SEND;
    static uint32_t magic[2];

    user = NOBODY;
    if (!online) {
        if (hello_tries ? hello_tries < 8 : now - lost_at >= RETRY_US) {
            hello_tries++;
            LINK_CTRL = LINK_CTRL_RESET;
            LINK_CTRL = LINK_CTRL_ENABLE;
            command(HELLO, CLP_CH_CONTROL, CLP_CTRL_HELLO, 0, 0, pad.rsp, 4, 64);
        } else if (hello_tries) {
            hello_tries = 0;
            lost_at = now;
        }
        return;
    }
    if (can_push && !pushing) {
        magic[0] = PUSH_MAGIC;
        magic[1] = fresh;
        command(PUSH, CLP_CH_CONTROL, PUSH_OPCODE, magic, 8, pad.rsp, 1, 64);
        return;
    }
    /* The controller first, but never twice in a row while others wait: finding
     * out about a new one takes many slow commands. */
    if (!pad_last && start_pad(now))
        return;
    if (pushing) {                              /* packets come and go by themselves */
        if (!start_request(now) && pad_last)
            start_pad(now);
        return;
    }
    /* An app that sends more than fits still wants to hear something. */
    if (sent_last && start_look(now))
        return;
    if (start_send() || start_request(now) || start_look(now))
        return;
    if (pad_last)
        start_pad(now);
}

/* ------------------------------------------------------------------ pushing */

#define NO_PIECE 0xFFFFu        /* the first one was dropped, so drop the rest */

static struct {
    /* out */
    const uint32_t *next;
    uint32_t left;
    uint32_t lead;              /* a command's number, opcode and channel */
    uint8_t has_lead, has_command, is_packet;
    uint8_t quiet;              /* the clock stands, an idle word lies there */
    uint8_t gave_idle;
    uint32_t quiet_at;          /* link_clock */
    /* in */
    uint32_t header, sum, words, got;
    uint32_t *to;
    uint32_t room;              /* words */
    uint32_t first;             /* of an answer */
    uint32_t piece;             /* words of the packet that came already */
    uint32_t report[8];
    /* The packets that were taken, for the ChisLink: the socket's tail and these. */
    socket_t *socket[PUSH_SOCKETS];             /* by the ChisLink's handle */
    uint8_t extra[PUSH_SOCKETS];
    uint8_t told[PUSH_SOCKETS];                 /* as the last idle word said */
} push;

/* From here on every word is pushed. */
static void push_start(void)
{
    pushing = 1;
    fresh = 0;
    push.left = push.has_lead = push.has_command = 0;
    push.words = push.piece = 0;
    for (int i = 0; i < PUSH_SOCKETS; i++) {
        socket_t *s = push.socket[i];

        /* It counts from 0 again, and packets that the app has not taken still
         * need their room. */
        push.extra[i] = s ? (uint8_t)-s->head : 0;
    }
    push.quiet = 1;
    push.quiet_at = link_clock();
    give(idle_word());
}

/* What command() left is to go out. */
static void push_command(void)
{
    uint32_t words = (cmd_header[1] + 3) / 4, sum;

    push.lead = seq | (uint32_t)clp_word_opcode(cmd_header[0]) << 16 |
                (uint32_t)clp_word_channel(cmd_header[0]) << 24;
    sum = push_sum(0, push.lead);
    for (uint32_t i = 0; i < words; i++)
        sum = push_sum(sum, cmd_payload[i]);
    cmd_header[3] = push_header(PUSH_COMMAND, 0, 4 + cmd_header[1], sum);
    cmd_at = of_timer_get_us();
    push.has_command = 1;
    state = WAIT;
}

static uint8_t push_taken(int i)
{
    return (uint8_t)(push.extra[i] + (push.socket[i] ? push.socket[i]->tail : 0));
}

static uint32_t idle_word(void)
{
    push.gave_idle = 1;
    push.told[0] = push_taken(0);
    push.told[1] = push_taken(1);
    return push_idle(push.told[0], push.told[1]);
}

/* Without a pause between our packets the ChisLink would never hear that there
 * is room for its own. */
static int must_tell(void)
{
    return (uint8_t)(push_taken(0) - push.told[0]) >= PUSH_WINDOW / 2 ||
           (uint8_t)(push_taken(1) - push.told[1]) >= PUSH_WINDOW / 2;
}

static int push_waits(void)
{
    return push.has_command || out_head != out_tail;
}

static uint32_t push_out(void)
{
    packet_out_t *o = &out[out_tail % RING];

    push.gave_idle = 0;
    if (push.has_lead) {
        push.has_lead = 0;
        return push.lead;
    }
    if (push.left) {
        uint32_t word = *push.next++;

        if (!--push.left && push.is_packet)
            out_tail++;
        return word;
    }
    if (must_tell())
        return idle_word();
    if (push.has_command) {
        push.has_command = push.is_packet = 0;
        push.has_lead = 1;
        push.next = cmd_payload;
        push.left = (cmd_header[1] + 3) / 4;
        return cmd_header[3];
    }
    if (out_head != out_tail) {
        push.is_packet = 1;
        push.next = o->words + 1;
        push.left = (o->bytes - 4 + 3) / 4;
        return push_header(PUSH_PACKET, o->words[0], o->bytes - 4, o->sum);
    }
    return idle_word();
}

/* Where does this frame go? */
static void push_frame_begins(void)
{
    uint32_t type = PUSH_TYPE(push.header), i = PUSH_SOCK(push.header) - 1;

    push.sum = push.got = push.room = 0;
    push.words = PUSH_WORDS(push.header);
    if (type == PUSH_PAD) {
        push.to = push.report;
        push.room = sizeof(push.report) / 4;
    } else if (type == PUSH_ANSWER) {
        push.to = rsp;
        push.room = rsp ? rsp_max : 0;
    } else if ((type == PUSH_PIECE || type == PUSH_PACKET) && i < PUSH_SOCKETS && push.socket[i] &&
               push.socket[i]->handle && push.socket[i]->head - push.socket[i]->tail < RING &&
               push.piece + push.words <= 2 + PACKET_WORDS) {
        push.to = push.socket[i]->in[push.socket[i]->head % RING].words + push.piece;
        push.room = push.words;
    }
}

/* It is there.  Returns 0 if it is damaged: then both start over. */
static int push_frame_ends(void)
{
    uint32_t bytes = PUSH_BYTES(push.header), i = PUSH_SOCK(push.header) - 1;

    if (!push_good(push.header, push.sum))
        return 0;
    switch (PUSH_TYPE(push.header)) {
    case PUSH_PAD:
        pad_decode((const uint8_t *)push.report, bytes);
        return 1;
    case PUSH_GONE:
        pad.gone = 1;
        if (pad.ready)
            pad.due = of_timer_get_us();        /* pad_step is asleep then */
        return 1;
    case PUSH_PIECE:
        push.piece = push.room ? push.piece + push.room : NO_PIECE;
        return i < PUSH_SOCKETS;
    case PUSH_PACKET:
        if (i >= PUSH_SOCKETS)
            return 0;
        if (push.room && push.socket[i]) {
            push.socket[i]->in[push.socket[i]->head % RING].bytes = push.piece * 4 + bytes;
            __asm__ volatile("" ::: "memory");
            push.socket[i]->head++;
        } else {
            push.extra[i]++;                    /* nobody wants it */
        }
        push.piece = 0;
        return 1;
    case PUSH_ANSWER:
        /* One to a command before the link was lost?  Nobody waits for it. */
        if (state != WAIT || bytes < 4 || (push.first ^ push.lead) & 0xFFFFFFu)
            return 1;
        rsp_bytes = bytes - 4 > rsp_limit ? 0 : bytes - 4;
        if (user == REQUEST && !request.wifi && rsp_bytes >= 4 && rsp[0] - 1 < PUSH_SOCKETS &&
            (request.opcode == CLP_NET_OPEN || request.opcode == CLP_NET_BIND)) {
            push.socket[rsp[0] - 1] = 0;        /* packets may follow before the app knows */
            push.extra[rsp[0] - 1] = 0;
        }
        done((int)(push.first >> 24));
        return 1;
    }
    return 0;                                   /* also PUSH_BAD */
}

/* One word came in for the one that was given. */
static void push_word(uint32_t word)
{
    int good = 1;

    if (push.words) {
        if (PUSH_TYPE(push.header) == PUSH_ANSWER) {
            if (!push.got)
                push.first = word;
            else if (push.got - 1 < push.room)
                push.to[push.got - 1] = word;
        } else if (push.got < push.room) {
            push.to[push.got] = word;
        }
        push.got++;
        push.sum = push_sum(push.sum, word);
        if (!--push.words)
            good = push_frame_ends();
    } else if (PUSH_IS_HEADER(word)) {
        push.header = word;
        push_frame_begins();
        if (!push.words)
            good = push_frame_ends();
    } else if (word != PUSH_IDLE) {
        odd_word = word;
        good = 0;
    } else if (push.gave_idle) {
        push.quiet = 1;
        push.quiet_at = link_clock();
        give(idle_word());
        return;
    }
    if (!good) {
        slips++;
        done(ST_LOST);
        return;
    }
    push.quiet = 0;
    give(push_out());
}

/* Takes the idle word back and gives the first one of a frame.  With
 * interrupts off. */
static void push_call(void)
{
    uint32_t t;

    /* It has begun a word: that one's interrupt goes on from there. */
    if (!pushing || !push.quiet || !push_waits() || link_clock() - push.quiet_at < LINK_CLOCKS(PUSH_REARM_US) ||
        LINK_STATUS & LINK_STATUS_RX_READY || (LINK_STATUS >> 16 & 63u) != 32)
        return;
    LINK_CTRL = LINK_CTRL_RESET;
    LINK_CTRL = LINK_CTRL_ENABLE;
    for (t = link_clock(); link_clock() - t < LINK_CLOCKS(PUSH_KICK_US); ) { }
    push.quiet = 0;
    give(push_out());
}

static void push_tick(uint32_t now)
{
    if (gives_seen != gives) {
        gives_seen = gives;
        word_at = now;
        if (pad.ready)
            pad.heard_at = now;
    }
    if (!(LINK_STATUS & LINK_STATUS_RX_READY) &&
        (now - word_at > WORD_US || (state != IDLE && now - cmd_at > word_limit)))
        done(ST_SILENT);
    else if (state == IDLE)
        next_command();
    push_call();
}

/* The response is complete, or the link failed. */
static void done(int status)
{
    uint32_t lost_in = state;

    state = IDLE;
    if (status < 0 && online) {
        /* Both sides may disagree about where a command starts. */
        online = 0;
        pushing = 0;
        losses++;
        last_loss = clp_word_opcode(cmd_header[0]) | (uint32_t)clp_word_channel(cmd_header[0]) << 8 |
                    lost_in << 16 | (uint32_t)-status << 24;
        hello_tries = 0;
        lost_at = of_timer_get_us();
        if (status != ST_SILENT)
            lost_at -= RETRY_US;                /* it is there, so ask right away */
        out_tail = out_head;
        wifi_ip = 0;
        wifi_asked = 0;
        wifi_off = 0;
        pad_restart();
    }
    switch (user) {
    case HELLO:
        if (status == CLP_STATUS_OK && rsp_bytes >= 16) {
            online = 1;
            hello_tries = 0;
            has_net = (pad.rsp[0] & CLP_CAP_NET) != 0;
            has_ble = (pad.rsp[0] & CLP_CAP_BLE) != 0;
            if (has_net && has_ble && (pad.rsp[0] & PUSH_CAP))
                offered = 1;
            can_push = offered ? PUSH_TRIES : 0;
            if (first) {
                first = has_net ? 2 : 0;
                first_since = of_timer_get_us();
            }
            of_os_timer_hold();
        } else if (status == ST_SILENT) {
            first = 1;                  /* it was off: a fresh start */
            hello_tries = 0;
            lost_at = of_timer_get_us();
        }
        break;
    case PAD:
        pad.status = status;
        rsp_bytes_pad = rsp_bytes;
        break;
    case SEND:
        if (status >= 0)
            out_tail++;         /* sent or refused: as with UDP, nobody is told */
        break;
    case REQUEST:
        if (request.wifi) {
            wifi_at = of_timer_get_us();
            if (status == CLP_STATUS_OK && rsp_bytes >= CLP_NET_STATUS_RESPONSE_BYTES) {
                wifi_error = wifi_words[14];
                wifi_gateway = wifi_words[3];
                wifi_ip = wifi_words[0] & CLP_NET_STATUS_FLAG_CONNECTED ? wifi_words[2] : 0;
                wifi_off = !wifi_ip;
                if (wifi_words[0] & CLP_NET_STATUS_FLAG_DISABLED)
                    first = 0;
            }
        } else {
            request.status = status;
            request.answer_bytes = rsp_bytes;
            request.state = 2;
        }
        break;
    case LOOK:
        if (status == CLP_STATUS_OK && rsp_bytes > 8) {
            looking->in[looking->head % RING].bytes = rsp_bytes;
            looking->head++;
            looking->was_empty = 0;
        } else {
            looking->was_empty = 1;
            looking->empty_at = of_timer_get_us();
        }
        break;
    case PUSH:
        if (status == CLP_STATUS_OK && rsp_bytes == 4 && pad.rsp[0] == PUSH_MAGIC)
            push_start();
        else if (status >= 0)
            can_push--;                 /* or was the word damaged?  After a few times the old way */
        break;
    case NOBODY:
        break;
    }
    next_command();
}

static void (*lent)(uint32_t word);     /* cable.c has the port */

static void link_isr(uint32_t word)
{
    if (!running) {
        if (lent)
            lent(word);
    } else if (pushing) {
        push_word(word);
    } else {
        heard = 1;
        link_word(word);
    }
}

/* A word is an interrupt, and there are thousands per second.  The way through
 * the boot ROM saves all 64 registers in uncached block RAM, about 9 us each
 * time.  This one saves the 16 that C code may change, in cached memory.  It
 * takes only the link's interrupt.  For everything else it does what the first
 * instructions of the ROM's _trap_entry (boot/start.S) do, and goes on behind
 * them.  They must be the same in both, link_vector() compares them. */
#ifndef HOST_TEST
__attribute__((used)) static uint32_t vector_stack[512] __attribute__((aligned(64)));
__attribute__((used)) static uint32_t vector_rom;       /* _trap_entry, behind the copy */
__attribute__((used, noinline)) static void vector_word(void)
{
    link_isr(LINK_RX_DATA);             /* read clears rx_ready and the interrupt */
}

__asm__(
"   .section .text.chislink_vector, \"ax\", @progbits\n"
"   .balign 64\n"
"chislink_vector:\n"
"   fence\n"                           /* as in the ROM: the game's stores first */
"   csrw  mscratch, sp\n"
"   la    sp, vector_stack + 2048 - 64\n"
"   sw    t0, 0(sp)\n"
"   sw    t1, 4(sp)\n"
"   csrr  t0, mcause\n"
"   li    t1, 0x8000000B\n"            /* external interrupt */
"   bne   t0, t1, 1f\n"
"   li    t0, 0x4D000000\n"            /* LINK_STATUS */
"   lw    t0, 0(t0)\n"
"   andi  t0, t0, 0x20\n"              /* RX_READY */
"   beqz  t0, 1f\n"
"   sw    ra, 8(sp)\n"
"   sw    t2, 12(sp)\n"
"   sw    a0, 16(sp)\n"
"   sw    a1, 20(sp)\n"
"   sw    a2, 24(sp)\n"
"   sw    a3, 28(sp)\n"
"   sw    a4, 32(sp)\n"
"   sw    a5, 36(sp)\n"
"   sw    a6, 40(sp)\n"
"   sw    a7, 44(sp)\n"
"   sw    t3, 48(sp)\n"
"   sw    t4, 52(sp)\n"
"   sw    t5, 56(sp)\n"
"   sw    t6, 60(sp)\n"
"   call  vector_word\n"
"   lw    ra, 8(sp)\n"
"   lw    t2, 12(sp)\n"
"   lw    a0, 16(sp)\n"
"   lw    a1, 20(sp)\n"
"   lw    a2, 24(sp)\n"
"   lw    a3, 28(sp)\n"
"   lw    a4, 32(sp)\n"
"   lw    a5, 36(sp)\n"
"   lw    a6, 40(sp)\n"
"   lw    a7, 44(sp)\n"
"   lw    t3, 48(sp)\n"
"   lw    t4, 52(sp)\n"
"   lw    t5, 56(sp)\n"
"   lw    t6, 60(sp)\n"
"   lw    t1, 4(sp)\n"
"   lw    t0, 0(sp)\n"
"   csrr  sp, mscratch\n"
"   fence\n"
"   mret\n"
"1: lw    t1, 4(sp)\n"
"   lw    t0, 0(sp)\n"
"   csrr  sp, mscratch\n"
"   .balign 4\n"
"chislink_vector_copy:\n"
"   fence\n"
"   csrw  mscratch, sp\n"
"   lui   sp, %hi(_stack_top)\n"
"   addi  sp, sp, %lo(_stack_top)\n"
"   addi  sp, sp, -272\n"
"   sw    x1, 4(sp)\n"
"   sw    x5, 20(sp)\n"
"chislink_vector_copy_end:\n"
"   lui   t0, %hi(vector_rom)\n"
"   lw    t0, %lo(vector_rom)(t0)\n"
"   jr    t0\n"
"   .text\n");

extern const uint16_t chislink_vector[], chislink_vector_copy[], chislink_vector_copy_end[];

static void link_vector(int on)
{
    static uint32_t rom;                /* its _trap_entry, 0: not ours to change */
    uint32_t now, words = (uint32_t)(chislink_vector_copy_end - chislink_vector_copy);

    __asm__ volatile("csrr %0, mtvec" : "=r"(now));
    if (on && now != (uint32_t)chislink_vector) {
        const uint16_t *p = (const uint16_t *)now;

        for (uint32_t i = 0; i < words; i++)
            if (p[i] != chislink_vector_copy[i])
                return;                 /* another ROM: slower, but right */
        rom = now;
        vector_rom = now + 2 * words;
        __asm__ volatile("fence; csrw mtvec, %0" :: "r"(chislink_vector) : "memory");
    } else if (!on && rom && now == (uint32_t)chislink_vector) {
        __asm__ volatile("csrw mtvec, %0" :: "r"(rom) : "memory");
    }
}
#else
static void link_vector(int on) { (void)on; }
#endif

void chislink_vector_lend(void (*cb)(uint32_t word))
{
    lent = cb;
    if (cb)
        of_irq_register_link_rx(link_isr);
    link_vector(cb != 0);
    if (!cb)
        of_irq_register_link_rx(0);
}

void chislink_tick(void)
{
    uint32_t irq;

    if (!running)
        return;
    irq = irq_off();
    if (pushing) {
        push_tick(of_timer_get_us());
    } else if (state == IDLE) {
        next_command();
    } else {
        uint32_t t = of_timer_get_us(), late;

        if (gives_seen != gives) {
            gives_seen = gives;
            word_at = t;
        }
        late = t - word_at;
        if (!(LINK_STATUS & LINK_STATUS_RX_READY))
            none_at = link_clock();

        /* An answered word is not late, only its interrupt is. */
        if (late > word_limit && (!(LINK_STATUS & LINK_STATUS_RX_READY) || late > word_limit * 2))
            done(ST_SILENT);
    }
    irq_restore(irq);
}

void chislink_start(void)
{
    uint32_t irq;

    if (!(LINK_STATUS & LINK_STATUS_GBA))
        return;
    irq = irq_off();
    state = IDLE;
    user = NOBODY;
    online = pushing = 0;
    heard = 0;
    fresh = 1;
    offered = 0;
    hello_tries = 0;
    lost_at = of_timer_get_us() - RETRY_US;
    for (int i = 0; i < OF_UDP_SOCKETS; i++)
        sockets[i].handle = 0;
    for (int i = 0; i < PUSH_SOCKETS; i++)
        push.socket[i] = 0;
    out_tail = out_head;
    request.state = 0;
    wifi_wanted = 0;
    joining = 0;
    wifi_off = 0;
    wifi_asked = 0;
    first = 1;
    pad.held = 0;
    wifi_ip = 0;
    pad.ready = 0;
    pad_restart();
    running = 1;
    of_irq_register_link_rx(link_isr);
    link_vector(1);
    irq_restore(irq);
    chislink_tick();
}

int chislink_stop(void)
{
    uint32_t irq;

    if (!running)
        return 0;
    irq = irq_off();
    running = 0;
    online = pushing = 0;
    state = IDLE;
    pad_let_go();
    pad.ready = 0;
    link_vector(0);
    of_irq_register_link_rx(0);         /* its settings are the next user's business */
    irq_restore(irq);
    return 1;
}

/* ------------------------------------------------------------- for the apps */

int chislink_there(void)
{
    return running && online;
}

int chislink_heard(void)
{
    return heard;
}

int chislink_wifi(int want, struct of_wifi_info *info)
{
    struct of_wifi_info i = { OF_WIFI_UNSUPPORTED, 0, 0, 0, 0, 0, 0, 0, 0 };

    if (running) {
        if (want) {
            uint32_t now = of_timer_get_us();

            wifi_wanted = 1;
            if (!joining || wifi_ip || now - join_seen > 1000000u) {
                join_since = now;               /* a new attempt */
                if (pad.held == 2)
                    pad.held = 0;
            }
            join_seen = now;
            joining = !wifi_ip;
        }
        chislink_tick();
        i.state = !online || !has_net ? OF_WIFI_NO_ADAPTER :
                  wifi_ip ? OF_WIFI_ON : wifi_wanted ? OF_WIFI_JOINING : OF_WIFI_OFF;
        i.ip = wifi_ip;
        i.gateway = wifi_ip ? wifi_gateway : 0;
        i.error = wifi_error;
        i.losses = losses;
        i.pad = pad.ready | (uint32_t)pad.step << 1 | pad.reports << 16;
        i.lost = last_loss;
        i.slips = slips;
        i.odd = odd_word;
    }
    if (info)
        *info = i;
    return i.state;
}

/* Hands the request to the interrupts and waits.  Returns CLP_STATUS_* or
 * ST_*. */
static int ask(uint8_t opcode, uint32_t bytes)
{
    uint32_t t0 = of_timer_get_us();

    request.opcode = opcode;
    request.bytes = bytes;
    __asm__ volatile("" ::: "memory");
    request.state = 1;
    while (request.state != 2) {
        chislink_tick();
        /* Not before the command ends: its words are still in use. */
        if (of_timer_get_us() - t0 > 5000000u && (user != REQUEST || request.wifi || state == IDLE)) {
            uint32_t irq = irq_off();
            int waits = request.state == 1 && user != REQUEST;

            if (waits)
                request.state = 0;
            irq_restore(irq);
            if (waits)
                return ST_LOST;
        }
    }
    request.state = 0;
    return request.status;
}

static socket_t *socket_of(int sock)
{
    return running && sock >= 1 && sock <= OF_UDP_SOCKETS && sockets[sock - 1].handle ?
           &sockets[sock - 1] : 0;
}

int chislink_udp_open(uint16_t port)
{
    if (!running || !wifi_ip)
        return -1;
    for (int i = 0; i < OF_UDP_SOCKETS; i++) {
        socket_t *s = &sockets[i];

        if (s->handle)
            continue;
        request.words[0] = 1;                   /* UDP */
        request.words[1] = 0;
        request.words[2] = port;
        if (ask(port ? CLP_NET_BIND : CLP_NET_OPEN, 12) != CLP_STATUS_OK ||
            request.answer_bytes < 4 || !request.answer)
            return -1;
        s->head = s->tail = 0;
        s->asked = s->was_empty = 0;
        __asm__ volatile("" ::: "memory");
        s->handle = request.answer;
        __asm__ volatile("" ::: "memory");
        if (request.answer <= PUSH_SOCKETS)
            push.socket[request.answer - 1] = s;
        return i + 1;
    }
    return -1;
}

void chislink_udp_close(int sock)
{
    socket_t *s = socket_of(sock);
    uint32_t t0 = of_timer_get_us();

    if (!s)
        return;
    /* The last packets say goodbye. */
    while (out_head != out_tail && of_timer_get_us() - t0 < 1000000u)
        chislink_tick();
    request.words[0] = s->handle;
    if (s->handle <= PUSH_SOCKETS)
        push.socket[s->handle - 1] = 0;
    s->handle = 0;
    if (online)
        ask(CLP_NET_CLOSE, 4);
}

int chislink_udp_send(int sock, uint32_t ip, uint16_t port, const void *data, uint32_t len)
{
    socket_t *s = socket_of(sock);
    packet_out_t *o = &out[out_head % RING];

    if (!s || !len || len > OF_UDP_MAX)
        return -1;
    if (!online || out_head - out_tail == RING)
        return 0;
    o->bytes = 12 + len;
    o->words[0] = s->handle;
    o->words[1] = ip;
    o->words[2] = port;
    o->words[2 + (len + 3) / 4] = 0;            /* the rest of the last word */
    __builtin_memcpy(o->words + 3, data, len);
    if (can_push) {
        o->sum = 0;
        for (uint32_t i = 1; i < 3 + (len + 3) / 4; i++)
            o->sum = push_sum(o->sum, o->words[i]);
    }
    __asm__ volatile("" ::: "memory");
    out_head++;
    s->was_empty = 0;                           /* an answer may follow soon */
    chislink_tick();
    return (int)len;
}

int chislink_udp_recv(int sock, uint32_t *ip, uint16_t *port, void *data, uint32_t size)
{
    socket_t *s = socket_of(sock);
    packet_in_t *in;
    uint32_t len;

    if (!s)
        return -1;
    s->asked_at = of_timer_get_us();
    s->asked = 1;
    if (s->head == s->tail) {
        chislink_tick();
        return 0;
    }
    in = &s->in[s->tail % RING];
    len = in->bytes - 8;
    if (len > size)
        len = size;
    if (ip)
        *ip = in->words[0];
    if (port)
        *port = (uint16_t)in->words[1];
    __builtin_memcpy(data, in->words + 2, len);
    __asm__ volatile("" ::: "memory");
    s->tail++;
    return (int)len;
}

int chislink_resolve(const char *name, uint32_t *ip)
{
    char *to = (char *)(request.words + 1);
    uint32_t n = 0;

    if (!running || !wifi_ip || !name || !name[0])
        return -1;
    for (; name[n]; n++) {
        if (n == sizeof(request.words) - 5)
            return -1;
        to[n] = name[n];
    }
    do
        to[n++] = 0;
    while (n & 3);
    request.words[0] = 0;
    if (ask(CLP_NET_RESOLVE, 4 + n) != CLP_STATUS_OK || request.answer_bytes < 4 || !request.answer)
        return -1;
    *ip = request.answer;
    return 0;
}
