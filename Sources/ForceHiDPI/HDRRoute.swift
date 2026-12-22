/// The physical panel's macOS setting determines the virtual source mode.
enum VirtualOutput: Equatable {
    case sdr, sdrWith16BitCompositing, nativeHDR

    init(panelHDR: Bool, compositeSDR: Bool) {
        self = panelHDR ? .nativeHDR : (compositeSDR ? .sdrWith16BitCompositing : .sdr)
    }

    func accepts(sourceHDR: Bool?) -> Bool {
        switch self {
        case .nativeHDR: return sourceHDR == true
        case .sdr: return sourceHDR != true
        // 16-bit SDR deliberately uses a PQ-capable source with gamma correction.
        case .sdrWith16BitCompositing: return true
        }
    }
}

/// One transaction, from before native routing through the final mirror commit.
/// A change during setup is distinct from a later edit in System Settings.
struct ActivationHDR {
    let enabled: Bool
    private(set) var resetDuringSetup = false

    init(enabled: Bool) { self.enabled = enabled }

    mutating func mirrored(panelHDR: Bool?) {
        resetDuringSetup = panelHDR == !enabled
    }

    mutating func takeRestore(panelHDR: Bool?, sourceHDR: Bool?, supported: Bool) -> Bool? {
        defer { resetDuringSetup = false }
        guard resetDuringSetup, supported, panelHDR == !enabled, let sourceHDR else { return nil }
        // Only restore physical HDR when the virtual source is ready for HDR.
        if enabled && !sourceHDR { return nil }
        return enabled
    }
}
