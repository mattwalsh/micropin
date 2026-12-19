#include "ws2812_frame.h"

#include "hardware/clocks.h"
#include "hardware/pio.h"
#include "pico/stdlib.h"
#include "tusb.h"

#include "ws2812.pio.h"

#define LED_CDC_INTERFACE 1u
#define OUTPUT_BRIGHTNESS 32u
#define SOF0 0xa5u
#define SOF1 0x5au
#define FRAME_TYPE_RGB 0x01u
#define FRAME_BYTES (WS2812_LED_COUNT * 3u)

typedef enum {
    WAIT_SOF0, WAIT_SOF1, WAIT_TYPE, WAIT_LENGTH_LO, WAIT_LENGTH_HI,
    WAIT_SEQUENCE, WAIT_PAYLOAD, WAIT_CRC_LO, WAIT_CRC_HI,
} parser_state_t;

static PIO s_pio = pio0;
static uint s_sm;
static uint8_t s_frame[FRAME_BYTES];
static uint16_t s_length;
static uint16_t s_position;
static uint16_t s_crc;
static uint16_t s_received_crc;
static uint8_t s_type;
static uint8_t s_sequence;
static parser_state_t s_state;

static uint16_t crc16_ccitt_update(uint16_t crc, uint8_t byte)
{
    crc ^= (uint16_t)byte << 8;
    for (unsigned bit = 0; bit < 8; bit++) {
        crc = (crc & 0x8000u) ? (uint16_t)((crc << 1) ^ 0x1021u) :
                                (uint16_t)(crc << 1);
    }
    return crc;
}

static void reply(uint8_t sequence, uint8_t status)
{
    const uint8_t response[] = { 0xacu, 0x4bu, sequence, status };
    tud_cdc_n_write(LED_CDC_INTERFACE, response, sizeof response);
    tud_cdc_n_write_flush(LED_CDC_INTERFACE);
}

static void show_frame(void)
{
    for (unsigned pixel = 0; pixel < WS2812_LED_COUNT; pixel++) {
        unsigned base = pixel * 3u;
        uint8_t red = (uint8_t)(((uint16_t)s_frame[base] * OUTPUT_BRIGHTNESS + 127u) / 255u);
        uint8_t green = (uint8_t)(((uint16_t)s_frame[base + 1u] * OUTPUT_BRIGHTNESS + 127u) / 255u);
        uint8_t blue = (uint8_t)(((uint16_t)s_frame[base + 2u] * OUTPUT_BRIGHTNESS + 127u) / 255u);
        uint32_t grb = ((uint32_t)green << 16) | ((uint32_t)red << 8) | blue;
        pio_sm_put_blocking(s_pio, s_sm, grb << 8u);
    }
    sleep_us(80); // WS2812B reset/latch time.
}

static void reset_parser(void)
{
    s_state = WAIT_SOF0;
    s_length = 0;
    s_position = 0;
    s_crc = 0xffffu;
}

static void consume_byte(uint8_t byte)
{
    switch (s_state) {
    case WAIT_SOF0: if (byte == SOF0) s_state = WAIT_SOF1; break;
    case WAIT_SOF1: s_state = byte == SOF1 ? WAIT_TYPE : WAIT_SOF0; break;
    case WAIT_TYPE: s_type = byte; s_state = WAIT_LENGTH_LO; break;
    case WAIT_LENGTH_LO: s_length = byte; s_state = WAIT_LENGTH_HI; break;
    case WAIT_LENGTH_HI: s_length |= (uint16_t)byte << 8; s_state = WAIT_SEQUENCE; break;
    case WAIT_SEQUENCE:
        s_sequence = byte;
        s_crc = crc16_ccitt_update(0xffffu, byte);
        s_position = 0;
        if (s_type != FRAME_TYPE_RGB || s_length != FRAME_BYTES) {
            reply(s_sequence, 0x01u);
            reset_parser();
        } else s_state = WAIT_PAYLOAD;
        break;
    case WAIT_PAYLOAD:
        s_frame[s_position++] = byte;
        s_crc = crc16_ccitt_update(s_crc, byte);
        if (s_position == s_length) s_state = WAIT_CRC_LO;
        break;
    case WAIT_CRC_LO: s_received_crc = byte; s_state = WAIT_CRC_HI; break;
    case WAIT_CRC_HI:
        s_received_crc |= (uint16_t)byte << 8;
        if (s_received_crc == s_crc) { show_frame(); reply(s_sequence, 0x00u); }
        else reply(s_sequence, 0x02u);
        reset_parser();
        break;
    }
}

void ws2812_frame_init(unsigned int pin)
{
    s_sm = pio_claim_unused_sm(s_pio, true);
    uint offset = pio_add_program(s_pio, &ws2812_program);
    ws2812_program_init(s_pio, s_sm, offset, pin, 800000.0f);
    reset_parser();
}

void ws2812_frame_task(void)
{
    while (tud_cdc_n_available(LED_CDC_INTERFACE)) {
        uint8_t byte;
        if (tud_cdc_n_read(LED_CDC_INTERFACE, &byte, 1) != 1) break;
        consume_byte(byte);
    }
}
