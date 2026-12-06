// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import UIKit

private enum LocalWindowsInstaller {
    static var cache: URL {
        URL.applicationSupportDirectory.appendingPathComponent("WindowsInstaller", isDirectory: true)
    }

    static func folder(for machine: String) -> URL {
        URL.documentsDirectory.appendingPathComponent("Machines/.install-\(machine)", isDirectory: true)
    }

    static func status(in folder: URL) -> (phase: Int, networkDriverFailed: Bool) {
        let disk = folder.appendingPathComponent("windows11.img")
        var networkDriverFailed: CInt = 0
        let phase = winios_installer_phase(disk.path, &networkDriverFailed)
        return (Int(phase), networkDriverFailed != 0)
    }

    static let networkDriverError = "Windows is installed. Its Ethernet driver needs attention. See C:\\Drivers\\netkvm_install.log in Windows."

    static func prepare(
        folder: URL, update: @escaping @Sendable (LocalMachineDownload.Update) -> Void,
        preparingMedia: @escaping @Sendable () -> Void
    ) async throws {
        let files = FileManager.default
        let staging = folder.appendingPathExtension("preparing")
        try files.createDirectory(at: folder.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let recipe = Bundle.main.resourceURL?.appendingPathComponent("WindowsInstaller", isDirectory: true),
              files.fileExists(atPath: recipe.appendingPathComponent("code.fd").path),
              files.fileExists(atPath: recipe.appendingPathComponent("vars.fd").path) else {
            throw MachineDownloadError.message("This build is missing the Windows setup resources.")
        }
        let phase = status(in: folder).phase
        let existingMedia = folder.appendingPathComponent("installer.img")
        if phase > 0 {
            try? files.removeItem(at: existingMedia)
            return
        }
        if files.fileExists(atPath: existingMedia.path) {
            preparingMedia()
            // Start WinPE with a blank target and firmware if setup stopped before laying down Windows.
            let vars = folder.appendingPathComponent("vars.fd")
            let disk = folder.appendingPathComponent("windows11.img")
            if files.fileExists(atPath: vars.path) { try files.removeItem(at: vars) }
            try files.copyItem(at: recipe.appendingPathComponent("vars.fd"), to: vars)
            if files.fileExists(atPath: disk.path) { try files.removeItem(at: disk) }
            try Data().write(to: disk)
            let handle = try FileHandle(forWritingTo: disk)
            defer { try? handle.close() }
            try handle.truncate(atOffset: 32 << 30)
            return
        }
        let requiredBytes: Int64 = 28 << 30
        let capacity = try folder.deletingLastPathComponent()
            .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        if let available = capacity.volumeAvailableCapacityForImportantUsage, available < requiredBytes {
            throw MachineDownloadError.message("Free at least 28 GiB to set up Windows.")
        }
        if files.fileExists(atPath: staging.path) { try files.removeItem(at: staging) }
        if files.fileExists(atPath: folder.path) { try files.removeItem(at: folder) }
        try files.createDirectory(at: staging, withIntermediateDirectories: false)
        try files.createDirectory(at: cache, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: staging) }

        let esd = try await LocalMachineDownload().downloadInstaller(in: cache, update: update)
        try Task.checkCancellation()
        preparingMedia()
        let result = Task.detached(priority: .userInitiated) {
            let errorCapacity = 256
            var error = [CChar](repeating: 0, count: errorCapacity)
            let rc = winios_build_installer(esd.path, staging.path, recipe.path, { _ in
                withUnsafeCurrentTask { $0?.isCancelled == true ? 1 : 0 }
            }, nil, &error, errorCapacity)
            try Task.checkCancellation()
            guard rc == 0 else {
                throw MachineDownloadError.message(String(cString: error))
            }
            let files = FileManager.default
            try files.removeItem(at: staging.appendingPathComponent("boot-files"))
            try files.removeItem(at: staging.appendingPathComponent("install.wim"))
            for name in ["code.fd", "vars.fd"] {
                try files.copyItem(at: recipe.appendingPathComponent(name), to: staging.appendingPathComponent(name))
            }
        }
        try await withTaskCancellationHandler {
            try await result.value
        } onCancel: {
            result.cancel()
        }
        try Task.checkCancellation()
        try files.moveItem(at: staging, to: folder)
        try? files.removeItem(at: esd)
    }
}

extension VMViewModel {
    func installWindowsOnDevice() {
        let bridge = WinIOSBridge.shared
        guard needsLocalMachine, canManageLocalMachines, !localMachineNeedsRelaunch else { return }
        guard bridge.isJITLive else {
            localMachineStatus = "Enable JIT below to install Windows."
            return
        }

        let staging = LocalWindowsInstaller.folder(for: selectedLocalMachineID)
        let wasIdleTimerDisabled = UIApplication.shared.isIdleTimerDisabled
        isInstallingWindows = true
        isImportingLocalMachine = true
        localMachineStatus = "Preparing Windows setup…"
        localMachineDownloadTask = Task {
            UIApplication.shared.isIdleTimerDisabled = true
            defer {
                localMachineDownloadTask = nil
                localMachineDownloadProgress = nil
                if !bridge.isVMRunning {
                    isInstallingWindows = false
                    isImportingLocalMachine = false
                    UIApplication.shared.isIdleTimerDisabled = wasIdleTimerDisabled
                }
            }
            do {
                let update: @Sendable (LocalMachineDownload.Update) -> Void = { [weak self] update in
                    Task { @MainActor in self?.updateLocalMachineDownload(update) }
                }
                try await LocalWindowsInstaller.prepare(folder: staging, update: update) { [weak self] in
                    Task { @MainActor in
                        guard let self, self.localMachineDownloadTask != nil else { return }
                        self.localMachineStatus = "Building Windows installation media…"
                        self.localMachineDownloadProgress = nil
                    }
                }
                try Task.checkCancellation()
                let setup = LocalWindowsInstaller.status(in: staging)
                let phase = setup.phase
                if phase == 2 {
                    // A previous session finished OOBE before it could publish the machine.
                    UIApplication.shared.isIdleTimerDisabled = wasIdleTimerDisabled
                    try installLocalMachine(staging)
                    if setup.networkDriverFailed { localMachineStatus = LocalWindowsInstaller.networkDriverError }
                    isInstallingWindows = false
                    isImportingLocalMachine = false
                    return
                }

                localMachineStatus = phase == 0 ? "Installing Windows 11…" : "Finishing Windows setup…"
                var installationFailure: String?
                let started = bridge.startInstallation(in: staging, attachInstaller: phase == 0) { [weak self] installerAttached in
                    guard let self else { return false }
                    let setup = LocalWindowsInstaller.status(in: staging)
                    if installerAttached && setup.phase == 1 {
                        try? FileManager.default.removeItem(at: staging.appendingPathComponent("installer.img"))
                        self.localMachineStatus = "Finishing Windows setup…"
                        return true
                    }
                    guard !installerAttached && setup.phase == 2 else {
                        installationFailure = installerAttached
                            ? "Windows PE stopped before applying Windows."
                            : "Windows stopped before completing the first sign-in."
                        return false
                    }
                    do {
                        try self.installLocalMachine(staging, bootWhenReady: false)
                        let networkEnabled = bridge.enableGuestNetworkAfterInstallation()
                        bridge.finishInstallation()
                        if setup.networkDriverFailed {
                            self.localMachineStatus = LocalWindowsInstaller.networkDriverError
                        } else if !networkEnabled {
                            self.localMachineStatus = "Windows is installed. Reopen Windows iOS to retry the guest’s internet connection."
                        }
                        self.isInstallingWindows = false
                        self.isImportingLocalMachine = false
                        return true
                    } catch {
                        installationFailure = error.localizedDescription
                        return false
                    }
                } onExit: { [weak self] reason in
                    guard let self else { return }
                    self.setupRequiresRelaunch = true
                    self.isInstallingWindows = false
                    self.isImportingLocalMachine = false
                    UIApplication.shared.isIdleTimerDisabled = wasIdleTimerDisabled
                    let message = installationFailure ?? "Windows setup stopped (\(reason))."
                    self.localMachineStatus = "\(message) Reopen Windows iOS and select Install Windows to retry."
                }
                guard started else {
                    setupRequiresRelaunch = true
                    throw MachineDownloadError.message(bridge.vmStatusText + " Reopen Windows iOS to retry setup.")
                }
                recordLocalBoot()
                syncFromBridge()
            } catch {
                localMachineStatus = Task.isCancelled ? "Windows setup canceled." : error.localizedDescription
            }
        }
    }
}
