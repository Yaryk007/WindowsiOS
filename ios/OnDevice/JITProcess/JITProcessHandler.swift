// SPDX-License-Identifier: GPL-2.0-or-later
// A classic app extension in PlugIns. Unlike the ExtensionKit helper, SideStore
// and other re-signers rewrite its bundle identifier, so this build can enable
// JIT on the device without StikDebug. Windows iOS starts it with the private
// NSExtension request API and receives progress on a loopback socket.
import Darwin
import Foundation

@objc(WindowsiOSJITProcessHandler)
final class WindowsiOSJITProcessHandler: NSObject, NSExtensionRequestHandling {
    private static let queue = DispatchQueue(label: "WindowsiOS.JITProcess")

    func beginRequest(with context: NSExtensionContext) {
        let info = (context.inputItems.first as? NSExtensionItem)?.userInfo ?? [:]
        guard let pid = (info["pid"] as? NSNumber)?.int32Value, pid > 0,
              let port = (info["port"] as? NSNumber)?.uint16Value, port > 0,
              let pairing = info["pairing"] as? Data else {
            context.cancelRequest(withError: NSError(domain: "WindowsiOSJITProcess", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "The JIT helper received an incomplete request."
            ]))
            return
        }

        Self.queue.async {
            let channel = StatusChannel(port: port)
            do {
                try WindowsiOSJITRunner.enableJIT(
                    for: pid, pairingData: pairing,
                    status: { channel.send("S", $0) },
                    attached: { channel.send("A", "") }
                )
                channel.send("F", "")
            } catch {
                channel.send("E", error.localizedDescription)
            }
            channel.close()
            context.completeRequest(returningItems: nil)
        }
    }
}

/// Line protocol to the host: "<tag> <text>\n". S status, A attached, F finished, E error.
private final class StatusChannel: @unchecked Sendable {
    private let lock = NSLock()
    private var fd: Int32

    init(port: UInt16) {
        fd = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { return }
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if connected != 0 {
            Darwin.close(fd)
            fd = -1
        }
    }

    func send(_ tag: String, _ text: String) {
        let line = tag + " " + text.replacingOccurrences(of: "\n", with: " ") + "\n"
        lock.withLock {
            guard fd >= 0 else { return }
            var bytes = Array(line.utf8)[...]
            while !bytes.isEmpty {
                let written = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
                if written < 0 && errno == EINTR { continue }
                if written <= 0 { return }
                bytes = bytes.dropFirst(written)
            }
        }
    }

    func close() {
        lock.withLock {
            if fd >= 0 { Darwin.close(fd) }
            fd = -1
        }
    }
}
