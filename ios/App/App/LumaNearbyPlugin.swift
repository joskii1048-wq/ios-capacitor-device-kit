import UIKit
import CoreBluetooth
import Capacitor

final class LumaViewController: CAPBridgeViewController {
    override func capacitorDidLoad() {
        bridge?.registerPluginInstance(LumaNearbyPlugin())
        bridge?.registerPluginInstance(LumaNfcPlugin())
        bridge?.registerPluginInstance(LumaAudioRoutePlugin())
        bridge?.registerPluginInstance(LumaSessionPlugin())
    }
}

/// Foreground BLE transport. Consent and message receipts are handled by protocol.ts.
@objc(LumaNearbyPlugin)
public final class LumaNearbyPlugin: CAPPlugin, CAPBridgedPlugin,
                                    CBCentralManagerDelegate, CBPeripheralDelegate, CBPeripheralManagerDelegate {
    public let identifier = "LumaNearbyPlugin"
    public let jsName = "LumaNearby"
    public let pluginMethods: [CAPPluginMethod] = [
        CAPPluginMethod(name: "start", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "stop", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "write", returnType: CAPPluginReturnPromise)
    ]

    private let service = CBUUID(string: "67c005f4-b599-4585-a9cb-6d50336d2492")
    private let pipe = CBUUID(string: "67c005f5-b599-4585-a9cb-6d50336d2492")
    private let closed = "Соединение Bluetooth прервалось"
    private let maxBytes = 4096
    private var starting: CAPPluginCall?
    private var scanner: CBCentralManager?
    private var server: CBPeripheralManager?
    private var local: CBMutableCharacteristic?
    private var clients = [UUID: Link]()
    private var subscribers = [UUID: Link]()
    private var links = [String: Link]()
    private var cooldown = Set<UUID>()

    private final class Link {
        let id = UUID().uuidString
        let remote: CBPeripheral?
        let subscriber: CBCentral?
        var channel: CBCharacteristic?
        var ready = false
        var buffer = Data()
        var pending: CAPPluginCall?
        var bytes = Data()
        var offset = 0

        init(remote: CBPeripheral? = nil, subscriber: CBCentral? = nil) {
            self.remote = remote
            self.subscriber = subscriber
        }
    }

    public override func load() {
        NotificationCenter.default.addObserver(self, selector: #selector(background),
            name: UIApplication.didEnterBackgroundNotification, object: nil)
    }

    @objc private func background() {
        shutdown("Режим Bluetooth выключен при сворачивании приложения")
    }

    @objc func start(_ call: CAPPluginCall) {
        DispatchQueue.main.async {
            guard self.scanner == nil else { call.reject("Bluetooth уже запущен"); return }
            self.starting = call
            self.scanner = CBCentralManager(delegate: self, queue: .main,
                options: [CBCentralManagerOptionShowPowerAlertKey: false])
            self.server = CBPeripheralManager(delegate: self, queue: .main,
                options: [CBPeripheralManagerOptionShowPowerAlertKey: false])
        }
    }

    @objc func stop(_ call: CAPPluginCall) {
        DispatchQueue.main.async {
            self.shutdown()
            call.resolve()
        }
    }

    private func shutdown(_ error: String? = nil) {
        guard let scanner = scanner else { return }
        scanner.delegate = nil
        server?.delegate = nil
        if scanner.isScanning { scanner.stopScan() }
        if server?.state == .poweredOn {
            server?.stopAdvertising()
            server?.removeAllServices()
        }
        for link in Array(links.values) { drop(link, notify: false) }
        self.scanner = nil
        server = nil
        local = nil
        cooldown.removeAll()
        if let call = starting {
            call.reject(error ?? closed)
            starting = nil
        } else if let message = error {
            notifyListeners("link", data: ["kind": "error", "message": message])
        }
    }

    private func update(_ state: CBManagerState) {
        switch state {
        case .unauthorized: shutdown("Разрешите Luma доступ к Bluetooth в настройках iOS")
        case .unsupported: shutdown("Bluetooth LE не поддерживается")
        case .poweredOff: shutdown("Включите Bluetooth")
        case .resetting: shutdown("Bluetooth перезапускается. Повторите поиск")
        case .poweredOn:
            guard scanner?.state == .poweredOn, server?.state == .poweredOn, local == nil else { return }
            let characteristic = CBMutableCharacteristic(type: pipe, properties: [.write, .indicate],
                                                          value: nil, permissions: [.writeable])
            local = characteristic
            let service = CBMutableService(type: self.service, primary: true)
            service.characteristics = [characteristic]
            server?.add(service)
            DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [weak self, weak characteristic] in
                guard let self = self, let characteristic = characteristic, self.local === characteristic,
                      self.starting != nil else { return }
                self.shutdown("Bluetooth не отвечает. Повторите поиск")
            }
        default: break
        }
    }

    public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if scanner === central { update(central.state) }
    }

    public func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        if server === peripheral { update(peripheral.state) }
    }

    public func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        guard server === peripheral else { return }
        guard error == nil else { shutdown("Не удалось запустить службу Bluetooth"); return }
        peripheral.startAdvertising([CBAdvertisementDataServiceUUIDsKey: [self.service]])
    }

    public func peripheralManagerDidStartAdvertising(_ peripheral: CBPeripheralManager, error: Error?) {
        guard server === peripheral else { return }
        guard error == nil else { shutdown("Не удалось сделать устройство видимым по Bluetooth"); return }
        scanner?.scanForPeripherals(withServices: [service], options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
        starting?.resolve()
        starting = nil
    }

    private func ready(_ link: Link) {
        guard !link.ready else { return }
        link.ready = true
        notifyListeners("link", data: ["kind": "open", "link": link.id, "central": link.remote != nil])
    }

    private func drop(_ link: Link, notify: Bool = true) {
        guard links.removeValue(forKey: link.id) != nil else { return }
        link.pending?.reject(closed)
        link.pending = nil
        if let remote = link.remote {
            let id = remote.identifier
            clients.removeValue(forKey: id)
            remote.delegate = nil
            if scanner?.state == .poweredOn && remote.state != .disconnected {
                scanner?.cancelPeripheralConnection(remote)
            }
            if notify {
                cooldown.insert(id)
                DispatchQueue.main.asyncAfter(deadline: .now() + 4.5) { [weak self] in
                    self?.cooldown.remove(id)
                }
            }
        }
        if let subscriber = link.subscriber { subscribers.removeValue(forKey: subscriber.identifier) }
        if notify && link.ready { notifyListeners("link", data: ["kind": "close", "link": link.id]) }
    }

    // MARK: Central role

    public func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                               advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let id = peripheral.identifier
        guard scanner === central, clients[id] == nil, !cooldown.contains(id), clients.count < 4 else { return }
        let link = Link(remote: peripheral)
        clients[id] = link
        links[link.id] = link
        peripheral.delegate = self
        central.connect(peripheral, options: nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 16) { [weak self, weak link] in
            if let link = link, !link.ready { self?.drop(link) }
        }
    }

    private func client(_ peripheral: CBPeripheral) -> Link? {
        guard let link = clients[peripheral.identifier], link.remote === peripheral else { return nil }
        return link
    }

    public func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        if scanner === central, client(peripheral) != nil { peripheral.discoverServices([service]) }
    }

    public func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        if scanner === central, let link = client(peripheral) { drop(link) }
    }

    public func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        if scanner === central, let link = client(peripheral) { drop(link) }
    }

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let link = client(peripheral) else { return }
        guard error == nil, let target = peripheral.services?.first(where: { $0.uuid == service }) else {
            drop(link); return
        }
        peripheral.discoverCharacteristics([pipe], for: target)
    }

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard let link = client(peripheral) else { return }
        guard error == nil, let channel = service.characteristics?.first(where: { $0.uuid == pipe }),
              channel.properties.contains(.write), channel.properties.contains(.indicate) else { drop(link); return }
        link.channel = channel
        peripheral.setNotifyValue(true, for: channel)
    }

    public func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic,
                           error: Error?) {
        guard let link = client(peripheral), link.channel === characteristic else { return }
        if error == nil && characteristic.isNotifying { ready(link) } else { drop(link) }
    }

    public func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard let link = client(peripheral), link.channel === characteristic else { return }
        guard error == nil, let data = characteristic.value else { drop(link); return }
        receive(link, data)
    }

    public func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard let link = client(peripheral), link.channel === characteristic else { return }
        if error != nil { drop(link) } else { pump(link) }
    }

    public func peripheral(_ peripheral: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        if let link = client(peripheral), invalidatedServices.contains(where: { $0.uuid == service }) { drop(link) }
    }

    // MARK: Peripheral role

    public func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral,
                                  didSubscribeTo characteristic: CBCharacteristic) {
        guard server === peripheral, characteristic.uuid == pipe, subscribers[central.identifier] == nil,
              subscribers.count < 4 else { return }
        let link = Link(subscriber: central)
        subscribers[central.identifier] = link
        links[link.id] = link
        ready(link)
    }

    public func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral,
                                  didUnsubscribeFrom characteristic: CBCharacteristic) {
        if server === peripheral, let link = subscribers[central.identifier] { drop(link) }
    }

    public func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        guard server === peripheral, let first = requests.first else { return }
        guard let link = subscribers[first.central.identifier], requests.allSatisfy({
            $0.central.identifier == first.central.identifier && $0.characteristic.uuid == pipe &&
            $0.offset == 0 && ($0.value?.count ?? 21) <= 20
        }) else {
            peripheral.respond(to: first, withResult: .writeNotPermitted)
            return
        }
        peripheral.respond(to: first, withResult: .success)
        for request in requests {
            if let data = request.value { receive(link, data) }
        }
    }

    public func peripheralManagerIsReady(toUpdateSubscribers peripheral: CBPeripheralManager) {
        guard server === peripheral else { return }
        for link in Array(subscribers.values) { pump(link) }
    }

    // MARK: Bounded newline-delimited UTF-8 frames, independent of negotiated ATT MTU

    private func receive(_ link: Link, _ data: Data) {
        guard link.ready, links[link.id] != nil else { return }
        for byte in data {
            if byte == 10 {
                if let payload = String(data: link.buffer, encoding: .utf8) {
                    notifyListeners("link", data: ["kind": "data", "link": link.id, "data": payload])
                }
                link.buffer.removeAll(keepingCapacity: true)
            } else if link.buffer.count < maxBytes { link.buffer.append(byte) }
            else { drop(link); return }
        }
    }

    @objc func write(_ call: CAPPluginCall) {
        DispatchQueue.main.async {
            guard let id = call.getString("link"), let link = self.links[id], link.ready, link.pending == nil,
                  let data = call.getString("data"), !data.contains("\n"), data.utf8.count <= self.maxBytes else {
                call.reject(self.closed); return
            }
            link.pending = call
            link.bytes = Data((data + "\n").utf8)
            link.offset = 0
            self.pump(link)
            DispatchQueue.main.asyncAfter(deadline: .now() + 22) { [weak self, weak link, weak call] in
                if let link = link, let call = call, link.pending === call { self?.drop(link) }
            }
        }
    }

    private func pump(_ link: Link) {
        guard let call = link.pending else { return }
        while link.offset < link.bytes.count {
            let end = min(link.offset + 20, link.bytes.count)
            let packet = link.bytes.subdata(in: link.offset..<end)
            if let peripheral = link.remote, let target = link.channel {
                link.offset = end
                peripheral.writeValue(packet, for: target, type: .withResponse)
                return // Continue on didWriteValueFor.
            }
            guard let central = link.subscriber, let server = server, let local = local else { drop(link); return }
            guard server.updateValue(packet, for: local, onSubscribedCentrals: [central]) else {
                return // Resume when peripheralManagerIsReady(toUpdateSubscribers:) fires.
            }
            link.offset = end
        }
        link.pending = nil
        link.bytes = Data()
        call.resolve()
    }
}
