ROMULATOR_SOURCE := $(CURDIR)/romulator/src
ROMULATOR_BUILD := $(CURDIR)/romulator/build
ROMULATOR_LED_BUILD := $(CURDIR)/romulator/build-led
ROMULATOR_FLASH_DISK_BUILD := $(CURDIR)/romulator/build-flash-disk
ROMULATOR_APERTURE_ONLY_BUILD := $(CURDIR)/romulator/build-aperture-only
ROMULATOR_APERTURE_FAST_BUILD := $(CURDIR)/romulator/build-aperture-fast
ROMULATOR_APERTURE_FASTER_BUILD := $(CURDIR)/romulator/build-aperture-faster
PICO_SDK_PATH ?= $(HOME)/dev/pico-sdk
PICOTOOL_DIR ?= $(CURDIR)/romulator/tooling/picotool
PICO_TOOLCHAIN_PATH ?= $(HOME)/opt/arm-gnu-toolchain-14.2.rel1-darwin-arm64-arm-none-eabi
CMAKE ?= cmake

.PHONY: all firmware firmware-led firmware-aperture-only firmware-aperture-fast firmware-aperture-faster clean-firmware clean-led-firmware clean-aperture-only-firmware clean-aperture-fast-firmware clean-aperture-faster-firmware

all: firmware

.PHONY: firmware-flash-disk
firmware-flash-disk:
	$(CMAKE) -S $(ROMULATOR_SOURCE) -B $(ROMULATOR_FLASH_DISK_BUILD) -G Ninja \
		-DPICO_SDK_PATH=$(PICO_SDK_PATH) \
		-Dpicotool_DIR=$(PICOTOOL_DIR) \
		-DPICO_TOOLCHAIN_PATH=$(PICO_TOOLCHAIN_PATH) \
		-DCMAKE_BUILD_TYPE=Release -DPICO_BOARD=pico \
		-DAPERTURE_ONLY=OFF -DAPERTURE_ON_CE2=ON -DWS2812_ON_CE4=ON \
		-DROMULATOR_FLASH_DISK=ON
	$(CMAKE) --build $(ROMULATOR_FLASH_DISK_BUILD) --target pico_eprom_emulator
	@echo "Flash disk ROMulator UF2: $(ROMULATOR_FLASH_DISK_BUILD)/pico_eprom_emulator.uf2"

# The permanent Micropin layout: aperture at $1000 (U31/ROM3 page), GP26 for
# WS2812 output, and the aperture_roundtrip four-ROM image set.  Runtime mode
# selection remains useful for diagnostics, but there is only one UF2.
firmware:
	$(CMAKE) -S $(ROMULATOR_SOURCE) -B $(ROMULATOR_BUILD) -G Ninja \
		-DPICO_SDK_PATH=$(PICO_SDK_PATH) \
		-Dpicotool_DIR=$(PICOTOOL_DIR) \
		-DPICO_TOOLCHAIN_PATH=$(PICO_TOOLCHAIN_PATH) \
		-DCMAKE_BUILD_TYPE=Release \
		-DPICO_BOARD=pico \
		-DAPERTURE_ONLY=OFF \
		-DAPERTURE_ON_CE2=ON \
		-DWS2812_ON_CE4=OFF
	$(CMAKE) --build $(ROMULATOR_BUILD) --target pico_eprom_emulator
	@echo "ROMulator UF2: $(ROMULATOR_BUILD)/pico_eprom_emulator.uf2"

# Same permanent decoder-page aperture and runtime mode switching as the
# baseline build, with GP26 driving the WS2812B strip instead of remaining
# available as a spare header pin.
firmware-led:
	$(CMAKE) -S $(ROMULATOR_SOURCE) -B $(ROMULATOR_LED_BUILD) -G Ninja \
		-DPICO_SDK_PATH=$(PICO_SDK_PATH) \
		-Dpicotool_DIR=$(PICOTOOL_DIR) \
		-DPICO_TOOLCHAIN_PATH=$(PICO_TOOLCHAIN_PATH) \
		-DCMAKE_BUILD_TYPE=Release \
		-DPICO_BOARD=pico \
		-DAPERTURE_ONLY=OFF \
		-DAPERTURE_ON_CE2=ON \
		-DWS2812_ON_CE4=ON
	$(CMAKE) --build $(ROMULATOR_LED_BUILD) --target pico_eprom_emulator
	@echo "LED ROMulator UF2: $(ROMULATOR_LED_BUILD)/pico_eprom_emulator.uf2"

# Diagnostic build for isolating any runtime ROM/aperture-mode and USB-MSC
# overhead. It uses the permanent U31/CE2 wiring and LEDs, but the aperture is
# always enabled: there is no mass-storage disk and no `setmode` command.
# It boots whatever ROM pages were last persisted by the normal firmware.
firmware-aperture-only:
	$(CMAKE) -S $(ROMULATOR_SOURCE) -B $(ROMULATOR_APERTURE_ONLY_BUILD) -G Ninja \
		-DPICO_SDK_PATH=$(PICO_SDK_PATH) \
		-Dpicotool_DIR=$(PICOTOOL_DIR) \
		-DPICO_TOOLCHAIN_PATH=$(PICO_TOOLCHAIN_PATH) \
		-DCMAKE_BUILD_TYPE=Release \
		-DPICO_BOARD=pico \
		-DAPERTURE_ONLY=ON \
		-DAPERTURE_ON_CE2=ON \
		-DWS2812_ON_CE4=ON
	$(CMAKE) --build $(ROMULATOR_APERTURE_ONLY_BUILD) --target pico_eprom_emulator
	@echo "Aperture-only diagnostic UF2: $(ROMULATOR_APERTURE_ONLY_BUILD)/pico_eprom_emulator.uf2"

# Timing-margin diagnostic: same fixed CE2 aperture personality as above,
# but overclocks the RP2040 from its nominal 125 MHz to 200 MHz. This does not
# change the target 8085 clock; it simply gives core1 more ROM-service polls.
firmware-aperture-fast:
	$(CMAKE) -S $(ROMULATOR_SOURCE) -B $(ROMULATOR_APERTURE_FAST_BUILD) -G Ninja \
		-DPICO_SDK_PATH=$(PICO_SDK_PATH) \
		-Dpicotool_DIR=$(PICOTOOL_DIR) \
		-DPICO_TOOLCHAIN_PATH=$(PICO_TOOLCHAIN_PATH) \
		-DCMAKE_BUILD_TYPE=Release \
		-DPICO_BOARD=pico \
		-DAPERTURE_ONLY=ON \
		-DAPERTURE_ON_CE2=ON \
		-DWS2812_ON_CE4=ON \
		-DROMULATOR_SYS_CLOCK_KHZ=200000
	$(CMAKE) --build $(ROMULATOR_APERTURE_FAST_BUILD) --target pico_eprom_emulator
	@echo "Fast aperture diagnostic UF2: $(ROMULATOR_APERTURE_FAST_BUILD)/pico_eprom_emulator.uf2"

# A short-duration follow-up timing test. 250 MHz is deliberately diagnostic,
# not a recommended permanent clock; it tests whether the remaining failures
# continue to move with the Pico's ROM-service response time.
firmware-aperture-faster:
	$(CMAKE) -S $(ROMULATOR_SOURCE) -B $(ROMULATOR_APERTURE_FASTER_BUILD) -G Ninja \
		-DPICO_SDK_PATH=$(PICO_SDK_PATH) \
		-Dpicotool_DIR=$(PICOTOOL_DIR) \
		-DPICO_TOOLCHAIN_PATH=$(PICO_TOOLCHAIN_PATH) \
		-DCMAKE_BUILD_TYPE=Release \
		-DPICO_BOARD=pico \
		-DAPERTURE_ONLY=ON \
		-DAPERTURE_ON_CE2=ON \
		-DWS2812_ON_CE4=ON \
		-DROMULATOR_SYS_CLOCK_KHZ=250000
	$(CMAKE) --build $(ROMULATOR_APERTURE_FASTER_BUILD) --target pico_eprom_emulator
	@echo "Faster aperture diagnostic UF2: $(ROMULATOR_APERTURE_FASTER_BUILD)/pico_eprom_emulator.uf2"

clean-firmware:
	$(CMAKE) -E remove_directory $(ROMULATOR_BUILD)

clean-led-firmware:
	$(CMAKE) -E remove_directory $(ROMULATOR_LED_BUILD)

clean-aperture-only-firmware:
	$(CMAKE) -E remove_directory $(ROMULATOR_APERTURE_ONLY_BUILD)

clean-aperture-fast-firmware:
	$(CMAKE) -E remove_directory $(ROMULATOR_APERTURE_FAST_BUILD)

clean-aperture-faster-firmware:
	$(CMAKE) -E remove_directory $(ROMULATOR_APERTURE_FASTER_BUILD)
