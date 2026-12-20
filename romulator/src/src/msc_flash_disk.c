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

#define SET_NAME_SIZE 48u
#define SET_FLASH_OFFSET (FLASH_METADATA_OFFSET + FLASH_SECTOR_SIZE)
typedef struct { char name[SET_NAME_SIZE]; uint16_t cluster; } rom_set_t;
static rom_set_t s_sets[ROOT_ENTRIES + 1];
static unsigned s_set_count;
static char s_active[SET_NAME_SIZE];

static unsigned fold(unsigned c)
{
    return c >= 'A' && c <= 'Z' ? c + ('a' - 'A') : c;
}

static int name_compare(const char *a, const char *b)
{
    while (*a && fold((uint8_t)*a) == fold((uint8_t)*b)) { a++; b++; }
    return (int)fold((uint8_t)*a) - (int)fold((uint8_t)*b);
}

static const char *stage_directory(uint16_t first)
{
    if (!s_storage_ok || !flush_cache()) return "flash";
    const uint8_t *disk = flash_at(DISK_FLASH_OFFSET);
    if (!supported_geometry(disk)) return "filesystem";
    const uint8_t *fat = disk + FAT1_LBA * SECTOR_SIZE;
    uint16_t clusters[NUM_CHIPS] = {0};
    uint16_t current = first;

    for (unsigned hops = 0; ; hops++) {
        if (hops > LAST_CLUSTER || (first && (current < 2 || current > LAST_CLUSTER)))
            return "directory";
        const uint8_t *dir = disk + (first ? cluster_address(current) : ROOT_LBA * SECTOR_SIZE);
        const unsigned entries = first ? IMAGE_SIZE_BYTES / 32u : ROOT_ENTRIES;
        bool end = false;
        for (unsigned i = 0; i < entries; i++) {
        const uint8_t *entry = dir + i * 32u;
        if (entry[0] == 0) { end = true; break; }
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
        if (end || !first) break;
        current = fat_get(fat, current);
        if (current >= 0xff8) break;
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

static void scan_sets(void)
{
    s_set_count = 0;
    if (!s_storage_ok || !flush_cache()) return;
    const uint8_t *disk = flash_at(DISK_FLASH_OFFSET);
    if (!supported_geometry(disk)) return;
    if (!stage_directory(0)) s_sets[s_set_count++] = (rom_set_t){ "root", 0 };
    const unsigned first_folder = s_set_count;
    const uint8_t *root = disk + ROOT_LBA * SECTOR_SIZE;
    char long_name[SET_NAME_SIZE] = {0};
    unsigned next = 0, checksum = 0;
    bool valid = false;
    static const uint8_t offsets[] = {1,3,5,7,9,14,16,18,20,22,24,28,30};
    for (unsigned i = 0; i < ROOT_ENTRIES; i++) {
        const uint8_t *e = root + i * 32;
        if (!e[0]) break;
        if (e[0] != 0xe5 && e[11] == 0x0f) {
            unsigned ordinal = e[0] & 0x1f;
            if (e[0] & 0x40) {
                memset(long_name, 0, sizeof long_name);
                valid = ordinal >= 1 && ordinal <= 4;
                next = ordinal;
                checksum = e[13];
            }
            if (!valid || !next || ordinal != next || e[13] != checksum) {
                valid = false;
                continue;
            }
            next--;
            for (unsigned j = 0; j < sizeof offsets; j++) {
                unsigned ch = get16(e + offsets[j]);
                unsigned pos = (ordinal - 1) * 13 + j;
                if (!ch || ch == 0xffff) continue;
                if (pos >= sizeof long_name - 1 || ch < 32 || ch > 126) valid = false;
                else long_name[pos] = (char)ch;
            }
            continue;
        }
        if (e[0] != 0xe5 && e[0] != '.' && (e[11] & 0x18) == 0x10) {
            rom_set_t set = {.cluster = get16(e + 26)};
            unsigned sum = 0;
            for (unsigned j = 0; j < 11; j++) sum = (((sum & 1) << 7) + (sum >> 1) + e[j]) & 255;
            if (valid && !next && sum == checksum && long_name[0])
                memcpy(set.name, long_name, sizeof set.name);
            else {
                unsigned n = 0;
                for (unsigned j = 0; j < 8 && e[j] != ' '; j++) set.name[n++] = e[j];
                if (e[8] != ' ') {
                    set.name[n++] = '.';
                    for (unsigned j = 8; j < 11 && e[j] != ' '; j++) set.name[n++] = e[j];
                }
            }
            if (set.name[0] != '.' && name_compare(set.name, "root") &&
                set.cluster >= 2 && set.cluster <= LAST_CLUSTER && !stage_directory(set.cluster)) {
                unsigned pos = s_set_count++;
                while (pos > first_folder && name_compare(s_sets[pos-1].name, set.name) > 0) {
                    s_sets[pos] = s_sets[pos-1]; pos--;
                }
                s_sets[pos] = set;
            }
        }
        valid = false;
    }
}

static int find_set(const char *name)
{
    for (unsigned i = 0; i < s_set_count; i++)
        if (!name_compare(name, s_sets[i].name)) return (int)i;
    return -1;
}

static const char *stage_roms(void)
{
    scan_sets();
    int index = find_set(s_active);
    if (index < 0) return s_active[0] ? "active-set-missing" : "no-active-set";
    return stage_directory(s_sets[index].cluster);
}

static void remember_set(void)
{
    const uint8_t *old = flash_at(SET_FLASH_OFFSET);
    if (!memcmp(old, "MPSET1", 6) && !memcmp(old + 8, s_active, sizeof s_active)) return;
    memset(s_metadata_page, 0xff, sizeof s_metadata_page);
    memcpy(s_metadata_page, "MPSET1", 6);
    memcpy(s_metadata_page + 8, s_active, sizeof s_active);
    uint32_t ints = save_and_disable_interrupts();
    flash_range_erase(SET_FLASH_OFFSET, FLASH_SECTOR_SIZE);
    flash_range_program(SET_FLASH_OFFSET, s_metadata_page, sizeof s_metadata_page);
    restore_interrupts(ints);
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
    scan_sets();
    const uint8_t *saved = flash_at(SET_FLASH_OFFSET);
    int index = -1;
    if (!memcmp(saved, "MPSET1", 6) && memchr(saved + 8, 0, SET_NAME_SIZE))
        index = find_set((const char *)saved + 8);
    if (index < 0 && s_set_count) index = 0;
    s_ready = index >= 0 && !stage_directory(s_sets[index].cluster);
    if (s_ready) memcpy(s_active, s_sets[index].name, sizeof s_active);
    for (unsigned chip = 0; chip < NUM_CHIPS; chip++) {
        emu_active_buffer[chip] = 0;
        if (s_ready) memcpy(emu_rom_image[chip][0], s_staging[chip], IMAGE_SIZE_BYTES);
        else memset(emu_rom_image[chip][0], 0xff, IMAGE_SIZE_BYTES);
    }
}

bool msc_disk_rom_ready(void) { return s_ready; }
bool msc_disk_flush(void) { return s_storage_ok && flush_cache(); }

static void activate_staged(void)
{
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
}

const char *msc_disk_reload(void)
{
    if (!s_ready) return msc_disk_select(NULL);
    const char *error = stage_roms();
    if (!error) activate_staged();
    return error;
}

const char *msc_disk_select(const char *name)
{
    scan_sets();
    if (!s_set_count) return "no-valid-sets";
    int active = find_set(s_active);
    int index = name ? find_set(name) : (active + 1) % (int)s_set_count;
    if (index < 0) return "unknown-set";
    if (!name && index == active) return "no-alternate-set";
    const char *error = stage_directory(s_sets[index].cluster);
    if (error) return error;
    memcpy(s_active, s_sets[index].name, sizeof s_active);
    activate_staged();
    remember_set();
    return NULL;
}

const char *msc_disk_active_set(void) { return s_active[0] ? s_active : NULL; }
unsigned msc_disk_scan_sets(void) { scan_sets(); return s_set_count; }
const char *msc_disk_set_name(unsigned i) { return i < s_set_count ? s_sets[i].name : NULL; }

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
