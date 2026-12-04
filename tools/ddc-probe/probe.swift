// Read-only DDC/CI probe for an external display on Apple Silicon.
// Builds only two kinds of requests: Get VCP Feature (opcode 0x01) and Capabilities Request (0xF3).
// It never sends Set VCP Feature (0x03) or any other command that changes the monitor.
//
// Usage: probe caps | probe get <hex>... | probe scan

import Foundation
import IOKit

let ddcAddress: UInt32 = 0x37
let hostAddress: UInt32 = 0x51
var standardChecksum = true

// MCCS codes that are write-only actions (degauss, factory resets, auto setup, save settings).
// A Get on them is harmless by spec, but they are skipped anyway.
let writeOnlyCodes: Set<UInt8> = [0x01, 0x04, 0x05, 0x06, 0x08, 0x0A, 0xA2, 0xB0]

func findExternalServices() -> [(service: IOAVService, name: String)] {
  var found: [(IOAVService, String)] = []
  var iterator = io_iterator_t()
  let root = IORegistryGetRootEntry(kIOMainPortDefault)
  defer { IOObjectRelease(root) }
  guard IORegistryEntryCreateIterator(root, "IOService", IOOptionBits(kIORegistryIterateRecursively), &iterator) == KERN_SUCCESS else { return [] }
  defer { IOObjectRelease(iterator) }
  var lastName = "?"
  while true {
    let entry = IOIteratorNext(iterator)
    if entry == 0 { break }
    defer { IOObjectRelease(entry) }
    var raw = [CChar](repeating: 0, count: 128)
    IORegistryEntryGetName(entry, &raw)
    let name = String(cString: raw)
    if name == "AppleCLCD2" || name == "IOMobileFramebufferShim" {
      lastName = "?"
      if let attrs = IORegistryEntryCreateCFProperty(entry, "DisplayAttributes" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? NSDictionary,
         let prod = attrs["ProductAttributes"] as? NSDictionary {
        lastName = "\(prod["ManufacturerID"] ?? "?") \(prod["ProductName"] ?? "?")"
      }
    } else if name == "DCPAVServiceProxy" {
      if let loc = IORegistryEntryCreateCFProperty(entry, "Location" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String,
         loc == "External",
         let svc = IOAVServiceCreateWithService(kCFAllocatorDefault, entry)?.takeRetainedValue() {
        found.append((svc, lastName))
      }
    }
  }
  return found
}

func send(_ svc: IOAVService, _ payload: [UInt8]) -> Bool {
  // Guard: only read requests ever leave this tool.
  precondition(payload.first == 0x01 || payload.first == 0xF3, "refusing to send a non-read DDC command")
  var packet: [UInt8] = [0x80 | UInt8(payload.count)] + payload
  var chk: UInt8 = standardChecksum ? (0x6E ^ 0x51) : 0x6E
  for byte in packet { chk ^= byte }
  packet.append(chk)
  return IOAVServiceWriteI2C(svc, ddcAddress, hostAddress, &packet, UInt32(packet.count)) == 0
}

func readRaw(_ svc: IOAVService, _ size: Int) -> [UInt8]? {
  var buf = [UInt8](repeating: 0, count: size)
  guard IOAVServiceReadI2C(svc, ddcAddress, 0, &buf, UInt32(size)) == 0 else { return nil }
  return buf
}

/// Returns the message body (opcode and data) if length and checksum are valid.
func body(_ r: [UInt8]) -> [UInt8]? {
  guard r.count >= 3, r[1] & 0x80 != 0 else { return nil }
  let len = Int(r[1] & 0x7F)
  guard 2 + len < r.count else { return nil }
  var chk: UInt8 = 0x50
  for i in 0 ..< (2 + len) { chk ^= r[i] }
  guard chk == r[2 + len] else { return nil }
  return Array(r[2 ..< (2 + len)])
}

enum VCP {
  case value(type: UInt8, max: Int, cur: Int)
  case unsupported
  case null
  case noReply
}

func getVCP(_ svc: IOAVService, _ code: UInt8, tries: Int = 3) -> VCP {
  var sawNull = false
  for _ in 0 ..< tries {
    guard send(svc, [0x01, code]) else { usleep(50000); continue }
    usleep(50000)
    guard let raw = readRaw(svc, 12), let b = body(raw) else { usleep(50000); continue }
    if b.isEmpty { sawNull = true; usleep(50000); continue }
    if b.count >= 8, b[0] == 0x02, b[2] == code {
      if b[1] != 0 { return .unsupported }
      return .value(type: b[3], max: Int(b[4]) << 8 | Int(b[5]), cur: Int(b[6]) << 8 | Int(b[7]))
    }
    usleep(50000)
  }
  return sawNull ? .null : .noReply
}

func capabilities(_ svc: IOAVService) -> String? {
  var out: [UInt8] = []
  var offset = 0
  while offset < 8192 {
    var fragment: [UInt8]?
    for _ in 0 ..< 6 {
      guard send(svc, [0xF3, UInt8(offset >> 8), UInt8(offset & 0xFF)]) else { usleep(50000); continue }
      usleep(60000)
      guard let raw = readRaw(svc, 40), let b = body(raw), b.count >= 3, b[0] == 0xE3,
            Int(b[1]) << 8 | Int(b[2]) == offset else { usleep(60000); continue }
      fragment = Array(b[3...])
      break
    }
    guard let f = fragment else {
      return out.isEmpty ? nil : String(decoding: out, as: UTF8.self) + "  <<truncated at offset \(offset)>>"
    }
    if f.isEmpty { break }
    out += f
    offset += f.count
    usleep(50000)
  }
  return String(decoding: out.filter { $0 != 0 }, as: UTF8.self)
}

func describe(_ code: UInt8, _ r: VCP) -> String {
  let hex = String(format: "0x%02X", code)
  switch r {
  case let .value(type, max, cur):
    return "\(hex)  cur=\(cur) (0x\(String(cur, radix: 16)))  max=\(max) (0x\(String(max, radix: 16)))  type=\(type == 0 ? "set" : "momentary")"
  case .unsupported: return "\(hex)  unsupported"
  case .null: return "\(hex)  null reply"
  case .noReply: return "\(hex)  no reply"
  }
}

let services = findExternalServices()
guard let target = services.first else {
  print("No external display service found")
  exit(1)
}
print("External displays: \(services.map(\.name)) — probing \(target.name)")
let svc = target.service

// Pick the request checksum the monitor answers to (brightness is always readable on this Dell).
if case .noReply = getVCP(svc, 0x10) {
  standardChecksum = false
  print("Standard checksum got no reply, trying MonitorControl's variant")
}
print("Brightness: \(describe(0x10, getVCP(svc, 0x10)))")

let args = CommandLine.arguments.dropFirst()
switch args.first ?? "scan" {
case "caps":
  print("Capabilities: \(capabilities(svc) ?? "<no reply>")")
case "get":
  for arg in args.dropFirst() {
    guard let code = UInt8(arg.replacingOccurrences(of: "0x", with: ""), radix: 16) else { continue }
    print(describe(code, getVCP(svc, code)))
  }
case "scan":
  var unsupported: [String] = []
  var silent: [String] = []
  for c in 0 ... 255 {
    let code = UInt8(c)
    if writeOnlyCodes.contains(code) { continue }
    let r = getVCP(svc, code, tries: 2)
    switch r {
    case .value: print(describe(code, r))
    case .unsupported: unsupported.append(String(format: "%02X", code))
    case .null, .noReply: silent.append(String(format: "%02X", code))
    }
    usleep(30000)
  }
  print("Unsupported: \(unsupported.joined(separator: " "))")
  print("No/null reply: \(silent.joined(separator: " "))")
default:
  print("Usage: probe caps | probe get <hex>... | probe scan")
}
