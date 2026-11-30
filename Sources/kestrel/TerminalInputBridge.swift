import Darwin
import Foundation
import KestrelCore

final class TerminalInputBridge {
    private let thread: Thread
    private let lock = NSLock()
    private var savedTermios: termios?

    init(
        uart: PL011UART, onEscapeExit: @escaping @Sendable () -> Void,
        onPowerButton: (@Sendable () -> Void)? = nil
    ) throws {
        let interactive = isatty(STDIN_FILENO) != 0
        if interactive {
            var saved = termios()
            guard tcgetattr(STDIN_FILENO, &saved) == 0 else { throw Self.terminalError() }
            var raw = saved
            cfmakeraw(&raw)
            raw.c_oflag = saved.c_oflag
            guard Self.applyAttributes(&raw) else { throw Self.terminalError() }
            savedTermios = saved
        }

        thread = Thread {
            Self.forwardInput(
                uart: uart, interactive: interactive, onEscapeExit: onEscapeExit, onPowerButton: onPowerButton
            )
        }
        thread.name = "Kestrel serial input"
        thread.start()
    }

    deinit {
        stop()
    }

    func stop() {
        thread.cancel()
        if Thread.current !== thread {
            while !thread.isFinished { Thread.sleep(forTimeInterval: 0.001) }
        }
        lock.withLock {
            if var saved = savedTermios, Self.applyAttributes(&saved) {
                savedTermios = nil
            }
        }
    }

    private static func applyAttributes(_ attributes: inout termios) -> Bool {
        while tcsetattr(STDIN_FILENO, TCSANOW, &attributes) == -1 {
            if errno != EINTR { return false }
        }
        return true
    }

    private static func terminalError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    private static func forwardInput(
        uart: PL011UART, interactive: Bool, onEscapeExit: @Sendable () -> Void,
        onPowerButton: (@Sendable () -> Void)?
    ) {
        var descriptor = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
        var buffer = [UInt8](repeating: 0, count: 1024)
        var escaped = false
        while !Thread.current.isCancelled {
            let ready = Darwin.poll(&descriptor, 1, 25)
            if ready == 0 || (ready < 0 && errno == EINTR) { continue }
            guard ready > 0, descriptor.revents & Int16(POLLIN) != 0, !Thread.current.isCancelled else { return }

            let count = buffer.withUnsafeMutableBytes { bytes in
                // SAFETY: buffer provides bytes.count writable bytes for the duration of read.
                Darwin.read(STDIN_FILENO, bytes.baseAddress, bytes.count)
            }
            if count < 0 && (errno == EINTR || errno == EAGAIN) { continue }
            guard count > 0 else { return }

            let input = buffer.prefix(count)
            if !interactive {
                uart.pushRXBytes(Array(input))
                continue
            }
            var output: [UInt8] = []
            for byte in input {
                if escaped {
                    escaped = false
                    if byte == 0x78 || byte == 0x58 {
                        uart.pushRXBytes(output)
                        onEscapeExit()
                        return
                    }
                    if byte == 0x70 || byte == 0x50 {
                        uart.pushRXBytes(output)
                        output.removeAll(keepingCapacity: true)
                        onPowerButton?()
                        continue
                    }
                    output.append(0x01)
                    if byte != 0x01 { output.append(byte) }
                } else if byte == 0x01 {
                    escaped = true
                } else {
                    output.append(byte)
                }
            }
            uart.pushRXBytes(output)
        }
    }
}
