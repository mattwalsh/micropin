# ROMulator firmware builds

Run these commands from the Micropin repository root.

## Supported variants

`make` (or `make firmware`)

- Raspberry Pi Pico / RP2040
- aperture mailbox on CE2 / `$1000-$17ff`, paired with the four-image
  `aperture_roundtrip` ROM set
- WS2812 output on CE4/GP26
- USB mass storage and persistent runtime `rom`/`aperture` selection retained
- output: `romulator/build/pico_eprom_emulator.uf2`

`make clean-firmware` removes its build directory.

## Persistent USB disk experiment

`make firmware-flash-disk` builds
`romulator/build-flash-disk/pico_eprom_emulator.uf2` for the Pico, with the
existing CE2 aperture and GP26 LED support. It uses a separate 512 KiB FAT12
flash volume and imports the prior root ROM files on first boot without
erasing their old slots. The root still supplies one active set:
`coin_1.bin` is required; absent ROMs 2–7 read as `$00`. Supplied files
must still be exactly 2 KiB.
Folders persist, but folder selection is not implemented. Keep the volume's
factory format rather than reformatting it.

USB writes do not activate a ROM or reset the game. After copying the set
and ejecting/syncing the volume, run:

```sh
python3 romulator/usb_helpers.py verify
./romulator-reset --wait
python3 romulator/usb_helpers.py verify
```

`verify mismatch slots=01` means the active copy of ROM 1 differs from
flash (one mask bit per slot). Expect `verify match` after a good reload.
Both commands flush the Pico's cache before reading but cannot flush
host-side writes. An invalid set does not replace the active one. If no
valid set is present at Pico boot, the target stays in reset until a valid
set is loaded. Checks cover file layout and bytes, not game behavior or
the contents of the motherboard RAM.

Flashing an older UF2 restores the old storage path. It will see the
original ROM slots, not changes made on the experimental volume.

## ROM7-tail aperture experiment

`make firmware-flash-disk-rom7` produces
`romulator/build-flash-disk-rom7/pico_eprom_emulator.uf2`. It uses the same
persistent USB volume and GPIO26 LED interface. The aperture is always on:
ROM3
and `$3800–$3EFF` serve normal ROM; only `$3F00–$3FFF` is reserved.
Mailbox bytes live at `$3F00–$3FBF` and response strobes at
`$3FC0–$3FE1`. No mode command is needed. The ROM build rejects explicitly
assembled bytes in `$3F00–$3FFF`; implicit ORG padding is allowed.

Pair it with the rebuilt four-ROM `aperture_roundtrip` image
(`./build aperture_roundtrip`). Do not mix these images with a
`$1000` firmware or put code/data needed by an aperture-mode game in
the reserved ROM7 tail. The Python USB protocol did not change.
The older `firmware-flash-disk` target still builds the `$1000` layout.

## Aperture-only diagnostic variant

`make firmware-aperture-only`

- Same U31 page-decode wiring, CE2 / `$1000-$17ff` aperture, and GP26 LED
  output as the normal unified firmware.
- Aperture is permanently enabled; it has no runtime `rom`/`aperture` switch,
  no USB mass-storage interface, and no storage-service task.
- It boots the ROM images already persisted by the normal firmware. Load the
  `aperture_roundtrip` images before flashing this diagnostic UF2.
- output: `romulator/build-aperture-only/pico_eprom_emulator.uf2`

To return to ordinary ROM loading and mode selection, reflash the normal
`make firmware` UF2.

## Fast aperture timing diagnostic

`make firmware-aperture-fast`

This is the aperture-only variant running the RP2040 at 200 MHz rather than
its nominal 125 MHz. The 8085 clock is unchanged. It is solely a timing-margin
test for the three U31 page wires: an improvement implicates page-wire skew or
signal integrity, while no improvement points elsewhere. Output:
`romulator/build-aperture-fast/pico_eprom_emulator.uf2`.

The local `romulator/tooling/picotool` package was preserved from the former
build tree so clean configurations do not attempt a network download. Override
`PICOTOOL_DIR` when using a separately installed compatible picotool package.
The Makefile also defaults `PICO_TOOLCHAIN_PATH` to the known-good ARM GNU 14.2
installation; override it when using another complete embedded toolchain.

The historical UF2 artifacts that predated this consolidation were copied to
the local `uf2_tmp` directory before their build trees were removed.
