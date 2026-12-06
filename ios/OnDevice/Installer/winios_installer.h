/* SPDX-License-Identifier: GPL-2.0-or-later */
#ifndef WINIOS_INSTALLER_H
#define WINIOS_INSTALLER_H

#include <stddef.h>

typedef int (*WinIOSInstallCancelled)(void *context);

/* Build the read-only installer NVMe image and the sparse target in staging. */
int winios_build_installer(const char *esd, const char *staging, const char *recipe,
                          WinIOSInstallCancelled cancelled, void *context,
                          char *error, size_t error_size);

/* Inspect the Windows target's EFI partition after a guest shutdown. */
int winios_installer_phase(const char *disk, int *network_driver_failed);

#endif
