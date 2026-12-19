# Relocatable PPM hold/PWM/AY source

This variant starts from `ppm_hold_pwm_ay` and replaces inferred ROM addresses
with assembler symbols.  RAM addresses and hardware constants deliberately
remain absolute.

## What is relocatable

- Both interrupt-vector PCHL tables (`REFLEX_DISPATCH_TABLE` and
  `CABINET_DISPATCH_TABLE`).
- The 26-entry software timer expiration table.
- The 32-entry playfield switch table, with named cup, standup, rollover,
  inlane, outlane, outhole, and extra-ball handlers.
- Music sequences and their range bounds.
- Score constants and the cup, reflex, rollover, player-display, and other ROM
  data tables referenced by code.

The assembler in `/Users/msw/dev/8085-Assembler` must include commit
`251929c`, which permits forward label expressions in `DW` directives.

## Deliberate relocation proof

`ROLLOVER_1_HANDLER` originally lived at `$145f`.  Its seven original bytes
are now NOPs and the handler currently lives at `$2ff5` in ROM 5.  The
playfield switch table contains that assembled symbol rather than a fixed
address.

Build and deploy to MAME:

```sh
./build ppm_hold_pwm_ay_reloc
```

Run the closed-loop relocation regression from `upstream/mame`:

```sh
./micropindev \
  -rompath ./roms -window -skip_gameinfo -sound none -nothrottle \
  -seconds_to_run 22 -autoboot_delay 0 \
  -autoboot_script ../../ppm_hold_pwm_ay_reloc/mame_relocated_rollover.lua \
  pencup2c
```

The expected result is:

```text
relocated rollover: PASS score=00>00 rollovers=ff>fe
```

The rollover bitmap transition is the direct proof: it is performed by the
handler that moved to ROM 5.

## Packed native-AY music

The original two-byte `(566 pitch, legacy control)` notes are now two-byte
native AY notes:

```text
byte 0: SSSSPPPP    style 0-15, AY period bits 11-8
byte 1: pppppppp    AY period bits 7-0
```

AY period zero is a rest.  A single `$ff` byte remains the sequence
terminator; consequently style 15 with a period in `$f00-$fff` is reserved.
The four-bit style indexes `AY_STYLE_TABLE`, whose four-byte entries contain
the software duration, R7 mixer, R6 noise period, and R8 volume/envelope
selection.  Styles 0-4 are musical lengths, 5-9 are reflex lengths, and
10-14 are prepared tone-plus-noise percussion lengths.  Style 15 preserves
the stock 13-tick rest.

This removes the 512-byte legacy-pitch conversion table and its sixth ROM.
The variant is once again five physical ROMs, with ROM 5 fixed at `$2800` by
an `ORG` directive.  Replacing the old duration comparison chain also frees
`$1f91-$1fdf`; the existing 24-byte cove remains at `$1fe0-$1ff7`, followed
by the deliberately pinned bit-mask table at `$1ff8-$1fff`.

The local `pencup2c` MAME configuration includes a write-only AY-3-8912 at
ports `$0b/$0c`, models the motherboard's inverted AY bus, and uses a nominal
1 MHz clock.  The historical four-ROM configurations retain their existing
566 sound model.

## Undocumented 8085 compaction

The relocatable source also uses two real 8085 instructions that Intel left
out of its published programming manual but the CPU implements:

- `LHLX` replaces eight little-endian ROM pointer loads used by computed
  dispatch and data tables.
- `LDHI` replaces three constant-offset address calculations.

These exact-equivalence substitutions, together with the bit-mask lookup
described below, reclaim 24 bytes and shorten the hot paths.  The savings are
collected in the labeled `RECLAIMED_ROM4_SPACE` block at `$1fe0-$1ff7`,
immediately before the fixed `$2000` RAM boundary.  Code and tables
between the optimized sites and that boundary therefore genuinely relocate;
the block is not a collection of holes left at the old addresses.

Legacy labels such as `o0781` retain their original-address names as
provenance; after compaction, their assembled addresses may differ.

`CHECK_ATH_BIT_OF_HL`, `SET_ATH_BIT_OF_HL`, and `CLEAR_ATH_BIT_OF_HL` now use
the eight-byte `BIT_MASK_TABLE` at `$1ff8-$1fff`.  This replaces the old
variable-time shift loop while preserving its complete calling contract:
`A` returns the original bit number, `HL/BC` are preserved, and the test flags
still describe the selected bit.  Pinning the table to the final eight bytes
of ROM 4 makes its low-byte indexed lookup safe without a page-carry branch.

Run the broader opcode regression from `upstream/mame` with:

```sh
./micropindev \
  -rompath ./roms -window -skip_gameinfo -sound none -nothrottle \
  -seconds_to_run 26 -autoboot_delay 0 \
  -autoboot_script ../../ppm_hold_pwm_ay_reloc/mame_undocumented_opcode_smoke.lua \
  pencup2c
```

It exercises cabinet, reflex, timer, and playfield dispatch plus the compacted
reflex and cup table helpers.  The expected final line begins:

```text
undocumented-opcode smoke: PASS
```

See [DISPATCH_TABLES.md](DISPATCH_TABLES.md) for the computed-index contracts,
the 26-slot software timer map, and the port/DMA table mappings.

See [BASIC_BLOCK_ANALYSIS.md](BASIC_BLOCK_ANALYSIS.md) for callable-entry
contracts and the first pass over high-fan-in internal blocks.

## Remaining constraint

This is source-relocatable assembly, not a linker/object-file format.  Code and
data can be moved by editing their order or using available ROM coves, and all
known code references follow their labels.  The physical ROM/RAM map and
fixed 2 KiB image boundaries remain hardware constraints.
