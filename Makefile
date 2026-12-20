ROMULATOR_SOURCE := $(CURDIR)/romulator/src
ROMULATOR_BUILD := $(CURDIR)/romulator/build
PICO_SDK_PATH ?= $(HOME)/dev/pico-sdk
PICOTOOL_DIR ?= $(CURDIR)/romulator/tooling/picotool
PICO_TOOLCHAIN_PATH ?= $(HOME)/opt/arm-gnu-toolchain-14.2.rel1-darwin-arm64-arm-none-eabi
CMAKE ?= cmake

.PHONY: all firmware clean-firmware
all: firmware

firmware:
	$(CMAKE) -S $(ROMULATOR_SOURCE) -B $(ROMULATOR_BUILD) -G Ninja \
		-DPICO_SDK_PATH=$(PICO_SDK_PATH) \
		-Dpicotool_DIR=$(PICOTOOL_DIR) \
		-DPICO_TOOLCHAIN_PATH=$(PICO_TOOLCHAIN_PATH) \
		-DCMAKE_BUILD_TYPE=Release -DPICO_BOARD=pico
	$(CMAKE) --build $(ROMULATOR_BUILD) --target pico_eprom_emulator
	@echo "ROMulator UF2: $(ROMULATOR_BUILD)/pico_eprom_emulator.uf2"

clean-firmware:
	$(CMAKE) -E remove_directory $(ROMULATOR_BUILD)
