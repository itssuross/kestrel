import Darwin
import Foundation
import os
import Hypervisor
import vmnet

public struct MACAddress: Equatable, CustomStringConvertible, Sendable {
    public let bytes: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8)
    public var array: [UInt8] { [bytes.0, bytes.1, bytes.2, bytes.3, bytes.4, bytes.5] }
    public var description: String { array.map { String(format: "%02X", $0) }.joined(separator: ":") }

    public static let defaultGuest = MACAddress(bytes: (0x52, 0x54, 0x00, 0x4B, 0x53, 0x01))

    public init(bytes: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8)) {
        self.bytes = bytes
    }

    public init?(parsing string: String) {
        let octets = string.split(separator: ":", omittingEmptySubsequences: false)
        guard octets.count == 6 else { return nil }
        var values: [UInt8] = []
        for octet in octets {
            guard octet.utf8.count == 2, octet.allSatisfy(\.isHexDigit),
                  let value = UInt8(octet, radix: 16) else { return nil }
            values.append(value)
        }
        self.init(bytes: (values[0], values[1], values[2], values[3], values[4], values[5]))
    }

    public static func == (lhs: MACAddress, rhs: MACAddress) -> Bool {
        lhs.bytes == rhs.bytes
    }
}

public protocol NetworkBackend: AnyObject, Sendable {
    var macAddress: MACAddress { get }
    func start(onFrameReceived: @escaping @Sendable ([UInt8]) -> Void) throws
    func sendFrame(_ frame: [UInt8]) throws
    func stop()
}

public final class LoopbackNetworkBackend: NetworkBackend, @unchecked Sendable {
    public let macAddress: MACAddress
    public let maxCapturedFrames: Int
    private let lock = OSAllocatedUnfairLock()
    private var frames: [[UInt8]] = []
    private var receiver: (@Sendable ([UInt8]) -> Void)?
    private var responder: (@Sendable ([UInt8]) -> [UInt8]?)?

    public init(macAddress: MACAddress = .defaultGuest, maxCapturedFrames: Int = 256) {
        self.maxCapturedFrames = max(0, maxCapturedFrames)
        self.macAddress = macAddress
    }

    public var transmittedFrames: [[UInt8]] { lock.withLock { frames } }

    public var onFrameTransmitted: (@Sendable ([UInt8]) -> [UInt8]?)? {
        get { lock.withLock { responder } }
        set { lock.withLock { responder = newValue } }
    }

    public func start(onFrameReceived: @escaping @Sendable ([UInt8]) -> Void) {
        lock.withLock { receiver = onFrameReceived }
    }

    public func sendFrame(_ frame: [UInt8]) {
        let callback = lock.withLock {
            if maxCapturedFrames > 0 {
                if frames.count == maxCapturedFrames { frames.removeFirst() }
                frames.append(frame)
            }
            return responder
        }
        let reply = if let callback { callback(frame) } else { Optional(frame) }
        if let reply { injectIncomingFrame(reply) }
    }

    public func injectIncomingFrame(_ frame: [UInt8]) {
        let callback = lock.withLock { receiver }
        callback?(frame)
    }

    public func stop() {
        lock.withLock {
            receiver = nil
            frames.removeAll()
        }
    }
}

public final class VMNetNetworkBackend: NetworkBackend, @unchecked Sendable {
    public let macAddress: MACAddress
    private let queue = DispatchQueue(label: "kestrel.vmnet")
    private let completionQueue = DispatchQueue(label: "kestrel.vmnet.completion")
    private let queueKey = DispatchSpecificKey<Bool>()
    private var interface: interface_ref?
    private var maxPacketSize = 0

    public init(macAddress: MACAddress = .defaultGuest) {
        self.macAddress = macAddress
        queue.setSpecific(key: queueKey, value: true)
    }

    deinit { stop() }

    public func start(onFrameReceived: @escaping @Sendable ([UInt8]) -> Void) throws {
        try onQueue {
            guard interface == nil else {
                throw HypervisorError.framework(code: hv_return_t(HV_BUSY), context: "vmnet_start_interface")
            }
            let descriptor = xpc_dictionary_create_empty()
            xpc_dictionary_set_value(
                descriptor, vmnet_operation_mode_key,
                xpc_uint64_create(UInt64(operating_modes_t.VMNET_SHARED_MODE.rawValue))
            )
            xpc_dictionary_set_bool(descriptor, vmnet_allocate_mac_address_key, false)

            let completed = DispatchSemaphore(value: 0)
            var status = vmnet_return_t.VMNET_FAILURE
            var packetSize: UInt64 = 0
            let handle = vmnet_start_interface(descriptor, completionQueue) { result, parameters in
                status = result
                if let parameters {
                    packetSize = xpc_dictionary_get_uint64(parameters, vmnet_max_packet_size_key)
                }
                completed.signal()
            }
            guard let handle else {
                throw HypervisorError.framework(
                    code: hv_return_t(HV_ERROR),
                    context: "vmnet_start_interface (shared mode requires host vmnet permission)"
                )
            }
            completed.wait()
            guard status == .VMNET_SUCCESS else {
                let code: Int = switch status {
                case .VMNET_INVALID_ACCESS, .VMNET_NOT_AUTHORIZED: HV_DENIED
                case .VMNET_SHARING_SERVICE_BUSY: HV_BUSY
                default: HV_ERROR
                }
                throw HypervisorError.framework(
                    code: hv_return_t(code),
                    context: "vmnet_start_interface (shared mode requires host vmnet permission)"
                )
            }

            interface = handle
            guard let size = Int(exactly: packetSize), size > 0 else {
                stop()
                throw HypervisorError.framework(code: hv_return_t(HV_ERROR), context: "vmnet maximum packet size")
            }
            maxPacketSize = size

            let events = vmnet_interface_set_event_callback(handle, .VMNET_INTERFACE_PACKETS_AVAILABLE, queue) {
                [weak self] event, _ in
                if event.contains(.VMNET_INTERFACE_PACKETS_AVAILABLE) {
                    self?.receiveFrames(onFrameReceived)
                }
            }
            guard events == .VMNET_SUCCESS else {
                stop()
                throw HypervisorError.framework(
                    code: hv_return_t(HV_ERROR), context: "vmnet_interface_set_event_callback"
                )
            }
        }
    }

    public func sendFrame(_ frame: [UInt8]) throws {
        try onQueue {
            guard let interface else {
                throw HypervisorError.framework(code: hv_return_t(HV_NO_DEVICE), context: "vmnet_write")
            }
            guard !frame.isEmpty, frame.count <= maxPacketSize else { throw POSIXError(.EMSGSIZE) }
            var packetCount: Int32 = 1
            let status = frame.withUnsafeBytes { bytes in
                // SAFETY: vmnet_write reads the frame and iovec synchronously.
                var vector = iovec(iov_base: UnsafeMutableRawPointer(mutating: bytes.baseAddress), iov_len: bytes.count)
                return withUnsafeMutablePointer(to: &vector) { pointer in
                    var packet = vmpktdesc(vm_pkt_size: bytes.count, vm_pkt_iov: pointer, vm_pkt_iovcnt: 1, vm_flags: 0)
                    return vmnet_write(interface, &packet, &packetCount)
                }
            }
            guard status == .VMNET_SUCCESS, packetCount == 1 else {
                throw HypervisorError.framework(code: hv_return_t(HV_ERROR), context: "vmnet_write")
            }
        }
    }

    public func stop() {
        onQueue {
            guard let interface else { return }
            self.interface = nil
            _ = vmnet_interface_set_event_callback(interface, .VMNET_INTERFACE_PACKETS_AVAILABLE, nil, nil)
            let completed = DispatchSemaphore(value: 0)
            let status = vmnet_stop_interface(interface, completionQueue) { _ in completed.signal() }
            if status == .VMNET_SUCCESS { completed.wait() }
        }
    }

    private func receiveFrames(_ onFrameReceived: @Sendable ([UInt8]) -> Void) {
        guard let interface else { return }
        var buffer = [UInt8](repeating: 0, count: maxPacketSize)
        while self.interface == interface {
            let length = buffer.withUnsafeMutableBytes { bytes in
                // SAFETY: vmnet_read writes within the iovec while both pointers are valid.
                var vector = iovec(iov_base: bytes.baseAddress, iov_len: bytes.count)
                return withUnsafeMutablePointer(to: &vector) { pointer in
                    var packet = vmpktdesc(vm_pkt_size: bytes.count, vm_pkt_iov: pointer, vm_pkt_iovcnt: 1, vm_flags: 0)
                    var packetCount: Int32 = 1
                    let status = vmnet_read(interface, &packet, &packetCount)
                    return status == .VMNET_SUCCESS && packetCount == 1 ? packet.vm_pkt_size : 0
                }
            }
            guard (1...buffer.count).contains(length) else { return }
            onFrameReceived(Array(buffer.prefix(length)))
        }
    }

    private func onQueue<T>(_ work: () throws -> T) rethrows -> T {
        if DispatchQueue.getSpecific(key: queueKey) != nil { return try work() }
        return try queue.sync(execute: work)
    }
}
