// BrightnessController.swift
//
// DDC/CI brightness control for the external display over I2C via
// IOAVService (the Apple-Silicon replacement for IOFramebufferService).
//
// The DDC packet format and the original IORegistry lookup were
// ported from MonitorControl's Arm64DDC.swift (© MonitorControl contributors
// @JoniVR, @theOneyouseek, @waydabber, and others; MIT licence — see
// https://github.com/MonitorControl/MonitorControl).
//
// Trimmed for a single target display: no polling, no read-back, no smoothing,
// just VCP 0x10 writes dispatched on a background queue.

import CoreGraphics
import Foundation
import IOKit
import CPrivateAPI

final class BrightnessController {
    // DDC/CI 7-bit addresses for DisplayPort/HDMI.
    private static let ddcAddress: UInt8 = 0x37
    private static let ddcDataAddress: UInt8 = 0x51
    // VCP opcode for luminance / backlight brightness.
    private static let vcpBrightness: UInt8 = 0x10
    private var service: IOAVService?
    private let writeQueue = DispatchQueue(label: "com.force-hidpi.brightness", qos: .userInitiated)
    private let stateLock = NSLock()
    private var pendingValue: (IOAVService, UInt16)?
    private var writerActive = false
    private var lastWrittenValue: UInt16?

    var isAvailable: Bool { service != nil }

    // MARK: - Public API

    // Quartz has no DDC service identifier. On Apple Silicon the physical
    // framebuffer and AV proxy share an endpoint name, not a registry parent.
    // Never guess from traversal order, EDID similarity or monitor name.
    static func serviceIndex(framebuffer: String, proxies: [String]) -> Int? {
        let components = framebuffer.split(separator: "/")
        guard let framebufferName = components.last,
              ["IOMobileFramebufferShim", "AppleCLCD2"].contains(framebufferName),
              let port = components.dropLast().last?.split(separator: "@").first,
              port.hasPrefix("dispext"), let number = UInt32(port.dropFirst(7)),
              port == "dispext\(number)" else { return nil }
        let matches = proxies.indices.filter { index in
            let path = proxies[index].split(separator: "/")
            return path.last == "DCPAVServiceProxy" &&
                path.dropLast().last?.hasPrefix("\(port):dcpav-service-epic:") == true
        }
        return matches.count == 1 ? matches.first : nil
    }

    private static func findService(_ id: CGDirectDisplayID) -> IOAVService? {
        guard let info = FHCreateDisplayInfo(id)?.takeRetainedValue() as NSDictionary?,
              let path = info[kIODisplayLocationKey] as? String else { return nil }
        let serial = CGDisplaySerialNumber(id)
        if serial != 0, let reported = info[kDisplaySerialNumber] as? UInt32, reported != serial { return nil }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("DCPAVServiceProxy"),
                                           &iterator) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }
        var candidates: [(service: io_service_t, path: String)] = []
        defer { for entry in candidates { IOObjectRelease(entry.service) } }
        while case let entry = IOIteratorNext(iterator), entry != 0 {
            var buffer = [CChar](repeating: 0, count: MemoryLayout<io_string_t>.size)
            guard IORegistryEntryGetPath(entry, kIOServicePlane, &buffer) == KERN_SUCCESS,
                  IORegistryEntryCreateCFProperty(entry, "Location" as CFString, kCFAllocatorDefault, 0)?
                    .takeRetainedValue() as? String == "External" else {
                IOObjectRelease(entry)
                continue
            }
            candidates.append((entry, String(cString: buffer)))
        }
        guard let index = serviceIndex(framebuffer: path, proxies: candidates.map(\.path)) else { return nil }
        return FHCreateAVService(candidates[index].service)?.takeRetainedValue()
    }

    private var generation = 0

    func resolveInBackground(displayID: CGDirectDisplayID, completion: @escaping (Bool) -> Void) {
        generation += 1
        let request = generation
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let found = Self.findService(displayID)
            DispatchQueue.main.async {
                guard let self, request == self.generation else { return }
                self.invalidate()
                self.stateLock.lock()
                self.service = found
                self.stateLock.unlock()
                completion(found != nil)
            }
        }
    }

    func invalidate() {
        generation += 1
        stateLock.lock()
        service = nil
        pendingValue = nil
        lastWrittenValue = nil
        stateLock.unlock()
    }

    /// Set brightness as a 0.0...1.0 float. Rapid calls (slider drags) coalesce
    /// to the most recent value: only one writer runs at a time, and when it
    /// finishes it picks up whatever the latest target is. UI thread never
    /// blocks on I2C latency.
    func setBrightness(_ value: Float) {
        guard let service else { return }
        let clamped = max(0, min(1, value))
        let raw = UInt16(Float(100) * clamped)

        stateLock.lock()
        pendingValue = (service, raw)
        let shouldStartWriter = !writerActive
        if shouldStartWriter { writerActive = true }
        stateLock.unlock()

        guard shouldStartWriter else { return }
        writeQueue.async { [weak self] in
            self?.drainWrites()
        }
    }

    private func drainWrites() {
        while true {
            stateLock.lock()
            guard let (service, target) = pendingValue else {
                writerActive = false
                stateLock.unlock()
                return
            }
            pendingValue = nil
            let last = lastWrittenValue
            stateLock.unlock()

            if target == last { continue }
            if writeVCP(service: service, code: Self.vcpBrightness, value: target) {
                stateLock.lock()
                if self.service === service { lastWrittenValue = target }
                stateLock.unlock()
            }
        }
    }

    // MARK: - DDC packet

    private func writeVCP(service: IOAVService, code: UInt8, value: UInt16) -> Bool {
        // Packet layout:  [sync, length, opcode, valueHi, valueLo, checksum]
        //   sync     = 0x80 | (data length + 1)   = 0x84 for a 3-byte payload
        //   length   = payload byte count         = 0x03
        //   opcode   = VCP code                    (0x10 for brightness)
        //   valueHi  = (value >> 8) & 0xFF
        //   valueLo  = value & 0xFF
        //   checksum = XOR of seed and all preceding packet bytes
        //
        // Seed depends on whether the payload is multi-byte (write) or single
        // (read). For writes: seed = (address << 1) XOR dataAddress.
        let ddcAddress = Self.ddcAddress
        let ddcDataAddress = Self.ddcDataAddress
        let payload: [UInt8] = [code, UInt8(value >> 8), UInt8(value & 0xFF)]
        var packet: [UInt8] = [UInt8(0x80 | (payload.count + 1)), UInt8(payload.count)]
        packet.append(contentsOf: payload)
        packet.append(0)

        var chk: UInt8 = (ddcAddress << 1) ^ ddcDataAddress
        for i in 0..<(packet.count - 1) { chk ^= packet[i] }
        packet[packet.count - 1] = chk

        // Retry loop mirrors MonitorControl's defaults for stubborn displays.
        // Write succeeds reliably on first attempt for most panels; the retries
        // are a safety net for HDMI TMDS glitches and USB-C dock pass-through.
        for _ in 0..<5 {
            for _ in 0..<2 {
                usleep(10_000)
                guard stateLock.withLock({ self.service === service }) else { return false }
                let rc = packet.withUnsafeMutableBufferPointer { buf -> IOReturn in
                    FHWriteI2C(service,
                                        UInt32(ddcAddress),
                                        UInt32(ddcDataAddress),
                                        buf.baseAddress,
                                        UInt32(buf.count))
                }
                if rc == 0 { return true }
            }
            usleep(20_000)
        }
        return false
    }
}
