#include "msc_disk.h"

#include <stdint.h>
#include <string.h>
#include "pico/stdlib.h"
#include "hardware/flash.h"
#include "hardware/sync.h"
#include "tusb.h"
#include "flash_layout.h"
#include "core1_emulator.h"
#include "reset_control.h"

// Place the volume *below* the old 64 KiB reservation. Old ROMs and the
// mode setting survive migration and remain available to the rollback UF2.
#define DISK_BYTES (512u * 1024u)
#define DISK_FLASH_OFFSET (FLASH_TARGET_OFFSET - DISK_BYTES)
#define SECTOR_SIZE 512u
#define TOTAL_SECTORS (DISK_BYTES / SECTOR_SIZE)
#define CLUSTER_SECTORS 4u
#define RESERVED_SECTORS 2u
#define FAT1_LBA RESERVED_SECTORS
#define FAT2_LBA (FAT1_LBA + 1u)
#define ROOT_LBA (FAT2_LBA + 1u)
#define ROOT_SECTORS 4u
#define ROOT_ENTRIES (ROOT_SECTORS * SECTOR_SIZE / 32u)
#define DATA_LBA (ROOT_LBA + ROOT_SECTORS)
#define LAST_CLUSTER (1u + (TOTAL_SECTORS - DATA_LBA) / CLUSTER_SECTORS)
#define COMMIT_IDLE_US 150000u
#define NO_BLOCK UINT32_MAX
#define MODE_METADATA_VERSION 3u

_Static_assert(CLUSTER_SECTORS * SECTOR_SIZE == IMAGE_SIZE_BYTES, "one ROM per cluster");
_Static_assert(DATA_LBA * SECTOR_SIZE == FLASH_SECTOR_SIZE, "metadata in first erase block");
_Static_assert(LAST_CLUSTER * 3u / 2u + 1u < SECTOR_SIZE, "FAT must fit");
_Static_assert(DISK_BYTES + 64u * 1024u < PICO_FLASH_SIZE_BYTES, "flash volume must fit");

extern const uint8_t __flash_binary_end;
static bool s_storage_ok;
static bool s_ready;
static bool s_ejected;
static bool s_dirty;
static msc_disk_mode_t s_mode;
static uint32_t s_cached_block = NO_BLOCK;
static absolute_time_t s_last_write;
static uint8_t s_cache[FLASH_SECTOR_SIZE] __attribute__((aligned(4)));
static uint8_t s_staging[NUM_CHIPS][IMAGE_SIZE_BYTES];
static uint8_t s_metadata_page[FLASH_PAGE_SIZE] __attribute__((aligned(4)));
static const uint8_t s_metadata_magic[8] = {'M','P','R','O','M','M','O','D'};
static const char s_file_names[NUM_CHIPS][12] = {
    "COIN_1  BIN", "COIN_2  BIN", "COIN_3  BIN", "COIN_4  BIN",
    "COIN_5  BIN", "COIN_6  BIN", "COIN_7  BIN"
};
static const char *const s_names[NUM_CHIPS] = {
    "coin_1.bin", "coin_2.bin", "coin_3.bin", "coin_4.bin",
    "coin_5.bin", "coin_6.bin", "coin_7.bin"
};

static const uint8_t *flash_at(uint32_t offset)
{
    return (const uint8_t *)(XIP_BASE + offset);
}

static bool erased(const uint8_t *bytes, size_t len)
{
    for (size_t i = 0; i < len; i++) if (bytes[i] != 0xff) return false;
    return true;
}

static void put16(uint8_t *p, uint16_t v) { p[0] = v; p[1] = v >> 8; }
static void put32(uint8_t *p, uint32_t v) { put16(p, v); put16(p + 2, v >> 16); }
static uint16_t get16(const uint8_t *p) { return (uint16_t)(p[0] | (uint16_t)p[1] << 8); }
static uint32_t get32(const uint8_t *p) { return get16(p) | (uint32_t)get16(p + 2) << 16; }

static bool flush_cache(void)
{
    if (!s_dirty) return true;
    const uint32_t flash_offset = DISK_FLASH_OFFSET + s_cached_block;
    uint32_t ints = save_and_disable_interrupts();
    flash_range_erase(flash_offset, FLASH_SECTOR_SIZE);
    flash_range_program(flash_offset, s_cache, sizeof s_cache);
    restore_interrupts(ints);
    if (memcmp(flash_at(flash_offset), s_cache, sizeof s_cache) != 0) return false;
    s_dirty = false;
    return true;
}

static bool select_cache_block(uint32_t block)
{
    if (block == s_cached_block) return true;
    if (!flush_cache()) return false;
    memcpy(s_cache, flash_at(DISK_FLASH_OFFSET + block), sizeof s_cache);
    s_cached_block = block;
    return true;
}

static bool disk_write(uint32_t address, const void *src, size_t len)
{
    // Callers bound each write to one USB sector, or one aligned ROM cluster.
    const uint32_t block = address & ~(FLASH_SECTOR_SIZE - 1u);
    if (!select_cache_block(block)) return false;
    uint8_t *dst = s_cache + (address - block);
    if (memcmp(dst, src, len) != 0) {
        memcpy(dst, src, len);
        s_dirty = true;
        s_last_write = get_absolute_time();
    }
    return true;
}

static void load_mode_metadata(void)
{
    const uint8_t *metadata = flash_at(FLASH_METADATA_OFFSET);
    if (memcmp(metadata, s_metadata_magic, sizeof s_metadata_magic) == 0 &&
        metadata[8] == MODE_METADATA_VERSION &&
        metadata[10] == (uint8_t)~metadata[9] &&
        (metadata[9] == MSC_DISK_MODE_ROM || metadata[9] == MSC_DISK_MODE_APERTURE)) {
        s_mode = (msc_disk_mode_t)metadata[9];
    }
    // Otherwise default to plain ROM mode for a fresh installation.
}

static void persist_mode_metadata(void)
{
    memset(s_metadata_page, 0xff, sizeof s_metadata_page);
    memcpy(s_metadata_page, s_metadata_magic, sizeof s_metadata_magic);
    s_metadata_page[8] = MODE_METADATA_VERSION;
    s_metadata_page[9] = (uint8_t)s_mode;
    s_metadata_page[10] = (uint8_t)~s_metadata_page[9];

    uint32_t ints = save_and_disable_interrupts();
    flash_range_erase(FLASH_METADATA_OFFSET, FLASH_SECTOR_SIZE);
    flash_range_program(FLASH_METADATA_OFFSET, s_metadata_page, sizeof s_metadata_page);
    restore_interrupts(ints);
}

static void fat_set(uint8_t *fat, unsigned cluster, uint16_t value)
{
    unsigned i = cluster * 3u / 2u;
    if (cluster & 1u) {
        fat[i] = (fat[i] & 0x0fu) | (value << 4);
        fat[i + 1u] = value >> 4;
    } else {
        fat[i] = value;
        fat[i + 1u] = (fat[i + 1u] & 0xf0u) | (value >> 8);
    }
}

static uint16_t fat_get(const uint8_t *fat, unsigned cluster)
{
    unsigned i = cluster * 3u / 2u;
    return (cluster & 1u) ? (fat[i] >> 4) | ((uint16_t)fat[i + 1u] << 4)
                          : fat[i] | ((uint16_t)(fat[i + 1u] & 0x0f) << 8);
}

static uint32_t cluster_address(unsigned cluster)
{
    return (DATA_LBA + (cluster - 2u) * CLUSTER_SECTORS) * SECTOR_SIZE;
}

static bool initialize_disk(void)
{
    bool present[NUM_CHIPS];
    for (unsigned chip = 0; chip < NUM_CHIPS; chip++) {
        const uint8_t *old = flash_at(flash_offset_for_chip(chip));
        present[chip] = !erased(old, IMAGE_SIZE_BYTES);
        if (present[chip] && !disk_write(cluster_address(2u + chip), old, IMAGE_SIZE_BYTES))
            return false;
    }
    if (!select_cache_block(0)) return false;
    memset(s_cache, 0, sizeof s_cache);
    uint8_t *boot = s_cache;
    boot[0] = 0xeb; boot[1] = 0x3c; boot[2] = 0x90;
    memcpy(boot + 3, "PICOEPRM", 8);
    put16(boot + 11, SECTOR_SIZE); boot[13] = CLUSTER_SECTORS;
    put16(boot + 14, RESERVED_SECTORS); boot[16] = 2;
    put16(boot + 17, ROOT_ENTRIES); put16(boot + 19, TOTAL_SECTORS);
    boot[21] = 0xf8; put16(boot + 22, 1); put16(boot + 24, 1); put16(boot + 26, 1);
    boot[36] = 0x80; boot[38] = 0x29; put32(boot + 39, 0x4d504644);
    memcpy(boot + 43, "EPROMEMU   ", 11); memcpy(boot + 54, "FAT12   ", 8);
    boot[510] = 0x55; boot[511] = 0xaa;
    uint8_t *fat = s_cache + FAT1_LBA * SECTOR_SIZE;
    fat_set(fat, 0, 0xff8); fat_set(fat, 1, 0xfff);
    uint8_t *entry = s_cache + ROOT_LBA * SECTOR_SIZE;
    memcpy(entry, "EPROMEMU   ", 11); entry[11] = 0x08;
    for (unsigned chip = 0; chip < NUM_CHIPS; chip++) {
        if (!present[chip]) continue;
        fat_set(fat, 2u + chip, 0xfff);
        entry += 32;
        memcpy(entry, s_file_names[chip], 11);
        entry[11] = 0x20; entry[12] = 0x18;
        put16(entry + 26, 2u + chip); put32(entry + 28, IMAGE_SIZE_BYTES);
    }
    memcpy(s_cache + FAT2_LBA * SECTOR_SIZE, fat, SECTOR_SIZE);
    s_dirty = true;
    return flush_cache();
}

static bool supported_geometry(const uint8_t *boot)
{
    return boot[510] == 0x55 && boot[511] == 0xaa &&
           get16(boot + 11) == SECTOR_SIZE && boot[13] == CLUSTER_SECTORS &&
           get16(boot + 14) == RESERVED_SECTORS && boot[16] == 2 &&
           get16(boot + 17) == ROOT_ENTRIES && get16(boot + 19) == TOTAL_SECTORS &&
           get16(boot + 22) == 1;
}

static const char *stage_roms(void)
{
    if (!s_storage_ok || !flush_cache()) return "flash";
    const uint8_t *disk = flash_at(DISK_FLASH_OFFSET);
    if (!supported_geometry(disk)) return "filesystem";
    const uint8_t *fat = disk + FAT1_LBA * SECTOR_SIZE;
    const uint8_t *root = disk + ROOT_LBA * SECTOR_SIZE;
    uint16_t clusters[NUM_CHIPS] = {0};

    for (unsigned i = 0; i < ROOT_ENTRIES; i++) {
        const uint8_t *entry = root + i * 32u;
        if (entry[0] == 0) break;
        if (entry[0] == 0xe5 || (entry[11] & 0x18)) continue;
        for (unsigned chip = 0; chip < NUM_CHIPS; chip++) {
            if (memcmp(entry, s_file_names[chip], 11) != 0) continue;
            unsigned cluster = get16(entry + 26);
            if (clusters[chip] || get32(entry + 28) != IMAGE_SIZE_BYTES ||
                cluster < 2u || cluster > LAST_CLUSTER || fat_get(fat, cluster) < 0xff8)
                return s_names[chip];
            clusters[chip] = cluster;
            break;
        }
    }
    for (unsigned chip = 0; chip < NUM_CHIPS; chip++) {
        if (!clusters[chip]) {
            if (chip == 0u) return s_names[chip]; // reset vector requires ROM1
            memset(s_staging[chip], 0x00, IMAGE_SIZE_BYTES);
            continue;
        }
        for (unsigned prior = 0; prior < chip; prior++)
            if (clusters[prior] == clusters[chip]) return s_names[chip];
        memcpy(s_staging[chip], disk + cluster_address(clusters[chip]), IMAGE_SIZE_BYTES);
        if (chip == 0u && erased(s_staging[chip], IMAGE_SIZE_BYTES)) return s_names[chip];
    }
    return NULL;
}

void msc_disk_init(void)
{
#ifdef APERTURE_ON_ROM7_TAIL
    s_mode = MSC_DISK_MODE_APERTURE;
#else
    load_mode_metadata();
#endif
    s_storage_ok = (uintptr_t)&__flash_binary_end <= (uintptr_t)XIP_BASE + DISK_FLASH_OFFSET;
    if (s_storage_ok && erased(flash_at(DISK_FLASH_OFFSET), FLASH_SECTOR_SIZE))
        s_storage_ok = initialize_disk();
    s_ready = stage_roms() == NULL;
    for (unsigned chip = 0; chip < NUM_CHIPS; chip++) {
        emu_active_buffer[chip] = 0;
        if (s_ready) memcpy(emu_rom_image[chip][0], s_staging[chip], IMAGE_SIZE_BYTES);
        else memset(emu_rom_image[chip][0], 0xff, IMAGE_SIZE_BYTES);
    }
}

bool msc_disk_rom_ready(void) { return s_ready; }
bool msc_disk_flush(void) { return s_storage_ok && flush_cache(); }

const char *msc_disk_reload(void)
{
    const char *error = stage_roms();
    if (error) return error;
    // Prepare all inactive banks while core1 still serves the old set.
    unsigned next[NUM_CHIPS];
    for (unsigned chip = 0; chip < NUM_CHIPS; chip++) {
        next[chip] = emu_active_buffer[chip] ^ 1u;
        memcpy(emu_rom_image[chip][next[chip]], s_staging[chip], IMAGE_SIZE_BYTES);
    }
    reset_control_notify_write();
    sleep_ms(10);
    for (unsigned chip = 0; chip < NUM_CHIPS; chip++) core1_emulator_publish(chip, next[chip]);
    s_ready = true;
    reset_control_release();
    return NULL;
}

const char *msc_disk_verify(bool *match, unsigned *different)
{
    const char *error = stage_roms();
    if (error) return error;
    if (!s_ready) return "no-active-set";
    *different = 0;
    for (unsigned chip = 0; chip < NUM_CHIPS; chip++) {
        if (memcmp(s_staging[chip], emu_rom_image[chip][emu_active_buffer[chip]], IMAGE_SIZE_BYTES))
            *different |= 1u << chip;
    }
    *match = *different == 0;
    return NULL;
}

msc_disk_mode_t msc_disk_mode(void) { return s_mode; }

void msc_disk_set_mode(msc_disk_mode_t mode)
{
    if (!s_storage_ok || mode == s_mode) return;
    s_mode = mode;
    persist_mode_metadata();
    core1_emulator_set_aperture_mode(mode == MSC_DISK_MODE_APERTURE);
}

void msc_disk_set_ejected(bool ejected) { s_ejected = ejected; }
bool msc_disk_is_ejected(void) { return s_ejected; }

void msc_disk_task(void)
{
    if (s_dirty && absolute_time_diff_us(s_last_write, get_absolute_time()) > COMMIT_IDLE_US) {
        s_last_write = get_absolute_time();
        flush_cache();
    }
}

static bool disk_ready(uint8_t lun)
{
    if (s_storage_ok && !s_ejected) return true;
    tud_msc_set_sense(lun, SCSI_SENSE_NOT_READY, 0x3a, 0);
    return false;
}

void tud_msc_inquiry_cb(uint8_t lun, uint8_t vendor_id[8], uint8_t product_id[16], uint8_t product_rev[4])
{
    (void)lun;
    memcpy(vendor_id, "PICOEMU ", 8);
    memcpy(product_id, "EPROM FLASH DISK", 16);
    memcpy(product_rev, "1.0 ", 4);
}

bool tud_msc_test_unit_ready_cb(uint8_t lun) { return disk_ready(lun); }

bool tud_msc_start_stop_cb(uint8_t lun, uint8_t power_condition, bool start, bool load_eject)
{
    (void)power_condition; (void)load_eject;
    if (start || flush_cache()) return true;
    tud_msc_set_sense(lun, SCSI_SENSE_MEDIUM_ERROR, 0x0c, 0);
    return false;
}

void tud_msc_capacity_cb(uint8_t lun, uint32_t *block_count, uint16_t *block_size)
{
    (void)lun;
    *block_count = TOTAL_SECTORS; *block_size = SECTOR_SIZE;
}

bool tud_msc_is_writable_cb(uint8_t lun) { return disk_ready(lun); }

static bool valid_io(uint8_t lun, uint32_t lba, uint32_t offset, uint32_t len)
{
    return disk_ready(lun) && lba < TOTAL_SECTORS &&
           offset <= SECTOR_SIZE && len <= SECTOR_SIZE - offset;
}

int32_t tud_msc_read10_cb(uint8_t lun, uint32_t lba, uint32_t offset, void *buffer, uint32_t len)
{
    if (!valid_io(lun, lba, offset, len)) return -1;
    uint32_t address = lba * SECTOR_SIZE + offset;
    uint32_t block = address & ~(FLASH_SECTOR_SIZE - 1u);
    const uint8_t *src = s_cached_block == block ? s_cache + address - block
                       : flash_at(DISK_FLASH_OFFSET + address);
    memcpy(buffer, src, len);
    return (int32_t)len;
}

int32_t tud_msc_write10_cb(uint8_t lun, uint32_t lba, uint32_t offset, uint8_t *buffer, uint32_t len)
{
    if (!valid_io(lun, lba, offset, len)) return -1;
    if (disk_write(lba * SECTOR_SIZE + offset, buffer, len)) return (int32_t)len;
    tud_msc_set_sense(lun, SCSI_SENSE_MEDIUM_ERROR, 0x0c, 0);
    return -1;
}

int32_t tud_msc_scsi_cb(uint8_t lun, const uint8_t scsi_cmd[16], void *buffer, uint16_t bufsize)
{
    (void)buffer; (void)bufsize;
    if (scsi_cmd[0] == 0x35) { // SYNCHRONIZE CACHE
        if (flush_cache()) return 0;
        tud_msc_set_sense(lun, SCSI_SENSE_MEDIUM_ERROR, 0x0c, 0);
    } else {
        tud_msc_set_sense(lun, SCSI_SENSE_ILLEGAL_REQUEST, 0x20, 0);
    }
    return -1;
}
