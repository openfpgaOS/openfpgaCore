// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: (c) 2026, ThinkElastic <Think@Elastic.com>
/* The pretend NimBLE and controller of the tests on a computer. */
#pragma once
#include <stdbool.h>
extern struct sim_cfg { int nopad, needs, hangup, late_wifi, no_wifi, noserver, slow, adv_ms, lost; } cfg;
extern unsigned now;                    /* us */
extern bool joined;                     /* the Wi-Fi */
extern unsigned char report_buttons;    /* what the controller sends next */
extern unsigned report_at, reports;     /* its last report */
void radio(void);                       /* lets things happen that are due */
void radio_restart(void);
void radio_hang_up(void);
bool radio_connected(void);
bool net_busy(void);
extern bool wifi_most;                   /* the Wi-Fi has most of the radio: nothing may be set up then */
extern unsigned heard_us, longest_us;   /* how long the search had the radio, and at once */
