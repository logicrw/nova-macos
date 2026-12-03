//
//  NovaPluginsLauncher.swift
//  Squirrel
//
//  独立插件中心伴侣应用（NovaSquirrel.app/Contents/Helpers/NovaPlugins.app）的启动与分布式通知联络。
//  输入法宿主进程完全不联网；所有在线市场浏览、下载校验、本地导入与插件设置界面都在 NovaPlugins.app 中运行。
//

import AppKit

enum NovaPluginsLauncher {
  static let bundleID = "im.nova.inputmethod.NovaSquirrel.Plugins"
  static let pluginsChanged = Notification.Name("NovaSquirrelPluginsChanged")
  static let pluginsImport = Notification.Name("NovaSquirrelPluginsImport")
  static let hostStateChanged = Notification.Name("NovaSquirrelHostStateChanged")

  static var appURL: URL { SquirrelApp.appDir.appending(components: "Contents", "Helpers", "NovaPlugins.app") }
  static var executable: URL { appURL.appending(components: "Contents", "MacOS", "NovaPlugins") }
  static var version: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? NovaPluginCheck.novaVersion }
  static var isInstalled: Bool { FileManager.default.isExecutableFile(atPath: executable.path) }
  static var isRunning: Bool { !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty }

  private final class ObserverBridge: NSObject {
    @objc func handlePluginsChanged(_ note: Notification) {
      let updatedID = note.userInfo?["updatedPluginID"] as? String
      DispatchQueue.main.async {
        NovaPluginStore.shared.reload()
        if NovaOptions.storedLayout != NovaOptions.layout && NovaOptions.storedLayout != NovaOptions.quanpin.id {
          NovaOptions.layout = "zrm"
        }
        if let updatedID, updatedID == NovaAux.scheme, NovaAux.scheme != NovaAux.native,
           NovaPluginStore.shared.plugin(updatedID, type: "aux") != nil {
          NovaAuxBuilder.shared.switchTo(updatedID)
        } else {
          NovaAux.ensureAvailable()
        }
        NovaThemes.reload()
        NotificationCenter.default.post(name: NovaPluginStore.didChange, object: nil)
        NotificationCenter.default.post(name: NovaOptions.changed, object: nil)
      }
    }
  }

  private static let bridge = ObserverBridge()
  private static var observing = false

  /// 打开 Nova 插件中心；已运行时切到前台，必要时通过分布式通知传递标签页与待导入包路径。
  static func open(tab: String? = nil, importing urls: [URL] = []) {
    guard isInstalled else {
      print("NovaPlugins.app not found at \(appURL.path)")
      return
    }
    if isRunning {
      if !urls.isEmpty || (tab != nil && !(tab?.isEmpty ?? true)) {
        var info = [String: Any]()
        if !urls.isEmpty { info["paths"] = urls.map(\.path) }
        if let tab, !tab.isEmpty { info["tab"] = tab }
        DistributedNotificationCenter.default().postNotificationName(
          pluginsImport, object: nil, userInfo: info, deliverImmediately: true)
      }
      NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first?.activate()
      return
    }

    var args = [String]()
    if let sharedPath = Bundle.main.sharedSupportPath {
      args += ["--shared-support", sharedPath]
    }
    args += ["--user-dir", SquirrelApp.userDir.path, "--nova-version", version]
    if let tab, !tab.isEmpty {
      args += ["--tab", tab]
    }
    for url in urls {
      args += ["--import", url.path]
    }

    let configuration = NSWorkspace.OpenConfiguration()
    configuration.arguments = args
    configuration.activates = true
    NSWorkspace.shared.openApplication(at: appURL, configuration: configuration) { _, error in
      if let error { print("open NovaPlugins: \(error.localizedDescription)") }
    }
  }

  static func postHostStateChanged() {
    DistributedNotificationCenter.default().postNotificationName(
      hostStateChanged, object: nil, userInfo: nil, deliverImmediately: true)
  }

  /// SquirrelApplicationDelegate.addObservers() 调用。
  static func observe() {
    guard !observing else { return }
    observing = true
    let distributed = DistributedNotificationCenter.default()
    distributed.addObserver(bridge,
                            selector: #selector(ObserverBridge.handlePluginsChanged(_:)),
                            name: pluginsChanged,
                            object: nil,
                            suspensionBehavior: .deliverImmediately)

    let local = NotificationCenter.default
    for name in [NovaOptions.changed, NovaAux.changed] {
      local.addObserver(forName: name, object: nil, queue: .main) { _ in
        guard isRunning else { return }
        postHostStateChanged()
      }
    }
  }
}
