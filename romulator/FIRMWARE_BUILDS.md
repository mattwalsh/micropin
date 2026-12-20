# ROMulator firmware

Run `make firmware` (or `make`) from the repository root. The single
RP2040 UF2 is `romulator/build/pico_eprom_emulator.uf2`. With the cabinet
off, run `./romulator-reload` to flash it.

This firmware includes the 512 KiB persistent FAT12 volume, GP26 WS2812
output, and the always-on aperture at `$3F00–$3FFF`. The ROM build rejects
explicitly assembled bytes in that range. USB copies do not reload or reset
the game: eject the volume, then use `./romulator-reset --wait` to reload
the active set. The `verify` helper compares the active RAM copy to disk.

The root and immediate subfolders can each hold a set. Use ASCII folder
names up to 47 characters (spaces work); `root` is reserved. Longer or
non-ASCII names may appear under their FAT short alias. Nested folders are
ignored. Each set requires `coin_1.bin`; missing slots read as zero.

After copying and ejecting the volume, use:

```sh
python3 romulator/usb_helpers.py sets
python3 romulator/usb_helpers.py select "Stock PPM"
python3 romulator/usb_helpers.py verify
python3 romulator/usb_helpers.py next
```

Selection resets the 8085 and persists the selected name in private Pico
flash. USB writes do neither. At boot, a missing saved set falls back to
the first valid set (root first, then alphabetical); with no valid set
the 8085 remains in reset. Serial selection does not require cabinet power.

### Cabinet boot selection

The patched `ppm_hold_pwm` sends a ROM7 strobe when the left flipper is
held at boot. The firmware uses the same operation as serial `next` and
ignores boot requests for five seconds after a successful switch. With no
valid alternate it leaves the game running.
`python3 romulator/usb_helpers.py bootswitch` counts detected signatures,
including ignored repeats; `verify` shows the active set.
USB can stay connected between cabinet boots; wait five seconds after a
switch before trying again.

`make clean-firmware` removes the canonical build directory. Override
`PICO_SDK_PATH`, `PICO_TOOLCHAIN_PATH`, or `PICOTOOL_DIR` if needed.
