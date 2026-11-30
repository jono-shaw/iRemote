import Foundation
import IOKit
import IOKit.hid

enum HIDManagerError: Error {
    case openFailed(IOReturn)
}

struct HIDEvent: CustomStringConvertible {
    enum Kind { case connected, disconnected, button, raw, axis }
    let kind: Kind
    let text: String
    let axisX: Int?
    let axisY: Int?
    /// For `.raw`: the input report exactly as IOKit delivered it
    /// (starting with the report ID byte when the interface uses IDs).
    let report: Data?
    let reportID: UInt32

    init(kind: Kind, text: String, axisX: Int? = nil, axisY: Int? = nil,
         report: Data? = nil, reportID: UInt32 = 0) {
        self.kind = kind
        self.text = text
        self.axisX = axisX
        self.axisY = axisY
        self.report = report
        self.reportID = reportID
    }

    var description: String {
        switch kind {
        case .connected:    return "🔗 \(text)"
        case .disconnected: return "✂️ \(text)"
        case .button:       return "🎛 \(text)"
        case .raw:          return "📦 \(text)"
        case .axis:         return "👆 \(text)"
        }
    }
}

/// The 1st-generation Siri Remote models iRemote supports. Both speak the
/// same BLE protocol on ATT handle 0x0023 (buttons, touchpad and voice) but
/// differ in how the microphone works:
///
/// - `0x0266` A1513 (2015, Apple TV HD): voice is Speex wideband in 82-byte
///   notifications, and holding Siri only *arms* the mic. Nothing streams
///   until the host writes feature report `0x98 = 0x01` (what an Apple TV
///   sends on Siri-down). macOS never sends it.
/// - `0x026D` A1962 (2017, Apple TV 4K): voice is Opus in 101-byte
///   notifications and the remote starts streaming on its own.
///
/// Over Bluetooth, macOS reports these remotes with the Bluetooth SIG vendor
/// ID for Apple (`0x004C`), not the USB vendor ID (`0x05AC`).
enum SiriRemoteModel {
    static let a1513ProductID = 0x0266
    static let a1962ProductID = 0x026D
    static let productIDs = [a1513ProductID, a1962ProductID]
    static let vendorIDs = [0x004C, 0x05AC]

    static func name(forProductID pid: Int) -> String {
        switch pid {
        case a1513ProductID: return "Siri Remote A1513"
        case a1962ProductID: return "Siri Remote A1962"
        default: return String(format: "Siri Remote PID 0x%04X", pid)
        }
    }
}

/// Path A foundation: surface every paired Apple-vendor HID device,
/// emit ButtonEvents for parsed HID values, and (for diagnostic builds)
/// dump raw input reports including any custom Report IDs that may
/// carry Opus voice payloads.
final class HIDManager {
    /// Set true to also dump raw input reports (heavy console output).
    /// Phase 2 will flip this on; Phase 1 leaves it off.
    var dumpRawReports: Bool = false

    private let manager: IOHIDManager
    private let onEvent: (HIDEvent) -> Void

    /// Per-device buffers must outlive the device subscription.
    private var perDevice: [DeviceKey: PerDevice] = [:]

    /// Hashable key per device (IOHIDDevice is a CF type, not directly hashable in Swift).
    private struct DeviceKey: Hashable {
        let raw: UnsafeRawPointer
        init(_ device: IOHIDDevice) {
            self.raw = UnsafeRawPointer(Unmanaged.passUnretained(device).toOpaque())
        }
    }

    private final class PerDevice {
        let device: IOHIDDevice
        let productID: Int
        let usagePage: Int
        let usage: Int
        let maxFeatureReportSize: Int
        var label: String = ""
        var reportCount = 0
        let reportBuffer: UnsafeMutablePointer<UInt8>
        let reportBufferSize: Int
        init(device: IOHIDDevice, productID: Int, usagePage: Int, usage: Int,
             maxFeatureReportSize: Int, bufferSize: Int) {
            self.device = device
            self.productID = productID
            self.usagePage = usagePage
            self.usage = usage
            self.maxFeatureReportSize = maxFeatureReportSize
            self.reportBufferSize = bufferSize
            self.reportBuffer = .allocate(capacity: bufferSize)
        }
        deinit {
            reportBuffer.deallocate()
        }
    }

    /// SetReport is a GATT write round trip, so it runs off the main thread.
    private let reportQueue = DispatchQueue(label: "iRemote.HIDManager.reports", qos: .userInitiated)
    private var lastVoiceStreamRequest: TimeInterval = 0

    init(onEvent: @escaping (HIDEvent) -> Void) {
        self.manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        self.onEvent = onEvent
    }

    func start() throws {
        // Match only the Siri Remote product IDs. Matching the whole Apple
        // vendor would also open the Mac's keyboards and trackpads (which
        // needs Input Monitoring) and could send remote-only reports to them.
        // Bluetooth remotes report vendor 0x004C. 0x05AC is what iRemote
        // matched before, kept so nothing that matched then stops matching.
        var matching: [[String: Any]] = []
        for vendorID in SiriRemoteModel.vendorIDs {
            for productID in SiriRemoteModel.productIDs {
                matching.append([kIOHIDVendorIDKey: vendorID, kIOHIDProductIDKey: productID])
            }
        }
        IOHIDManagerSetDeviceMatchingMultiple(manager, matching as CFArray)

        let ctx = Unmanaged.passUnretained(self).toOpaque()

        IOHIDManagerRegisterDeviceMatchingCallback(manager, { ctx, _, _, device in
            guard let ctx else { return }
            Unmanaged<HIDManager>.fromOpaque(ctx).takeUnretainedValue().handleMatched(device)
        }, ctx)

        IOHIDManagerRegisterDeviceRemovalCallback(manager, { ctx, _, _, device in
            guard let ctx else { return }
            Unmanaged<HIDManager>.fromOpaque(ctx).takeUnretainedValue().handleRemoved(device)
        }, ctx)

        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)

        if dumpRawReports {
            onEvent(HIDEvent(kind: .connected, text: "Input Monitoring before open: \(Self.listenAccessDescription())"))
        }
        let result = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        if dumpRawReports {
            onEvent(HIDEvent(kind: .connected, text: String(
                format: "IOHIDManagerOpen → 0x%08X (%@); Input Monitoring now: %@",
                UInt32(bitPattern: result), Self.ioReturnName(result), Self.listenAccessDescription()
            )))
        }
        // "Not permitted" means at least one remote interface needs Input
        // Monitoring. The others (including the vendor interface used for
        // the voice-stream request) still open, so keep running.
        guard result == kIOReturnSuccess || result == kIOReturnNotPermitted else {
            throw HIDManagerError.openFailed(result)
        }
        if result == kIOReturnNotPermitted {
            onEvent(HIDEvent(kind: .connected, text: "some interfaces need Input Monitoring (System Settings → Privacy & Security)"))
        }
    }

    /// Asks the connected remote to start streaming its microphone, the
    /// way an Apple TV does when Siri goes down: a write of feature
    /// report `0x98` with value `0x01` to the remote's "keyhole" Feature
    /// characteristic (ATT handle 0x001D on the wire). The A1513 needs it,
    /// otherwise holding Siri only arms the mic and nothing is sent. The
    /// A1962 already streams by itself, and the request is a no-op there.
    ///
    /// Captures of macOS's remote driver show it writing the caller's buffer
    /// to the characteristic as is, so the buffer is `[report id, value]`.
    /// The report ID argument is 0x98 first;
    /// if the transport rejects an ID it does not list, the 0xFF ID that
    /// macOS assigns to the remote's feature report is tried with the same
    /// bytes. The first write that succeeds wins.
    func requestVoiceStream(trigger: String, completion: @escaping (String) -> Void) {
        let now = ProcessInfo.processInfo.systemUptime
        // The HID Siri edge and the sniffed BLE button report describe the
        // same press; collapse them into one request.
        guard now - lastVoiceStreamRequest > 0.5 else { return }
        lastVoiceStreamRequest = now

        let candidates = voiceStreamCandidates()
        guard !candidates.isEmpty else {
            completion("Voice stream request (\(trigger)) skipped: no Siri Remote HID interface is open")
            return
        }

        let work = candidates.map { entry in
            (device: entry.device,
             label: String(format: "%@, page 0x%04X usage 0x%02X",
                           SiriRemoteModel.name(forProductID: entry.productID),
                           entry.usagePage, entry.usage))
        }
        reportQueue.async {
            var failures: [String] = []
            for candidate in work {
                for reportID in [CFIndex(0x98), CFIndex(0xFF)] {
                    var bytes: [UInt8] = [0x98, 0x01]
                    let result = IOHIDDeviceSetReport(
                        candidate.device,
                        kIOHIDReportTypeFeature,
                        reportID,
                        &bytes,
                        bytes.count
                    )
                    if result == kIOReturnSuccess {
                        let line = "Voice stream request (\(trigger)) sent to \(candidate.label)"
                        DispatchQueue.main.async { completion(line) }
                        return
                    }
                    failures.append(String(format: "%@ id 0x%02lX → 0x%08X",
                                           candidate.label, reportID, UInt32(bitPattern: result)))
                }
            }
            let line = "Voice stream request (\(trigger)) failed: " + failures.joined(separator: "; ")
            DispatchQueue.main.async { completion(line) }
        }
    }

    /// Interfaces that can carry the feature write, best first. The raw
    /// HID-over-GATT collection (vendor page 0xFF00, usage 0x0B) holds the
    /// remote's only Feature report, so it goes first.
    private func voiceStreamCandidates() -> [PerDevice] {
        perDevice.values
            .filter { $0.maxFeatureReportSize >= 2 || $0.maxFeatureReportSize == 0 }
            .sorted { lhs, rhs in
                func rank(_ e: PerDevice) -> Int {
                    if e.usagePage == 0xFF00 && e.usage == 0x0B { return 0 }
                    if e.usagePage == 0xFF00 { return 1 }
                    return e.maxFeatureReportSize >= 2 ? 2 : 3
                }
                return rank(lhs) < rank(rhs)
            }
    }

    // MARK: - Match / Remove

    private func handleMatched(_ device: IOHIDDevice) {
        let name = stringProp(device, kIOHIDProductKey) ?? "(unknown)"
        let pid = intProp(device, kIOHIDProductIDKey) ?? 0
        let vid = intProp(device, kIOHIDVendorIDKey) ?? 0

        guard isLikelySiriRemote(pid: pid) else {
            // Helpful for diagnosing matching issues, but quiet on the menu.
            NSLog("HIDManager ignoring non-remote: name=%@ vid=0x%04x pid=0x%04x", name, vid, pid)
            return
        }

        let usagePage = intProp(device, kIOHIDPrimaryUsagePageKey) ?? 0
        let usage = intProp(device, kIOHIDPrimaryUsageKey) ?? 0
        let maxFeature = intProp(device, kIOHIDMaxFeatureReportSizeKey) ?? 0
        let model = SiriRemoteModel.name(forProductID: pid)
        let displayName = name.isEmpty ? model : "\(name) (\(model))"
        onEvent(HIDEvent(kind: .connected, text: String(
            format: "%@ VID=%@ PID=%@ page 0x%04X usage 0x%02X feature %d",
            displayName, hex4(vid), hex4(pid), usagePage, usage, maxFeature
        )))

        let maxInput = intProp(device, kIOHIDMaxInputReportSizeKey) ?? 0
        let entry = PerDevice(
            device: device,
            productID: pid,
            usagePage: usagePage,
            usage: usage,
            maxFeatureReportSize: maxFeature,
            bufferSize: max(512, maxInput)
        )
        entry.label = String(format: "page 0x%04X/0x%02X", usagePage, usage)
        perDevice[DeviceKey(device)] = entry

        if dumpRawReports {
            logInterfaceDetails(device, label: entry.label, maxInput: maxInput, maxFeature: maxFeature)
        }

        // Parsed HID values (Consumer-page buttons, generic-desktop axes).
        IOHIDDeviceRegisterInputValueCallback(device, { ctx, _, _, value in
            guard let ctx else { return }
            Unmanaged<HIDManager>.fromOpaque(ctx).takeUnretainedValue().handleValue(value)
        }, Unmanaged.passUnretained(self).toOpaque())

        // Raw input reports (only logged when dumpRawReports is true).
        IOHIDDeviceRegisterInputReportCallback(
            device,
            entry.reportBuffer,
            entry.reportBufferSize,
            { ctx, _, sender, type, reportID, report, length in
                guard let ctx else { return }
                Unmanaged<HIDManager>.fromOpaque(ctx).takeUnretainedValue()
                    .handleRawReport(sender: sender, type: type, reportID: reportID, report: report, length: length)
            },
            Unmanaged.passUnretained(self).toOpaque()
        )
    }

    private func handleRemoved(_ device: IOHIDDevice) {
        let name = stringProp(device, kIOHIDProductKey) ?? "(unknown)"
        perDevice.removeValue(forKey: DeviceKey(device))
        onEvent(HIDEvent(kind: .disconnected, text: name))
    }

    // MARK: - Events

    private func handleValue(_ value: IOHIDValue) {
        let element = IOHIDValueGetElement(value)
        let usagePage = IOHIDElementGetUsagePage(element)
        let usage = IOHIDElementGetUsage(element)
        let intValue = IOHIDValueGetIntegerValue(value)

        // Generic Desktop X/Y axes carry touchpad position. Surface them as
        // .axis events so the trackpad driver can turn them into cursor
        // movement; the button parser (which ignores them) is untouched.
        if usagePage == 0x01 {
            switch usage {
            case 0x30: // X
                onEvent(HIDEvent(kind: .axis, text: "X=\(intValue)", axisX: Int(intValue), axisY: nil))
                return
            case 0x31: // Y
                onEvent(HIDEvent(kind: .axis, text: "Y=\(intValue)", axisX: nil, axisY: Int(intValue)))
                return
            default:
                break
            }
        }

        guard let parsed = ButtonReportParser.parse(usagePage: usagePage, usage: usage, value: intValue) else {
            return
        }
        onEvent(HIDEvent(kind: .button, text: parsed))
    }

    private func handleRawReport(sender: UnsafeMutableRawPointer?, type: IOHIDReportType, reportID: UInt32,
                                 report: UnsafePointer<UInt8>, length: CFIndex) {
        guard dumpRawReports else { return }
        var label = "page ?"
        var index = 0
        if let sender {
            let device = Unmanaged<IOHIDDevice>.fromOpaque(sender).takeUnretainedValue()
            if let entry = perDevice[DeviceKey(device)] {
                entry.reportCount += 1
                label = entry.label
                index = entry.reportCount
            }
        }
        let display = min(length, 32)
        var hex = ""
        for i in 0..<display { hex += String(format: "%02x ", report[i]) }
        if length > display { hex += "…" }
        let typeStr: String
        switch type {
        case kIOHIDReportTypeInput: typeStr = "IN"
        case kIOHIDReportTypeOutput: typeStr = "OUT"
        case kIOHIDReportTypeFeature: typeStr = "FEAT"
        default: typeStr = "?"
        }
        onEvent(HIDEvent(
            kind: .raw,
            text: "\(label) #\(index) \(typeStr) ID=\(hex2(reportID)) len=\(length) \(hex)",
            report: Data(bytes: report, count: length),
            reportID: reportID
        ))
    }

    /// One-off description of a matched interface: its input reports by
    /// ID, its report descriptor, and whether this process may open it.
    /// `IOHIDDeviceOpen` on a device the manager already opened returns the
    /// manager's result, so "not permitted" here means this interface is
    /// the one that needs Input Monitoring.
    private func logInterfaceDetails(_ device: IOHIDDevice, label: String, maxInput: Int, maxFeature: Int) {
        let transport = stringProp(device, kIOHIDTransportKey) ?? "?"
        var inputBits: [UInt32: Int] = [:]
        var usages: [String] = []
        if let elements = IOHIDDeviceCopyMatchingElements(device, nil, IOOptionBits(kIOHIDOptionsTypeNone)) as? [IOHIDElement] {
            for element in elements {
                let type = IOHIDElementGetType(element)
                guard type == kIOHIDElementTypeInput_Misc || type == kIOHIDElementTypeInput_Button
                        || type == kIOHIDElementTypeInput_Axis || type == kIOHIDElementTypeInput_ScanCodes else { continue }
                let id = IOHIDElementGetReportID(element)
                let bits = Int(IOHIDElementGetReportSize(element)) * Int(IOHIDElementGetReportCount(element))
                inputBits[id, default: 0] += bits
                let page = IOHIDElementGetUsagePage(element)
                let usage = IOHIDElementGetUsage(element)
                if usages.count < 12 {
                    usages.append(String(format: "%X:%X", page, usage))
                }
            }
        }
        let reports = inputBits.keys.sorted().map { id in
            String(format: "ID 0x%02X = %d bytes", id, (inputBits[id]! + 7) / 8)
        }.joined(separator: ", ")
        let openResult = IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone))
        onEvent(HIDEvent(kind: .connected, text: String(
            format: "%@ transport=%@ maxInput=%d maxFeature=%d inputs: %@ usages: %@ open → %@",
            label, transport, maxInput, maxFeature,
            reports.isEmpty ? "none" : reports,
            usages.joined(separator: " "),
            Self.ioReturnName(openResult)
        )))
        if let descriptor = IOHIDDeviceGetProperty(device, kIOHIDReportDescriptorKey as CFString) as? Data {
            let hex = descriptor.map { String(format: "%02x", $0) }.joined(separator: " ")
            onEvent(HIDEvent(kind: .connected, text: "\(label) report descriptor (\(descriptor.count) bytes): \(hex)"))
        }
    }

    private static func listenAccessDescription() -> String {
        let access = IOHIDCheckAccess(kIOHIDRequestTypeListenEvent)
        switch access {
        case kIOHIDAccessTypeGranted: return "granted"
        case kIOHIDAccessTypeDenied: return "denied"
        default: return "not decided"
        }
    }

    private static func ioReturnName(_ result: IOReturn) -> String {
        switch result {
        case kIOReturnSuccess: return "ok"
        case kIOReturnNotPermitted: return "not permitted (needs Input Monitoring)"
        case kIOReturnExclusiveAccess: return "exclusive access (another client holds it)"
        default: return String(format: "0x%08X", UInt32(bitPattern: result))
        }
    }

    // MARK: - Helpers

    private func isLikelySiriRemote(pid: Int) -> Bool {
        // 0x0265 and 0x0267 used to be listed here, but those are the Magic
        // Trackpad 2 and Magic Keyboard. The 2nd/3rd-gen remotes (0x0314,
        // 0x0315) use a different protocol that iRemote does not decode.
        SiriRemoteModel.productIDs.contains(pid)
    }

    private func stringProp(_ device: IOHIDDevice, _ key: String) -> String? {
        IOHIDDeviceGetProperty(device, key as CFString) as? String
    }

    private func intProp(_ device: IOHIDDevice, _ key: String) -> Int? {
        IOHIDDeviceGetProperty(device, key as CFString) as? Int
    }

    private func hex4(_ v: Int) -> String { String(format: "0x%04X", v) }
    private func hex2(_ v: UInt32) -> String { String(format: "0x%02X", v) }
}
