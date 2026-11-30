import Hypervisor

public enum KestrelVersion: Sendable {
    public static let current = "0.12.0"

    public static func isEL2Supported() -> Bool {
        var supported = false
        let status = hv_vm_config_get_el2_supported(&supported)
        return status == HV_SUCCESS && supported
    }
}
