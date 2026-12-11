// SPDX-License-Identifier: GPL-2.0-or-later
import ExtensionFoundation
import Foundation

@main
struct JITExtension: AppExtension {
    var configuration: ConnectionHandler {
        ConnectionHandler { connection in
            connection.exportedInterface = NSXPCInterface(with: WindowsiOSJITService.self)
            connection.exportedObject = JITService()
            connection.remoteObjectInterface = NSXPCInterface(with: WindowsiOSJITClient.self)
            connection.activate()
            return true
        }
    }
}

private final class JITService: NSObject, WindowsiOSJITService {
    private static let queue = DispatchQueue(label: "WindowsiOS.JITHelper")

    func enableJIT(pairingData: Data, reply: @escaping (String?) -> Void) {
        guard let connection = NSXPCConnection.current(),
              let client = connection.remoteObjectProxy as? WindowsiOSJITClient,
              connection.processIdentifier > 0 else {
            reply("The helper could not identify WindowsiOS.")
            return
        }

        let hostPID = connection.processIdentifier
        Self.queue.async {
            do {
                try Self.enableJIT(for: hostPID, pairingData: pairingData, client: client)
                reply(nil)
            } catch {
                reply(error.localizedDescription)
            }
        }
    }

    private static func enableJIT(for pid: Int32, pairingData: Data, client: WindowsiOSJITClient) throws {
        try WindowsiOSJITRunner.enableJIT(
            for: pid, pairingData: pairingData,
            status: { client.updateJITStatus($0) },
            attached: { client.debuggerDidAttach() }
        )
    }
}
