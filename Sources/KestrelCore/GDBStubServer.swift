import Darwin
import Foundation
import os

public final class GDBStubServer: @unchecked Sendable {
    public let boundPort: UInt16
    private let listener: Listener
    private let thread: Thread

    public init(port: UInt16, cpuCount: Int, controller: DebugController) throws {
        let listener = try Listener(port: port, cpuCount: cpuCount, controller: controller)
        self.listener = listener
        boundPort = listener.boundPort
        thread = Thread { listener.run() }
        thread.name = "Kestrel GDB stub"
        thread.start()
    }

    deinit { stop() }

    public func stop() {
        listener.stop()
        while !thread.isFinished { Thread.sleep(forTimeInterval: 0.001) }
    }
}

private final class Listener: @unchecked Sendable {
    let boundPort: UInt16
    private let cpuCount: Int
    private let controller: DebugController
    private let lock = OSAllocatedUnfairLock()
    private var socket: Int32
    private var activeSession: GDBSession?
    private var stopping = false

    init(port: UInt16, cpuCount: Int, controller: DebugController) throws {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw socketError() }
        do {
            var enabled: Int32 = 1
            guard setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
                throw socketError()
            }

            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = port.bigEndian
            address.sin_addr.s_addr = in_addr_t(INADDR_LOOPBACK).bigEndian
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            // SAFETY: sockaddr_in is a sockaddr of family AF_INET and length describes its full storage.
            try withUnsafeMutablePointer(to: &address) { pointer in
                try pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    guard bind(fd, $0, length) == 0, listen(fd, 1) == 0,
                          getsockname(fd, $0, &length) == 0 else { throw socketError() }
                }
            }
            boundPort = UInt16(bigEndian: address.sin_port)
        } catch {
            Darwin.close(fd)
            throw error
        }
        socket = fd
        self.cpuCount = cpuCount
        self.controller = controller
    }

    func run() {
        let fd = lock.withLock { socket }
        defer {
            lock.withLock {
                Darwin.close(fd)
                socket = -1
            }
        }
        while !lock.withLock({ stopping }) {
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&descriptor, 1, 100)
            if ready == 0 || (ready < 0 && errno == EINTR) { continue }
            guard ready > 0, descriptor.revents & Int16(POLLIN) != 0 else { return }
            let connection = accept(fd, nil, nil)
            if connection < 0 && (errno == EINTR || errno == ECONNABORTED) { continue }
            guard connection >= 0 else { return }
            let session = GDBSession(socket: connection, cpuCount: cpuCount, controller: controller)
            let accepted = lock.withLockUnchecked {
                guard !stopping else { return false }
                activeSession = session
                return true
            }
            if accepted {
                session.run()
                controller.detachAndResume()
            }
            lock.withLock {
                Darwin.close(connection)
                activeSession = nil
            }
        }
    }

    func stop() {
        let targetExited: Bool
        if case .exited = controller.stopReason {
            targetExited = true
        } else {
            targetExited = false
        }
        lock.withLock {
            stopping = true
            if socket >= 0 { shutdown(socket, SHUT_RDWR) }
            activeSession?.stop(targetExited: targetExited)
        }
        controller.detachAndResume()
    }
}

private func socketError() -> POSIXError {
    POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
}
