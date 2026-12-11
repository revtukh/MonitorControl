//  Fork addition: one switch in the display's menu block with its inputs and "Off" (standby).
//  The inputs and the standby value come from the display's own DDC capabilities string,
//  read once on Apple Silicon and cached in prefs per display.
//
//  While the display shows another input or is off, it is hidden from macOS (as if unplugged),
//  so windows move to the other screens; DDC keeps working. The same private call BetterDisplay
//  uses for "Disconnect". `defaults write io.github.revtukh.MonitorControl forkHideWhenAway -bool false`
//  turns that off.

import Cocoa
import os.log

@_silgen_name("CGSConfigureDisplayEnabled")
private func CGSConfigureDisplayEnabled(_ config: CGDisplayConfigRef?, _ display: CGDirectDisplayID, _ enabled: Bool) -> CGError

extension OtherDisplay {
  private static let capabilitiesKey = "forkCapabilities"
  private static var capabilitiesInFlight: Set<String> = []
  private static var standby: [CGDirectDisplayID: Bool] = [:]
  private static var activeInput: [CGDirectDisplayID: UInt8] = [:]
  private static var homeInput: [CGDirectDisplayID: UInt8] = [:]
  private static var offRequest: [CGDirectDisplayID: Int] = [:]

  /// MCCS input source values. Values above 0x12 are not in MCCS 2.2; 0x1B is what Dell uses for USB-C.
  private static let inputNames: [UInt8: (base: String, number: Int)] = [
    0x01: ("VGA", 1), 0x02: ("VGA", 2), 0x03: ("DVI", 1), 0x04: ("DVI", 2),
    0x05: ("Composite", 1), 0x06: ("Composite", 2), 0x07: ("S-Video", 1), 0x08: ("S-Video", 2),
    0x0C: ("Component", 1), 0x0D: ("Component", 2), 0x0E: ("Component", 3),
    0x0F: ("DisplayPort", 1), 0x10: ("DisplayPort", 2), 0x11: ("HDMI", 1), 0x12: ("HDMI", 2),
    0x1B: ("USB-C", 1),
  ]

  var cachedCapabilities: String {
    prefs.string(forKey: Self.capabilitiesKey + self.prefsId) ?? ""
  }

  /// Values listed for a VCP code in the capabilities string, e.g. `60(1B 11 )` → [0x1B, 0x11].
  func capabilityValues(for code: UInt8) -> [UInt8]? {
    let caps = self.cachedCapabilities.uppercased()
    guard let vcpRange = caps.range(of: "VCP(") else {
      return nil
    }
    let pattern = String(format: "(?:^|[ (])%02X\\(([0-9A-F ]*)\\)", code)
    guard let regex = try? NSRegularExpression(pattern: pattern),
          let match = regex.firstMatch(in: caps, range: NSRange(vcpRange.upperBound..., in: caps)),
          let valuesRange = Range(match.range(at: 1), in: caps) else {
      return nil
    }
    return caps[valuesRange].split(separator: " ").compactMap { $0.count == 2 ? UInt8($0, radix: 16) : nil }
  }

  /// Inputs to offer in the menu, named "HDMI" when there is one HDMI and "HDMI 1", "HDMI 2" when there are more.
  func inputSources() -> [(code: UInt8, name: String)] {
    let codes = self.capabilityValues(for: Command.inputSelect.rawValue) ?? []
    return codes.map { code in
      guard let known = Self.inputNames[code] else {
        return (code, String(format: "Input %02X", code))
      }
      let sameBase = codes.filter { Self.inputNames[$0]?.base == known.base }.count
      return (code, sameBase > 1 ? "\(known.base) \(known.number)" : known.base)
    }
  }

  var supportsStandby: Bool {
    self.capabilityValues(for: Command.powerMode.rawValue)?.contains(0x04) ?? false
  }

  var isInStandby: Bool {
    Self.standby[self.identifier] ?? false
  }

  /// Last input read from or written to the display.
  var lastActiveInput: UInt8? {
    Self.activeInput[self.identifier]
  }

  /// The input this Mac is connected to. Dell reports it in the high byte of VCP 0x60 (0x1B11 = Mac on USB-C, HDMI shown).
  var homeInput: UInt8? {
    Self.homeInput[self.identifier]
  }

  /// Reads the capabilities string in the background once per display, then rebuilds the menu.
  func loadCapabilitiesIfNeeded() {
    guard Arm64DDC.isArm64, self.arm64ddc, let service = self.arm64avService, self.cachedCapabilities.isEmpty,
          !Self.capabilitiesInFlight.contains(self.prefsId) else {
      return
    }
    Self.capabilitiesInFlight.insert(self.prefsId)
    let prefsKey = Self.capabilitiesKey + self.prefsId
    DisplayManager.shared.globalDDCQueue.async(flags: .barrier) {
      let caps = Self.readCapabilities(service: service)
      DispatchQueue.main.async {
        Self.capabilitiesInFlight.remove(self.prefsId)
        guard let caps = caps, caps.contains("vcp(") else {
          os_log("Could not read DDC capabilities for %{public}@", type: .info, self.name)
          return
        }
        prefs.set(caps, forKey: prefsKey)
        menu.updateMenus(dontClose: true)
      }
    }
  }

  func selectInput(_ code: UInt8) {
    Self.activeInput[self.identifier] = code
    self.writeDDCDirect(Command.inputSelect.rawValue, UInt16(code))
  }

  /// Standby. The Dell ignores standby while it shows another input (and may apply it later, on the Mac's input),
  /// so switch back to the Mac's input first and send standby once it has settled.
  func turnOff() {
    Self.standby[self.identifier] = true
    let request = (Self.offRequest[self.identifier] ?? 0) + 1
    Self.offRequest[self.identifier] = request
    guard let home = self.homeInput, let active = self.lastActiveInput, active != home else {
      self.writeDDCDirect(Command.powerMode.rawValue, 0x04)
      return
    }
    self.selectInput(home)
    // A timer in common modes, so it also fires while the menu stays open.
    RunLoop.main.add(Timer(timeInterval: 4, repeats: false) { _ in
      guard Self.offRequest[self.identifier] == request, self.isInStandby else {
        return
      }
      self.writeDDCDirect(Command.powerMode.rawValue, 0x04)
    }, forMode: .common)
  }

  /// Wakes the display; another input is selected a few seconds later, because the Dell ignores
  /// an input change that comes right after the wake-up.
  func wake(andSelect input: UInt8) {
    self.setStandby(false)
    guard input != self.lastActiveInput else {
      return
    }
    let request = Self.offRequest[self.identifier]
    RunLoop.main.add(Timer(timeInterval: 3, repeats: false) { _ in
      guard Self.offRequest[self.identifier] == request, !self.isInStandby else {
        return
      }
      self.selectInput(input)
    }, forMode: .common)
  }

  func setStandby(_ on: Bool) {
    Self.offRequest[self.identifier] = (Self.offRequest[self.identifier] ?? 0) + 1
    Self.standby[self.identifier] = on
    self.writeDDCDirect(Command.powerMode.rawValue, on ? 0x04 : 0x01)
  }

  /// Reads the active input and power mode in the background; the active input is the low byte.
  func readInputAndPower(completion: @escaping (_ input: UInt8?, _ standby: Bool?) -> Void) {
    DispatchQueue.global(qos: .userInitiated).async {
      let inputValue = self.readDDCValues(for: .inputSelect, tries: 2, minReplyDelay: nil)?.current
      let input = inputValue.map { UInt8($0 & 0xFF) }
      let home = inputValue.map { UInt8($0 >> 8) }
      let power = self.readDDCValues(for: .powerMode, tries: 2, minReplyDelay: nil).map { $0.current != 0x01 }
      Self.onMainWhileMenuIsOpen {
        if let power = power {
          Self.standby[self.identifier] = power
        }
        if let input = input {
          Self.activeInput[self.identifier] = input
        }
        if let home = home, self.inputSources().contains(where: { $0.code == home }) {
          Self.homeInput[self.identifier] = home
        }
        completion(input, power)
      }
    }
  }

  // MARK: Hidden from macOS while away

  private static var hidden: [CGDirectDisplayID: OtherDisplay] = [:]
  private static let hiddenKey = "forkHiddenDisplays"
  private static let hideWhenAwayKey = "forkHideWhenAway"
  private static var hiddenWatch: Timer?
  private static var lastSwitch: [CGDirectDisplayID: Date] = [:]
  /// After a switch the display is left alone for a while: the Dell needs seconds to settle on an input.
  private static let settleTime: TimeInterval = 15
  /// After this Mac's input is chosen for a hidden display: how long the app keeps asking for it
  /// and leaves the display shown whatever input it reads.
  private static let homeSettleTime: TimeInterval = 50

  var isHidden: Bool {
    Self.hidden[self.identifier] != nil
  }

  /// Displays hidden from macOS by this app; one that came back by itself (cable plugged again) is dropped.
  static func hiddenDisplays() -> [OtherDisplay] {
    // Asks macOS, not DisplayManager: its list still holds a display hidden a moment ago until the
    // reconfiguration has run, and a display dropped here is never shown again (not even on quit).
    var ids = [CGDirectDisplayID](repeating: 0, count: 16)
    var count: UInt32 = 0
    let online = CGGetOnlineDisplayList(16, &ids, &count) == .success ? Set(ids.prefix(Int(count))) : []
    for (id, display) in Self.hidden where online.contains(id) && display.isSettled {
      Self.hidden[id] = nil
      Self.saveHidden()
    }
    return Array(Self.hidden.values)
  }

  /// Hidden and in standby: its menu block has only the switch. Hidden on another input keeps the DDC sliders.
  var isHiddenAndOff: Bool {
    self.isHidden && self.isInStandby
  }

  /// What the menu block of a hidden display holds: nothing but the switch in standby, and the brightness
  /// slider only while the monitor gives a real brightness.
  private struct HiddenMenuState: Equatable {
    let standby: Bool
    let brightness: Bool
  }

  private static var menuHiddenState: [CGDirectDisplayID: HiddenMenuState] = [:]
  private static var hiddenBrightnessRead: [CGDirectDisplayID: Float] = [:]

  private static func hiddenState() -> [CGDirectDisplayID: HiddenMenuState] {
    Dictionary(uniqueKeysWithValues: Self.hiddenDisplays().map {
      ($0.identifier, HiddenMenuState(standby: $0.isInStandby, brightness: $0.hiddenBrightnessShown))
    })
  }

  /// In an HDR preset (a console sending HDR) the Dell reports brightness 0 and ignores writes, and there is
  /// no other way to get the real value; so a hidden display gets a brightness slider only when the monitor
  /// reported a brightness above 0 when the menu was opened.
  var hiddenBrightnessShown: Bool {
    (Self.hiddenBrightnessRead[self.identifier] ?? 0) > 0
  }

  /// Rebuilds the menu (also while it is open) when a display that stayed hidden went between another input
  /// and standby, so its sliders come and go. Hiding and showing reconfigure the displays, which rebuilds it anyway.
  static func rebuildMenuIfNeeded() {
    Self.onMainWhileMenuIsOpen {
      let changed = Self.hiddenState().contains { id, state in
        Self.menuHiddenState[id].map { $0 != state } ?? false
      }
      if changed {
        menu.updateMenus(dontClose: true)
      }
    }
  }

  // Sliders while hidden: no picture comes from the Mac, so the software-dimming half of the combined brightness
  // scale cannot work, and the Dell keeps brightness and volume per input. So the sliders of a hidden display
  // show the monitor's own values (read when the menu opens, 0–100 % of the DDC range with its cap) and
  // write them over DDC only; the values saved for this Mac's input stay as they are.

  private static var hiddenValues: [CGDirectDisplayID: [Command: Float]] = [:]

  func hiddenSliderValue(_ command: Command) -> Float {
    Self.hiddenValues[self.identifier]?[command] ?? 0
  }

  private static var hiddenWriteToken: [CGDirectDisplayID: [Command: Date]] = [:]

  func setWhileHidden(_ command: Command, _ value: Float) {
    Self.hiddenValues[self.identifier, default: [:]][command] = value
    // The coalescing write of the sliders: a drag sends only the latest value.
    self.writeDDCValues(command: command, value: self.convValueToDDC(for: command, from: value))
    // A second after the last change, read it back: the Dell locks brightness in its HDR presets
    // (a console sending HDR) and ignores the write; the slider then goes back to the real value.
    let token = Date()
    Self.hiddenWriteToken[self.identifier, default: [:]][command] = token
    RunLoop.main.add(Timer(timeInterval: 1, repeats: false) { _ in
      guard Self.hiddenWriteToken[self.identifier]?[command] == token else {
        return
      }
      self.readHiddenSliderValues(only: command)
    }, forMode: .common)
  }

  /// Reads the values behind the sliders of a hidden display and moves the sliders.
  fileprivate func readHiddenSliderValues(only: Command? = nil) {
    // On menu open brightness is read even without a slider: it decides whether there should be one.
    let commands = (only.map { [$0] } ?? [Command.audioSpeakerVolume, .contrast, .brightness]).filter {
      self.sliderHandler[$0] != nil || (only == nil && $0 == .brightness && !prefs.bool(forKey: PrefKey.hideBrightness.rawValue))
    }
    guard self.isHidden, !commands.isEmpty else {
      return
    }
    DispatchQueue.global(qos: .userInitiated).async {
      var values: [Command: Float] = [:]
      for command in commands {
        if let current = self.readDDCValues(for: command, tries: 2, minReplyDelay: nil)?.current {
          values[command] = self.convDDCToValue(for: command, from: current)
          self.writeDDCQueue.async(flags: .barrier) {
            self.writeDDCLastSavedValue[command] = current
          }
        }
      }
      Self.onMainWhileMenuIsOpen {
        for (command, value) in values {
          if let only = only, Self.hiddenWriteToken[self.identifier]?[only] != nil, Self.hiddenValues[self.identifier]?[only] != value {
            os_log("%{public}@ did not take %{public}@ on this input", type: .info, self.name, String(reflecting: command))
          }
          Self.hiddenValues[self.identifier, default: [:]][command] = value
          self.sliderHandler[command]?.setValue(value, displayID: self.identifier)
        }
        if only == nil {
          Self.hiddenBrightnessRead[self.identifier] = values[.brightness] ?? 0
          Self.rebuildMenuIfNeeded()
        }
      }
    }
  }

  /// The menu's displays plus the hidden ones, in the order `sortDisplaysByFriendlyName` uses.
  static func addingHiddenDisplays(to displays: [Display]) -> [Display] {
    Self.menuHiddenState = Self.hiddenState()
    let all = displays + Self.hiddenDisplays().filter { hidden in !displays.contains { $0 === hidden } }
    return all.sorted { lhs, rhs in
      let lhsTitle = lhs.readPrefAsString(key: .friendlyName).isEmpty ? lhs.name : lhs.readPrefAsString(key: .friendlyName)
      let rhsTitle = rhs.readPrefAsString(key: .friendlyName).isEmpty ? rhs.name : rhs.readPrefAsString(key: .friendlyName)
      return lhsTitle.localizedStandardCompare(rhsTitle) == .orderedDescending
    }
  }

  /// The switch in the menu: an input, or nil for standby. Any input but this Mac's, and standby,
  /// hide the display from macOS; this Mac's input shows it again.
  func switchTo(input: UInt8?) {
    let token = Date()
    Self.lastSwitch[self.identifier] = token
    Self.switchTarget[self.identifier] = input
    if let input = input, input == self.homeInput || self.homeInput == nil {
      let wasHidden = self.isHidden
      self.unhide()
      if self.isInStandby {
        self.wake(andSelect: input)
      } else if wasHidden {
        // The Dell picks up the signal again on its own input only when asked, a moment after the Mac sends it.
        self.after(2, token: token) {
          self.selectInput(input)
        }
      } else {
        self.selectInput(input)
      }
      if wasHidden {
        self.keepInput(input, after: 7, token: token)
      }
    } else {
      if let input = input {
        if self.isInStandby {
          self.wake(andSelect: input)
        } else {
          self.selectInput(input)
        }
      } else {
        self.turnOff()
      }
      // Once the command has gone out: without a signal from the Mac the Dell looks for another input by itself.
      self.after(1, token: token) {
        self.hide()
      }
    }
    Self.rebuildMenuIfNeeded()
  }

  /// A display shown to macOS while it shows another input (after a relaunch, or switched with its own
  /// buttons) is hidden as the switch would do: otherwise windows sit on it and its sliders show and change
  /// the values saved for this Mac's input. Standby is left alone (inactivity and the OLED break use it).
  func hideIfAway(input: UInt8?, standby: Bool?) {
    guard !self.isHidden, self.isSettled, standby == false, let input = input, let home = self.homeInput, input != home,
          self.inputSources().contains(where: { $0.code == input }) else {
      return
    }
    os_log("%{public}@ shows input %{public}@, hiding it from macOS", type: .info, self.name, String(format: "%02X", input))
    Self.lastSwitch[self.identifier] = Date()
    Self.switchTarget[self.identifier] = input
    self.hide()
  }

  /// At launch: hides displays that show another input (shown again on quit or after a crash).
  static func hideDisplaysAway() {
    for display in DisplayManager.shared.getOtherDisplays() where !display.isSw() && display.supportsStandby {
      display.readInputAndPower { input, standby in
        display.hideIfAway(input: input, standby: standby)
      }
    }
  }

  /// Shows every display this app has hidden: on quit, and on launch after a crash.
  static func unhideAll() {
    var ids = Set(Self.hidden.keys)
    ids.formUnion((prefs.array(forKey: Self.hiddenKey) as? [Int] ?? []).map { CGDirectDisplayID($0) })
    Self.hidden.removeAll()
    Self.saveHidden()
    for id in ids {
      os_log("Showing display %{public}@ to macOS again", type: .info, String(id))
      _ = Self.setEnabled(id, true)
    }
  }

  private func hide() {
    guard prefs.object(forKey: Self.hideWhenAwayKey) as? Bool ?? true, !self.isHidden else {
      return
    }
    // Never hide the last screen macOS has (lid closed).
    var active = [CGDirectDisplayID](repeating: 0, count: 16)
    var count: UInt32 = 0
    guard CGGetActiveDisplayList(16, &active, &count) == .success,
          active.prefix(Int(count)).contains(where: { $0 != self.identifier }) else {
      return
    }
    Self.hidden[self.identifier] = self
    Self.saveHidden()
    // The last written values belong to this Mac's input; the other input has its own.
    self.writeDDCQueue.async(flags: .barrier) {
      self.writeDDCLastSavedValue.removeAll()
    }
    guard Self.setEnabled(self.identifier, false) else {
      Self.hidden[self.identifier] = nil
      Self.saveHidden()
      return
    }
    os_log("%{public}@ hidden from macOS while it is away", type: .info, self.name)
    Self.watchHidden()
  }

  private func unhide() {
    guard self.isHidden else {
      return
    }
    Self.hidden[self.identifier] = nil
    Self.saveHidden()
    os_log("%{public}@ shown to macOS again", type: .info, self.name)
    _ = Self.setEnabled(self.identifier, true)
  }

  private static func setEnabled(_ id: CGDirectDisplayID, _ enabled: Bool) -> Bool {
    var config: CGDisplayConfigRef?
    guard CGBeginDisplayConfiguration(&config) == .success else {
      return false
    }
    guard CGSConfigureDisplayEnabled(config, id, enabled) == .success else {
      CGCancelDisplayConfiguration(config)
      return false
    }
    return CGCompleteDisplayConfiguration(config, .forSession) == .success
  }

  /// Saved so a launch after a crash can show the displays again.
  private static func saveHidden() {
    prefs.set(Self.hidden.keys.map { Int($0) }, forKey: Self.hiddenKey)
  }

  /// While a display is hidden: when it is back on this Mac's input and on (its own input button or power
  /// button, or it went looking for a signal after the console was switched off), show it to macOS again.
  private static func watchHidden() {
    guard Self.hiddenWatch == nil else {
      return
    }
    let timer = Timer(timeInterval: 5, repeats: true) { timer in
      let displays = Self.hiddenDisplays()
      guard !displays.isEmpty else {
        timer.invalidate()
        Self.hiddenWatch = nil
        return
      }
      for display in displays where display.isSettled {
        display.readInputAndPower { input, standby in
          guard display.isHidden, display.isSettled, standby == false, let input = input, input == display.homeInput else {
            return
          }
          os_log("%{public}@ is back on this Mac's input", type: .info, display.name)
          display.unhide()
        }
      }
    }
    RunLoop.main.add(timer, forMode: .common)
    Self.hiddenWatch = timer
  }

  private static var switchTarget: [CGDirectDisplayID: UInt8?] = [:]

  /// What the switch was last set to (nil: standby) while the display is still getting there:
  /// a menu rebuilt meanwhile shows that instead of the state read before.
  var pendingSwitch: UInt8?? {
    self.isSettled ? nil : Self.switchTarget[self.identifier]
  }

  private var isSettled: Bool {
    let target = Self.switchTarget[self.identifier] ?? nil
    let wait = target != nil && target == self.homeInput ? Self.homeSettleTime : Self.settleTime
    return Date().timeIntervalSince(Self.lastSwitch[self.identifier] ?? .distantPast) > wait
  }

  /// Runs the block later unless another switch came in meanwhile; a timer in common modes,
  /// so it also fires while the menu stays open.
  private func after(_ seconds: TimeInterval, token: Date, _ block: @escaping () -> Void) {
    RunLoop.main.add(Timer(timeInterval: seconds, repeats: false) { _ in
      guard Self.lastSwitch[self.identifier] == token else {
        return
      }
      block()
    }, forMode: .common)
  }

  /// After a hidden display is shown on this Mac's input: reads the input every 5 s until `homeSettleTime`
  /// and asks again whenever it is elsewhere. While macOS sets the link up the Dell loses the Mac's signal
  /// for a moment, looks for another one and stays on the console's HDMI if that is on (2026-12-11).
  private func keepInput(_ input: UInt8, after seconds: TimeInterval, token: Date) {
    self.after(seconds, token: token) {
      self.readInputAndPower { active, standby in
        guard Self.lastSwitch[self.identifier] == token else {
          return
        }
        if standby == false, let active = active, active != input {
          os_log("%{public}@ on input %{public}@, asking for %{public}@ again", type: .info, self.name,
                 String(format: "%02X", active), String(format: "%02X", input))
          self.selectInput(input)
        }
        if Date().timeIntervalSince(token) + 5 < Self.homeSettleTime {
          self.keepInput(input, after: 5, token: token)
        }
      }
    }
  }

  /// Runs a block on the main thread even while the status menu is tracking:
  /// `DispatchQueue.main` waits until the menu closes, while the run loop's common modes keep running.
  static func onMainWhileMenuIsOpen(_ block: @escaping () -> Void) {
    CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue, block)
    CFRunLoopWakeUp(CFRunLoopGetMain())
  }

  /// One-off write that bypasses the slider de-duplication in `writeDDCValues`,
  /// so picking the same input again after a change from the monitor's own menu still works.
  private func writeDDCDirect(_ code: UInt8, _ value: UInt16) {
    DisplayManager.shared.globalDDCQueue.async(flags: .barrier) {
      if Arm64DDC.isArm64 {
        if self.arm64ddc {
          _ = Arm64DDC.write(service: self.arm64avService, command: code, value: value)
        }
      } else {
        _ = self.ddc?.write(command: code, value: value, errorRecoveryWaitTime: 2000)
      }
    }
  }

  /// DDC/CI Capabilities Request (0xF3), read in fragments until the display returns an empty one.
  private static func readCapabilities(service: IOAVService) -> String? {
    var result: [UInt8] = []
    var offset = 0
    while offset < 4096 {
      var fragment: [UInt8]?
      for _ in 0 ..< 5 {
        var packet: [UInt8] = [0x83, 0xF3, UInt8(offset >> 8), UInt8(offset & 0xFF)]
        var checksum: UInt8 = ARM64_DDC_7BIT_ADDRESS << 1 ^ ARM64_DDC_DATA_ADDRESS
        for byte in packet {
          checksum ^= byte
        }
        packet.append(checksum)
        usleep(10000)
        guard IOAVServiceWriteI2C(service, UInt32(ARM64_DDC_7BIT_ADDRESS), UInt32(ARM64_DDC_DATA_ADDRESS), &packet, UInt32(packet.count)) == 0 else {
          continue
        }
        usleep(60000)
        var reply = [UInt8](repeating: 0, count: 40)
        guard IOAVServiceReadI2C(service, UInt32(ARM64_DDC_7BIT_ADDRESS), 0, &reply, UInt32(reply.count)) == 0 else {
          continue
        }
        let length = Int(reply[1] & 0x7F)
        guard reply[1] & 0x80 != 0, length >= 3, 2 + length < reply.count, reply[2] == 0xE3,
              Int(reply[3]) << 8 | Int(reply[4]) == offset,
              Arm64DDC.checksum(chk: 0x50, data: &reply, start: 0, end: 1 + length) == reply[2 + length] else {
          continue
        }
        fragment = Array(reply[5 ..< (2 + length)])
        break
      }
      guard let data = fragment else {
        return nil
      }
      if data.isEmpty {
        break
      }
      result += data
      offset += data.count
      usleep(50000)
    }
    return String(bytes: result.filter { $0 != 0 }, encoding: .ascii)
  }
}

/// One row under a display's sliders: a single switch with the display's inputs and "Off" (standby).
final class InputPowerRow: NSView {
  private static let rows = NSHashTable<InputPowerRow>.weakObjects()
  private static let offTag = -1
  private weak var display: OtherDisplay?
  private var picker: PillSwitch?

  /// A row for the display, or nil when its capabilities are not known yet or give fewer than two states.
  static func make(for display: OtherDisplay) -> InputPowerRow? {
    display.loadCapabilitiesIfNeeded()
    var states = display.inputSources().map { (tag: Int($0.code), name: $0.name) }
    if display.supportsStandby {
      states.append((tag: Self.offTag, name: "Off"))
    }
    guard states.count > 1 else {
      return nil
    }
    let row = InputPowerRow(display: display, states: states)
    Self.rows.add(row)
    return row
  }

  /// Called when the menu opens: selects the state read from the display.
  static func refreshAll() {
    for row in Self.rows.allObjects {
      row.refresh()
    }
  }

  private init(display: OtherDisplay, states: [(tag: Int, name: String)]) {
    self.display = display
    // Same size as a slider row (SliderHandler: slider 28 pt + 14), and the pill sits where a slider bar sits.
    let width: CGFloat = 210 + (prefs.bool(forKey: PrefKey.enableSliderPercent.rawValue) ? 38 : 0)
    super.init(frame: NSRect(x: 0, y: 0, width: width, height: SliderHandler.MCSliderCell.legacyKnobHeight + 14))
    let picker = PillSwitch(frame: NSRect(x: 15.5, y: 10, width: 176, height: 21), states: states)
    picker.onChange = { [weak self] tag in
      self?.stateChanged(tag)
    }
    self.addSubview(picker)
    self.picker = picker
    self.showState()
  }

  @available(*, unavailable)
  required init?(coder _: NSCoder) {
    nil
  }

  private func refresh() {
    self.display?.readInputAndPower { [weak self] input, standby in
      self?.display?.hideIfAway(input: input, standby: standby)
      self?.showState()
      OtherDisplay.rebuildMenuIfNeeded()
      self?.display?.readHiddenSliderValues()
    }
  }

  private func showState() {
    guard let display = self.display else {
      return
    }
    if let pending = display.pendingSwitch {
      self.picker?.selectedTag = pending.map { Int($0) } ?? Self.offTag
    } else if display.isInStandby {
      self.picker?.selectedTag = Self.offTag
    } else if let input = display.lastActiveInput {
      self.picker?.selectedTag = Int(input)
    }
  }

  private func stateChanged(_ tag: Int) {
    self.display?.switchTo(input: tag == Self.offTag ? nil : UInt8(tag))
  }
}

/// A segmented switch drawn like the menu's sliders: gray pill bar, the selected segment is a white knob.
final class PillSwitch: NSView {
  private let states: [(tag: Int, name: String)]
  var onChange: ((Int) -> Void)?
  var selectedTag: Int? {
    didSet {
      self.needsDisplay = true
    }
  }

  // Colours of SliderHandler.MCSliderCell.
  private let barFillColor = NSColor.systemGray.withAlphaComponent(0.2)
  private let barStrokeColor = NSColor.systemGray.withAlphaComponent(0.5)
  private let knobFillColor = NSColor(white: 1, alpha: 1)
  private let knobStrokeColor = NSColor.systemGray.withAlphaComponent(0.5)
  private let knobShadowColor = NSColor(white: 0, alpha: 0.03)

  init(frame: NSRect, states: [(tag: Int, name: String)]) {
    self.states = states
    super.init(frame: frame)
  }

  @available(*, unavailable)
  required init?(coder _: NSCoder) {
    nil
  }

  private func segmentRect(_ index: Int) -> NSRect {
    let width = self.bounds.width / CGFloat(self.states.count)
    return NSRect(x: self.bounds.minX + width * CGFloat(index), y: self.bounds.minY, width: width, height: self.bounds.height)
  }

  override func draw(_: NSRect) {
    let rect = self.bounds.insetBy(dx: 0.5, dy: 0.5)
    let radius = rect.height / 2
    let bar = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
    self.barFillColor.setFill()
    bar.fill()
    if let index = self.states.firstIndex(where: { $0.tag == self.selectedTag }) {
      let knobRect = self.segmentRect(index).insetBy(dx: 0.5, dy: 0.5)
      for i in 1 ... 3 {
        let shadow = NSBezierPath(roundedRect: knobRect.offsetBy(dx: CGFloat(-2 * i), dy: 0), xRadius: radius, yRadius: radius)
        self.knobShadowColor.setFill()
        shadow.fill()
      }
      let knob = NSBezierPath(roundedRect: knobRect, xRadius: radius, yRadius: radius)
      self.knobFillColor.setFill()
      knob.fill()
      self.knobStrokeColor.setStroke()
      knob.stroke()
    }
    self.barStrokeColor.setStroke()
    bar.stroke()
    for (index, state) in self.states.enumerated() {
      let selected = state.tag == self.selectedTag
      let attrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 11, weight: selected ? .semibold : .regular),
        .foregroundColor: selected ? NSColor.black.withAlphaComponent(0.75) : NSColor.secondaryLabelColor,
      ]
      let title = NSAttributedString(string: state.name, attributes: attrs)
      let size = title.size()
      let segment = self.segmentRect(index)
      title.draw(at: NSPoint(x: segment.midX - size.width / 2, y: segment.midY - size.height / 2))
    }
  }

  override func mouseDown(with event: NSEvent) {
    let point = self.convert(event.locationInWindow, from: nil)
    let index = Int(point.x / (self.bounds.width / CGFloat(self.states.count)))
    // The selected segment can be clicked again: it repeats the command, e.g. hides a display that
    // shows another input but was shown to macOS again (after a relaunch).
    guard self.states.indices.contains(index) else {
      return
    }
    self.selectedTag = self.states[index].tag
    self.onChange?(self.states[index].tag)
  }
}
