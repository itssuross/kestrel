import Darwin
import Foundation
import KestrelCore

@main
struct KestrelCLI {
    private static let bytesPerMiB = 1024 * 1024
    private static let usage = "Usage: kestrel [--kernel <path>] [--bios <path> [--nvram <path>]] [--initrd <path>] [--append <cmdline>] [--ram-mb <mb>] [--cpus <count>] [--gic <2|3>] [--el2] [--drive <path[:ro|:rw]>]... [--drive-readonly] [--net <none|user|loopback>] [--mac <xx:xx:xx:xx:xx:xx>] [--gdb <port> [--freeze]] [--no-stdin] [--verbose]\n"
        + "       kestrel --version | -V\n"
        + "Specify at least one of --kernel or --bios.\n"
        + "  --kernel <path> Load an ELF64, Linux Image, or raw ARM64 kernel\n"
        + "  --bios <path>  Boot an ARM64 firmware image from flash bank 0\n"
        + "  --nvram <path> Persist flash bank 1 in a 64 MiB file (requires --bios)\n"
        + "  --initrd <path> Load an initial ramdisk into guest RAM\n"
        + "  --append <cmdline> Pass a command line to the kernel (quote it as one argument)\n"
        + "  --ram-mb <mb>  Guest RAM in MiB (default 64)\n"
        + "  --cpus <count> Number of vCPUs, 1 through 8 (default 1)\n"
        + "  --gic <2|3>    Select emulated GICv2 (default) or native GICv3\n"
        + "  --el2          Start the guest at EL2 on supported hardware\n"
        + "  --version, -V  Print the Kestrel version and exit\n"
        + "  --drive <path[:ro|:rw]> Attach a raw VirtIO disk image (repeat up to 8 times)\n"
        + "  --drive-readonly  Default unsuffixed drives to read-only (otherwise read/write)\n"
        + "  --net <mode>   Network backend (none, user for vmnet shared NAT, or loopback, default none)\n"
        + "  --mac <xx:xx:xx:xx:xx:xx>  Guest Ethernet MAC address (default 52:54:00:4B:53:01)\n"
        + "  --gdb <port>   Listen for GDB or LLDB on 127.0.0.1 (ports 1 through 65535)\n"
        + "  --freeze       Pause at guest entry until the debugger resumes (requires --gdb)\n"
        + "  --no-stdin     Disable serial input forwarding\n"
        + "  --verbose      Show image format, entry point, DTB IPA, vCPUs, GIC, EL2, firmware, NVRAM, drives, networking, initrd, and bootargs\n"
        + "  --help         Show this help\n"
        + "When stdin is a terminal, press Ctrl-A then p to signal the guest power button, or Ctrl-A then x to exit."

    static func main() {
        do {
            var arguments = CommandLine.arguments.dropFirst()
            var kernelPath: String?
            var biosPath: String?
            var nvramPath: String?
            var initrdPath: String?
            var appendArgs: String?
            var ramSize = 64 * bytesPerMiB
            var cpuCount = 1
            var gicVersion = 2
            var el2Enabled = false
            var driveArguments: [String] = []
            var driveReadOnly = false
            var networkMode = NetworkMode.none
            var mac = MACAddress.defaultGuest
            var gdbPort: UInt16?
            var freeze = false
            var noStdin = false
            var verbose = false
            while let flag = arguments.popFirst() {
                switch flag {
                case "--version", "-V":
                    print("kestrel \(KestrelVersion.current)")
                    return
                case "--help":
                    print(usage)
                    return
                case "--kernel":
                    kernelPath = try takeValue(for: flag, from: &arguments)
                case "--bios":
                    biosPath = try takeValue(for: flag, from: &arguments)
                case "--nvram":
                    nvramPath = try takeValue(for: flag, from: &arguments)
                case "--initrd":
                    initrdPath = try takeValue(for: flag, from: &arguments)
                case "--append":
                    appendArgs = try takeValue(for: flag, from: &arguments)
                case "--ram-mb":
                    let value = try takeValue(for: flag, from: &arguments)
                    guard let mebibytes = Int(value), (1...Int.max / bytesPerMiB).contains(mebibytes) else {
                        throw CLIError.invalidRAM(value)
                    }
                    ramSize = mebibytes * bytesPerMiB
                case "--cpus":
                    let value = try takeValue(for: flag, from: &arguments)
                    guard let count = Int(value), (1...8).contains(count) else {
                        throw CLIError.invalidCPUCount(value)
                    }
                    cpuCount = count
                case "--gic":
                    let value = try takeValue(for: flag, from: &arguments)
                    guard let version = Int(value), version == 2 || version == 3 else {
                        throw CLIError.invalidGICVersion(value)
                    }
                    gicVersion = version
                case "--el2":
                    el2Enabled = true
                case "--drive":
                    guard driveArguments.count < VirtualMachine.maxBlockDevices else { throw CLIError.tooManyDrives }
                    driveArguments.append(try takeValue(for: flag, from: &arguments))
                case "--drive-readonly":
                    driveReadOnly = true
                case "--net":
                    let value = try takeValue(for: flag, from: &arguments)
                    guard let mode = NetworkMode(rawValue: value) else { throw CLIError.invalidNetworkMode(value) }
                    networkMode = mode
                case "--mac":
                    let value = try takeValue(for: flag, from: &arguments)
                    guard let address = MACAddress(parsing: value) else { throw CLIError.invalidMAC(value) }
                    mac = address
                case "--gdb":
                    let value = try takeValue(for: flag, from: &arguments)
                    guard let port = UInt16(value), port > 0 else { throw CLIError.invalidGDBPort(value) }
                    gdbPort = port
                case "--freeze":
                    freeze = true
                case "--no-stdin":
                    noStdin = true
                case "--verbose":
                    verbose = true
                default:
                    throw CLIError.unknownArgument(flag)
                }
            }
            guard kernelPath != nil || biosPath != nil else { throw CLIError.missingBootImage }
            guard biosPath != nil || nvramPath == nil else { throw CLIError.missingBIOS }
            let biosURL = biosPath.map { URL(fileURLWithPath: $0) }
            if let biosURL, let nvramPath {
                let nvramURL = URL(fileURLWithPath: nvramPath)
                guard biosURL.standardizedFileURL.resolvingSymlinksInPath() !=
                    nvramURL.standardizedFileURL.resolvingSymlinksInPath() else {
                    throw CLIError.sharedFlashPath
                }
            }

            guard !driveArguments.isEmpty || !driveReadOnly else { throw CLIError.missingDrive }
            guard gdbPort != nil || !freeze else { throw CLIError.missingGDBPort }
            let drives = try driveArguments.map { try parseDrive($0, defaultReadOnly: driveReadOnly) }
            let storages = try drives.map { try FileBlockStorage(path: $0.path, readOnly: $0.readOnly) }
            let image = try kernelPath.map { try Data(contentsOf: URL(fileURLWithPath: $0)) }
            let biosData = try biosURL.map { try Data(contentsOf: $0) }
            let networkBackend: (any NetworkBackend)? = switch networkMode {
            case .none: nil
            case .user: VMNetNetworkBackend(macAddress: mac)
            case .loopback: LoopbackNetworkBackend(macAddress: mac)
            }
            let vm = try VirtualMachine(
                ramSizeBytes: ramSize, cpuCount: cpuCount, gicVersion: gicVersion, el2Enabled: el2Enabled,
                blockStorages: storages, networkBackend: networkBackend
            )
            if let biosData {
                try vm.loadFirmware(biosData, nvramPath: nvramPath)
            }
            let loaded = try image.map { try vm.loadKernel($0) }
            if let initrdPath {
                let initrdData = try Data(contentsOf: URL(fileURLWithPath: initrdPath))
                _ = try vm.loadInitrd(initrdData)
            }
            vm.bootargs = appendArgs
            if verbose {
                let format = loaded?.format.rawValue ?? "firmware"
                let kernelEntry = biosURL == nil ? loaded?.entryPoint : nil
                let entry = kernelEntry ?? PFlashDevice.bank0BaseIPA
                let entryPoint = String(entry, radix: 16)
                let dtbIPA = String(vm.dtbIPA, radix: 16)
                let bios = biosPath.map { " bios=\($0)" } ?? ""
                let nvram = nvramPath.map { " nvram=\($0)" } ?? ""
                let driveDetails = drives.enumerated().map { index, drive in
                    " drive[\(index)]=\(drive.path) (\(drive.readOnly ? "ro" : "rw"))"
                }.joined()
                let initrd = vm.initrdRange.map {
                    " initrd=0x\(String($0.lowerBound, radix: 16))..<0x\(String($0.upperBound, radix: 16))"
                } ?? ""
                let bootargs = appendArgs.map { " bootargs=\($0.debugDescription)" } ?? ""
                let diagnostic = "kestrel: format=\(format) entry=0x\(entryPoint) dtb=0x\(dtbIPA) cpus=\(cpuCount) gic=v\(gicVersion) el2=\(el2Enabled) net=\(networkMode.rawValue) mac=\(mac)\(bios)\(nvram)\(driveDetails)\(initrd)\(bootargs)\n"
                try? FileHandle.standardError.write(contentsOf: Data(diagnostic.utf8))
            }
            if let gdbPort {
                let boundPort = try vm.enableGDBStub(port: gdbPort, freezeOnStart: freeze)
                let frozen = freeze ? " (frozen at entry)" : ""
                let message = "gdbstub: listening on 127.0.0.1:\(boundPort)\(frozen)\n"
                try? FileHandle.standardError.write(contentsOf: Data(message.utf8))
            }
            let status = try run(vm, forwardStdin: !noStdin)
            switch status {
            case .systemOff, .systemReset:
                return
            case .canceled:
                throw CLIError.canceled
            }
        } catch {
            try? FileHandle.standardError.write(contentsOf: Data("kestrel: \(error)\n".utf8))
            exit(EXIT_FAILURE)
        }
    }

    private static func run(_ vm: VirtualMachine, forwardStdin: Bool) throws -> VMExitStatus {
        let input = forwardStdin ? try TerminalInputBridge(
            uart: vm.uart, onEscapeExit: vm.requestShutdown, onPowerButton: vm.pressPowerButton
        ) : nil
        defer { input?.stop() }
        return try vm.run()
    }

    private static func parseDrive(
        _ argument: String, defaultReadOnly: Bool
    ) throws(CLIError) -> (path: String, readOnly: Bool) {
        let suffix = argument.suffix(3)
        guard suffix == ":ro" || suffix == ":rw" else { return (argument, defaultReadOnly) }
        let path = String(argument.dropLast(3))
        guard !path.isEmpty else { throw .missingValue("--drive") }
        return (path, suffix == ":ro")
    }

    private static func takeValue(
        for flag: String,
        from arguments: inout ArraySlice<String>
    ) throws(CLIError) -> String {
        guard let value = arguments.popFirst(), !value.isEmpty, !value.hasPrefix("--") else {
            throw .missingValue(flag)
        }
        return value
    }

    private enum NetworkMode: String {
        case none, user, loopback
    }

    private enum CLIError: Error, CustomStringConvertible {
        case missingBootImage
        case missingBIOS
        case sharedFlashPath
        case missingDrive
        case tooManyDrives
        case missingGDBPort
        case missingValue(String)
        case invalidCPUCount(String)
        case invalidGICVersion(String)
        case invalidRAM(String)
        case invalidGDBPort(String)
        case invalidNetworkMode(String)
        case invalidMAC(String)
        case unknownArgument(String)
        case canceled

        var description: String {
            switch self {
            case .missingDrive: "--drive-readonly requires --drive <path[:ro|:rw]>"
            case .tooManyDrives: "--drive supports at most \(VirtualMachine.maxBlockDevices) disks"
            case .missingGDBPort: "--freeze requires --gdb <port>"
            case .missingBootImage: "Pass at least one of --kernel <path> or --bios <path>"
            case .missingBIOS: "--nvram requires --bios <path>"
            case .sharedFlashPath: "--bios and --nvram require separate paths"
            case let .missingValue(flag): "\(flag) requires a value"
            case let .invalidCPUCount(value): "Invalid vCPU count \(value), expected 1 through 8"
            case let .invalidGICVersion(value): "Invalid --gic value \(value), expected 2 or 3"
            case let .invalidRAM(value): "Invalid guest RAM size \(value) MiB"
            case let .invalidGDBPort(value): "Invalid GDB port \(value), expected 1 through 65535"
            case let .invalidNetworkMode(value): "Invalid network mode \(value), expected none, user, or loopback"
            case let .invalidMAC(value): "Invalid MAC address \(value), expected xx:xx:xx:xx:xx:xx"
            case let .unknownArgument(flag): "Unknown argument \(flag)"
            case .canceled: "Guest execution was canceled"
            }
        }
    }
}
