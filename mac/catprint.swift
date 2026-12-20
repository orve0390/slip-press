import Foundation
import CoreBluetooth
import ImageIO
import CoreGraphics

// catprint <png> <widthPx> [energy]  : prints a PNG on an AE30 "cat printer"
// catprint --info                     : connects, asks for state/info, logs replies
let args = CommandLine.arguments
let infoOnly = args.count > 1 && args[1] == "--info"
let pngPath = infoOnly ? "" : (args.count > 1 ? args[1] : "")
let width = args.count > 2 ? Int(args[2])! : 384
let energy = args.count > 3 ? Int(args[3])! : 0x8000
let speed = args.count > 4 ? UInt8(args[4])! : 0x20
let pace = args.count > 5 ? Int(args[5])! : 6

func log(_ s: String) { print(s); fflush(stdout) }
func hex(_ d: Data) -> String { d.map { String(format: "%02x", $0) }.joined(separator: " ") }

// ---- protocol ----
let crcTable: [UInt8] = (0..<256).map { i -> UInt8 in
    var c = UInt8(i)
    for _ in 0..<8 { c = (c & 0x80) != 0 ? (c << 1) ^ 0x07 : (c << 1) }
    return c
}
func crc8(_ d: [UInt8]) -> UInt8 { d.reduce(0) { crcTable[Int($0 ^ $1)] } }
func pkt(_ cmd: UInt8, _ data: [UInt8]) -> Data {
    Data([0x51, 0x78, cmd, 0x00, UInt8(data.count & 0xff), UInt8(data.count >> 8)] + data + [crc8(data), 0xFF])
}

// ---- image -> rows of LSB-first bytes ----
func rows(from path: String, width: Int) -> [[UInt8]] {
    guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
          let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { log("cannot read \(path)"); exit(1) }
    let h = Int((Double(img.height) * Double(width) / Double(img.width)).rounded())
    var px = [UInt8](repeating: 255, count: width * h)
    let ctx = CGContext(data: &px, width: width, height: h, bitsPerComponent: 8, bytesPerRow: width,
                        space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
    ctx.setFillColor(gray: 1, alpha: 1); ctx.fill(CGRect(x: 0, y: 0, width: width, height: h))
    ctx.interpolationQuality = .high
    ctx.draw(img, in: CGRect(x: 0, y: 0, width: width, height: h))
    var out: [[UInt8]] = []
    for y in 0..<h {
        var row = [UInt8](repeating: 0, count: width / 8)
        for x in 0..<width where px[y * width + x] < 128 { row[x / 8] |= UInt8(1 << (x % 8)) }
        out.append(row)
    }
    log("image \(img.width)x\(img.height) -> \(width)x\(h)")
    return out
}

final class Printer: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    var central: CBCentralManager!
    var p: CBPeripheral?
    var tx: CBCharacteristic?
    var queue: [Data] = []
    var paused = false
    var timer: DispatchSourceTimer?

    override init() { super.init(); central = CBCentralManager(delegate: self, queue: nil) }

    func centralManagerDidUpdateState(_ c: CBCentralManager) {
        guard c.state == .poweredOn else { log("bluetooth state \(c.state.rawValue)"); return }
        let known = c.retrieveConnectedPeripherals(withServices: [CBUUID(string: "AE30")])
        if let k = known.first { attach(k); return }
        c.scanForPeripherals(withServices: nil, options: nil)
    }
    func attach(_ x: CBPeripheral) { p = x; x.delegate = self; central.stopScan(); central.connect(x, options: nil) }
    func centralManager(_ c: CBCentralManager, didDiscover x: CBPeripheral, advertisementData ad: [String: Any], rssi: NSNumber) {
        let name = x.name ?? (ad[CBAdvertisementDataLocalNameKey] as? String) ?? ""
        if p == nil, let uu = ad[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID], uu.contains(CBUUID(string: "AF30")) {
            log("found \(name)"); attach(x)
        }
    }
    var pendingServices = 0, started = false
    func centralManager(_ c: CBCentralManager, didConnect x: CBPeripheral) { x.discoverServices(infoOnly ? nil : [CBUUID(string: "AE30")]) }
    func peripheral(_ x: CBPeripheral, didDiscoverServices e: Error?) {
        pendingServices = x.services?.count ?? 0
        for s in x.services ?? [] { x.discoverCharacteristics(nil, for: s) }
    }
    func peripheral(_ x: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        for ch in s.characteristics ?? [] {
            if ch.uuid == CBUUID(string: "AE01") { tx = ch }
            if ch.uuid == CBUUID(string: "AE02") || (infoOnly && (ch.properties.contains(.notify) || ch.properties.contains(.indicate))) {
                x.setNotifyValue(true, for: ch)
            }
            if infoOnly && ch.properties.contains(.read) { x.readValue(for: ch) }
        }
        pendingServices -= 1
        if pendingServices <= 0 && !started {
            started = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.start() }
        }
    }
    func peripheral(_ x: CBPeripheral, didUpdateValueFor ch: CBCharacteristic, error: Error?) {
        guard let v = ch.value else { return }
        log(infoOnly ? "<- [\(ch.uuid.uuidString)] \(hex(v))" : "<- \(hex(v))")
        let b = [UInt8](v)
        // Flow control: the printer sends 51 78 AE .. 10 when its buffer is full and .. 00 when it has room again.
        if b.count >= 7 && b[0] == 0x51 && b[1] == 0x78 && b[2] == 0xAE { paused = b[6] != 0x00 }
        if b.count >= 3 && b[0] == 0x51 && b[1] == 0x78 && b[2] == 0xA3 { stateReplies += 1 }
        if b.count >= 3 && b[0] == 0x51 && b[1] == 0x78 && b[2] == 0xA8 { infoReplied = true }
        finishIfConfirmed()
    }

    // The printer handles commands in order, so its answer to the last status request proves the whole job
    // arrived. But it may still be printing from its buffer then, and if the connection closes it finishes at
    // its faint default heat (seen: evenly pale slips). Rows go out at about the printer's own speed (30 ms
    // pace, flow control honoured), so little is left in the buffer at the end: stay a few seconds more.
    var stateReplies = 0, infoReplied = false, sentAll = false, rowCount = 0, exiting = false
    var linger: Double { infoOnly ? 0 : 3.0 + Double(rowCount) * 0.004 }
    func finishIfConfirmed() {
        guard sentAll, !exiting else { return }
        if (infoOnly && infoReplied) || (!infoOnly && stateReplies >= 2) {
            exiting = true
            log("confirmed; staying connected \(String(format: "%.1f", linger)) s while it prints")
            DispatchQueue.main.asyncAfter(deadline: .now() + linger) { exit(0) }
        }
    }

    func start() {
        let lattStart: [UInt8] = [0xAA, 0x55, 0x17, 0x38, 0x44, 0x5F, 0x5F, 0x5F, 0x44, 0x38, 0x2C]
        let lattEnd: [UInt8] = [0xAA, 0x55, 0x17, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x17]
        queue.append(pkt(0xA3, [0x00]))            // get device state
        queue.append(pkt(0xA8, [0x00]))            // get device info
        if infoOnly { queue.append(pkt(0xAB, [0x00])) }   // battery query on some models
        if !infoOnly {
            queue.append(pkt(0xA4, [0x33]))        // quality
            queue.append(pkt(0xBD, [speed]))       // speed for images
            queue.append(pkt(0xAF, [UInt8(energy & 0xff), UInt8(energy >> 8)]))  // energy
            queue.append(pkt(0xBE, [0x01]))        // apply energy
            queue.append(pkt(0xA9, [0x00]))        // update device
            queue.append(pkt(0xA6, lattStart))
            let rs = rows(from: pngPath, width: width); rowCount = rs.count
            for r in rs { queue.append(pkt(0xA2, r)) }
            queue.append(pkt(0xA6, lattEnd))
            queue.append(pkt(0xBD, [0x08]))
            queue.append(pkt(0xA1, [0x60, 0x00]))  // feed paper so the slip clears the cutter
            queue.append(pkt(0xA3, [0x00]))
        }
        log("sending \(queue.count) packets")
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now(), repeating: .milliseconds(pace))
        t.setEventHandler { [self] in
            guard let x = p, let ch = tx else { return }
            if queue.isEmpty {
                t.cancel(); log("done sending")
                sentAll = true
                finishIfConfirmed()
                DispatchQueue.main.asyncAfter(deadline: .now() + 3 + linger) { exit(0) }   // no answer came
                return
            }
            if paused || !x.canSendWriteWithoutResponse { return }
            x.writeValue(queue.removeFirst(), for: ch, type: .withoutResponse)
        }
        timer = t; t.resume()
    }
}

let printer = Printer()
// Give up if the printer is not found within 45 s; a found job may run as long as it needs (5 min cap).
DispatchQueue.main.asyncAfter(deadline: .now() + 45) { if printer.tx == nil { log("timeout"); exit(2) } }
DispatchQueue.main.asyncAfter(deadline: .now() + 300) { log("timeout"); exit(2) }
RunLoop.main.run()
