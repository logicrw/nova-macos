//
//  SquirrelApplicationDelegate.swift
//  Squirrel
//
//  Created by Leo Liu on 5/6/24.
//

import UserNotifications
import AppKit
import InputMethodKit

final class SquirrelApplicationDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
  static let rimeWikiURL = URL(string: "https://github.com/rime/home/wiki")!
  static let notificationIdentifier = "SquirrelNotification"

  let rimeAPI: RimeApi_stdbool = rime_get_api_stdbool().pointee
  var config: SquirrelConfig?
  var panel: NovaPanel?
  var enableNotifications = false
  // 方案或 default.yaml 里配置的 ascii_composer/switch_key/Shift_L（nova-macos#38）。
  private(set) var leftShiftSwitchKey: String?
  // 用户最后一次自己选的输入法。锁屏期间系统强切 ABC 不算，解锁后靠它切回 Nova。
  private var lastUserInputSourceID = SquirrelInstaller.currentInputSourceID() ?? ""
  // 正在锁屏：输入控制器透传按键，避免未启用 ABC 时锁屏密码框吞字（nova-macos#43）。
  private(set) var isScreenLocked = false
  // 锁屏及解锁后 1 秒内忽略输入法切换通知，避免系统强切 ABC 覆盖 lastUserInputSourceID。
  private var ignoreInputSourceChange = false
  func applicationWillFinishLaunching(_ notification: Notification) {
    panel = NovaPanel()
    addObservers()
  }

  // 双击 .novaplugin（Info.plist 里登记的 im.nova.plugin 类型）：交由 NovaPlugins.app 打开并校验导入。
  func application(_ application: NSApplication, open urls: [URL]) {
    let plugins = urls.filter { ["novaplugin", "zip"].contains($0.pathExtension.lowercased()) || $0.hasDirectoryPath }
    guard !plugins.isEmpty else { return }
    NovaPluginsLauncher.open(importing: plugins)
  }

  func applicationWillTerminate(_ notification: Notification) {
    // swiftlint:disable:next notification_center_detachment
    NotificationCenter.default.removeObserver(self)
    DistributedNotificationCenter.default().removeObserver(self)
    panel?.hide()
  }

  func deploy() {
    print("Start maintenance...")
    self.shutdownRime()
    self.startRime(fullCheck: true)
    self.loadSettings()
  }

  func syncUserData() {
    print("Sync user data")
    _ = rimeAPI.sync_user_data()
  }

  func openLogFolder() {
    NSWorkspace.shared.open(SquirrelApp.logDir)
  }

  func openRimeFolder() {
    NSWorkspace.shared.open(SquirrelApp.userDir)
  }

  func openWiki() {
    NSWorkspace.shared.open(Self.rimeWikiURL)
  }

  static func showMessage(msgText: String?) {
    let center = UNUserNotificationCenter.current()
    center.requestAuthorization(options: [.alert, .provisional]) { _, error in
      if let error = error {
        print("User notification authorization error: \(error.localizedDescription)")
      }
    }
    center.getNotificationSettings { settings in
      if (settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional) && settings.alertSetting == .enabled {
        let content = UNMutableNotificationContent()
        content.title = NSLocalizedString("Squirrel", comment: "")
        if let msgText = msgText {
          content.subtitle = msgText
        }
        content.interruptionLevel = .active
        let request = UNNotificationRequest(identifier: Self.notificationIdentifier, content: content, trigger: nil)
        center.add(request) { error in
          if let error = error {
            print("User notification request error: \(error.localizedDescription)")
          }
        }
      }
    }
  }

  func setupRime() {
    createDirIfNotExist(path: SquirrelApp.userDir)
    createDirIfNotExist(path: SquirrelApp.logDir)
    // swiftlint:disable identifier_name
    let notification_handler: @convention(c) (UnsafeMutableRawPointer?, RimeSessionId, UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Void = notificationHandler
    let context_object = Unmanaged.passUnretained(self).toOpaque()
    // swiftlint:enable identifier_name
    rimeAPI.set_notification_handler(notification_handler, context_object)

    var squirrelTraits = RimeTraits.rimeStructInit()
    squirrelTraits.setCString(Bundle.main.sharedSupportPath!, to: \.shared_data_dir)
    squirrelTraits.setCString(SquirrelApp.userDir.path(), to: \.user_data_dir)
    squirrelTraits.setCString(SquirrelApp.logDir.path(), to: \.log_dir)
    squirrelTraits.setCString("Squirrel", to: \.distribution_code_name)
    squirrelTraits.setCString("Nova 星语", to: \.distribution_name)
    squirrelTraits.setCString(Bundle.main.object(forInfoDictionaryKey: kCFBundleVersionKey as String) as! String, to: \.distribution_version)
    squirrelTraits.setCString("rime.squirrel", to: \.app_name)
    rimeAPI.setup(&squirrelTraits)
  }

  func startRime(fullCheck: Bool) {
    print("Initializing la rime...")
    rimeAPI.initialize(nil)
    // check for configuration updates
    if rimeAPI.start_maintenance(fullCheck) {
      // update squirrel config
      // print("[DEBUG] maintenance suceeds")
      _ = rimeAPI.deploy_config_file("squirrel.yaml", "config_version")
    } else {
      // print("[DEBUG] maintenance fails")
    }
  }

  func loadSettings() {
    leftShiftSwitchKey = loadDefaultLeftShiftSwitchKey()
    config = SquirrelConfig()
    if !config!.openBaseConfig() {
      return
    }

    enableNotifications = config!.getString("show_notifications_when") != "never"
    if let panel = panel, let config = self.config {
      panel.load(config: config)
    }
  }

  func loadSettings(for schemaID: String) {
    if schemaID.count == 0 || schemaID.first == "." {
      return
    }
    let schema = SquirrelConfig()
    if let panel = panel, let config = self.config {
      if schema.open(schemaID: schemaID, baseConfig: config) {
        leftShiftSwitchKey = schema.getString("ascii_composer/switch_key/Shift_L") ?? loadDefaultLeftShiftSwitchKey()
        if schema.has(section: "style") {
          panel.load(config: schema)
        } else {
          panel.load(config: config)
        }
      } else {
        leftShiftSwitchKey = loadDefaultLeftShiftSwitchKey()
        panel.load(config: config)
      }
    }
    schema.close()
  }

  // 读取 default.yaml（含 default.custom.yaml）里的 ascii_composer/switch_key/Shift_L。
  private func loadDefaultLeftShiftSwitchKey() -> String? {
    var defaultConfig = RimeConfig()
    guard rimeAPI.config_open("default", &defaultConfig) else { return nil }
    defer { _ = rimeAPI.config_close(&defaultConfig) }
    return rimeAPI.config_get_cstring(&defaultConfig, "ascii_composer/switch_key/Shift_L").map { String(cString: $0) }
  }

  // prevent freezing the system
  func problematicLaunchDetected() -> Bool {
    var detected = false
    // 文件名不和官方版共用：两个都没进沙盒，临时目录是同一个，2 秒内先后启动会被对方的记录误判成崩溃重启。
    let logFile = FileManager.default.temporaryDirectory.appendingPathComponent("nova_squirrel_launch.json", conformingTo: .json)
    // print("[DEBUG] archive: \(logFile)")
    do {
      let archive = try Data(contentsOf: logFile, options: [.uncached])
      let decoder = JSONDecoder()
      decoder.dateDecodingStrategy = .millisecondsSince1970
      let previousLaunch = try decoder.decode(Date.self, from: archive)
      if previousLaunch.timeIntervalSinceNow >= -2 {
        detected = true
      }
    } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {

    } catch {
      print("Error occurred during processing launch time archive: \(error.localizedDescription)")
      return detected
    }
    do {
      let encoder = JSONEncoder()
      encoder.dateEncodingStrategy = .millisecondsSince1970
      let record = try encoder.encode(Date.now)
      try record.write(to: logFile)
    } catch {
      print("Error occurred during saving launch time to archive: \(error.localizedDescription)")
    }
    return detected
  }

  // add an awakeFromNib item so that we can set the action method.  Note that
  // any menuItems without an action will be disabled when displayed in the Text
  // Input Menu.
  func addObservers() {
    let center = NSWorkspace.shared.notificationCenter
    center.addObserver(forName: NSWorkspace.willPowerOffNotification, object: nil, queue: nil, using: workspaceWillPowerOff)

    let notifCenter = DistributedNotificationCenter.default()
    notifCenter.addObserver(forName: .init("NovaSquirrelReloadNotification"), object: nil, queue: nil, using: rimeNeedsReload)
    notifCenter.addObserver(forName: .init("NovaSquirrelSyncNotification"), object: nil, queue: nil, using: rimeNeedsSync)
    // 输入法切换通知要立即送达：Nova 是后台程序，默认挂起期间收不到分布式通知。
    notifCenter.addObserver(self, selector: #selector(inputSourceChanged(_:)),
                            name: .init(kTISNotifySelectedKeyboardInputSourceChanged as String),
                            object: nil, suspensionBehavior: .deliverImmediately)
    notifCenter.addObserver(self, selector: #selector(screenLocked(_:)),
                            name: .init("com.apple.screenIsLocked"),
                            object: nil, suspensionBehavior: .deliverImmediately)
    notifCenter.addObserver(self, selector: #selector(screenUnlocked(_:)),
                            name: .init("com.apple.screenIsUnlocked"),
                            object: nil, suspensionBehavior: .deliverImmediately)
    // Squirrel --quit 发来的退出请求，见 Main.swift。
    notifCenter.addObserver(self, selector: #selector(quitRequested(_:)),
                            name: .init("NovaSquirrelQuitNotification"),
                            object: nil, suspensionBehavior: .deliverImmediately)
    // 使用引导（NovaGuide.app）发来的：选了打法、打开设置的某一页。
    NovaGuideLauncher.observe()
    // 插件中心（NovaPlugins.app）发来的：导入、卸载、开关或插件设置变化。
    NovaPluginsLauncher.observe()
  }

  @objc func quitRequested(_: Notification) {
    DispatchQueue.main.async { NSApp.terminate(nil) }
  }

  @objc func inputSourceChanged(_: Notification) {
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.finalizeStrandedComposition()
      // 锁屏界面和密码框会强切 ABC，这种切换不是用户选的，不记。
      if !self.ignoreInputSourceChange && !IsSecureEventInputEnabled() {
        self.lastUserInputSourceID = SquirrelInstaller.currentInputSourceID() ?? ""
      }
    }
  }

  @objc func screenLocked(_: Notification) {
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.isScreenLocked = true
      self.ignoreInputSourceChange = true
      self.panel?.inputController?.clearForLockScreen()
    }
  }

  // 锁屏时系统切到 ABC，解锁后不会切回来。锁屏前用的是 Nova、解锁后停在 ABC，就切回 Nova。
  // 解锁立即恢复按键处理，但等 1 秒再恢复记录 lastUserInputSourceID（解锁后系统还会发几次切换通知）。
  @objc func screenUnlocked(_: Notification) {
    DispatchQueue.main.async { [weak self] in
      self?.isScreenLocked = false
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
      guard let self else { return }
      self.ignoreInputSourceChange = false
      let current = SquirrelInstaller.currentInputSourceID() ?? ""
      guard current == "com.apple.keylayout.ABC",
            let mode = SquirrelInstaller.InputMode(rawValue: self.lastUserInputSourceID) else { return }
      SquirrelInstaller().select(mode: mode)
    }
  }

  // macOS 26 起，别的程序用 TISSelectInputSource() 切走输入法时（比如系统按窗口自动切换输入法），
  // 不会调 deactivateServer：没上屏的内容留在 Rime 里，候选面板也留在屏幕上。
  // 切换通知还会发，这里补做一次 deactivateServer。从菜单栏手动切换时系统已经调过，这里什么也不做。
  func finalizeStrandedComposition() {
    let currentInputSourceID = SquirrelInstaller.currentInputSourceID() ?? ""
    guard !currentInputSourceID.hasPrefix("im.nova.inputmethod.NovaSquirrel") else { return }
    if let inputController = panel?.inputController {
      inputController.deactivateServer(inputController.client())
    }
  }

  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    print("Squirrel is quitting.")
    rimeAPI.cleanup_all_sessions()
    return .terminateNow
  }

}

private func notificationHandler(contextObject: UnsafeMutableRawPointer?, sessionId: RimeSessionId, messageTypeC: UnsafePointer<CChar>?, messageValueC: UnsafePointer<CChar>?) {
  let delegate: SquirrelApplicationDelegate = Unmanaged<SquirrelApplicationDelegate>.fromOpaque(contextObject!).takeUnretainedValue()

  let messageType = messageTypeC.map { String(cString: $0) }
  let messageValue = messageValueC.map { String(cString: $0) }
  if messageType == "deploy" {
    switch messageValue {
    case "start":
      SquirrelApplicationDelegate.showMessage(msgText: NSLocalizedString("deploy_start", comment: ""))
    case "success":
      SquirrelApplicationDelegate.showMessage(msgText: NSLocalizedString("deploy_success", comment: ""))
    case "failure":
      SquirrelApplicationDelegate.showMessage(msgText: NSLocalizedString("deploy_failure", comment: ""))
    default:
      break
    }
    return
  }
  // off
  if !delegate.enableNotifications {
    return
  }

  if messageType == "schema" {
    // 只有 Nova 一个方案：不报方案名，报当前是中文还是英文。
    let label = delegate.rimeAPI.get_option(sessionId, "ascii_mode") ? "英" : "中"
    delegate.showStatusMessage(msgTextLong: label, msgTextShort: label)
    return
  } else if messageType == "option" {
    let state = messageValue?.first != "!"
    let optionName = if state {
      messageValue
    } else {
      String(messageValue![messageValue!.index(after: messageValue!.startIndex)...])
    }
    if let optionName = optionName {
      optionName.withCString { name in
        let stateLabelLong = delegate.rimeAPI.get_state_label_abbreviated(sessionId, name, state, false)
        let stateLabelShort = delegate.rimeAPI.get_state_label_abbreviated(sessionId, name, state, true)
        let longLabel = stateLabelLong.str.map { String(cString: $0) }
        let shortLabel = stateLabelShort.str.map { String(cString: $0) }
        delegate.showStatusMessage(msgTextLong: longLabel, msgTextShort: shortLabel)
      }
    }
  }
}

private extension SquirrelApplicationDelegate {
  func showStatusMessage(msgTextLong: String?, msgTextShort: String?) {
    if !(msgTextLong ?? "").isEmpty || !(msgTextShort ?? "").isEmpty {
      panel?.updateStatus(long: msgTextLong ?? "", short: msgTextShort ?? "")
    }
  }

  func shutdownRime() {
    config?.close()
    rimeAPI.finalize()
  }

  func workspaceWillPowerOff(_: Notification) {
    print("Finalizing before logging out.")
    self.shutdownRime()
  }

  func rimeNeedsReload(_: Notification) {
    print("Reloading rime on demand.")
    self.deploy()
  }

  func rimeNeedsSync(_: Notification) {
    print("Sync rime on demand.")
    self.syncUserData()
  }

  func createDirIfNotExist(path: URL) {
    let fileManager = FileManager.default
    if !fileManager.fileExists(atPath: path.path()) {
      do {
        try fileManager.createDirectory(at: path, withIntermediateDirectories: true)
      } catch {
        print("Error creating user data directory: \(path.path())")
      }
    }
  }
}

extension NSApplication {
  var squirrelAppDelegate: SquirrelApplicationDelegate {
    self.delegate as! SquirrelApplicationDelegate
  }
}
