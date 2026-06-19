import CoreMIDI
import CoreBluetooth
import Foundation

// MARK: - Public surface

struct MIDIDeviceInfo: Sendable {
    let id: String
    let name: String
    let manufacturer: String
}

protocol MIDIBridgeDelegate: AnyObject, Sendable {
    func midiDevicesChanged(_ devices: [MIDIDeviceInfo])
    func midiMessage(fromDevice id: String, bytes: [UInt8])
}

// MARK: - Actor

actor MIDIBridge {

    weak var delegate: (any MIDIBridgeDelegate)?

    // MARK: CoreMIDI state

    private var midiClient: MIDIClientRef = 0
    private var inputPort: MIDIPortRef = 0
    private var midiDevices: [String: MIDIDeviceInfo] = [:]

    // MARK: CoreBluetooth state

    private var bleDelegate: BLEDelegate?
    private var centralManager: CBCentralManager?
    private var bleDevices: [String: MIDIDeviceInfo] = [:]

    // MARK: Lifecycle

    func start(delegate: any MIDIBridgeDelegate) throws {
        self.delegate = delegate
        // Start BLE unconditionally — it is independent of CoreMIDI. A CoreMIDI
        // failure (rare on device) must not silently disable BLE MIDI as well.
        startBLE()
        try startCoreMIDI()
    }

    func stop() {
        if inputPort != 0 { MIDIPortDispose(inputPort); inputPort = 0 }
        if midiClient != 0 { MIDIClientDispose(midiClient); midiClient = 0 }
        centralManager?.stopScan()
        midiDevices.removeAll()
        bleDevices.removeAll()
    }

    /// Stops BLE scanning. Call when the app enters the background so the system
    /// does not penalise the app for scanning while suspended.
    func suspendBLEScan() {
        centralManager?.stopScan()
    }

    /// Resumes BLE scanning after the app returns to the foreground.
    /// If CoreBluetooth is not yet powered on, `centralManagerDidUpdateState` in
    /// `BLEDelegate` will call `bleManagerReady()` once power is restored.
    func resumeBLEScan() {
        guard let cm = centralManager, cm.state == .poweredOn else { return }
        cm.scanForPeripherals(
            withServices: [CBUUID(string: "03B80E5A-EDE8-4B33-A751-6CE34EC4C700")],
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
        )
    }

    // MARK: CoreMIDI

    private func startCoreMIDI() throws {
        var status = MIDIClientCreateWithBlock("FeedbackClientMIDI" as CFString, &midiClient) { [weak self] notif in
            guard let self else { return }
            let id = notif.pointee.messageID
            guard id == .msgObjectAdded || id == .msgObjectRemoved || id == .msgSetupChanged else { return }
            Task { await self.refreshCoreMIDIDevices() }
        }
        guard status == noErr else { throw MIDIError(status: status, context: "MIDIClientCreate") }

        status = MIDIInputPortCreateWithProtocol(
            midiClient,
            "FeedbackClientIn" as CFString,
            MIDIProtocolID._1_0,
            &inputPort
        ) { [weak self] eventList, srcConnRefCon in
            guard let self else { return }
            // Recover the originating endpoint's uniqueID from the refcon bit pattern set
            // at MIDIPortConnectSource time. Used to attribute each message to its source
            // device when multiple MIDI sources are connected simultaneously.
            let uidInt32 = Int32(truncatingIfNeeded: Int(bitPattern: srcConnRefCon))

            // Parse ALL packets in the event list before crossing the Task boundary —
            // the eventList pointer is only valid for the duration of this callback.
            // For MIDI 1.0 protocol each UMP packet encodes one message as:
            //   words.0 = [type|group (8 bits)][status (8 bits)][d1 (8 bits)][d2 (8 bits)]
            //
            // MIDIEventList.unsafeSequence() is not exposed in this SDK; iterate manually.
            // C layout: { MIDIProtocolID (4 B), numPackets (4 B), MIDIEventPacket packet[1] }
            // MIDIEventPacket has 8-byte alignment; offset 8 is correctly aligned.
            var parsedMessages: [[UInt8]] = []
            let numPackets = Int(eventList.pointee.numPackets)
            if numPackets > 0 {
                let packetFieldOffset = MemoryLayout<MIDIProtocolID>.size
                                      + MemoryLayout<UInt32>.size
                var packetPtr = (UnsafeMutableRawPointer(mutating: eventList) + packetFieldOffset)
                    .assumingMemoryBound(to: MIDIEventPacket.self)
                for i in 0 ..< numPackets {
                    let word   = packetPtr.pointee.words.0
                    let status = UInt8((word >> 16) & 0xFF)
                    let d1     = UInt8((word >>  8) & 0xFF)
                    let d2     = UInt8( word        & 0xFF)
                    // Filter Active Sensing (0xFE) and MIDI Clock (0xF8) — not used by feedBack.
                    if status != 0 && status != 0xFE && status != 0xF8 {
                        parsedMessages.append([status, d1, d2])
                    }
                    if i < numPackets - 1 { packetPtr = MIDIEventPacketNext(packetPtr) }
                }
            }
            guard !parsedMessages.isEmpty else { return }
            Task { await self.receivedMIDIMessages(parsedMessages, fromUID: uidInt32) }
        }
        guard status == noErr else { throw MIDIError(status: status, context: "MIDIInputPortCreate") }

        refreshCoreMIDIDevices()
    }

    private func refreshCoreMIDIDevices() {
        var updated: [String: MIDIDeviceInfo] = [:]
        let count = MIDIGetNumberOfSources()
        for i in 0 ..< count {
            let endpoint = MIDIGetSource(i)
            guard endpoint != 0 else { continue }
            let uid  = endpointUID(endpoint)
            let info = MIDIDeviceInfo(
                id: uid,
                name: endpointString(endpoint, kMIDIPropertyName) ?? "Unknown",
                manufacturer: endpointString(endpoint, kMIDIPropertyManufacturer) ?? ""
            )
            updated[uid] = info
            // Pass the endpoint's uniqueID as the refcon bit pattern so the input
            // callback can identify the originating source per MIDIPortConnectSource call.
            // Zero uniqueID maps to nil (UnsafeMutableRawPointer(bitPattern: 0) == nil),
            // which the callback treats as "source unknown" and falls back to first device.
            let rawUID = endpointInt32UID(endpoint)
            let refcon = UnsafeMutableRawPointer(bitPattern: Int(rawUID))
            MIDIPortConnectSource(inputPort, endpoint, refcon)
        }
        midiDevices = updated
        notifyDeviceListChanged()
    }

    private func receivedMIDIMessages(_ messages: [[UInt8]], fromUID uidInt32: Int32) {
        // Resolve the source device ID from the recovered uniqueID. If the ID is not in
        // the current device table (e.g. the device was removed between callback and Task
        // dispatch, or UID was 0/unset), fall back to the first known device.
        let deviceID: String
        let candidateID = "midi-\(uidInt32)"
        if midiDevices[candidateID] != nil {
            deviceID = candidateID
        } else if let first = midiDevices.values.first?.id {
            deviceID = first
        } else {
            return
        }
        for bytes in messages {
            delegate?.midiMessage(fromDevice: deviceID, bytes: bytes)
        }
    }

    // MARK: CoreBluetooth

    private func startBLE() {
        let d = BLEDelegate(bridge: self)
        bleDelegate = d
        // CBCentralManager and its delegate callbacks will run on this serial queue.
        let queue = DispatchQueue(label: "com.feedback.BLEQueue", qos: .userInitiated)
        centralManager = CBCentralManager(delegate: d, queue: queue)
    }

    // Called by BLEDelegate after .poweredOn. Only passes Sendable values across boundary.
    func bleManagerReady() {
        centralManager?.scanForPeripherals(
            withServices: [CBUUID(string: "03B80E5A-EDE8-4B33-A751-6CE34EC4C700")],
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
        )
    }

    func bleDeviceDiscovered(id: String, name: String?) {
        guard bleDevices[id] == nil else { return }
        bleDevices[id] = MIDIDeviceInfo(id: id, name: name ?? "BLE MIDI Device", manufacturer: "")
        notifyDeviceListChanged()
    }

    func bleDeviceDisconnected(id: String) {
        bleDevices.removeValue(forKey: id)
        notifyDeviceListChanged()
        centralManager?.scanForPeripherals(
            withServices: [CBUUID(string: "03B80E5A-EDE8-4B33-A751-6CE34EC4C700")],
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
        )
    }

    func bleReceivedData(_ data: Data, deviceID: String) {
        for bytes in parseBLEMIDIPacket(data) {
            delegate?.midiMessage(fromDevice: deviceID, bytes: bytes)
        }
    }

    // MARK: Helpers

    private func notifyDeviceListChanged() {
        let all = Array(midiDevices.values) + Array(bleDevices.values)
        delegate?.midiDevicesChanged(all)
    }

    private func endpointUID(_ endpoint: MIDIEndpointRef) -> String {
        "midi-\(endpointInt32UID(endpoint))"
    }

    private func endpointInt32UID(_ endpoint: MIDIEndpointRef) -> Int32 {
        var uid: Int32 = 0
        MIDIObjectGetIntegerProperty(endpoint, kMIDIPropertyUniqueID, &uid)
        return uid
    }

    private func endpointString(_ endpoint: MIDIEndpointRef, _ prop: CFString) -> String? {
        var ref: Unmanaged<CFString>?
        guard MIDIObjectGetStringProperty(endpoint, prop, &ref) == noErr,
              let v = ref?.takeRetainedValue() else { return nil }
        return v as String
    }
}

// MARK: - BLE Delegate (must be NSObject; lives outside the actor)

// SAFETY: All CBCentralManagerDelegate and CBPeripheralDelegate callbacks are dispatched
// on the serial queue supplied at CBCentralManager init time. `peripherals` is only
// mutated from those callbacks, so access is serialised without a lock.
private final class BLEDelegate: NSObject,
                                  CBCentralManagerDelegate,
                                  CBPeripheralDelegate,
                                  @unchecked Sendable {

    private let bridge: MIDIBridge
    // CBPeripheral must be retained by us; not shared with the actor to avoid Sendable issues.
    private var peripherals: [UUID: CBPeripheral] = [:]

    init(bridge: MIDIBridge) { self.bridge = bridge }

    // MARK: CBCentralManagerDelegate

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard central.state == .poweredOn else { return }
        Task { await bridge.bleManagerReady() }
    }

    func centralManager(_ central: CBCentralManager,
                        didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any],
                        rssi RSSI: NSNumber) {
        let uuid = peripheral.identifier
        peripherals[uuid] = peripheral
        central.connect(peripheral, options: nil)
        let name = peripheral.name ?? (advertisementData[CBAdvertisementDataLocalNameKey] as? String)
        let idString = uuid.uuidString
        Task { await bridge.bleDeviceDiscovered(id: idString, name: name) }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        peripheral.delegate = self
        peripheral.discoverServices([CBUUID(string: "03B80E5A-EDE8-4B33-A751-6CE34EC4C700")])
    }

    func centralManager(_ central: CBCentralManager,
                        didDisconnectPeripheral peripheral: CBPeripheral,
                        error: Error?) {
        let idString = peripheral.identifier.uuidString
        peripherals.removeValue(forKey: peripheral.identifier)
        Task { await bridge.bleDeviceDisconnected(id: idString) }
    }

    // MARK: CBPeripheralDelegate

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard error == nil else { return }
        let svcUUID = CBUUID(string: "03B80E5A-EDE8-4B33-A751-6CE34EC4C700")
        let charUUID = CBUUID(string: "7772E5DB-3868-4112-A1A9-F2669D106BF3")
        peripheral.services?
            .filter { $0.uuid == svcUUID }
            .forEach { peripheral.discoverCharacteristics([charUUID], for: $0) }
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didDiscoverCharacteristicsFor service: CBService,
                    error: Error?) {
        guard error == nil else { return }
        let charUUID = CBUUID(string: "7772E5DB-3868-4112-A1A9-F2669D106BF3")
        service.characteristics?
            .filter { $0.uuid == charUUID }
            .forEach { peripheral.setNotifyValue(true, for: $0) }
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didUpdateValueFor characteristic: CBCharacteristic,
                    error: Error?) {
        guard error == nil, let data = characteristic.value else { return }
        let idString = peripheral.identifier.uuidString
        Task { await bridge.bleReceivedData(data, deviceID: idString) }
    }
}

// MARK: - BLE MIDI packet parser

/// Parse MIDI messages from a BLE MIDI packet.
///
/// BLE MIDI packet format (Apple "MIDI over Bluetooth Low Energy" spec, §3.2):
///   - Byte 0: Header byte — always `0x80 | timestamp_high`.
///   - Each MIDI event starts with an optional TimestampLow byte
///     (`0x80–0xBF`, i.e. bit 7 set and bit 6 clear), followed by either:
///       • A MIDI status byte (`0x80–0xFF`) and its data bytes, or
///       • MIDI data bytes for running status (omitting the repeated status byte).
///   - MIDI data bytes are always `0x00–0x7F` (bit 7 = 0).
///
/// At each event boundary the parser consumes one leading byte in the range
/// `0x80–0xBF` as a timestamp. Because MIDI data bytes cannot have bit 7 set,
/// there is no ambiguity between a timestamp byte and a running-status data byte
/// at that position. After consuming the optional timestamp, the next byte with
/// bit 7 set is the new MIDI status; without bit 7 it is running-status data.
///
/// Exposed as `internal` for unit testing. The actor calls it via `bleReceivedData`.
func parseBLEMIDIPacket(_ data: Data) -> [[UInt8]] {
    guard data.count >= 2 else { return [] }

    var messages: [[UInt8]] = []
    var i = data.index(after: data.startIndex) // skip header byte
    var runningStatus: UInt8 = 0

    while i < data.endIndex {
        // At an event boundary: consume an optional TimestampLow byte (0x80–0xBF).
        // TimestampLow: bit 7 = 1, bit 6 = 0. MIDI data bytes always have bit 7 = 0,
        // so a byte in 0x80–0xBF here can only be a timestamp or a new status byte.
        // The spec places the timestamp first, so consume it greedily.
        let b0 = data[i]
        if b0 & 0xC0 == 0x80 {
            // Timestamp byte — advance past it.
            i = data.index(after: i)
            guard i < data.endIndex else { break }
        }

        let b = data[i]
        if b & 0x80 != 0 {
            // New MIDI status byte.
            runningStatus = b
            i = data.index(after: i)
        }
        // If b & 0x80 == 0 this is a running-status data byte; use runningStatus as-is.

        guard runningStatus != 0 else { break }

        let dataCount = midiDataByteCount(for: runningStatus)
        guard dataCount > 0 else { break } // SysEx / unhandled — stop parsing

        guard data.distance(from: i, to: data.endIndex) >= dataCount else { break }

        var msg: [UInt8] = [runningStatus]
        for _ in 0 ..< dataCount {
            msg.append(data[i])
            i = data.index(after: i)
        }
        // Filter Active Sensing (0xFE) and MIDI Clock (0xF8) — not used by feedBack.
        let s = msg[0]
        guard s != 0xFE, s != 0xF8 else { continue }
        messages.append(msg)
    }
    return messages
}

/// Returns the number of data bytes that follow the given MIDI status byte.
///
/// Covers the message types feedBack's plugins consume (Note On/Off, Sustain CC,
/// Pitch Bend, Program Change, Channel Pressure, Polyphonic Aftertouch).
/// Returns 0 for System Exclusive and unhandled system messages.
///
/// Exposed as `internal` so `parseBLEMIDIPacket` unit tests can verify individual cases.
func midiDataByteCount(for status: UInt8) -> Int {
    switch status & 0xF0 {
    case 0x80, 0x90, 0xA0, 0xB0, 0xE0: return 2 // Note Off/On, Poly AT, CC, Pitch Bend
    case 0xC0, 0xD0:                    return 1 // Program Change, Channel Pressure
    default:                            return 0 // SysEx, real-time — not handled
    }
}

// MARK: - Error type

private struct MIDIError: Error, CustomStringConvertible {
    let status: OSStatus
    let context: String
    var description: String { "\(context) failed with OSStatus \(status)" }
}
