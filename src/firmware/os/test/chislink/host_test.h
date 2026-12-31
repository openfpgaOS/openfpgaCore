/* What hal/chislink.c needs from the machine. */
#include <stdint.h>
uint32_t *link_reset(void);
#define LINK_CTRL            (*link_reset())
void link_give(uint32_t word);
uint32_t link_status(void);
#define LINK_STATUS          link_status()
#define LINK_STATUS_RX_READY (1u << 5)
uint32_t of_timer_get_us(void);
uint32_t irq_off(void);
void irq_restore(uint32_t was);
void of_os_timer_hold(void);
void of_irq_register_link_rx(void (*cb)(uint32_t));
uint32_t of_timer_get_us(void);
static inline uint32_t link_clock(void) { return of_timer_get_us(); }
#define LINK_CLOCKS(us) (us)
