//
//  NovaGuideLauncher.swift
//  Squirrel
//
//  使用引导（新手引导）的启动和联络。引导是单独的 app：NovaSquirrel.app/Contents/Helpers/NovaGuide.app，
//  源码在 NovaGuide/，内容在 nova-schema/guide/guide.json，设计见 docs/onboarding.md。
//  输入法给不了自己进程里的窗口打字，所以练习窗口放在别的进程里，系统像对别的 app 一样让 Nova 服务它。
//
//  - 装完第一次登录（--login-setup）：问引导要不要打开（--check），新装打开全部，升级只看新功能，
//    同一版本重装不打开。打开过的版本记在 NovaGuideLastVersion。
//  - 菜单栏的 Nova 菜单、设置 →「使用说明」里的「使用引导」：随时打开全部。
//  - Nova 把当前设置（打法和它的码表、辅助码、快捷键、开关）写进 guide-context.json 交给引导，
//    引导按它换算每个例子要按的键。设置变了就重写，并发 NovaSquirrelGuideContextChanged。
//  - 引导里选了打法、要打开设置的某一页：引导发分布式通知过来，这里校验后照办。
//

import AppKit

enum NovaGuideLauncher {
  /// 总开关。内容还有错误引导的地方，暂时关掉：装完不自动打开，菜单和设置里不放入口，
  /// 第一次切到 Nova 时照常弹「先选输入方式」。改好后改回 true。
  static let enabled = false
  static let bundleID = "im.nova.inputmethod.NovaSquirrel.Guide"
  static let lastVersionKey = "NovaGuideLastVersion"
  /// --login-setup 开始的时间。之后两分钟里引导随时会打开，第一次切到 Nova 时不弹选打法的设置窗口。
  static let openingKey = "NovaGuideOpening"
  static let setLayout = Notification.Name("NovaSquirrelGuideSetLayout")
  static let showSettings = Notification.Name("NovaSquirrelGuideShowSettings")
  static let contextChanged = Notification.Name("NovaSquirrelGuideContextChanged")

  static var appURL: URL { SquirrelApp.appDir.appending(components: "Contents", "Helpers", "NovaGuide.app") }
  static var executable: URL { appURL.appending(components: "Contents", "MacOS", "NovaGuide") }
  static var contextURL: URL { SquirrelApp.logDir.appending(component: "guide-context.json") }
  static var version: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0" }
  static var isInstalled: Bool { enabled && FileManager.default.isExecutableFile(atPath: executable.path) }
  static var isRunning: Bool { !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty }

  // 打开时的模式。只有 open()、afterLoginSetup 设；设置变了重写 context 时沿用文件里原来的
  // （引导可能是 --login-setup 那个进程打开的，输入法进程里这两个值是默认的）。
  private static var mode = "full"
  private static var since: String?

  /// 引导开着，或者 --login-setup 刚开始、引导马上要打开：这时不弹选打法的设置窗口（引导的第一步就是选打法）。
  static var guideOwnsFirstRun: Bool {
    guard enabled else { return false }
    if let start = UserDefaults.standard.object(forKey: openingKey) as? Date, Date().timeIntervalSince(start) < 120 {
      return true
    }
    return isRunning
  }

  /// 沿用 context 文件里现有的模式。
  private static func keepModeFromFile() {
    guard let data = try? Data(contentsOf: contextURL),
          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
    if let fileMode = json["mode"] as? String { mode = fileMode }
    since = json["since"] as? String
  }

  // MARK: context

  /// 交给引导的当前设置，格式见 docs/onboarding.md 的「运行时设置」。
  static func context() -> [String: Any] {
    let store = NovaPluginStore.shared
    let layouts: [[String: Any]] = NovaOptions.layouts.map { item in
      var entry: [String: Any] = ["id": item.id, "name": item.name, "hint": item.hint]
      // 自然码也是内置插件（plugins/zrm/keys.tsv）；全拼没有码表，按键就是拼音。
      if item.id != NovaOptions.quanpin.id,
         let plugin = store.plugin(item.id, type: "shuangpin") {
        entry["keys"] = plugin.url.appendingPathComponent("keys.tsv").path
      }
      return entry
    }
    var aux: [String: Any] = ["id": NovaAux.scheme, "name": NovaAux.name]
    if let plugin = store.plugin(NovaAux.scheme, type: "aux") {
      aux["table"] = plugin.url.appendingPathComponent("codes.tsv").path
    }
    var out: [String: Any] = [
      "mode": mode,
      "appVersion": version,
      "layout": NovaOptions.layout,
      "layoutChosen": NovaOptions.layoutChosen,
      "layouts": layouts,
      "aux": aux,
      "hotkeys": Dictionary(uniqueKeysWithValues: NovaOptions.hotkeyActions.map { ($0.id, NovaOptions.hotkey($0.id)) }),
      "options": Dictionary(uniqueKeysWithValues: NovaOptions.toggles.map { ($0.id, NovaOptions.toggle($0.id)) }),
      "novaExecutable": Bundle.main.executablePath ?? ""
    ]
    if let since { out["since"] = since }
    return out
  }

  @discardableResult
  static func writeContext() -> Bool {
    do {
      try FileManager.default.createDirectory(at: SquirrelApp.logDir, withIntermediateDirectories: true)
      let data = try JSONSerialization.data(withJSONObject: context(), options: [.prettyPrinted, .sortedKeys])
      try data.write(to: contextURL, options: .atomic)
      return true
    } catch {
      print("guide context: \(error.localizedDescription)")
      return false
    }
  }

  // MARK: 打开

  /// 菜单、设置里的「使用引导」：打开全部。已经开着就换成全部并拿到前面。
  static func open(mode: String = "full", since: String? = nil) {
    guard isInstalled else {
      print("NovaGuide.app not found at \(appURL.path)")
      return
    }
    self.mode = mode
    self.since = since
    writeContext()
    if isRunning {
      postContextChanged()
      NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first?.activate()
      return
    }
    let configuration = NSWorkspace.OpenConfiguration()
    configuration.arguments = ["--context", contextURL.path]
    configuration.activates = true
    NSWorkspace.shared.openApplication(at: appURL, configuration: configuration) { _, error in
      if let error { print("open NovaGuide: \(error.localizedDescription)") }
    }
  }

  /// 装完第一次登录时（SquirrelInstaller.loginSetup 最后调）。这时是命令行进程，没有跑 NSApplication，
  /// 所以用 /usr/bin/open 打开，等它返回。
  static func afterLoginSetup(log: (String) -> Void) {
    guard isInstalled else {
      log(enabled ? "guide: NovaGuide.app missing" : "guide: disabled")
      return
    }
    let last = UserDefaults.standard.string(forKey: lastVersionKey)
    var args = ["--check", "--app-version", version]
    if let last { args += ["--last-version", last] }
    if NovaOptions.layoutChosen { args.append("--layout-chosen") }
    guard let answer = run(executable.path, args) else {
      log("guide: --check failed")
      return
    }
    UserDefaults.standard.set(version, forKey: lastVersionKey)
    let parts = answer.split(separator: " ").map(String.init)
    log("guide: last=\(last ?? "-") chosen=\(NovaOptions.layoutChosen) -> \(answer)")
    guard let first = parts.first, first == "full" || first == "whatsnew" else { return }
    mode = first
    since = parts.count > 1 ? parts[1] : nil
    guard writeContext() else { return }
    _ = run("/usr/bin/open", [appURL.path, "--args", "--context", contextURL.path])
  }

  private static func run(_ path: String, _ args: [String]) -> String? {
    let task = Process()
    task.executableURL = URL(fileURLWithPath: path)
    task.arguments = args
    let pipe = Pipe()
    task.standardOutput = pipe
    task.standardError = FileHandle.nullDevice
    guard (try? task.run()) != nil else { return nil }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    task.waitUntilExit()
    guard task.terminationStatus == 0 else { return nil }
    return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
  }

  // MARK: 联络（输入法进程里）

  static func postContextChanged() {
    DistributedNotificationCenter.default().postNotificationName(contextChanged, object: nil, userInfo: nil,
                                                                 deliverImmediately: true)
  }

  /// SquirrelApplicationDelegate.addObservers 调。
  static func observe() {
    let distributed = DistributedNotificationCenter.default()
    distributed.addObserver(forName: setLayout, object: nil, queue: .main) { note in
      // 任何程序都能发这个通知，只认设置里本来就列着的打法。
      guard let id = note.userInfo?["layout"] as? String,
            NovaOptions.layouts.contains(where: { $0.id == id }) else { return }
      NovaOptions.layout = id
    }
    distributed.addObserver(forName: showSettings, object: nil, queue: .main) { note in
      let tabName = note.userInfo?["tab"] as? String ?? ""
      if tabName == "plugins" {
        NovaPluginsLauncher.open()
        return
      }
      let tabs: [String: NovaSettingsWindow.Tab] = ["layout": .layout, "options": .options, "appearance": .appearance,
                                                   "help": .help, "advanced": .advanced, "about": .about]
      NovaSettingsWindow.shared.show(tab: tabs[tabName] ?? .layout)
    }
    // 引导开着时设置变了：重写 context，引导按新的打法、快捷键重新换算例子。
    let local = NotificationCenter.default
    for name in [NovaOptions.changed, NovaPluginStore.didChange, NovaAux.changed] {
      local.addObserver(forName: name, object: nil, queue: .main) { _ in
        guard isRunning else { return }
        keepModeFromFile()
        guard writeContext() else { return }
        postContextChanged()
      }
    }
  }
}
