import Foundation

/// The Bluetooth LE byte format of Zengge lights: the ones sold under Briturn, Surplife, Magic Home
/// and many other names, that advertise as "IOTWF…", "IOTBT…" or "LEDnetWF…" with a manufacturer
/// id in 0x5A00…0x5AFF. Commands go to characteristic FF01 of service FFFF and replies come back as
/// notifications on FF02, which must be switched on first. No pairing; one connection at a time.
///
/// Every packet is `00 <seq> 80 00 00 <len> <len+1> <kind> <inner…>`, kind 0x0a for a status query
/// and 0x0b for a command. The inner bytes are the classic Magic Home ones (power `71 23|24 0f <sum>`,
/// status `81 8a 8b 96`) or the newer colour command `3b a1 <hue/2> <sat %> <value %> 00×8`.
/// Replies are an 8-byte header and JSON `{"code":0,"payload":"<hex>"}`. Checked against an
/// AK001-ZJ21413 ("IOTWF038", Briturn app) in December 2026.
public enum ZenggeBLE {
    public static let serviceUUID = "FFFF"
    public static let writeUUID = "FF01"
    public static let notifyUUID = "FF02"
    public static let companyIDs: ClosedRange<UInt16> = 0x5A00...0x5AFF
    public static let namePrefixes = ["IOTWF", "IOTBT", "LEDNETWF"]

    public enum Kind: UInt8 {
        case query = 0x0A
        case command = 0x0B
    }

    /// The envelope around `inner`.
    public static func packet(_ inner: [UInt8], kind: Kind, seq: UInt8) -> [UInt8] {
        [0x00, seq, 0x80, 0x00, 0x00, UInt8(inner.count & 0xFF), UInt8((inner.count + 1) & 0xFF), kind.rawValue] + inner
    }

    static func withChecksum(_ bytes: [UInt8]) -> [UInt8] {
        bytes + [UInt8(bytes.reduce(0) { $0 + Int($1) } & 0xFF)]
    }

    public static let statusQuery: [UInt8] = withChecksum([0x81, 0x8A, 0x8B])

    public static func power(_ on: Bool) -> [UInt8] {
        withChecksum([0x71, on ? 0x23 : 0x24, 0x0F])
    }

    /// Hue in degrees; saturation and value 0…1. The light takes hue in 2° steps and value 1…100 %.
    public static func color(hue: Double, saturation: Double, value: Double) -> [UInt8] {
        let degrees = (hue.truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360)
        let h = UInt8(min(179, Int(degrees) / 2))
        let s = UInt8(Int((max(0, min(1, saturation)) * 100).rounded()))
        let v = UInt8(max(1, Int((max(0, min(1, value)) * 100).rounded())))
        return [0x3B, 0xA1, h, s, v] + [UInt8](repeating: 0, count: 8)
    }

    /// Whether an advertisement looks like one of these lights.
    public static func isLight(name: String?, manufacturerData: [UInt8]?) -> Bool {
        if let data = manufacturerData, data.count >= 2 {
            let company = UInt16(data[0]) | UInt16(data[1]) << 8 // little-endian
            if companyIDs.contains(company) { return true }
        }
        let upper = (name ?? "").uppercased()
        return namePrefixes.contains { upper.hasPrefix($0) }
    }

    /// The payload bytes of a notification (the hex inside its JSON), or nil when it is not one.
    public static func payload(ofNotification data: [UInt8]) -> [UInt8]? {
        guard data.count > 8 else { return nil }
        let body = Data(data[8...])
        guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let hex = json["payload"] as? String else { return nil }
        return bytes(hex: hex)
    }

    static func bytes(hex: String) -> [UInt8]? {
        let digits = hex.filter { !$0.isWhitespace }
        guard digits.count % 2 == 0 else { return nil }
        var out: [UInt8] = []
        var index = digits.startIndex
        while index < digits.endIndex {
            let next = digits.index(index, offsetBy: 2)
            guard let byte = UInt8(digits[index..<next], radix: 16) else { return nil }
            out.append(byte)
            index = next
        }
        return out
    }

    /// True for the 14-byte status reply (`81 …`).
    public static func isStatus(_ payload: [UInt8]) -> Bool { payload.count >= 12 && payload[0] == 0x81 }

    /// True for the update a light pushes by itself after a change (`EA 81 …`).
    public static func isPush(_ payload: [UInt8]) -> Bool { payload.count >= 7 && payload[0] == 0xEA && payload[1] == 0x81 }

    /// The panel's light state from a status reply: `on`, `brightness` 0…1 and `color` "#rrggbb"
    /// at full value. The reply's red, green and blue already carry the brightness.
    public static func light(fromStatus p: [UInt8]) -> [String: Any]? {
        guard isStatus(p) else { return nil }
        var out: [String: Any] = ["on": p[2] == 0x23]
        let r = Double(p[6]) / 255, g = Double(p[7]) / 255, b = Double(p[8]) / 255
        if max(r, g, b) > 0, let hsv = ColorMath.hsv(ColorMath.hex(r: r, g: g, b: b)) {
            out["color"] = ColorMath.hex(hue: hsv.h, saturation: hsv.s)
            out["brightness"] = max(0.01, (hsv.v * 100).rounded() / 100)
        } else if p[9] > 0 {
            out["brightness"] = (Double(p[9]) / 255 * 100).rounded() / 100 // warm white channel
        }
        return out
    }

    /// The commands for a change made in the panel, in the order to send them.
    /// `state` is the lamp's whole new state, for the colour a brightness change needs.
    public static func commands(patch: [String: Any], state: [String: Any]) -> [[UInt8]] {
        let patch = DeviceKind.withPower(patch, state: state)
        if patch["on"] as? Bool == false { return [power(false)] }
        var out: [[UInt8]] = []
        if patch["on"] as? Bool == true { out.append(power(true)) }
        if patch["color"] != nil || patch["brightness"] != nil {
            let hex = patch["color"] as? String ?? state["color"] as? String ?? "#ffffff"
            let brightness = patch.double("brightness") ?? state.double("brightness") ?? 1
            let hsv = ColorMath.hsv(hex) ?? (h: 0, s: 0, v: 1)
            out.append(color(hue: hsv.h, saturation: hsv.s, value: brightness))
        }
        return out
    }
}

#if os(iOS) && canImport(CoreBluetooth)
import CoreBluetooth

/// Zengge Bluetooth lights (Briturn and the like), spoken to directly from the iPhone: no account,
/// no hub, no Wi-Fi. A light is in reach in about the same room. It takes one connection at a time,
/// so its own app cannot reach it while House Control holds it.
///
/// Nothing is asked of the user until `enable()`: creating the central manager is what shows the
/// system's Bluetooth prompt. A device id is the iPhone's own identifier for the light (iOS does
/// not tell apps a Bluetooth address), so a plan linked on one iPhone has to be linked again on another.
@MainActor
public final class BluetoothLightService: NSObject, DeviceService {
    public let id = "bluetooth"
    public let title = "Bluetooth"
    public var onChange: (() -> Void)?

    private static let enabledKey = "bluetooth.enabled"
    private static let namesKey = "bluetooth.names"

    private var central: CBCentralManager?
    private var stateWaiters: [CheckedContinuation<Void, Never>] = []
    /// Lights heard during the last scan, by identifier.
    private var heard: [UUID: CBPeripheral] = [:]
    private var scanning = false
    private var links: [UUID: Link] = [:]
    private var watched: Set<String> = []

    /// A light's connection: its write characteristic once found, and who waits for what.
    private final class Link {
        let peripheral: CBPeripheral
        var write: CBCharacteristic?
        var ready = false
        var seq: UInt8 = 0
        var partial: [UInt8] = []
        var readyWaiters: [CheckedContinuation<Bool, Never>] = []
        var statusWaiters: [CheckedContinuation<[UInt8]?, Never>] = []
        init(_ peripheral: CBPeripheral) { self.peripheral = peripheral }
    }

    public override init() {
        super.init()
        if UserDefaults.standard.bool(forKey: Self.enabledKey) { start() }
    }

    /// Only the app itself says why it uses Bluetooth; without that text iOS ends the process
    /// (a widget, for one), so nothing here touches Bluetooth there.
    private static var mayUseBluetooth: Bool {
        Bundle.main.object(forInfoDictionaryKey: "NSBluetoothAlwaysUsageDescription") != nil
    }

    private var names: [String: String] {
        get { UserDefaults.standard.dictionary(forKey: Self.namesKey) as? [String: String] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: Self.namesKey) }
    }

    public var isEnabled: Bool { central != nil }
    public var isConnected: Bool { central?.state == .poweredOn }

    public var info: [String: Any] {
        guard let central else { return ["connected": false, "enabled": false] }
        let state: String = switch central.state {
        case .poweredOn: "on"
        case .poweredOff: "off"
        case .unauthorized: "denied"
        case .unsupported: "unsupported"
        default: "starting"
        }
        return ["connected": isConnected, "enabled": true, "state": state, "denied": central.state == .unauthorized,
                "lights": names.count]
    }

    /// Starts Bluetooth (and with it the permission prompt the first time).
    public func enable() async {
        guard Self.mayUseBluetooth else { return }
        UserDefaults.standard.set(true, forKey: Self.enabledKey)
        start()
        await untilKnownState()
    }

    public func disconnect() {
        UserDefaults.standard.set(false, forKey: Self.enabledKey)
        if let central {
            if scanning { central.stopScan() }
            for link in links.values { central.cancelPeripheralConnection(link.peripheral) }
        }
        for link in links.values { fail(link) }
        links = [:]
        heard = [:]
        central?.delegate = nil
        central = nil
        releaseStateWaiters()
    }

    public func watch(_ ids: Set<String>) { watched = ids }

    private func start() {
        guard central == nil, Self.mayUseBluetooth else { return }
        central = CBCentralManager(delegate: self, queue: nil) // callbacks on the main queue
    }

    private func untilKnownState(timeout: Double = 15) async {
        guard let central, central.state == .unknown || central.state == .resetting else { return }
        await withCheckedContinuation { continuation in
            stateWaiters.append(continuation)
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                self?.releaseStateWaiters()
            }
        }
    }

    private func releaseStateWaiters() {
        let all = stateWaiters
        stateWaiters = []
        all.forEach { $0.resume() }
    }

    // MARK: - Devices

    public func devices() async throws -> [ServiceDevice] {
        guard let central, isConnected else { throw ServiceFailure("Turn on Bluetooth to find your lights") }
        if !scanning {
            // The hub asks every platform for its devices one after another: listen long only
            // while no light is known yet.
            scanning = true
            central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
            try? await Task.sleep(nanoseconds: names.isEmpty ? 5_000_000_000 : 1_500_000_000)
            central.stopScan()
            scanning = false
        }
        var known = names
        for (uuid, peripheral) in heard { known[uuid.uuidString] = peripheral.name ?? known[uuid.uuidString] ?? "Bluetooth light" }
        names = known
        return known.sorted { $0.value < $1.value }.map { id, name in
            var device = ServiceDevice(id: id, name: name, kind: .light)
            device.capabilities = ["brightness", "color"]
            device.online = UUID(uuidString: id).map { heard[$0] != nil || links[$0]?.ready == true } ?? false
            device.detail = "Zengge · Bluetooth"
            return device
        }
    }

    public func read(_ ids: Set<String>) async throws -> [String: DeviceReading] {
        guard isConnected else { throw ServiceFailure("Bluetooth is off") }
        var out: [String: DeviceReading] = [:]
        for id in ids {
            guard let link = await connectedLink(id), let status = await status(of: link),
                  let light = ZenggeBLE.light(fromStatus: status) else {
                out[id] = DeviceReading(online: false)
                continue
            }
            out[id] = DeviceReading(light: light)
        }
        return out
    }

    public func send(kind: DeviceKind, id: String, patch: [String: Any], state: [String: Any]) async throws {
        guard kind == .light else { throw ServiceFailure("Only lights can be linked over Bluetooth") }
        guard isConnected else { throw ServiceFailure("Turn on Bluetooth to switch this light") }
        guard let link = await connectedLink(id) else {
            throw ServiceFailure("The light is out of Bluetooth reach, or its own app is connected to it")
        }
        for (index, command) in ZenggeBLE.commands(patch: patch, state: state).enumerated() {
            if index > 0 { try? await Task.sleep(nanoseconds: 60_000_000) }
            write(command, kind: .command, to: link)
        }
    }

    // MARK: - Connection

    private func connectedLink(_ id: String, timeout: Double = 10) async -> Link? {
        guard let central, let uuid = UUID(uuidString: id) else { return nil }
        if let link = links[uuid], link.ready, link.peripheral.state == .connected { return link }
        let peripheral = heard[uuid] ?? central.retrievePeripherals(withIdentifiers: [uuid]).first
        guard let peripheral else { return nil }
        let link = links[uuid] ?? Link(peripheral)
        links[uuid] = link
        peripheral.delegate = self
        let ok = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            link.readyWaiters.append(continuation)
            switch peripheral.state {
            case .connected: connected(peripheral) // connected, but not set up: find the characteristics again
            case .connecting: break
            default: central.connect(peripheral)
            }
            Task { @MainActor [weak self, weak link] in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                guard let self, let link, !link.ready else { return }
                self.central?.cancelPeripheralConnection(link.peripheral)
                self.finishConnecting(link, ok: false)
            }
        }
        return ok ? link : nil
    }

    private func finishConnecting(_ link: Link, ok: Bool) {
        link.ready = ok
        let all = link.readyWaiters
        link.readyWaiters = []
        all.forEach { $0.resume(returning: ok) }
    }

    private func fail(_ link: Link) {
        link.ready = false
        link.write = nil
        finishConnecting(link, ok: false)
        let all = link.statusWaiters
        link.statusWaiters = []
        all.forEach { $0.resume(returning: nil) }
    }

    private func write(_ inner: [UInt8], kind: ZenggeBLE.Kind, to link: Link) {
        guard let characteristic = link.write else { return }
        link.seq = link.seq &+ 1
        let packet = ZenggeBLE.packet(inner, kind: kind, seq: link.seq)
        link.peripheral.writeValue(Data(packet), for: characteristic, type: .withoutResponse)
    }

    private func status(of link: Link, timeout: Double = 3) async -> [UInt8]? {
        await withCheckedContinuation { (continuation: CheckedContinuation<[UInt8]?, Never>) in
            link.statusWaiters.append(continuation)
            write(ZenggeBLE.statusQuery, kind: .query, to: link)
            Task { @MainActor [weak link] in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                guard let link, !link.statusWaiters.isEmpty else { return }
                let all = link.statusWaiters
                link.statusWaiters = []
                all.forEach { $0.resume(returning: nil) }
            }
        }
    }

    // MARK: - Callbacks (main queue)

    fileprivate func stateChanged() {
        guard let central else { return }
        if central.state != .unknown && central.state != .resetting { releaseStateWaiters() }
        if central.state != .poweredOn {
            for link in links.values { fail(link) }
        }
        onChange?()
    }

    fileprivate func discovered(_ peripheral: CBPeripheral, advertisement: [String: Any]) {
        let name = advertisement[CBAdvertisementDataLocalNameKey] as? String ?? peripheral.name
        let maker = (advertisement[CBAdvertisementDataManufacturerDataKey] as? Data).map { [UInt8]($0) }
        guard ZenggeBLE.isLight(name: name, manufacturerData: maker) else { return }
        heard[peripheral.identifier] = peripheral
        if let name { names[peripheral.identifier.uuidString] = name }
    }

    fileprivate func connected(_ peripheral: CBPeripheral) {
        peripheral.discoverServices([CBUUID(string: ZenggeBLE.serviceUUID)])
    }

    fileprivate func lost(_ peripheral: CBPeripheral) {
        guard let link = links[peripheral.identifier] else { return }
        fail(link)
    }

    fileprivate func foundServices(_ peripheral: CBPeripheral) {
        guard let service = peripheral.services?.first(where: { $0.uuid == CBUUID(string: ZenggeBLE.serviceUUID) }) else {
            if let link = links[peripheral.identifier] { finishConnecting(link, ok: false) }
            return
        }
        peripheral.discoverCharacteristics([CBUUID(string: ZenggeBLE.writeUUID), CBUUID(string: ZenggeBLE.notifyUUID)], for: service)
    }

    fileprivate func foundCharacteristics(_ peripheral: CBPeripheral, service: CBService) {
        guard let link = links[peripheral.identifier] else { return }
        let all = service.characteristics ?? []
        link.write = all.first { $0.uuid == CBUUID(string: ZenggeBLE.writeUUID) }
        guard link.write != nil, let notify = all.first(where: { $0.uuid == CBUUID(string: ZenggeBLE.notifyUUID) }) else {
            finishConnecting(link, ok: false)
            return
        }
        // The light ignores writes until its replies are switched on.
        peripheral.setNotifyValue(true, for: notify)
    }

    fileprivate func notifying(_ peripheral: CBPeripheral, ok: Bool) {
        guard let link = links[peripheral.identifier] else { return }
        finishConnecting(link, ok: ok && link.write != nil)
    }

    fileprivate func received(_ peripheral: CBPeripheral, _ data: Data) {
        guard let link = links[peripheral.identifier] else { return }
        // A reply longer than the connection's packet size comes in pieces.
        let payload: [UInt8]
        if let whole = ZenggeBLE.payload(ofNotification: [UInt8](data)) {
            link.partial = []
            payload = whole
        } else {
            link.partial += [UInt8](data)
            guard let joined = ZenggeBLE.payload(ofNotification: link.partial) else {
                if link.partial.count > 1024 { link.partial = [] }
                return
            }
            link.partial = []
            payload = joined
        }
        if ZenggeBLE.isStatus(payload), !link.statusWaiters.isEmpty {
            let all = link.statusWaiters
            link.statusWaiters = []
            all.forEach { $0.resume(returning: payload) }
        } else if ZenggeBLE.isPush(payload), watched.contains(peripheral.identifier.uuidString) {
            onChange?() // changed from its remote or its own app: read it again
        }
    }
}

extension BluetoothLightService: CBCentralManagerDelegate, CBPeripheralDelegate {
    nonisolated public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        MainActor.assumeIsolated { stateChanged() }
    }

    nonisolated public func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                                           advertisementData: [String: Any], rssi RSSI: NSNumber) {
        MainActor.assumeIsolated { discovered(peripheral, advertisement: advertisementData) }
    }

    nonisolated public func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        MainActor.assumeIsolated { connected(peripheral) }
    }

    nonisolated public func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        MainActor.assumeIsolated { lost(peripheral) }
    }

    nonisolated public func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        MainActor.assumeIsolated { lost(peripheral) }
    }

    nonisolated public func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        MainActor.assumeIsolated { foundServices(peripheral) }
    }

    nonisolated public func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        MainActor.assumeIsolated { foundCharacteristics(peripheral, service: service) }
    }

    nonisolated public func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        MainActor.assumeIsolated { notifying(peripheral, ok: error == nil) }
    }

    nonisolated public func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard let data = characteristic.value else { return }
        MainActor.assumeIsolated { received(peripheral, data) }
    }
}
#endif
