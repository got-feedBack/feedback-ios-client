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
        try startCoreMIDI()
        startBLE()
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
        ) { [weak self] eventList, _ in
            guard let self else { return }
            // Parse while the pointer is valid (cannot store the pointer across Task boundary).
            // For MIDI 1.0 protocol each UMP word layout: [type|group][status][d1][d2].
            // TODO(phase-4): iterate all numPackets for sources that batch multiple packets.
            guard eventList.pointee.numPackets >= 1 else { return }
            let word = eventList.pointee.packet.words.0
            let status = UInt8((word >> 16) & 0xFF)
            let d1     = UInt8((word >>  8) & 0xFF)
            let d2     = UInt8( word        & 0xFF)
            guard status != 0, status != 0xFE, status != 0xF8 else { return }
            let bytes = [status, d1, d2]
            Task { await self.receivedMIDIBytes(bytes) }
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
            MIDIPortConnectSource(inputPort, endpoint, nil)
        }
        midiDevices = updated
        notifyDeviceListChanged()
    }

    private func receivedMIDIBytes(_ bytes: [UInt8]) {
        // Use the first connected CoreMIDI device as the source ID.
        // TODO(phase-4): track per-endpoint source when multiple devices are present.
        guard let id = midiDevices.values.first?.id else { return }
        delegate?.midiMessage(fromDevice: id, bytes: bytes)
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
        // BLE MIDI packet: [header byte][timestamp byte][status][d1][d2…]
        guard data.count >= 3 else { return }
        let bytes = Array(data.dropFirst(2))
        guard bytes[0] != 0xFE, bytes[0] != 0xF8 else { return }
        delegate?.midiMessage(fromDevice: deviceID, bytes: bytes)
    }

    // MARK: Helpers

    private func notifyDeviceListChanged() {
        let all = Array(midiDevices.values) + Array(bleDevices.values)
        delegate?.midiDevicesChanged(all)
    }

    private func endpointUID(_ endpoint: MIDIEndpointRef) -> String {
        var uid: Int32 = 0
        MIDIObjectGetIntegerProperty(endpoint, kMIDIPropertyUniqueID, &uid)
        return "midi-\(uid)"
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

// MARK: - Error type

private struct MIDIError: Error, CustomStringConvertible {
    let status: OSStatus
    let context: String
    var description: String { "\(context) failed with OSStatus \(status)" }
}
