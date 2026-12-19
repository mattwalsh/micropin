cmake_minimum_required(VERSION 3.13)

# Pull in the Pico SDK (must run before project())
include(pico_sdk_import.cmake)

project(pico_eprom_emulator C CXX ASM)

option(APERTURE_ONLY "Build CDC-only firmware with CE4 permanently in aperture mode" OFF)
option(WS2812_ON_CE4 "Use ROM5 /CE (GP26) as the WS2812B data pin" OFF)
option(APERTURE_ON_CE2 "Serve the aperture from ROM3 /CE2 (GP21) instead of CE4" OFF)
option(APERTURE_ON_ROM7_TAIL "Serve the aperture at the end of ROM7 ($3F00)" OFF)
option(ROMULATOR_FLASH_DISK "Use the experimental persistent USB volume" OFF)
set(ROMULATOR_SYS_CLOCK_KHZ 0 CACHE STRING
    "Optional RP2040 system-clock override for ROM timing diagnostics (0 = default)")

set(CMAKE_C_STANDARD 11)
set(CMAKE_CXX_STANDARD 17)

# Target board: plain Raspberry Pi Pico (RP2040)
set(PICO_BOARD pico CACHE STRING "Board type")

pico_sdk_init()

set(ROMULATOR_DISK_SOURCE src/msc_disk.c)
if(ROMULATOR_FLASH_DISK)
    if(APERTURE_ONLY)
        message(FATAL_ERROR "The flash disk requires USB mass storage")
    endif()
    set(ROMULATOR_DISK_SOURCE src/msc_flash_disk.c)
endif()

add_executable(pico_eprom_emulator
    src/main.c
    src/core1_emulator.c
    src/reset_control.c
    ${ROMULATOR_DISK_SOURCE}
    src/usb_control.c
    src/usb_descriptors.c
    src/ws2812_frame.c
)

target_include_directories(pico_eprom_emulator PRIVATE
    ${CMAKE_CURRENT_LIST_DIR}
    ${CMAKE_CURRENT_LIST_DIR}/src
)

# Core1's emulation loop lives entirely in RAM and never reads flash, so we
# can tell the SDK's flash helpers that core1 does not need to be locked out
# during flash_range_erase/flash_range_program. This avoids the SDK trying to
# IPC-pause core1 (and therefore avoids any chance of it stalling mid-cycle)
# every time we commit a new ROM image to flash.
target_compile_definitions(pico_eprom_emulator PRIVATE
    PICO_FLASH_ASSUME_CORE1_SAFE=1
)
if(ROMULATOR_FLASH_DISK)
    target_compile_definitions(pico_eprom_emulator PRIVATE ROMULATOR_FLASH_DISK=1)
endif()

if(APERTURE_ONLY)
    target_compile_definitions(pico_eprom_emulator PRIVATE APERTURE_ONLY=1)
    pico_set_program_name(pico_eprom_emulator "micropin_aperture")
else()
    pico_set_program_name(pico_eprom_emulator "pico_eprom_emulator")
endif()

if(WS2812_ON_CE4)
    # GP26 is the only ROMulator GPIO brought to the socket/header that can
    # be repurposed without touching A0..A10, D0..D7, or reset. This build
    # intentionally makes ROM5 / CE4 unavailable.
    target_compile_definitions(pico_eprom_emulator PRIVATE WS2812_ON_CE4=1)
endif()

if(APERTURE_ON_CE2)
    target_compile_definitions(pico_eprom_emulator PRIVATE APERTURE_ON_CE2=1)
endif()
if(APERTURE_ON_ROM7_TAIL)
    if(APERTURE_ON_CE2 OR NOT ROMULATOR_FLASH_DISK)
        message(FATAL_ERROR "ROM7-tail aperture requires the flash disk and excludes CE2")
    endif()
    target_compile_definitions(pico_eprom_emulator PRIVATE APERTURE_ON_ROM7_TAIL=1)
endif()

if(ROMULATOR_SYS_CLOCK_KHZ)
    target_compile_definitions(pico_eprom_emulator PRIVATE
        ROMULATOR_SYS_CLOCK_KHZ=${ROMULATOR_SYS_CLOCK_KHZ})
endif()

target_link_libraries(pico_eprom_emulator PRIVATE
    pico_stdlib
    pico_multicore
    pico_bootrom
    pico_unique_id
    hardware_flash
    hardware_clocks
    hardware_sync
    hardware_gpio
    hardware_pio
    tinyusb_device
)

pico_generate_pio_header(pico_eprom_emulator
    ${CMAKE_CURRENT_LIST_DIR}/src/ws2812.pio
)

# Give the emulator a couple of ms of stack headroom on core1 for safety
pico_set_program_version(pico_eprom_emulator "0.1.0")

# We don't need a USB CDC/UART console competing with our own USB MSC device,
# so route stdio to UART only (handy for a debug probe / serial adapter).
pico_enable_stdio_uart(pico_eprom_emulator 1)
pico_enable_stdio_usb(pico_eprom_emulator 0)

pico_add_extra_outputs(pico_eprom_emulator)
