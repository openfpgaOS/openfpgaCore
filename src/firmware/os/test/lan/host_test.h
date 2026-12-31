/* What hal/lan.c and hal/cable.c need from the machine. */
#include <stdint.h>
uint32_t link_status(void);
#define LINK_STATUS link_status()
void link_ctrl(uint32_t bits);
void link_give(uint32_t word);
uint32_t link_clock(void);
#define LINK_CLOCKS(us) ((us) * 100u)
uint32_t of_timer_get_us(void);
uint32_t irq_off(void);
void irq_restore(uint32_t was);
void of_os_timer_hold(void);
void chislink_vector_lend(void (*cb)(uint32_t));
