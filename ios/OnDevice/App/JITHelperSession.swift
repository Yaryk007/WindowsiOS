// SPDX-License-Identifier: GPL-2.0-or-later
import Darwin
import ExtensionFoundation
import Foundation

extension AppExtensionPoint {
    @Definition
    static var windowsiOSJIT: AppExtensionPoint {
        Name("WindowsiOSJIT")
        UserInterface(false)
        Scope(restriction: .application)
    }
}

/// Runs the debugger that enables JIT in a separate process: a process cannot debug itself.
/// Developer-signed builds use the ExtensionKit helper in Extensions. Re-signed builds
/// (SideStore) use the classic helper in PlugIns, whose bundle identifier re-signers rewrite.
@MainActor
final class JITHelperSession {
    enum Result {
        case finished
        case failed(String)
    }

    private(set) var attached = false
    private(set) var result: Result?
    private var closeHelper: () -> Void = {}
    private var helperFinished = false

    private static let extensionKitHelperID = Bundle(
        url: Bundle.main.bundleURL.appendingPathComponent("Extensions/WindowsiOSJITHelper.appex")
    )?.bundleIdentifier

    private static let plugInHelperID = Bundle.main.builtInPlugInsURL.flatMap {
        Bundle(url: $0.appendingPathComponent("WindowsiOSJITProcess.appex"))?.bundleIdentifier
    }

    static var isAvailable: Bool { extensionKitHelperID != nil || plugInHelperID != nil }

    init(pairingData: Data, update: @escaping @MainActor (String) -> Void) async throws {
        if let helperID = Self.extensionKitHelperID {
            do {
                try await startExtensionKitHelper(helperID, pairingData: pairingData, update: update)
                return
            } catch {
                guard Self.plugInHelperID != nil else { throw error }
                update("Starting the JIT helper…")
            }
        }
        guard let helperID = Self.plugInHelperID else {
            throw SetupError.message("The JIT helper is missing. Enable JIT using StikDebug.")
        }
        try await startPlugInHelper(helperID, pairingData: pairingData, update: update)
    }

    func close() {
        closeHelper()
        closeHelper = {}
    }

    // MARK: ExtensionKit helper

    private func startExtensionKitHelper(
        _ helperID: String, pairingData: Data, update: @escaping @MainActor (String) -> Void
    ) async throws {
        let monitor = try await AppExtensionPoint.Monitor(appExtensionPoint: .windowsiOSJIT)
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(5)
        while !monitor.identities.contains(where: { $0.bundleIdentifier == helperID }), clock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        guard let helper = monitor.identities.first(where: { $0.bundleIdentifier == helperID }) else {
            throw SetupError.message("iOS could not find the JIT helper. Install the app and extensions with their original bundle identifiers.")
        }
        let process = try await AppExtensionProcess(configuration: .init(appExtensionIdentity: helper))
        let connection: NSXPCConnection
        do {
            connection = try process.makeXPCConnection()
        } catch {
            process.invalidate()
            throw error
        }
        closeHelper = {
            connection.invalidate()
            process.invalidate()
        }

        connection.exportedInterface = NSXPCInterface(with: WindowsiOSJITClient.self)
        connection.exportedObject = Callbacks(
            update: update,
            attached: { [weak self] in self?.attached = true }
        )
        connection.remoteObjectInterface = NSXPCInterface(with: WindowsiOSJITService.self)
        connection.invalidationHandler = { [weak self] in
            Task { @MainActor in
                guard let self, self.result == nil else { return }
                self.result = .failed("The JIT helper disconnected. Try again.")
            }
        }
        connection.activate()

        guard let proxy = connection.remoteObjectProxyWithErrorHandler({ [weak self] error in
            Task { @MainActor in self?.result = .failed(error.localizedDescription) }
        }) as? WindowsiOSJITService else {
            close()
            throw SetupError.message("The JIT helper is unavailable. Try again.")
        }
        proxy.enableJIT(pairingData: pairingData) { [weak self] error in
            Task { @MainActor in
                self?.result = error.map(Result.failed) ?? .finished
            }
        }
    }

    private final class Callbacks: NSObject, WindowsiOSJITClient {
        private let update: @MainActor (String) -> Void
        private let attached: @MainActor () -> Void

        init(update: @escaping @MainActor (String) -> Void, attached: @escaping @MainActor () -> Void) {
            self.update = update
            self.attached = attached
        }

        func updateJITStatus(_ status: String) {
            Task { @MainActor in update(status) }
        }

        func debuggerDidAttach() {
            Task { @MainActor in attached() }
        }
    }

    // MARK: PlugIns helper

    private func startPlugInHelper(
        _ helperID: String, pairingData: Data, update: @escaping @MainActor (String) -> Void
    ) async throws {
        let listener = try StatusListener()
        let plugIn: WinIOSJITPlugIn
        do {
            plugIn = try WinIOSJITPlugIn(bundleIdentifier: helperID)
        } catch {
            listener.close()
            throw SetupError.message("iOS could not open the JIT helper. Reinstall Windows iOS. (\(error.localizedDescription))")
        }
        closeHelper = { [weak self] in
            listener.close()
            if self?.helperFinished != true { plugIn.kill() }
        }

        listener.run { [weak self] tag, text in
            Task { @MainActor in
                guard let self else { return }
                switch tag {
                case "S": update(text)
                case "A": self.attached = true
                case "F":
                    self.helperFinished = true
                    if self.result == nil { self.result = .finished }
                case "E":
                    self.helperFinished = true
                    if self.result == nil { self.result = .failed(text) }
                default: break
                }
            }
        }

        let started: Int32 = await withCheckedContinuation { continuation in
            plugIn.start(
                userInfo: ["pid": NSNumber(value: getpid()), "port": NSNumber(value: listener.port), "pairing": pairingData],
                started: { continuation.resume(returning: $0) },
                ended: { [weak self] message in
                    guard let self, self.result == nil else { return }
                    self.result = .failed(message ?? "The JIT helper stopped. Try again.")
                }
            )
        }
        guard started > 0 else {
            close()
            throw SetupError.message("The JIT helper did not start. Reinstall Windows iOS and try again.")
        }
    }
}

/// Accepts one loopback connection from the PlugIns helper and reads "<tag> <text>" lines.
private final class StatusListener: @unchecked Sendable {
    let port: UInt16
    private let socket: Int32
    private let lock = NSLock()
    private var closed = false

    init() throws {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, length) == 0 && Darwin.listen(fd, 1) == 0 && Darwin.getsockname(fd, $0, &length) == 0
            }
        }
        guard ok else {
            let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            Darwin.close(fd)
            throw error
        }
        socket = fd
        port = UInt16(bigEndian: address.sin_port)
    }

    func run(_ handle: @escaping @Sendable (String, String) -> Void) {
        Thread.detachNewThread { [self] in
            var descriptor = pollfd(fd: socket, events: Int16(POLLIN), revents: 0)
            var peer: Int32 = -1
            while peer < 0 {
                if lock.withLock({ closed }) { return }
                let ready = Darwin.poll(&descriptor, 1, 250)
                if ready < 0 && errno != EINTR { return }
                if ready > 0 { peer = Darwin.accept(socket, nil, nil) }
            }
            defer { Darwin.close(peer) }
            var pending = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            var reader = pollfd(fd: peer, events: Int16(POLLIN), revents: 0)
            while !lock.withLock({ closed }) {
                let ready = Darwin.poll(&reader, 1, 250)
                if ready < 0 && errno != EINTR { return }
                if ready <= 0 { continue }
                let count = Darwin.read(peer, &buffer, buffer.count)
                if count <= 0 { return }
                pending.append(contentsOf: buffer[0..<count])
                while let newline = pending.firstIndex(of: 0x0A) {
                    let line = String(decoding: pending[pending.startIndex..<newline], as: UTF8.self)
                    pending.removeSubrange(pending.startIndex...newline)
                    let tag = String(line.prefix(1))
                    let text = line.count > 2 ? String(line.dropFirst(2)) : ""
                    handle(tag, text)
                }
            }
        }
    }

    func close() {
        lock.withLock {
            guard !closed else { return }
            closed = true
            Darwin.close(socket)
        }
    }
}

enum SetupError: LocalizedError {
    case message(String)

    var errorDescription: String? {
        switch self {
        case .message(let description): return description
        }
    }
}
