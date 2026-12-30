// Finds the Tune Buds over bluetooth le, keeps the control link and passes bytes both ways.
import CoreBluetooth
import UIKit

final class Link: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    private static let service = CBUUID(string: "65786365-6C70-6F69-6E74-2E636F6D0000")
    private static let from = CBUUID(string: "65786365-6C70-6F69-6E74-2E636F6D0001")
    private static let to = CBUUID(string: "65786365-6C70-6F69-6E74-2E636F6D0002")
    private static let company = 3787, products = [0x20B9, 0x20BA]

    private struct Seen { let peripheral: CBPeripheral; let name: String; let key: String?; var rssi: Int }

    var onEvent: ([String: Any]) -> Void = { _ in }
    private(set) var ready = false
    private var central: CBCentralManager?
    private var seen: [UUID: Seen] = [:]
    private var chosen: Seen?, chosenAt = Date.distantPast
    private var out: CBCharacteristic?
    private var joining: ((String?) -> Void)?
    private var writing: ((String?) -> Void)?
    private var scanning: (() -> Void)?     // called for every new sighting
    private var scanTurn = 0, joinTurn = 0

    private var key: String? {
        get { UserDefaults.standard.string(forKey: "buds.key") }
        set { UserDefaults.standard.set(newValue, forKey: "buds.key") }
    }

    var available: Bool { central.map { $0.state != .poweredOff && $0.state != .unauthorized } ?? true }

    /// ios asks for permission the moment the manager is made, so that waits until bluetooth is needed
    private func whenOn(_ tries: Int = 40, _ then: @escaping (String?) -> Void) {
        if central == nil { central = CBCentralManager(delegate: self, queue: .main) }
        switch central!.state {
        case .poweredOn: then(nil)
        case .poweredOff: then("off")
        case .unauthorized: then("denied")
        case .unsupported: then("unsupported")
        default:
            // the permission question can stay open for a while
            if tries <= 0 && CBCentralManager.authorization != .notDetermined { then("off"); return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in self?.whenOn(tries - 1, then) }
        }
    }

    // ---- looking

    func find(all: Bool, asked: Bool, _ done: @escaping (String?, String?) -> Void) {
        whenOn { [weak self] error in
            guard let self = self else { return }
            if let e = error { done(nil, e); return }
            self.look(seconds: all ? 5 : 10, all: all) { list in
                if all { self.ask("Pick your buds", list, done); return }
                if let mine = list.first(where: { $0.key != nil && $0.key == self.key }) { self.choose(mine, done); return }
                if !asked || list.isEmpty { done(nil, "none"); return }
                // both buds and new addresses carry the same key, so different keys mean different pairs
                let pairs = Set(list.map { $0.key ?? $0.peripheral.identifier.uuidString })
                if pairs.count == 1 { self.choose(list[0], done) } else { self.ask("Which buds are yours?", list, done) }
            }
        }
    }

    private func choose(_ s: Seen, _ done: (String?, String?) -> Void) { chosen = s; chosenAt = Date(); done(s.name, nil) }

    private func ask(_ title: String, _ list: [Seen], _ done: @escaping (String?, String?) -> Void) {
        if list.isEmpty { done(nil, "none"); return }
        let a = UIAlertController(title: title, message: "The closest device is first.", preferredStyle: .alert)
        for s in list.prefix(8) { a.addAction(UIAlertAction(title: s.name, style: .default) { [weak self] _ in self?.choose(s, done) }) }
        a.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in done(nil, "cancel") })
        Core.shared.present(a)
    }

    /// strongest first; without all it ends soon after the first match
    private func look(seconds: Double, all: Bool, _ done: @escaping ([Seen]) -> Void) {
        guard let c = central else { done([]); return }
        scanTurn += 1
        let me = scanTurn
        seen = [:]
        for p in c.retrieveConnectedPeripherals(withServices: [Link.service]) { seen[p.identifier] = Seen(peripheral: p, name: p.name ?? "JBL Tune Buds", key: nil, rssi: -40) }
        var closing = false
        let finish = { [weak self] in
            guard let self = self, me == self.scanTurn else { return }
            self.scanTurn += 1
            self.scanning = nil
            self.central?.stopScan()
            done(self.seen.values.filter { all || $0.key != nil || $0.rssi == -40 }.sorted { $0.rssi > $1.rssi })
        }
        scanning = { [weak self] in
            guard let self = self, !all, !closing, let hit = self.seen.values.first(where: { $0.key != nil }) else { return }
            closing = true
            DispatchQueue.main.asyncAfter(deadline: .now() + (hit.key == self.key ? 0.05 : 1.5), execute: finish)
        }
        c.scanForPeripherals(withServices: nil, options: nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: finish)
    }

    func centralManager(_ c: CBCentralManager, didDiscover p: CBPeripheral, advertisementData d: [String: Any], rssi: NSNumber) {
        let r = rssi.intValue
        if r >= 0 || r < -95 { return }
        var k: String?
        if let m = d[CBAdvertisementDataManufacturerDataKey] as? Data, m.count >= 4 {
            let b = [UInt8](m)
            // company, product, then a checksum of the pair's own address at bytes 9 and 10
            if Int(b[0]) | Int(b[1]) << 8 == Link.company, Link.products.contains(Int(b[2]) | Int(b[3]) << 8) { k = b.count >= 11 ? String(format: "%02x%02x", b[9], b[10]) : "?" }
        }
        let name = p.name ?? d[CBAdvertisementDataLocalNameKey] as? String
        guard k != nil || name != nil else { return }
        seen[p.identifier] = Seen(peripheral: p, name: name ?? "JBL Tune Buds", key: k, rssi: max(r, seen[p.identifier]?.rssi ?? -127))
        scanning?()
    }

    // ---- connecting

    func connect(_ done: @escaping (String?) -> Void) {
        whenOn { [weak self] error in
            guard let self = self else { return }
            if let e = error { done(e); return }
            if let s = self.chosen, Date().timeIntervalSince(self.chosenAt) < 12 { self.join(s, done); return }
            // the buds change their address, so look again instead of waiting for the old one
            self.look(seconds: 8, all: false) { list in
                let k = self.chosen?.key ?? self.key
                if let s = list.first(where: { $0.key != nil && $0.key == k }) ?? (k == nil ? list.first : nil) ?? self.chosen { self.join(s, done) } else { done("none") }
            }
        }
    }

    private func join(_ s: Seen, _ done: @escaping (String?) -> Void) {
        letGo()
        chosen = s
        chosenAt = .distantPast
        joinTurn += 1
        let me = joinTurn
        joining = done
        s.peripheral.delegate = self
        central?.connect(s.peripheral, options: nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [weak self] in if let self = self, me == self.joinTurn, self.joining != nil { self.failed("no answer") } }
    }

    private func failed(_ why: String) {
        let j = joining
        joining = nil
        letGo()
        j?(why)
    }

    private func letGo() {
        ready = false
        out = nil
        let j = joining, w = writing
        joining = nil
        writing = nil
        if let p = chosen?.peripheral, p.state != .disconnected { central?.cancelPeripheralConnection(p) }
        j?("stopped")
        w?("disconnected")
    }

    func drop() { scanTurn += 1; scanning = nil; if central?.state == .poweredOn { central?.stopScan() }; joinTurn += 1; letGo() }

    func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral) { if p === chosen?.peripheral { p.discoverServices([Link.service]) } }
    func centralManager(_ c: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) { if p === chosen?.peripheral { failed(error?.localizedDescription ?? "refused") } }

    func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        guard p === chosen?.peripheral else { return }
        if joining != nil { if !ready && p.state == .disconnected { failed(error?.localizedDescription ?? "dropped") }; return }
        let was = ready
        letGo()
        if was { onEvent(["gone": error?.localizedDescription ?? "closed"]) }
    }

    func centralManagerDidUpdateState(_ c: CBCentralManager) {
        if c.state == .poweredOn || c.state == .unknown { return }
        let was = ready
        if joining != nil || ready { letGo() }
        if was { onEvent(["gone": "bluetooth went off"]) }
    }

    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        guard joining != nil else { return }
        guard let s = p.services?.first(where: { $0.uuid == Link.service }) else { failed("no control service"); return }
        p.discoverCharacteristics([Link.from, Link.to], for: s)
    }

    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        guard joining != nil else { return }
        guard let i = s.characteristics?.first(where: { $0.uuid == Link.from }), let o = s.characteristics?.first(where: { $0.uuid == Link.to }) else { failed("no control service"); return }
        out = o
        p.setNotifyValue(true, for: i)
    }

    func peripheral(_ p: CBPeripheral, didUpdateNotificationStateFor c: CBCharacteristic, error: Error?) {
        guard let j = joining else { return }
        if let e = error { failed(e.localizedDescription); return }
        joining = nil
        ready = true
        if let k = chosen?.key { key = k }
        j(nil)
    }

    func peripheral(_ p: CBPeripheral, didUpdateValueFor c: CBCharacteristic, error: Error?) {
        if ready, let v = c.value { onEvent(["data": v.map { Int($0) }]) }
    }

    // ---- sending, one at a time, the page waits for each

    func write(_ bytes: [UInt8], _ done: @escaping (String?) -> Void) {
        guard ready, let p = chosen?.peripheral, let o = out else { done("not connected"); return }
        if o.properties.contains(.write) {
            writing?("replaced")
            writing = done
            p.writeValue(Data(bytes), for: o, type: .withResponse)
        } else {
            p.writeValue(Data(bytes), for: o, type: .withoutResponse)
            done(nil)
        }
    }

    func peripheral(_ p: CBPeripheral, didWriteValueFor c: CBCharacteristic, error: Error?) {
        let w = writing
        writing = nil
        w?(error?.localizedDescription)
    }
}
