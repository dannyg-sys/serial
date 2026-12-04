import Foundation
import CoreBluetooth
import IOKit

/// Parameters for the HID keyboard bridge: a LilyGO T-Dongle-S3 running the
/// t-dongle-hid-bridge firmware (BLE Nordic-UART in, USB HID keyboard out).
/// Whatever is written to this transport is typed on the device the dongle is
/// plugged into.
struct HIDParams: Equatable {
    /// Which dongle: its advertised name ("T-Dongle HID F0A8") or just the id
    /// ("F0A8"). Empty = the only one in range; refused if there are several.
    var name: String = ""
    /// Whether linking may start a pairing (macOS then asks for the PIN). Only for
    /// connections opened in the window: pairing is a human step, never the API's.
    var allowPairing = true
}

/// Where a dongle stands with this computer.
enum HIDPairing: String {
    case unpaired       // no computer is paired with it yet
    case pairing        // macOS is asking for the PIN
    case paired         // linked over the paired, encrypted connection
    case refused        // paired with another computer
}

/// One message of the dongle protocol (first byte = opcode).
enum HIDMessage: Equatable {
    case text(String)       // 'T'  type text
    case key(String)        // 'S'  special key: enter, tab, esc, up, down, …
    case combo(String)      // 'K'  e.g. "ctrl+c", "ctrl+alt+t"
    case config(String)     // 'C'  e.g. "delay=20", "layout=us"

    /// Special-key names the firmware understands.
    static let knownKeys: Set<String> = ["enter", "tab", "esc", "space", "backspace", "delete",
                                         "up", "down", "left", "right", "home", "end"]

    var wire: Data {
        switch self {
        case .text(let s):   return Data(("T" + s).utf8)
        case .key(let s):    return Data(("S" + s).utf8)
        case .combo(let s):  return Data(("K" + s).utf8)
        case .config(let s): return Data(("C" + s).utf8)
        }
    }

    /// What to show in the terminal once the dongle has confirmed the message.
    /// The dongle is write-only, so this echo is the only feedback there is.
    var echo: String {
        func dim(_ s: String) -> String { "\u{1b}[2m‹\(s)›\u{1b}[0m" }
        switch self {
        case .text(let s): return s
        case .key(let k):
            switch k {
            case "enter":     return "\r\n"
            case "tab":       return "\t"
            case "backspace": return "\u{8} \u{8}"
            default:          return dim(k)
            }
        case .combo(let c):  return dim(c)
        case .config(let c): return dim(c)
        }
    }
}

/// Turns the byte stream a terminal produces (printable text, CR, control
/// bytes, xterm escape sequences) into dongle messages.
enum HIDTranslator {
    static let maxText = 150            // payload bytes per text message

    static func translate(_ data: Data) -> [HIDMessage] {
        let b = [UInt8](data)
        var out: [HIDMessage] = []
        var run: [UInt8] = []
        func flush() {
            guard !run.isEmpty else { return }
            out.append(.text(String(decoding: run, as: UTF8.self)))
            run.removeAll(keepingCapacity: true)
        }

        var i = 0
        while i < b.count {
            let c = b[i]
            switch c {
            case 0x20...0x7E:
                run.append(c)
                if run.count >= maxText { flush() }
                i += 1
            case 0x0D:                                  // CR (and CRLF) = Enter
                flush(); out.append(.key("enter")); i += 1
                if i < b.count, b[i] == 0x0A { i += 1 }
            case 0x0A:
                flush(); out.append(.key("enter")); i += 1
            case 0x09:
                flush(); out.append(.key("tab")); i += 1
            case 0x08, 0x7F:
                flush(); out.append(.key("backspace")); i += 1
            case 0x1B:
                flush()
                let (msg, used) = escape(b, at: i)
                if let msg { out.append(msg) }
                i += used
            case 0x01...0x1A:                           // Ctrl-A … Ctrl-Z
                flush()
                out.append(.combo("ctrl+\(Character(UnicodeScalar(c + 0x60)))"))
                i += 1
            default:
                i += 1      // NUL, other controls, non-ASCII: the firmware can't type them
            }
        }
        flush()
        return out
    }

    /// Decode the escape sequence starting at `i`. Returns the message (nil if
    /// the sequence has no keyboard equivalent) and how many bytes it consumed.
    private static func escape(_ b: [UInt8], at i: Int) -> (HIDMessage?, Int) {
        guard i + 1 < b.count else { return (.key("esc"), 1) }
        let next = b[i + 1]

        func cursor(_ final: UInt8) -> HIDMessage? {
            switch final {
            case 0x41: return .key("up")
            case 0x42: return .key("down")
            case 0x43: return .key("right")
            case 0x44: return .key("left")
            case 0x48: return .key("home")
            case 0x46: return .key("end")
            default:   return nil
            }
        }

        if next == 0x4F {                               // SS3: ESC O A
            guard i + 2 < b.count else { return (nil, 2) }
            return (cursor(b[i + 2]), 3)
        }
        if next == 0x5B {                               // CSI: ESC [ params final
            var j = i + 2
            var params: [UInt8] = []
            while j < b.count, (0x20...0x3F).contains(b[j]) { params.append(b[j]); j += 1 }
            guard j < b.count else { return (nil, b.count - i) }
            let final = b[j]
            let used = j - i + 1
            if final == 0x7E {                          // ESC [ n ~
                let n = Int(String(decoding: params, as: UTF8.self)
                    .split(separator: ";").first ?? "") ?? 0
                switch n {
                case 1, 7: return (.key("home"), used)
                case 4, 8: return (.key("end"), used)
                case 3:    return (.key("delete"), used)
                default:   return (nil, used)
                }
            }
            return (cursor(final), used)
        }
        if (0x21...0x7E).contains(next) {               // ESC x = Option/Alt + x
            return (.combo("alt+\(Character(UnicodeScalar(next)))"), 2)
        }
        return (.key("esc"), 1)
    }
}

// MARK: - BLE transport

/// Owns the single Bluetooth link to the dongle. Messages are sent one at a
/// time with acknowledged writes; the dongle notifies "ok" when it has finished
/// typing, and only then is the next message sent and the echo shown.
final class HIDBridgeTransport: NSObject, Transport, CBCentralManagerDelegate, CBPeripheralDelegate {
    static let serviceUUID = CBUUID(string: "6E400001-B5A3-F393-E0A9-E50E24DCCA9E")
    static let rxUUID      = CBUUID(string: "6E400002-B5A3-F393-E0A9-E50E24DCCA9E") // we write
    static let txUUID      = CBUUID(string: "6E400003-B5A3-F393-E0A9-E50E24DCCA9E") // dongle notifies
    static let stateUUID   = CBUUID(string: "6E400004-B5A3-F393-E0A9-E50E24DCCA9E") // "paired"/"unpaired"

    static let pairingText  = "Pairing: type the PIN shown on the dongle's display"
    static let refusedText  = "This dongle is paired with another computer. "
                            + "Hold BOOT on the dongle for 5 seconds to reset it."
    static let unpairedText = "This dongle is not paired yet. Open it in the Serial Terminal window "
                            + "(Open Connection ▸ Bluetooth) and type the PIN shown on its display."
    static let failedText   = "Pairing failed or was cancelled. Connect again for a new PIN."
    static let staleText    = "The dongle was reset and no longer knows this Mac. Remove it in "
                            + "System Settings ▸ Bluetooth, then connect again to pair."

    var onData: ((Data) -> Void)?
    var onClosed: ((String?) -> Void)?
    /// Something the user has to do while the connection stays open (nil = nothing).
    var onNotice: ((String?) -> Void)?

    var supportsLineSettings: Bool { false }
    var needsManualWindowSize: Bool { false }   // never type `stty …` into the target
    var label: String { "hid · " + (params.name.isEmpty ? "T-Dongle" : params.name) }

    private let params: HIDParams
    private let q = DispatchQueue(label: "hid.bridge")
    private let openLock = NSLock()
    private var _open = false
    var isOpen: Bool { openLock.lock(); defer { openLock.unlock() }; return _open }
    private func setOpen(_ v: Bool) { openLock.lock(); _open = v; openLock.unlock() }

    // Everything below is touched only on `q`.
    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var rx: CBCharacteristic?
    private var tx: CBCharacteristic?
    private var pairing: HIDPairing?            // nil: not known yet, or firmware without pairing
    private var pairingMessage: String?
    private var dongleHasBond: Bool?            // what the dongle itself says
    private var subscribing = false             // waiting for the link to become secure
    private var securityRetried = false
    private var lastConnectError: String?
    private var linked = false
    private var everLinked = false
    private var pending: [HIDMessage] = []
    private var inFlight: HIDMessage?
    private var ackTimer: DispatchWorkItem?
    private var scanTimer: DispatchWorkItem?
    private var lastDropNotice = Date.distantPast
    /// Dongles seen in the current scan, and the one we settled on.
    private var candidates: [UUID: (p: CBPeripheral, name: String)] = [:]
    private var settleTimer: DispatchWorkItem?
    private var wanted: String                  // name/id to link to ("" = the only one)
    private var chosenName = ""
    private var guardCache: (at: Date, local: Bool)?
    /// One enter per queued message, one leave when it is confirmed or dropped.
    private let work = DispatchGroup()

    init(params: HIDParams) {
        self.params = params
        self.wanted = params.name.trimmingCharacters(in: .whitespaces)
    }

    /// Whether the BLE link is up right now (safe from any thread but `q`).
    var isLinked: Bool { q.sync { linked } }
    /// Advertised name of the dongle we are (or were last) linked to.
    var dongleName: String { q.sync { chosenName } }

    /// Pairing state and, if there is something for the user to do, what.
    var pairingStatus: (state: HIDPairing?, message: String?) { q.sync { (pairing, pairingMessage) } }

    /// `wanted` may be the full advertised name or just its trailing id.
    static func matches(_ advertised: String, wanted: String) -> Bool {
        let a = advertised.lowercased()
        let w = wanted.lowercased().trimmingCharacters(in: .whitespaces)
        return w.isEmpty || a == w || a.hasSuffix(" " + w)
    }

    /// The 4-hex-digit id at the end of a dongle name (= tail of its USB serial).
    static func idSuffix(of name: String) -> String? {
        guard let last = name.split(separator: " ").last, last.count == 4,
              last.allSatisfy({ $0.isHexDigit }) else { return nil }
        return last.uppercased()
    }

    // MARK: Transport

    func open() throws {
        setOpen(true)
        q.async { [weak self] in
            guard let self else { return }
            self.emit("hid bridge: looking for the dongle…")
            self.central = CBCentralManager(delegate: self, queue: self.q)
        }
    }

    @discardableResult func write(_ data: Data) throws -> Int {
        guard isOpen else { throw SerialError.notOpen }
        enqueue(HIDTranslator.translate(data))
        return data.count
    }

    /// Send a key / combo / config message that has no terminal byte form.
    func send(_ message: HIDMessage) throws {
        guard isOpen else { throw SerialError.notOpen }
        enqueue([message])
    }

    // MARK: Feedback-loop guard

    /// True when the USB side of this dongle is attached to this Mac: then keys
    /// typed in our own window would be typed straight back into it and loop
    /// forever. The dongle is recognised by the id in its name, which is the tail
    /// of its USB serial number; without an id (old firmware) any Espressif USB
    /// device counts.
    static func dongleAttachedToThisMac(idSuffix: String?) -> Bool {
        guard let matching = IOServiceMatching("IOUSBHostDevice") as NSMutableDictionary? else {
            return false
        }
        matching["idVendor"] = 0x303A                   // Espressif
        var iter: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iter) == KERN_SUCCESS else {
            return false
        }
        defer { IOObjectRelease(iter) }
        while true {
            let dev = IOIteratorNext(iter)
            if dev == 0 { return false }
            defer { IOObjectRelease(dev) }
            guard let idSuffix else { return true }
            let serial = IORegistryEntryCreateCFProperty(dev, "USB Serial Number" as CFString,
                                                         kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? String ?? ""
            if serial.uppercased().filter({ $0.isHexDigit }).hasSuffix(idSuffix) { return true }
        }
    }

    /// Called for keystrokes coming from the terminal view. Returns true (and
    /// says why in the terminal) when they must not be sent.
    func refuseKeyboardInput() -> Bool {
        let (name, cached) = q.sync { (chosenName, guardCache) }
        let local: Bool
        if let cached, Date().timeIntervalSince(cached.at) < 2 {
            local = cached.local
        } else {
            local = Self.dongleAttachedToThisMac(idSuffix: Self.idSuffix(of: name))
            q.async { [weak self] in self?.guardCache = (Date(), local) }
        }
        guard local else { return false }
        q.async { [weak self] in
            guard let self, Date().timeIntervalSince(self.lastDropNotice) > 3 else { return }
            self.lastDropNotice = Date()
            self.emit("the dongle is plugged into this Mac, so typing here would be typed "
                      + "straight back into this window in a loop — plug it into the target device")
        }
        return true
    }

    /// Block until everything queued has been typed (false on timeout).
    func waitUntilIdle(timeout: TimeInterval) -> Bool {
        work.wait(timeout: .now() + timeout) == .success
    }

    func reconfigure(_ settings: SerialSettings) throws { /* not applicable */ }

    func close() {
        setOpen(false)
        q.async { [weak self] in self?.teardown() }
    }

    // MARK: Queue (all on q)

    private func enqueue(_ msgs: [HIDMessage]) {
        guard !msgs.isEmpty else { return }
        msgs.forEach { _ in work.enter() }
        q.async { [weak self] in
            guard let self else { return }
            // Once a link has been lost, don't hoard keystrokes for whatever the
            // dongle is plugged into next — drop them and say so.
            if !self.isOpen || (!self.linked && self.everLinked) {
                msgs.forEach { _ in self.work.leave() }
                if self.isOpen, Date().timeIntervalSince(self.lastDropNotice) > 2 {
                    self.lastDropNotice = Date()
                    self.emit("not linked — input dropped")
                }
                return
            }
            self.pending.append(contentsOf: msgs)
            self.pump()
        }
    }

    private func pump() {
        guard linked, inFlight == nil, let p = peripheral, let rx, !pending.isEmpty else { return }
        let m = pending.removeFirst()
        inFlight = m
        let wire = m.wire
        p.writeValue(wire, for: rx, type: .withResponse)
        // Typing time grows with length and the dongle's key delay.
        let t = DispatchWorkItem { [weak self] in
            self?.emit("no confirmation from the dongle")
            self?.finish(confirmed: false)
        }
        ackTimer = t
        q.asyncAfter(deadline: .now() + 5 + Double(wire.count) * 0.25, execute: t)
    }

    private func finish(confirmed: Bool) {
        ackTimer?.cancel(); ackTimer = nil
        guard let m = inFlight else { return }
        inFlight = nil
        if confirmed { onData?(Data(m.echo.utf8)) }
        work.leave()
        pump()
    }

    private func dropAll() {
        ackTimer?.cancel(); ackTimer = nil
        if inFlight != nil { inFlight = nil; work.leave() }
        pending.forEach { _ in work.leave() }
        pending.removeAll()
    }

    private func teardown() {
        scanTimer?.cancel(); scanTimer = nil
        settleTimer?.cancel(); settleTimer = nil
        candidates.removeAll()
        dropAll()
        central?.stopScan()
        if let p = peripheral { central?.cancelPeripheralConnection(p) }
        peripheral = nil; rx = nil; tx = nil; linked = false; subscribing = false
        central = nil
        onNotice?(nil)
    }

    private func setPairing(_ state: HIDPairing?, _ message: String? = nil) {
        pairing = state
        pairingMessage = message
        onNotice?(message)
        if let message { emit(message) }
    }

    /// Give up on this link and say why. No automatic retry: each one could make
    /// macOS ask for a PIN again.
    private func stop(_ state: HIDPairing, _ message: String) {
        pairing = state
        pairingMessage = message
        fail(message)
    }

    private static func isSecurityError(_ error: Error?) -> Bool {
        if let e = error as? CBATTError {
            return [.insufficientAuthentication, .insufficientEncryption,
                    .insufficientEncryptionKeySize].contains(e.code)
        }
        if let e = error as? CBError {
            return [.peerRemovedPairingInformation, .encryptionTimedOut].contains(e.code)
        }
        return false
    }

    /// The link could not be secured: tell the cases apart for the user.
    private func securityFailed(_ error: Error?) {
        if dongleHasBond == true {
            stop(.refused, Self.refusedText)
        } else if (error as? CBError)?.code == .peerRemovedPairingInformation {
            stop(.unpaired, Self.staleText)
        } else {
            stop(.unpaired, Self.failedText)
        }
    }

    /// Subscribing needs the paired, encrypted link, so this is what makes macOS
    /// encrypt it (or pair, for a new dongle). Nothing is written before it succeeds.
    private func subscribe() {
        guard let p = peripheral, let tx else { return }
        subscribing = true
        p.setNotifyValue(true, for: tx)
    }

    private func fail(_ reason: String) {
        guard isOpen else { return }
        emit(reason)                    // also visible to the API's /read
        setOpen(false)
        teardown()
        onClosed?(reason)
    }

    /// A dimmed status line in the terminal (and in the API's /read stream).
    private func emit(_ s: String) {
        onData?(Data("\r\n\u{1b}[2m[ \(s) ]\u{1b}[0m\r\n".utf8))
    }

    private func startScan() {
        guard isOpen, let central, central.state == .poweredOn else { return }
        candidates.removeAll()
        settleTimer?.cancel(); settleTimer = nil
        // Duplicates on, so a name that arrives in a later packet is still seen.
        central.scanForPeripherals(withServices: [Self.serviceUUID],
                                   options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
        scanTimer?.cancel(); scanTimer = nil
        guard !everLinked else { return }      // after a drop, keep waiting for it to return
        let t = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.fail(self.wanted.isEmpty
                      ? "dongle not found — is it plugged in and powered?"
                      : "dongle '\(self.wanted)' not found — is it plugged in and powered?")
        }
        scanTimer = t
        q.asyncAfter(deadline: .now() + 20, execute: t)
    }

    // MARK: CBCentralManagerDelegate

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:    startScan()
        case .unauthorized: fail("Bluetooth permission denied — allow Serial Terminal under "
                                 + "System Settings ▸ Privacy & Security ▸ Bluetooth")
        case .poweredOff:   fail("Bluetooth is off")
        case .unsupported:  fail("Bluetooth is not available on this Mac")
        default:            break
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard self.peripheral == nil else { return }
        // Prefer the name in this advertisement: CoreBluetooth's cached
        // `peripheral.name` can be stale after a firmware rename.
        let advertised = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        let name = advertised ?? candidates[peripheral.identifier]?.name ?? peripheral.name ?? ""
        candidates[peripheral.identifier] = (peripheral, name)

        if !wanted.isEmpty {
            // A specific dongle was asked for: take it once its real name is seen.
            if advertised != nil, Self.matches(name, wanted: wanted) { link(peripheral, name: name) }
            return
        }
        // No name given: wait briefly to see whether there is more than one.
        guard settleTimer == nil else { return }
        let t = DispatchWorkItem { [weak self] in self?.chooseSingle() }
        settleTimer = t
        q.asyncAfter(deadline: .now() + 1.5, execute: t)
    }

    /// Without a name we only link when exactly one dongle is in range — typing
    /// into whichever happened to answer first could hit the wrong device.
    private func chooseSingle() {
        settleTimer = nil
        guard peripheral == nil, isOpen else { return }
        if candidates.count == 1, let c = candidates.values.first {
            link(c.p, name: c.name)
            return
        }
        let names = candidates.values.map { $0.name.isEmpty ? "unnamed" : $0.name }.sorted()
        fail("several dongles in range (\(names.joined(separator: ", "))) — choose one by name")
    }

    private func link(_ p: CBPeripheral, name: String) {
        dongleHasBond = nil                     // it may have been reset since the last link
        scanTimer?.cancel(); scanTimer = nil
        settleTimer?.cancel(); settleTimer = nil
        central?.stopScan()
        chosenName = name
        peripheral = p
        p.delegate = self
        central?.connect(p)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        peripheral.discoverServices([Self.serviceUUID])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral,
                        error: Error?) {
        self.peripheral = nil
        // macOS still has the key of a dongle that was reset: retrying can't help.
        if Self.isSecurityError(error) { securityFailed(error); return }
        if let text = error?.localizedDescription, text != lastConnectError {
            lastConnectError = text
            emit("could not connect: \(text) — trying again")
        }
        startScan()
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral,
                        error: Error?) {
        let hadWork = inFlight != nil || !pending.isEmpty
        let wasSecuring = subscribing
        linked = false; rx = nil; tx = nil; self.peripheral = nil
        subscribing = false
        guard isOpen else { return }
        // Dropped while pairing, or by a dongle that will not let us in. A paired Mac
        // that merely lost the signal keeps waiting below.
        if pairing == .pairing || Self.isSecurityError(error)
            || (wasSecuring && !everLinked && (error as? CBError)?.code == .peripheralDisconnected) {
            securityFailed(error)
            return
        }
        dropAll()
        emit(hadWork ? "dongle disconnected — unsent input dropped; waiting for it to come back…"
                     : "dongle disconnected — waiting for it to come back…")
        startScan()
    }

    // MARK: CBPeripheralDelegate

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let s = peripheral.services?.first(where: { $0.uuid == Self.serviceUUID }) else {
            fail("device has no HID-bridge service"); return
        }
        peripheral.discoverCharacteristics([Self.rxUUID, Self.txUUID, Self.stateUUID], for: s)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService,
                    error: Error?) {
        let chars = service.characteristics ?? []
        rx = chars.first { $0.uuid == Self.rxUUID }
        tx = chars.first { $0.uuid == Self.txUUID }
        guard rx != nil, tx != nil else {
            fail("device is missing the HID-bridge characteristics"); return
        }
        dongleHasBond = nil
        if let state = chars.first(where: { $0.uuid == Self.stateUUID }) {
            peripheral.readValue(for: state)
        } else {
            subscribe()                         // firmware from before pairing: an open link
        }
    }

    /// The dongle said whether it is paired (with us or with someone else).
    private func gotDongleState(_ bonded: Bool) {
        dongleHasBond = bonded
        if !bonded {
            // After a drop this means it was reset: don't pop up a PIN prompt unasked.
            guard params.allowPairing, !everLinked else { stop(.unpaired, Self.unpairedText); return }
            setPairing(.pairing, Self.pairingText)
        }
        subscribe()
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard characteristic.uuid == Self.txUUID, subscribing else { return }
        subscribing = false
        if let error {
            if pairing == .pairing || Self.isSecurityError(error) { securityFailed(error) }
            else { fail("could not subscribe to the dongle: \(error.localizedDescription)") }
            return
        }
        setPairing(dongleHasBond == nil ? nil : .paired)
        securityRetried = false
        lastConnectError = nil
        linked = true
        everLinked = true
        guardCache = nil
        if chosenName.isEmpty { chosenName = peripheral.name ?? "dongle" }
        if wanted.isEmpty { wanted = chosenName }       // after a drop, relink to this one only
        emit("linked to \(chosenName) — what you type here is typed on the "
             + "device it is plugged into")
        pump()
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic,
                    error: Error?) {
        if characteristic.uuid == Self.stateUUID {
            guard !linked, !subscribing else { return }
            if let error { fail("could not read the dongle's state: \(error.localizedDescription)"); return }
            gotDongleState(String(decoding: characteristic.value ?? Data(), as: UTF8.self) == "paired")
            return
        }
        guard characteristic.uuid == Self.txUUID else { return }
        securityRetried = false
        finish(confirmed: true)                 // the dongle's "ok": typing is done
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic,
                    error: Error?) {
        guard let error else { return }
        // Refused for lack of security means the dongle never took it, so sending the
        // same message again cannot type it twice. Any other failure is not resent.
        if Self.isSecurityError(error), let m = inFlight {
            guard !securityRetried else { securityFailed(error); return }
            securityRetried = true
            ackTimer?.cancel(); ackTimer = nil
            inFlight = nil
            pending.insert(m, at: 0)
            pump()                              // macOS secures the link before this one goes out
            return
        }
        emit("write failed: \(error.localizedDescription)")
        finish(confirmed: false)
    }
}
