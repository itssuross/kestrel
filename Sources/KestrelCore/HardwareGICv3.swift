import Hypervisor

public struct HardwareGICv3: Sendable {
    public static let distributorBaseAddress: UInt64 = 0x0800_0000
    public static let redistributorBaseAddress: UInt64 = 0x080A_0000

    public let distributorSize: Int
    public let redistributorRegionSize: Int

    public init() throws(HypervisorError) {
        var distSize = 0
        var redistRegionSize = 0
        try hvCheck(hv_gic_get_distributor_size(&distSize), context: "hv_gic_get_distributor_size")
        try hvCheck(hv_gic_get_redistributor_region_size(&redistRegionSize), context: "hv_gic_get_redistributor_region_size")
        distributorSize = distSize
        redistributorRegionSize = redistRegionSize

        let config = hv_gic_config_create()
        try hvCheck(hv_gic_config_set_distributor_base(config, Self.distributorBaseAddress),
                    context: "hv_gic_config_set_distributor_base")
        try hvCheck(hv_gic_config_set_redistributor_base(config, Self.redistributorBaseAddress),
                    context: "hv_gic_config_set_redistributor_base")
        try hvCheck(hv_gic_create(config), context: "hv_gic_create")
    }

    public func pulseSPI(intID: UInt32) {
        _ = hv_gic_set_spi(intID, false)
        _ = hv_gic_set_spi(intID, true)
    }

    public func reset() throws(HypervisorError) {
        try hvCheck(hv_gic_reset(), context: "hv_gic_reset")
    }
}
