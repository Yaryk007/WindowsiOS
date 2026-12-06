/* SPDX-License-Identifier: GPL-2.0-or-later */
#define _POSIX_C_SOURCE 200809L
#include "winios_installer.h"

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#include <uuid/uuid.h>
#include <zlib.h>

#define DIR FatFsDir
#include "ff.h"
#include "diskio.h"
#undef DIR
#include "wimlib.h"

enum { SECTOR = 512, GPT_ENTRIES = 128, GPT_ENTRY_SIZE = 128 };
enum { EFI_START = 2048, IMAGE_START = 2 * 1024 * 1024, MEDIA_SECTORS = 20 * 1024 * 1024 };
static const uint8_t efi_guid[16] = {
    0x28, 0x73, 0x2a, 0xc1, 0x1f, 0xf8, 0xd2, 0x11, 0xba, 0x4b, 0, 0xa0, 0xc9, 0x3e, 0xc9, 0x3b
};
static const uint8_t basic_guid[16] = {
    0xa2, 0xa0, 0xd0, 0xeb, 0xe5, 0xb9, 0x33, 0x44, 0x87, 0xc0, 0x68, 0xb6, 0xb7, 0x26, 0x99, 0xc7
};

typedef struct InstallWork {
    WinIOSInstallCancelled cancelled;
    void *context;
} InstallWork;

/* FatFs addresses a partition as a disk. Serialize mount and format operations. */
static pthread_mutex_t volume_lock = PTHREAD_MUTEX_INITIALIZER;
static int volume_fd = -1;
static uint64_t volume_start, volume_sectors;
PARTITION VolToPart[FF_VOLUMES] = { {0, 0} };

static int io_at(int fd, void *buffer, size_t size, uint64_t offset, int write) {
    uint8_t *bytes = buffer;
    while (size) {
        ssize_t count = write ? pwrite(fd, bytes, size, (off_t)offset)
                              : pread(fd, bytes, size, (off_t)offset);
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0) return -1;
        bytes += count;
        size -= (size_t)count;
        offset += (uint64_t)count;
    }
    return 0;
}

DSTATUS disk_status(BYTE drive) {
    return drive == 0 && volume_fd >= 0 ? 0 : STA_NOINIT;
}

DSTATUS disk_initialize(BYTE drive) {
    return disk_status(drive);
}

static DRESULT sectors_io(BYTE drive, void *buffer, LBA_t sector, UINT count, int write) {
    if (disk_status(drive)) return RES_NOTRDY;
    if (sector > volume_sectors || count > volume_sectors - sector) return RES_PARERR;
    return io_at(volume_fd, buffer, (size_t)count * SECTOR, (volume_start + sector) * SECTOR, write)
        ? RES_ERROR : RES_OK;
}

DRESULT disk_read(BYTE drive, BYTE *buffer, LBA_t sector, UINT count) {
    return sectors_io(drive, buffer, sector, count, 0);
}

DRESULT disk_write(BYTE drive, const BYTE *buffer, LBA_t sector, UINT count) {
    return sectors_io(drive, (void *)buffer, sector, count, 1);
}

DRESULT disk_ioctl(BYTE drive, BYTE operation, void *buffer) {
    if (disk_status(drive)) return RES_NOTRDY;
    switch (operation) {
    case CTRL_SYNC: return fsync(volume_fd) == 0 ? RES_OK : RES_ERROR;
    case GET_SECTOR_COUNT: *(LBA_t *)buffer = (LBA_t)volume_sectors; return RES_OK;
    case GET_BLOCK_SIZE: *(DWORD *)buffer = 1; return RES_OK;
    default: return RES_PARERR;
    }
}

static void set_le(uint8_t *dest, uint64_t value, unsigned bytes) {
    for (unsigned i = 0; i < bytes; i++) dest[i] = (uint8_t)(value >> (8 * i));
}

static uint64_t get_le(const uint8_t *src, unsigned bytes) {
    uint64_t result = 0;
    for (unsigned i = 0; i < bytes; i++) result |= (uint64_t)src[i] << (8 * i);
    return result;
}

static void partition(uint8_t *entry, const uint8_t *type, uint64_t first, uint64_t last, const char *name) {
    memcpy(entry, type, 16);
    uuid_generate_random(entry + 16);
    set_le(entry + 32, first, 8);
    set_le(entry + 40, last, 8);
    for (unsigned i = 0; name[i]; i++) entry[56 + 2 * i] = (uint8_t)name[i];
}

static int write_gpt(int fd, int mark_efi) {
    uint8_t mbr[SECTOR] = {0};
    mbr[447] = 2;
    mbr[450] = 0xee;
    memset(mbr + 451, 0xff, 3);
    set_le(mbr + 454, 1, 4);
    set_le(mbr + 458, MEDIA_SECTORS - 1, 4);
    set_le(mbr + 510, 0xaa55, 2);
    if (io_at(fd, mbr, sizeof mbr, 0, 1)) return -1;

    uint8_t entries[GPT_ENTRIES * GPT_ENTRY_SIZE] = {0};
    const uint64_t table_sectors = sizeof entries / SECTOR;
    const uint64_t backup = MEDIA_SECTORS - 1;
    const uint64_t last = backup - table_sectors - 1;
    partition(entries, mark_efi ? efi_guid : basic_guid, EFI_START, IMAGE_START - 1, "Windows PE");
    partition(entries + GPT_ENTRY_SIZE, basic_guid, IMAGE_START, last, "Windows Image");

    uint8_t header[SECTOR] = {0};
    memcpy(header, "EFI PART", 8);
    set_le(header + 8, 0x10000, 4);
    set_le(header + 12, 92, 4);
    set_le(header + 40, 2 + table_sectors, 8);
    set_le(header + 48, last, 8);
    uuid_generate_random(header + 56);
    set_le(header + 80, GPT_ENTRIES, 4);
    set_le(header + 84, GPT_ENTRY_SIZE, 4);
    set_le(header + 88, crc32(0, entries, sizeof entries), 4);
    for (unsigned copy = 0; copy < 2; copy++) {
        uint64_t current = copy ? backup : 1;
        uint64_t table = copy ? backup - table_sectors : 2;
        set_le(header + 16, 0, 4);
        set_le(header + 24, current, 8);
        set_le(header + 32, copy ? 1 : backup, 8);
        set_le(header + 72, table, 8);
        set_le(header + 16, crc32(0, header, 92), 4);
        if (io_at(fd, header, sizeof header, current * SECTOR, 1) ||
            io_at(fd, entries, sizeof entries, table * SECTOR, 1)) return -1;
    }
    return 0;
}

static int is_cancelled(const InstallWork *work) {
    return work->cancelled && work->cancelled(work->context);
}

static enum wimlib_progress_status wim_progress(enum wimlib_progress_msg message,
    union wimlib_progress_info *info, void *context) {
    (void)message;
    (void)info;
    return is_cancelled(context) ? WIMLIB_PROGRESS_STATUS_ABORT : WIMLIB_PROGRESS_STATUS_CONTINUE;
}

static int make_wim(WIMStruct *esd, int index, const char *destination, const char *recipe, InstallWork *work) {
    WIMStruct *output = NULL;
    int error = wimlib_create_new_wim(WIMLIB_COMPRESSION_TYPE_LZX, &output);
    if (error) return error;
    wimlib_register_progress_function(output, wim_progress, work);
    error = wimlib_export_image(esd, index, output, NULL, NULL, recipe ? WIMLIB_EXPORT_FLAG_BOOT : 0);
    if (!error) error = wimlib_write(output, destination, 1, 0, 2);
    wimlib_free(output);
    if (error || !recipe) return error;

    /* Exported images share metadata with the ESD until written and reopened. */
    output = NULL;
    error = wimlib_open_wim_with_progress(destination, WIMLIB_OPEN_FLAG_WRITE_ACCESS, &output, wim_progress, work);
    if (!error) {
        static const char *const names[] = { "startnet.cmd", "unattend_panther.xml", "winios-finish.cmd", "netkvm" };
        struct wimlib_update_command updates[4] = {0};
        char paths[4][PATH_MAX], targets[4][64];
        for (size_t i = 0; i < 4; i++) {
            if (snprintf(paths[i], sizeof paths[i], "%s/%s", recipe, names[i]) >= (int)sizeof paths[i]) {
                error = WIMLIB_ERR_INVALID_PARAM;
                break;
            }
            snprintf(targets[i], sizeof targets[i], "/Windows/System32/%s", names[i]);
            updates[i].op = WIMLIB_UPDATE_OP_ADD;
            updates[i].add.fs_source_path = paths[i];
            updates[i].add.wim_target_path = targets[i];
            updates[i].add.add_flags = WIMLIB_ADD_FLAG_NO_ACLS;
        }
        if (!error) error = wimlib_update_image(output, 1, updates, 4, 0);
    }
    if (!error) error = wimlib_overwrite(output, 0, 2);
    if (output) wimlib_free(output);
    return error;
}

static FRESULT copy_file(const char *source, const char *destination, void *buffer, UINT capacity,
                        const InstallWork *work) {
    FILE *file = fopen(source, "rb");
    if (!file) return FR_DISK_ERR;
    FIL output;
    FRESULT result = f_open(&output, destination, FA_CREATE_NEW | FA_WRITE);
    if (result == FR_OK) {
        while (!is_cancelled(work)) {
            size_t count = fread(buffer, 1, capacity, file);
            if (!count) {
                if (ferror(file)) result = FR_DISK_ERR;
                break;
            }
            UINT written = 0;
            result = f_write(&output, buffer, (UINT)count, &written);
            if (result != FR_OK || written != count) {
                if (result == FR_OK) result = FR_DENIED;
                break;
            }
        }
        FRESULT closed = f_close(&output);
        if (result == FR_OK) result = is_cancelled(work) ? FR_INT_ERR : closed;
    }
    fclose(file);
    return result;
}

static FRESULT copy_tree(const char *source, const char *destination, void *buffer, UINT capacity,
                        const InstallWork *work) {
    DIR *dir = opendir(source);
    if (!dir) return FR_DISK_ERR;
    FRESULT result = FR_OK;
    struct dirent *item;
    while (!is_cancelled(work) && (item = readdir(dir))) {
        const char *name = item->d_name;
        if (!strcmp(name, ".") || !strcmp(name, "..")) continue;
        char src[PATH_MAX], dst[PATH_MAX];
        if (snprintf(src, sizeof src, "%s/%s", source, name) >= (int)sizeof src ||
            snprintf(dst, sizeof dst, "%s/%s", destination, name) >= (int)sizeof dst) {
            result = FR_INVALID_NAME;
            break;
        }
        struct stat st;
        if (lstat(src, &st) || !(S_ISDIR(st.st_mode) || S_ISREG(st.st_mode))) {
            result = FR_DISK_ERR;
            break;
        }
        if (S_ISDIR(st.st_mode)) {
            result = f_mkdir(dst);
            if (result == FR_OK) result = copy_tree(src, dst, buffer, capacity, work);
        } else {
            result = copy_file(src, dst, buffer, capacity, work);
        }
        if (result != FR_OK) break;
    }
    closedir(dir);
    return is_cancelled(work) ? FR_INT_ERR : result;
}

static FRESULT populate_partition(int fd, BYTE partition_number, BYTE format, const char *tree,
                                  const char *image, void *buffer, UINT capacity, const InstallWork *work) {
    volume_fd = fd;
    volume_start = 0;
    volume_sectors = MEDIA_SECTORS;
    VolToPart[0].pt = partition_number;
    FATFS fs;
    MKFS_PARM options = { .fmt = format, .n_fat = 2 };
    FRESULT result = f_mkfs("0:", &options, buffer, capacity);
    if (result == FR_OK) result = f_mount(&fs, "0:", 1);
    if (result == FR_OK) {
        if (tree) result = copy_tree(tree, "0:", buffer, capacity, work);
        else {
            result = f_mkdir("0:/sources");
            if (result == FR_OK) result = copy_file(image, "0:/sources/install.wim", buffer, capacity, work);
        }
    }
    f_mount(NULL, "0:", 0);
    volume_fd = -1;
    return result;
}

int winios_build_installer(const char *esd, const char *stage, const char *recipe,
                          WinIOSInstallCancelled cancelled, void *context, char *error, size_t size) {
    char boot_tree[PATH_MAX], sources[PATH_MAX], boot_wim[PATH_MAX], install_wim[PATH_MAX];
    char installer[PATH_MAX], target[PATH_MAX];
    if (snprintf(boot_tree, sizeof boot_tree, "%s/boot-files", stage) >= (int)sizeof boot_tree ||
        snprintf(sources, sizeof sources, "%s/sources", boot_tree) >= (int)sizeof sources ||
        snprintf(boot_wim, sizeof boot_wim, "%s/boot.wim", sources) >= (int)sizeof boot_wim ||
        snprintf(install_wim, sizeof install_wim, "%s/install.wim", stage) >= (int)sizeof install_wim ||
        snprintf(installer, sizeof installer, "%s/installer.img", stage) >= (int)sizeof installer ||
        snprintf(target, sizeof target, "%s/windows11.img", stage) >= (int)sizeof target) {
        snprintf(error, size, "The setup path is too long.");
        return -1;
    }
    if (mkdir(boot_tree, 0700) || mkdir(sources, 0700)) {
        snprintf(error, size, "Could not create the setup folder: %s", strerror(errno));
        return -1;
    }

    InstallWork work = { cancelled, context };
    WIMStruct *input = NULL;
    const char *const boot_paths[] = { "/efi", "/boot", "/bootmgr.efi" };
    int rc = wimlib_open_wim_with_progress(esd, 0, &input, wim_progress, &work);
    if (!rc) rc = wimlib_extract_paths(input, 1, boot_tree, boot_paths, 3, WIMLIB_EXTRACT_FLAG_NO_ACLS);
    if (!rc) rc = make_wim(input, 2, boot_wim, recipe, &work);
    if (!rc) rc = make_wim(input, 6, install_wim, NULL, &work);
    if (input) wimlib_free(input);
    if (rc) {
        snprintf(error, size, "Could not prepare Windows installation media: %s", wimlib_get_error_string(rc));
        return -1;
    }

    int fd = open(installer, O_RDWR | O_CREAT | O_EXCL, 0600);
    const UINT capacity = 1024 * 1024;
    void *buffer = malloc(capacity);
    rc = -1;
    if (fd >= 0 && buffer && !ftruncate(fd, (off_t)MEDIA_SECTORS * SECTOR) && !write_gpt(fd, 0)) {
        pthread_mutex_lock(&volume_lock);
        FRESULT result = populate_partition(fd, 1, FM_FAT32,
                                            boot_tree, NULL, buffer, capacity, &work);
        if (result == FR_OK) result = populate_partition(fd, 2, FM_EXFAT, NULL, install_wim, buffer, capacity, &work);
        pthread_mutex_unlock(&volume_lock);
        if (result == FR_OK && !write_gpt(fd, 1) && !fsync(fd)) rc = 0;
        else snprintf(error, size, "Could not write the installer partitions (filesystem error %d).", result);
    } else {
        snprintf(error, size, "Could not create the installer disk: %s", strerror(errno));
    }
    if (fd >= 0) close(fd);
    free(buffer);
    if (rc) return -1;
    fd = open(target, O_RDWR | O_CREAT | O_EXCL, 0600);
    if (fd < 0 || ftruncate(fd, (off_t)32 << 30)) {
        snprintf(error, size, "Could not create the Windows disk: %s", strerror(errno));
        if (fd >= 0) close(fd);
        return -1;
    }
    close(fd);
    return 0;
}

int winios_installer_phase(const char *disk, int *network_driver_failed) {
    if (network_driver_failed) *network_driver_failed = 0;
    int fd = open(disk, O_RDONLY);
    if (fd < 0) return 0;
    int phase = 0;
    uint8_t header[SECTOR], entry[GPT_ENTRY_SIZE];
    struct stat info;
    if (fstat(fd, &info) || info.st_size < 3 * SECTOR ||
        io_at(fd, header, sizeof header, SECTOR, 0) || memcmp(header, "EFI PART", 8) ||
        get_le(header + 84, 4) != GPT_ENTRY_SIZE) goto done;

    uint64_t file_sectors = (uint64_t)info.st_size / SECTOR;
    uint64_t table = get_le(header + 72, 8), entries = get_le(header + 80, 4);
    if (table < 2 || table >= file_sectors || entries > GPT_ENTRIES ||
        entries * GPT_ENTRY_SIZE > (file_sectors - table) * SECTOR) goto done;
    for (uint64_t index = 0; index < entries; index++) {
        if (io_at(fd, entry, sizeof entry, table * SECTOR + index * GPT_ENTRY_SIZE, 0)) break;
        if (memcmp(efi_guid, entry, 16)) continue;
        uint64_t start = get_le(entry + 32, 8), last = get_le(entry + 40, 8);
        if (start < 34 || last < start || last >= file_sectors) break;
        pthread_mutex_lock(&volume_lock);
        volume_fd = fd;
        volume_start = start;
        volume_sectors = last - start + 1;
        VolToPart[0].pt = 0;
        FATFS fs;
        FILINFO status;
        if (f_mount(&fs, "0:", 1) == FR_OK &&
            f_stat("0:/EFI/Microsoft/Boot/BCD", &status) == FR_OK && status.fsize > 0 &&
            f_stat("0:/WINIOS1.OK", &status) == FR_OK && status.fsize > 0) {
            phase = 1;
            if (f_stat("0:/WINIOS2.OK", &status) == FR_OK && status.fsize > 0) {
                phase = 2;
                if (network_driver_failed) {
                    *network_driver_failed = f_stat("0:/WINIOSNET.ERR", &status) == FR_OK && status.fsize > 0;
                }
            }
        }
        f_mount(NULL, "0:", 0);
        volume_fd = -1;
        pthread_mutex_unlock(&volume_lock);
        break;
    }
done:
    close(fd);
    return phase;
}
