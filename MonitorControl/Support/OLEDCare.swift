//  Fork addition: OLED care.
//  The Dell S3225QC runs its Pixel Refresh (6–8 min) by itself when it goes to standby after 4 h of use;
//  a long day in front of it without a break leaves that for the night. This counts the time an OLED
//  display shows this Mac and, once it reaches 4 h, reminds to give the display a break. "Turn Off" in
//  the reminder puts the display into standby and wakes it on the first keyboard or mouse input once
//  the break is long enough for the refresh.
//  The display also goes to standby when the Mac has had no keyboard or mouse input for a while
//  (unless an app keeps the displays awake, e.g. a playing video) and wakes on the next input;
//  the Mac's own screen stays on.
//
//  Settings (defaults write io.github.revtukh.MonitorControl <key> -int <minutes>):
//  forkOLEDRefreshMinutes (240) use after which the display refreshes at its next standby,
//  forkOLEDBreakMinutes (10) standby long enough for the refresh, forkOLEDRepeatMinutes (60),
//  forkIdleOffMinutes (5, 0 = never) inactivity before the display goes to standby.

import Cocoa
import IOKit.pwr_mgt
import os.log
import UserNotifications

final class OLEDCare: NSObject, UNUserNotificationCenterDelegate {
  static let shared = OLEDCare()

  private enum Key {
    static let refreshMinutes = "forkOLEDRefreshMinutes"
    static let breakMinutes = "forkOLEDBreakMinutes"
    static let repeatMinutes = "forkOLEDRepeatMinutes"
    static let idleOffMinutes = "forkIdleOffMinutes"
    static let isOLED = "forkOLED" // + prefsId: 1 = OLED (VCP 0xB6 = 6), 0 = not
    static let use = "forkOLEDUse" // + prefsId: seconds shown since the last Pixel Refresh
    static let lastLit = "forkOLEDLastLit" // + prefsId: last check that found the display showing this Mac
  }

  private static let category = "forkOLEDBreak"
  private static let turnOffAction = "forkOLEDTurnOff"
  private static let tick: TimeInterval = 10
  private static let oledTechnology: UInt16 = 6 // MCCS display technology type

  private var timer: Timer?
  private var ticks = 0
  private var lastReminder: [String: Date] = [:]
  private var breakStart: [String: Date] = [:]
  private var idleOff: Set<String> = [] // displays put into standby for inactivity
  private var idleCheckInFlight: Set<String> = []
  private var inputWatch: Timer?
  private var oledCheckInFlight: Set<String> = []
  private var notificationsSetUp = false

  private func minutes(_ key: String, default value: Int) -> TimeInterval {
    let stored = prefs.integer(forKey: key)
    return TimeInterval(stored > 0 ? stored : value) * 60
  }

  private var refreshAfter: TimeInterval { self.minutes(Key.refreshMinutes, default: 240) }
  private var breakLength: TimeInterval { self.minutes(Key.breakMinutes, default: 10) }
  private var repeatAfter: TimeInterval { self.minutes(Key.repeatMinutes, default: 60) }

  /// Nil when switched off with 0.
  private var idleOffAfter: TimeInterval? {
    let stored = prefs.object(forKey: Key.idleOffMinutes) as? Int ?? 5
    return stored > 0 ? TimeInterval(stored) * 60 : nil
  }

  private static var secondsSinceInput: TimeInterval {
    guard let anyInput = CGEventType(rawValue: ~0) else {
      return 0
    }
    return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput)
  }

  /// An app holds the displays awake (video playback, presentations, `caffeinate -d`).
  private static var displaySleepPrevented: Bool {
    var status: Unmanaged<CFDictionary>?
    guard IOPMCopyAssertionsStatus(&status) == kIOReturnSuccess, let levels = status?.takeRetainedValue() as? [String: Int] else {
      return false
    }
    return (levels[kIOPMAssertionTypePreventUserIdleDisplaySleep] ?? 0) > 0 || (levels[kIOPMAssertionTypeNoDisplaySleep] ?? 0) > 0
  }

  func start() {
    guard self.timer == nil else {
      return
    }
    // Common modes, so the count goes on while the status menu is open.
    let timer = Timer(timeInterval: Self.tick, repeats: true) { [weak self] _ in
      self?.check()
    }
    RunLoop.main.add(timer, forMode: .common)
    self.timer = timer
  }

  // MARK: - Counting

  private func check() {
    let now = Date()
    self.ticks += 1
    for display in self.oledDisplays() {
      self.setUpNotificationsIfNeeded()
      let id = display.prefsId
      // Every 5 min: notice a power button press or an input change made in the monitor's own menu.
      if self.ticks % 30 == 0, CGDisplayIsAsleep(display.identifier) == 0 {
        display.readInputAndPower { input, standby in
          display.hideIfAway(input: input, standby: standby) // switched with the monitor's own buttons
        }
      }
      guard self.showsThisMac(display) else {
        continue
      }
      if let after = self.idleOffAfter, self.breakStart[id] == nil, Self.secondsSinceInput >= after, !Self.displaySleepPrevented {
        self.turnOffWhenIdle(display, after: after)
      }
      var use = prefs.double(forKey: Key.use + id)
      if let lastLit = prefs.object(forKey: Key.lastLit + id) as? Date {
        let gap = now.timeIntervalSince(lastLit)
        if gap >= self.breakLength {
          if use >= self.refreshAfter {
            os_log("OLED care: %{public}@ was dark for %.0f min after %.1f h, Pixel Refresh assumed", type: .info, display.name, gap / 60, use / 3600)
            use = 0
            self.lastReminder[id] = nil
          }
        } else if gap > 0, gap <= Self.tick * 2.5 {
          use += gap
        }
      }
      prefs.set(use, forKey: Key.use + id)
      prefs.set(now, forKey: Key.lastLit + id)
      if use >= self.refreshAfter, self.breakStart[id] == nil,
         now.timeIntervalSince(self.lastReminder[id] ?? .distantPast) >= self.repeatAfter {
        self.lastReminder[id] = now
        self.remind(display, use: use)
      }
    }
  }

  /// Display awake, not in standby and on this Mac's input (unknown input counts as this Mac).
  private func showsThisMac(_ display: OtherDisplay) -> Bool {
    guard CGDisplayIsAsleep(display.identifier) == 0, !display.isInStandby else {
      return false
    }
    guard let input = display.lastActiveInput, let home = display.homeInput else {
      return true
    }
    return input == home
  }

  private func oledDisplays() -> [OtherDisplay] {
    DisplayManager.shared.getOtherDisplays().filter { display in
      guard !display.isSw(), display.supportsStandby else {
        return false
      }
      switch prefs.object(forKey: Key.isOLED + display.prefsId) as? Int {
      case 1:
        return true
      case 0:
        return false
      default:
        self.checkIsOLED(display)
        return false
      }
    }
  }

  /// Reads the display technology (VCP 0xB6) once per display, if the capabilities string lists it.
  private func checkIsOLED(_ display: OtherDisplay) {
    let id = display.prefsId
    let caps = display.cachedCapabilities.uppercased()
    guard !caps.isEmpty, !self.oledCheckInFlight.contains(id) else {
      return
    }
    guard caps.range(of: "(?:^|[ (])B6(?=[ ()])", options: .regularExpression) != nil else {
      prefs.set(0, forKey: Key.isOLED + id)
      return
    }
    self.oledCheckInFlight.insert(id)
    DispatchQueue.global(qos: .utility).async {
      let technology = display.readDDCValues(for: .displayTechnologyType, tries: 3, minReplyDelay: nil)?.current
      OtherDisplay.onMainWhileMenuIsOpen {
        self.oledCheckInFlight.remove(id)
        guard let technology = technology else {
          return
        }
        let isOLED = technology & 0xFF == Self.oledTechnology
        os_log("OLED care: %{public}@ display technology %d, OLED: %{public}@", type: .info, display.name, technology, String(isOLED))
        prefs.set(isOLED ? 1 : 0, forKey: Key.isOLED + id)
      }
    }
  }

  // MARK: - Break and inactivity

  private func startBreak(displayId id: String) {
    guard let display = DisplayManager.shared.getOtherDisplays().first(where: { $0.prefsId == id }) else {
      return
    }
    os_log("OLED care: break for %{public}@", type: .info, display.name)
    self.idleOff.remove(id)
    self.breakStart[id] = Date()
    display.turnOff()
    self.watchInput()
  }

  /// Re-reads the input and power state first: the display may have been switched to another source
  /// (a console on HDMI) from its own menu since the last read.
  private func turnOffWhenIdle(_ display: OtherDisplay, after: TimeInterval) {
    let id = display.prefsId
    guard !self.idleCheckInFlight.contains(id) else {
      return
    }
    self.idleCheckInFlight.insert(id)
    display.readInputAndPower { input, standby in
      self.idleCheckInFlight.remove(id)
      guard standby == false, let input = input, input == display.homeInput, self.breakStart[id] == nil,
            Self.secondsSinceInput >= after, !Self.displaySleepPrevented else {
        return
      }
      os_log("OLED care: no input for %.0f min, %{public}@ to standby", type: .info, Self.secondsSinceInput / 60, display.name)
      self.idleOff.insert(id)
      display.setStandby(true)
      self.watchInput()
    }
  }

  /// Checks every second, while a display waits for input, whether it is time to wake it.
  private func watchInput() {
    guard self.inputWatch == nil else {
      return
    }
    let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
      self?.wakeOnInput()
    }
    RunLoop.main.add(timer, forMode: .common)
    self.inputWatch = timer
  }

  /// Inactivity standby ends on any input; a break only once it is long enough for the refresh.
  private func wakeOnInput() {
    let now = Date()
    let input = Self.secondsSinceInput < 2
    for display in DisplayManager.shared.getOtherDisplays() {
      let id = display.prefsId
      guard self.idleOff.contains(id) || self.breakStart[id] != nil else {
        continue
      }
      guard display.isInStandby else { // woken from the menu
        self.idleOff.remove(id)
        self.breakStart[id] = nil
        continue
      }
      if let start = self.breakStart[id], now.timeIntervalSince(start) < self.breakLength {
        continue
      }
      if input {
        os_log("OLED care: input, waking %{public}@", type: .info, display.name)
        self.idleOff.remove(id)
        self.breakStart[id] = nil
        display.setStandby(false)
      }
    }
    // Displays that went away are dropped too.
    let present = Set(DisplayManager.shared.getOtherDisplays().map(\.prefsId))
    self.idleOff.formIntersection(present)
    self.breakStart = self.breakStart.filter { present.contains($0.key) }
    if self.idleOff.isEmpty, self.breakStart.isEmpty {
      self.inputWatch?.invalidate()
      self.inputWatch = nil
    }
  }

  // MARK: - Notifications

  private func setUpNotificationsIfNeeded() {
    guard !self.notificationsSetUp else {
      return
    }
    self.notificationsSetUp = true
    let center = UNUserNotificationCenter.current()
    center.delegate = self
    let turnOff = UNNotificationAction(identifier: Self.turnOffAction, title: "Turn Off for \(Int(self.breakLength / 60)) min", options: [])
    center.setNotificationCategories([UNNotificationCategory(identifier: Self.category, actions: [turnOff], intentIdentifiers: [])])
    center.requestAuthorization(options: [.alert, .sound]) { granted, error in
      os_log("OLED care: notifications allowed: %{public}@ %{public}@", type: .info, String(granted), error?.localizedDescription ?? "")
    }
  }

  private func remind(_ display: OtherDisplay, use: TimeInterval) {
    let formatter = DateComponentsFormatter()
    formatter.allowedUnits = use >= 3600 ? [.hour, .minute] : [.minute]
    formatter.unitsStyle = .short
    let content = UNMutableNotificationContent()
    content.title = "Give \(display.name) a break"
    // Short enough that the action button shown on hover does not cover it.
    content.body = "On for \(formatter.string(from: use) ?? "hours") since its last Pixel Refresh. "
      + "A \(Int(self.breakLength / 60))\u{00A0}min break lets it run one."
    content.categoryIdentifier = Self.category
    content.userInfo = ["display": display.prefsId]
    os_log("OLED care: reminder for %{public}@ after %.1f h", type: .info, display.name, use / 3600)
    // The same identifier replaces the previous reminder instead of stacking them.
    UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "forkOLED-" + display.prefsId, content: content, trigger: nil))
  }

  func userNotificationCenter(_: UNUserNotificationCenter, willPresent _: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
    completionHandler([.banner, .list])
  }

  func userNotificationCenter(_: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping () -> Void) {
    if response.actionIdentifier == Self.turnOffAction, let id = response.notification.request.content.userInfo["display"] as? String {
      OtherDisplay.onMainWhileMenuIsOpen {
        self.startBreak(displayId: id)
      }
    }
    completionHandler()
  }
}
