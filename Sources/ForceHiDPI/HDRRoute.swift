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

/// Wait for two consistent samples and avoid repeating rejected mode changes.
struct HDRFollower {
    private var pending: VirtualOutput?
    private var attempted: VirtualOutput?

    private var retryAt: ContinuousClock.Instant?
    private var retried = false

    mutating func failed(at now: ContinuousClock.Instant = .now) {
        if !retried { retryAt = now.advanced(by: .seconds(10)) }
    }

    mutating func next(panelHDR: Bool?, sourceHDR: Bool?, current: VirtualOutput,
                       compositeSDR: Bool, now: ContinuousClock.Instant = .now) -> VirtualOutput? {
        guard let panelHDR, sourceHDR != nil else {
            pending = nil
            return nil
        }
        let desired = VirtualOutput(panelHDR: panelHDR, compositeSDR: compositeSDR)
        guard desired != current || !desired.accepts(sourceHDR: sourceHDR) else {
            self = HDRFollower()
            return nil
        }
        if let attempted, attempted != desired { self = HDRFollower() }
        if let retryAt, now >= retryAt, pending == desired {
            self.retryAt = nil
            retried = true
            attempted = nil
        }
        defer { pending = desired }
        guard pending == desired, attempted == nil else { return nil }
        attempted = desired
        return desired
    }
}
