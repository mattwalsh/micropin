#ifndef WS2812_FRAME_H
#define WS2812_FRAME_H

#include <stdint.h>

// USB CDC interface 1 carries fixed-size RGB frames. The matching host
// utility is romulator/pico_test/send_rainbow.py.
#define WS2812_LED_COUNT 160u

void ws2812_frame_init(unsigned int pin);
void ws2812_frame_task(void);

#endif // WS2812_FRAME_H
