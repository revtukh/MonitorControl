// DDC write test for the Dell S3225QC: input switch and standby/wake.
// Only these writes are allowed: 0x60 = 0x11 (HDMI) / 0x1B (USB-C), 0xD6 = 0x04 (standby) / 0x01 (on).
//
// Build: swiftc -O -import-objc-header tools/ddc-probe/bridge.h tools/ddc-probe/ddc-test.swift -o /tmp/ddc-test
// Usage: ddc-test <mode> [watch seconds, default 8] [lead-in seconds]
// Modes: input, standby, and the sequences behind the quirks in docs/dell-s3225qc-ddc.md:
// hdmi-standby, hdmi-late-standby, hdmi-deferred, hdmi-roundtrip, off-from-hdmi.

import CoreGraphics
import Foundation
import IOKit

let ddcAddress: UInt32 = 0x37
let hostAddress: UInt32 = 0x51
let allowedWrites: [UInt8: Set<UInt16>] = [0x60: [0x11, 0x1B], 0xD6: [0x01, 0x04]]
let start = Date()

func log(_ s: String) {
  print(String(format: "[%5.1fs] ", Date().timeIntervalSince(start)) + s)
  fflush(stdout)
}

func externalService() -> IOAVService? {
  var iterator = io_iterator_t()
  let root = IORegistryGetRootEntry(kIOMainPortDefault)
  defer { IOObjectRelease(root) }
  guard IORegistryEntryCreateIterator(root, "IOService", IOOptionBits(kIORegistryIterateRecursively), &iterator) == KERN_SUCCESS else { return nil }
  defer { IOObjectRelease(iterator) }
  while true {
    let entry = IOIteratorNext(iterator)
    if entry == 0 { return nil }
    defer { IOObjectRelease(entry) }
    var raw = [CChar](repeating: 0, count: 128)
    IORegistryEntryGetName(entry, &raw)
    guard String(cString: raw) == "DCPAVServiceProxy",
          let loc = IORegistryEntryCreateCFProperty(entry, "Location" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String,
          loc == "External" else { continue }
    return IOAVServiceCreateWithService(kCFAllocatorDefault, entry)?.takeRetainedValue()
  }
}

func onlineDisplays() -> Int {
  var count: UInt32 = 0
  CGGetOnlineDisplayList(0, nil, &count)
  return Int(count)
}

func sendPacket(_ svc: IOAVService, _ payload: [UInt8]) -> Bool {
  var packet: [UInt8] = [0x80 | UInt8(payload.count)] + payload
  var chk: UInt8 = 0x6E ^ 0x51
  for byte in packet { chk ^= byte }
  packet.append(chk)
  return IOAVServiceWriteI2C(svc, ddcAddress, hostAddress, &packet, UInt32(packet.count)) == 0
}

func getVCP(_ svc: IOAVService, _ code: UInt8) -> UInt16? {
  for _ in 0 ..< 3 {
    guard sendPacket(svc, [0x01, code]) else { usleep(50000); continue }
    usleep(50000)
    var r = [UInt8](repeating: 0, count: 12)
    guard IOAVServiceReadI2C(svc, ddcAddress, 0, &r, 12) == 0, r[1] == 0x88 else { usleep(50000); continue }
    var chk: UInt8 = 0x50
    for i in 0 ..< 10 { chk ^= r[i] }
    guard chk == r[10], r[2] == 0x02, r[4] == code else { usleep(50000); continue }
    return UInt16(r[8]) << 8 | UInt16(r[9])
  }
  return nil
}

func setVCP(_ svc: IOAVService, _ code: UInt8, _ value: UInt16) -> Bool {
  precondition(allowedWrites[code]?.contains(value) == true, "write not allowed")
  var ok = false
  for _ in 0 ..< 2 { // two write cycles, as MonitorControl does
    ok = sendPacket(svc, [0x03, code, UInt8(value >> 8), UInt8(value & 0xFF)]) || ok
    usleep(20000)
  }
  return ok
}

func hex(_ v: UInt16?) -> String { v.map { String(format: "0x%04X", $0) } ?? "no reply" }

/// Writes, then watches the display for `seconds`: is the DDC service there, how many displays macOS sees, what the code reads.
func step(_ code: UInt8, _ value: UInt16, watch seconds: Int) {
  var svc = externalService()
  if svc == nil {
    log("No DDC service, waiting up to 40 s for it")
    for _ in 0 ..< 40 where svc == nil {
      sleep(1)
      svc = externalService()
    }
  }
  guard let service = svc else {
    log("DDC service never came back: cannot write \(String(format: "%02X", code))=\(String(format: "%02X", value))")
    return
  }
  log("SET \(String(format: "%02X", code)) = \(String(format: "0x%02X", value)): write \(setVCP(service, code, value) ? "ok" : "FAILED")")
  for _ in 0 ..< seconds {
    sleep(1)
    let s = externalService()
    log("displays=\(onlineDisplays()) ddcService=\(s != nil) 60=\(hex(s.flatMap { getVCP($0, 0x60) })) D6=\(hex(s.flatMap { getVCP($0, 0xD6) }))")
  }
}

let mode = CommandLine.arguments.dropFirst().first ?? ""
let watch = Int(CommandLine.arguments.dropFirst(2).first ?? "") ?? 8
let leadIn = UInt32(CommandLine.arguments.dropFirst(3).first ?? "") ?? 0
if leadIn > 0 { log("Starting in \(leadIn) s"); sleep(leadIn) }
guard let svc = externalService() else { log("No external display service"); exit(1) }
log("Before: displays=\(onlineDisplays()) input(60)=\(hex(getVCP(svc, 0x60))) power(D6)=\(hex(getVCP(svc, 0xD6)))")
switch mode {
case "input":
  step(0x60, 0x11, watch: watch)
  step(0x60, 0x1B, watch: watch)
case "standby":
  step(0xD6, 0x04, watch: watch)
  step(0xD6, 0x01, watch: watch)
case "hdmi-standby":
  step(0x60, 0x11, watch: 4)
  step(0xD6, 0x04, watch: 6)
  step(0xD6, 0x01, watch: 4)
  step(0x60, 0x1B, watch: 4)
case "hdmi-late-standby":
  step(0x60, 0x11, watch: 10)
  step(0xD6, 0x04, watch: 10)
  step(0xD6, 0x01, watch: 3)
  step(0x60, 0x1B, watch: 3)
case "hdmi-deferred":
  step(0x60, 0x11, watch: 8)
  step(0xD6, 0x04, watch: 40)
  step(0x60, 0x1B, watch: 30)
  step(0xD6, 0x01, watch: 3)
case "hdmi-roundtrip":
  step(0x60, 0x11, watch: 10)
  step(0x60, 0x1B, watch: 40)
case "off-from-hdmi":
  step(0x60, 0x11, watch: 6)
  step(0x60, 0x1B, watch: 3)
  step(0xD6, 0x04, watch: 40)
  step(0xD6, 0x01, watch: 3)
default:
  log("Unknown mode, see the comment at the top of the file")
}
if let s = externalService() {
  log("After: displays=\(onlineDisplays()) input(60)=\(hex(getVCP(s, 0x60))) power(D6)=\(hex(getVCP(s, 0xD6)))")
} else {
  log("After: displays=\(onlineDisplays()) ddcService=false")
}
