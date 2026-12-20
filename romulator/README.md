# Micropin ROMulator

This is the one permanent ROMulator configuration for the Micropin board.
It emulates ROM pages from a Pico, offers the 8085 mailbox used by the host
game software, and drives the WS2812 LED strip.

## Build and flash

From the repository root:

```sh
make
./romulator-reload --device /dev/cu.usbmodemEPROM5_00011
```

The resulting UF2 is `romulator/build/pico_eprom_emulator.uf2`. There are no
separate standard or LED firmware builds.

## Address map

The Pico reads three U31 decoder inputs wired to CPU A11, A12, and A13. Each
page is 2 KB.

| CPU range | Contents |
| --- | --- |
| `$0000–$1FFF` | ROMs 1–4 |
| `$2000–$27FF` | Motherboard address gap (not served by Pico) |
| `$2800–$37FF` | ROMs 5–6 |
| `$3800–$3EFF` | ROM7 prefix |
| `$3F00–$3FFF` | Always-on aperture |

## ROM images

The USB drive is named `EPROMEMU` and exposes `COIN_1.BIN` through
`COIN_7.BIN`. Every image is exactly 2 KB. Copying images does not activate
them; use an explicit reset or ROM-set selection.

The normal aperture image set is in `../aperture_roundtrip`:

```sh
cp -X aperture_roundtrip/coin_{1,2,3,4}.bin /Volumes/EPROMEMU/
./romulator-eject --device /dev/cu.usbmodemEPROM5_00011
```

The current `aperture_roundtrip.asm` defines its mailbox sequence byte
at `$3F00`; use the matching ROM7-tail UF2. See
[firmware builds](FIRMWARE_BUILDS.md) for ROM-set and reload instructions.

## LEDs and control USB

The control CDC device accepts firmware maintenance commands such as `reset`,
`bootsel`, and `verify`. The second CDC device carries raw WS2812 frames.
GP26 is the LED data output; power the strip from its own fused 5 V supply and
tie its ground to Pico ground.
