// SPDX-License-Identifier: GPL-2.0-or-later
// Shared by both JIT helpers: the ExtensionKit helper (developer-signed builds)
// and the PlugIns helper (SideStore and other re-signed builds).
import Foundation
import StikJIT

enum WindowsiOSJITRunner {
    static func enableJIT(
        for pid: Int32, pairingData: Data,
        status: @escaping (String) -> Void, attached: @escaping () -> Void
    ) throws {
        let files = FileManager.default
        let cache = try files.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let temporaryFile = files.temporaryDirectory.appendingPathComponent("device-pairing.plist")
        defer { try? files.removeItem(at: temporaryFile) }
        try pairingData.write(to: temporaryFile, options: [.atomic, .completeFileProtection])

        guard let script = Bundle.main.url(forResource: "henge-jit", withExtension: "js") else {
            throw CocoaError(.fileNoSuchFile)
        }
        try StikJIT.enableJIT(
            targetPID: pid,
            pairingFile: temporaryFile,
            ddiPaths: .default(in: cache.appendingPathComponent("StikJIT", isDirectory: true)),
            script: .custom(script),
            forceScript: true,
            preparationProgress: { stage in
                switch stage {
                case .checkingReachability:
                    status("Connecting to this iPhone…")
                case .checkingDDI, .verifyingDDI:
                    status("Checking the Developer Disk Image…")
                case .downloadingDDI(_, let message):
                    status(message)
                case .mountingDDI:
                    status("Mounting the Developer Disk Image…")
                case .ready:
                    status("Attaching the debugger…")
                }
            },
            progress: { message in
                // The bundled script reports the reply before it resumes the host process.
                let prefix = "attach_response = "
                guard message.hasPrefix(prefix) else { return }
                let response = message.dropFirst(prefix.count)
                if response == "OK" || response.hasPrefix("T") || response.hasPrefix("S") {
                    attached()
                }
            }
        )
    }
}
