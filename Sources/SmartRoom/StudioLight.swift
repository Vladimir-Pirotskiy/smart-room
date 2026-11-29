import CommonCrypto
import CoreBluetooth
import Foundation

/// The remote a studio light listens to: the identity its Bluetooth packets carry. The lamp obeys
/// any packet that carries it, so Smart Room speaks as that remote once it has heard it once.
///
/// Packets follow the "FanLamp / LampSmart" advert format (the one public description is the
/// ha-ble-adv project, `codecs/fanlamp.py`); what is here is what was confirmed on a Yongeer
/// SL-300Pro with its remote.
struct StudioRemote: Equatable {
    var prefix: [UInt8]   // 3 bytes, the first one of the packet's service data
    var deviceType: UInt16
    var uid: UInt32
    var index: UInt8

    /// The light's key in the store, which also keeps the remote's identity: "studio-<prefix>-<type>-<uid>-<index>".
    var key: String {
        "studio-" + prefix.map { String(format: "%02x", $0) }.joined()
            + String(format: "-%04x-%08x-%02x", deviceType, uid, index)
    }

    init(prefix: [UInt8], deviceType: UInt16, uid: UInt32, index: UInt8) {
        self.prefix = prefix
        self.deviceType = deviceType
        self.uid = uid
        self.index = index
    }

    init?(key: String) {
        let parts = key.split(separator: "-")
        guard parts.count == 5, parts[0] == "studio", parts[1].count == 6,
              let p = UInt32(parts[1], radix: 16), let type = UInt16(parts[2], radix: 16),
              let uid = UInt32(parts[3], radix: 16), let index = UInt8(parts[4], radix: 16)
        else { return nil }
        self.init(prefix: [UInt8(p >> 16 & 0xFF), UInt8(p >> 8 & 0xFF), UInt8(p & 0xFF)], deviceType: type, uid: uid, index: index)
    }
}

/// Commands of the format that a white studio light understands.
enum StudioCommand {
    static let on: UInt8 = 0x10
    static let off: UInt8 = 0x11
    /// Cold and warm LED levels, 0...255 each, in arg1 and arg2 (arg0 0 sets them directly).
    static let levels: UInt8 = 0x21
    static let night: UInt8 = 0x23
}

/// A command heard from the remote.
struct StudioPress {
    let remote: StudioRemote
    let counter: UInt8
    let command: UInt8
    let args: (UInt8, UInt8, UInt8)
}

enum StudioCodec {
    /// Coolest and warmest white of the lamp, as sold.
    static let kelvinRange = 2700...6500

    /// LED levels for a brightness (percent) and a colour temperature: the warmer channel fades
    /// out as the light gets cooler and the other way round, both at full in the middle.
    static func levels(dimming: Int, kelvin: Int) -> (cold: UInt8, warm: UInt8) {
        let span = Double(kelvinRange.upperBound - kelvinRange.lowerBound)
        let warmth = min(max(Double(kelvinRange.upperBound - kelvin) / span, 0), 1)
        let level = Double(min(max(dimming, 0), 100)) / 100
        func byte(_ share: Double) -> UInt8 { UInt8(min(max((min(1, share * 2) * level * 255).rounded(), 0), 255)) }
        var cold = byte(1 - warmth), warm = byte(warmth)
        // 1 % still lights the lamp.
        if level > 0, cold == 0, warm == 0 { if warmth > 0.5 { warm = 1 } else { cold = 1 } }
        return (cold, warm)
    }

    /// The other way: what brightness and colour temperature a pair of levels is.
    static func look(cold: UInt8, warm: UInt8) -> (dimming: Int, kelvin: Int) {
        let c = Double(cold), w = Double(warm), top = max(c, w)
        guard top > 0 else { return (1, 4600) }
        let warmth = c >= w ? w / c / 2 : 1 - c / w / 2
        let span = Double(kelvinRange.upperBound - kelvinRange.lowerBound)
        return (max(1, Int((top / 255 * 100).rounded())), kelvinRange.upperBound - Int((warmth * span).rounded()))
    }

    /// One packet, 26 bytes: the service-data header `F0 08` and the 24 bytes after it, ready to
    /// go on air as a list of thirteen 16-bit service UUIDs.
    static func packet(_ remote: StudioRemote, command: UInt8, args: (UInt8, UInt8, UInt8), counter: UInt8, seed: UInt16) -> [UInt8] {
        var base = remote.prefix + [counter]
        base += [UInt8(remote.deviceType & 0xFF), UInt8(remote.deviceType >> 8)]
        base += (0..<4).map { UInt8(remote.uid >> (8 * $0) & 0xFF) }
        base += [remote.index, command, 0, 0, args.0, args.1, args.2]
        let signature = sign(Array(base[1..<17]), counter: counter, seed: seed)
        var d = base + [UInt8(signature & 0xFF), UInt8(signature >> 8), 0, UInt8(seed & 0xFF), UInt8(seed >> 8)]
        let s8 = Int(seed & 0xFF), salt = Int(d[1] & 3) << 5
        for i in 2..<(d.count - 2) {
            d[i] ^= xbox[((s8 + (i - 2) + 9) & 0x1F) + salt] ^ UInt8(s8)
        }
        let crc = crc16(d, seed: seed ^ 0xFFFF)
        return [0xF0, 0x08] + d + [UInt8(crc & 0xFF), UInt8(crc >> 8)]
    }

    /// Reads a remote's packet: the 24 bytes of service data for UUID F008. Nil unless its checksum holds.
    static func decode(_ raw: [UInt8]) -> StudioPress? {
        guard raw.count == 24 else { return nil }
        let seed = UInt16(raw[20]) | UInt16(raw[21]) << 8
        guard crc16(Array(raw[0..<22]), seed: seed ^ 0xFFFF) == UInt16(raw[22]) | UInt16(raw[23]) << 8 else { return nil }
        var d = raw
        let s8 = Int(seed & 0xFF), salt = Int(d[1] & 3) << 5
        for i in 2..<20 {
            d[i] ^= xbox[((s8 + (i - 2) + 9) & 0x1F) + salt] ^ UInt8(s8)
        }
        let type = UInt16(d[4]) | UInt16(d[5]) << 8
        let uid = (0..<4).reduce(UInt32(0)) { $0 | UInt32(d[6 + $1]) << (8 * $1) }
        let remote = StudioRemote(prefix: Array(d[0..<3]), deviceType: type, uid: uid, index: d[10])
        return StudioPress(remote: remote, counter: d[3], command: d[11], args: (d[14], d[15], d[16]))
    }

    /// The UUIDs to advertise so that the packet's bytes go on air in order.
    static func uuids(_ packet: [UInt8]) -> [CBUUID] {
        stride(from: 0, to: packet.count - 1, by: 2).map { CBUUID(data: Data([packet[$0 + 1], packet[$0]])) }
    }

    /// A packet whose thirteen UUIDs all differ: the system may drop repeats from the list.
    static func freshPacket(_ remote: StudioRemote, command: UInt8, args: (UInt8, UInt8, UInt8), counter: UInt8) -> [UInt8] {
        while true {
            let packet = packet(remote, command: command, args: args, counter: counter, seed: UInt16.random(in: 1...0xFFF5))
            if Set(uuids(packet)).count == packet.count / 2 { return packet }
        }
    }

    private static func sign(_ plain: [UInt8], counter: UInt8, seed: UInt16) -> UInt16 {
        let key: [UInt8] = [UInt8(seed & 0xFF), UInt8(seed >> 8), counter, 0x0D, 0xBF, 0xE6, 0x42, 0x68, 0x41, 0x99, 0x2D, 0x0F, 0xB0, 0x54, 0xBB, 0x16]
        var out = [UInt8](repeating: 0, count: 16)
        var moved = 0
        let status = CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionECBMode),
                             key, key.count, nil, plain, plain.count, &out, out.count, &moved)
        guard status == kCCSuccess else { return 0xFFFF }
        let value = UInt16(out[0]) | UInt16(out[1]) << 8
        return value == 0 ? 0xFFFF : value
    }

    /// CRC-16/CCITT, most significant bit first.
    private static func crc16(_ bytes: [UInt8], seed: UInt16) -> UInt16 {
        var crc = seed
        for byte in bytes {
            crc ^= UInt16(byte) << 8
            for _ in 0..<8 { crc = crc & 0x8000 != 0 ? crc << 1 ^ 0x1021 : crc << 1 }
        }
        return crc
    }

    private static let xbox: [UInt8] = [
        0xB7, 0xFD, 0x93, 0x26, 0x36, 0x3F, 0xF7, 0xCC, 0x34, 0xA5, 0xE5, 0xF1, 0x71, 0xD8, 0x31, 0x15,
        0x04, 0xC7, 0x23, 0xC3, 0x18, 0x96, 0x05, 0x9A, 0x07, 0x12, 0x80, 0xE2, 0xEB, 0x27, 0xB2, 0x75,
        0xD0, 0xEF, 0xAA, 0xFB, 0x43, 0x4D, 0x33, 0x85, 0x45, 0xF9, 0x02, 0x7F, 0x50, 0x3C, 0x9F, 0xA8,
        0x51, 0xA3, 0x40, 0x8F, 0x92, 0x9D, 0x38, 0xF5, 0xBC, 0xB6, 0xDA, 0x21, 0x10, 0xFF, 0xF3, 0xD2,
        0xE0, 0x32, 0x3A, 0x0A, 0x49, 0x06, 0x24, 0x5C, 0xC2, 0xD3, 0xAC, 0x62, 0x91, 0x95, 0xE4, 0x79,
        0xE7, 0xC8, 0x37, 0x6D, 0x8D, 0xD5, 0x4E, 0xA9, 0x6C, 0x56, 0xF4, 0xEA, 0x65, 0x7A, 0xAE, 0x08,
        0xE1, 0xF8, 0x98, 0x11, 0x69, 0xD9, 0x8E, 0x94, 0x9B, 0x1E, 0x87, 0xE9, 0xCE, 0x55, 0x28, 0xDF,
        0x8C, 0xA1, 0x89, 0x0D, 0xBF, 0xE6, 0x42, 0x68, 0x41, 0x99, 0x2D, 0x0F, 0xB0, 0x54, 0xBB, 0x16,
    ]
}

/// Speaks to studio lights the way their remote does, and listens to the remote.
///
/// The Mac can only broadcast a list of service UUIDs (CoreBluetooth offers no manufacturer or
/// service data in adverts), so each packet goes out as thirteen 16-bit UUIDs, which puts its
/// bytes on air in the order the lamp reads. One packet at a time, each for a short slot. The
/// lamp never answers: what the store shows is what was last sent or heard from the remote.
/// Bluetooth starts only once a studio light is known or being looked for, so macOS asks for
/// Bluetooth access only from people who have one. Main queue only.
final class StudioTransport: NSObject, CBPeripheralManagerDelegate, CBCentralManagerDelegate {
    /// Bluetooth became usable (true) or stopped being so.
    var onReady: ((Bool) -> Void)?
    /// A press heard from a remote, once per press however often the remote repeats it.
    var onPress: ((StudioPress) -> Void)?

    private(set) var isReady = false
    private var peripheral: CBPeripheralManager?
    private var central: CBCentralManager?

    /// What each lamp should be showing, and what it was last sent.
    private struct Target: Equatable {
        var on: Bool
        var cold: UInt8
        var warm: UInt8
    }
    private var wanted: [String: (remote: StudioRemote, target: Target)] = [:]
    private var sent: [String: Target] = [:]
    /// When each lamp's state last settled; it is sent once more a moment later, as nothing says
    /// whether a packet arrived.
    private var settledAt: [String: Date] = [:]
    private var confirmed: Set<String> = []
    private var oneShots: [(remote: StudioRemote, command: UInt8)] = []
    private var slotEnds = Date.distantPast
    private var timer: Timer?
    private var heard: [UInt32: UInt8] = [:]

    private static let counterKey = "studioCounter"
    private var counter = UInt8(UserDefaults.standard.integer(forKey: StudioTransport.counterKey) & 0xFF)

    /// Turns Bluetooth on for this app. Harmless to call again.
    func start() {
        guard peripheral == nil else { return }
        peripheral = CBPeripheralManager(delegate: self, queue: .main)
        central = CBCentralManager(delegate: self, queue: .main)
        let tick = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(tick, forMode: .common)
        timer = tick
    }

    /// Asks for this state; sent as soon as the radio is free, superseding anything not yet sent.
    func set(_ remote: StudioRemote, on: Bool, cold: UInt8, warm: UInt8) {
        let target = Target(on: on, cold: cold, warm: warm)
        guard wanted[remote.key]?.target != target else { return }
        wanted[remote.key] = (remote, target)
        confirmed.remove(remote.key)
        settledAt[remote.key] = nil
    }

    /// Takes over what the remote just did, so that it isn't undone by a resend.
    func heardFromRemote(_ remote: StudioRemote, on: Bool, cold: UInt8, warm: UInt8) {
        let target = Target(on: on, cold: cold, warm: warm)
        wanted[remote.key] = (remote, target)
        sent[remote.key] = target
        confirmed.insert(remote.key)
    }

    /// A command that isn't a state, such as a blink: off then on.
    func send(_ remote: StudioRemote, _ command: UInt8) {
        oneShots.append((remote, command))
    }

    func forget(_ key: String) {
        wanted[key] = nil
        sent[key] = nil
        settledAt[key] = nil
        confirmed.remove(key)
        oneShots.removeAll { $0.remote.key == key }
    }

    /// Stops advertising when the app quits, so the last packet isn't left on air.
    func stop() {
        peripheral?.stopAdvertising()
    }

    private func tick() {
        guard isReady, let peripheral else { return }
        let now = Date()
        guard now >= slotEnds else { return }
        guard let next = nextPacket(now: now) else {
            if peripheral.isAdvertising { peripheral.stopAdvertising() }
            return
        }
        counter &+= 1
        UserDefaults.standard.set(Int(counter), forKey: Self.counterKey)
        let packet = StudioCodec.freshPacket(next.remote, command: next.command, args: next.args, counter: counter)
        peripheral.stopAdvertising()
        peripheral.startAdvertising([CBAdvertisementDataServiceUUIDsKey: StudioCodec.uuids(packet)])
        slotEnds = now.addingTimeInterval(next.hold)
        Trace.log("-> studio cmd=\(String(format: "%02x", next.command)) args=\(next.args) for \(next.hold)s")
    }

    /// The next thing to say: a one-shot first, then the power of a lamp, then its levels, then a
    /// repeat of a state that has been still for a second. Power is held longer on air than
    /// levels: missing it is the more visible mistake.
    private func nextPacket(now: Date) -> (remote: StudioRemote, command: UInt8, args: (UInt8, UInt8, UInt8), hold: TimeInterval)? {
        if !oneShots.isEmpty {
            let shot = oneShots.removeFirst()
            return (shot.remote, shot.command, (0, 0, 0), 0.5)
        }
        for key in wanted.keys.sorted() {
            guard let (remote, target) = wanted[key] else { continue }
            let last = sent[key]
            if last?.on != target.on {
                // Switched on, the lamp comes back at the levels it had; new ones follow in the next slot.
                sent[key] = target.on ? Target(on: true, cold: last?.cold ?? 0, warm: last?.warm ?? 0) : target
                settledAt[key] = nil
                return (remote, target.on ? StudioCommand.on : StudioCommand.off, (0, 0, 0), 0.5)
            }
            if target.on, last?.cold != target.cold || last?.warm != target.warm {
                sent[key] = target
                settledAt[key] = nil
                return (remote, StudioCommand.levels, (0, target.cold, target.warm), 0.2)
            }
        }
        for key in wanted.keys.sorted() where !confirmed.contains(key) {
            guard let (remote, target) = wanted[key] else { continue }
            guard let since = settledAt[key] else {
                settledAt[key] = now
                continue
            }
            guard now.timeIntervalSince(since) >= 1 else { continue }
            confirmed.insert(key)
            return target.on
                ? (remote, StudioCommand.levels, (0, target.cold, target.warm), 0.4)
                : (remote, StudioCommand.off, (0, 0, 0), 0.4)
        }
        return nil
    }

    // MARK: CoreBluetooth

    func peripheralManagerDidUpdateState(_ manager: CBPeripheralManager) {
        let ready = manager.state == .poweredOn
        Trace.log("== studio bluetooth \(manager.state.rawValue)")
        guard ready != isReady else { return }
        isReady = ready
        if ready {
            // Whatever the lamp did meanwhile (its own remote, the wall switch), say it all again.
            sent = [:]
            confirmed = []
        }
        onReady?(ready)
    }

    func peripheralManagerDidStartAdvertising(_ manager: CBPeripheralManager, error: Error?) {
        if let error { Trace.log("== studio advert failed: \(error.localizedDescription)") }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        Trace.log("== studio scanner \(central.state.rawValue)")
        guard central.state == .poweredOn else { return }
        central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
    }

    /// The remote's service data is for UUID F008, but macOS reports it byte-swapped, as 08F0;
    /// both are accepted in case that ever changes.
    private static let serviceUUIDs = [CBUUID(string: "08F0"), CBUUID(string: "F008")]

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String: Any], rssi: NSNumber) {
        guard let services = advertisementData[CBAdvertisementDataServiceDataKey] as? [CBUUID: Data],
              let data = Self.serviceUUIDs.lazy.compactMap({ services[$0] }).first
        else { return }
        guard data.count == 24, let press = StudioCodec.decode([UInt8](data)) else {
            Trace.log("<- studio unreadable F008 data, \(data.count) bytes")
            return
        }
        // A remote repeats each press many times; the counter tells presses apart.
        guard heard[press.remote.uid] != press.counter else { return }
        heard[press.remote.uid] = press.counter
        Trace.log("<- studio remote cmd=\(String(format: "%02x", press.command)) args=\(press.args)")
        onPress?(press)
    }
}


extension Light {
    /// A studio light, known by its remote. Nothing is reported back: until the app or the remote
    /// changes it, it shows what it was last set to.
    static func studio(_ remote: StudioRemote) -> Light {
        var light = Light(mac: remote.key, ip: "")
        light.kind = .studio
        light.minKelvin = StudioCodec.kelvinRange.lowerBound
        light.maxKelvin = StudioCodec.kelvinRange.upperBound
        light.mode = .white(kelvin: 4600)
        return light
    }
}

/// Slow scenes in white for a light that has no colour, animated by the app: only brightness and
/// colour temperature move, and never fast, as a studio light is big and bright. Brightness moves
/// below the level the user chose, which stays the scene's top.
struct WhiteScene: Identifiable, Hashable {
    /// Ids from 1001 up, clear of the lamps' own numbered scenes.
    let id: Int
    let name: String
    let summary: String
    let swatch: [UInt32]

    static let breathe = WhiteScene(id: 1001, name: "Breathe", summary: "Brightness rises and falls once every eight seconds, in the white it had", swatch: [0xFFE2B8, 0x8A7A66])
    static let candle = WhiteScene(id: 1002, name: "Candle", summary: "Warm white with a slow, small flicker", swatch: [0xFFB45A, 0xFF8A2A])
    static let drift = WhiteScene(id: 1003, name: "Drift", summary: "The white wanders from warm to daylight and back over a minute and a half", swatch: [0xFFB45A, 0xDDE8FF])
    static let sunrise = WhiteScene(id: 1004, name: "Sunrise", summary: "Ten minutes from a faint warm glow to full daylight, then stays", swatch: [0xFF8A2A, 0xFFF4E0])

    static let all = [breathe, candle, drift, sunrise]
    static func named(_ id: Int) -> WhiteScene? { all.first { $0.id == id } }

    /// What the scene shows `t` seconds after it started: a share of the chosen brightness and a
    /// colour temperature (`base` is the white the light had). `noise` is a slow random in 0...1.
    func look(at t: Double, base: Int, noise: Double) -> (share: Double, kelvin: Int, finished: Bool) {
        switch id {
        case Self.breathe.id:
            return (0.55 + 0.45 * (0.5 + 0.5 * cos(2 * .pi * t / 8)), base, false)
        case Self.candle.id:
            return (0.82 + 0.18 * noise, 2700, false)
        case Self.drift.id:
            return (1, 2700 + Int(2300 * (0.5 - 0.5 * cos(2 * .pi * t / 90))), false)
        case Self.sunrise.id:
            let p = min(t / 600, 1)
            return (0.01 + 0.99 * p * p, 2700 + Int(2300 * p), p >= 1)
        default:
            return (1, base, false)
        }
    }
}
