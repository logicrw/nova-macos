//
//  NovaPluginsView.swift
//  Squirrel
//
//  输入法宿主进程内的无界面插件存储（NovaPluginStore）：扫描内置与用户插件、读取启用开关与声明式设置，
//  向 NovaOptions.properties 与 NovaThemes 提供当前生效的插件目录。
//  插件管理与在线市场界面位于独立伴侣应用 NovaPlugins.app（见 NovaPluginsLauncher.swift）。
//

import Combine
import Foundation

final class NovaPluginStore: ObservableObject {
  static let shared = NovaPluginStore()
  static let generationKey = "NovaPluginsGen"

  static var builtinDir: URL? { Bundle.main.sharedSupportURL?.appendingPathComponent("plugins", isDirectory: true) }
  static var userDir: URL { SquirrelApp.userDir.appendingPathComponent("plugins", isDirectory: true) }
  static var switches: NovaPluginSwitches { shared.switches }
  /// 插件列表、开关变了（导入、删除、开关）。设置里的「输入方式」按它刷新。
  static let didChange = Notification.Name("NovaPluginsChanged")
  static var novaVersion: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0" }

  /// 导入、删除或修改插件设置一次加一。设给 Rime 的会话属性 nova_plugins_gen，Lua 看到变了就热重载。
  static var generation: Int { shared.generation }

  let defaults: UserDefaults
  let builtinRoot: URL?
  let userRoot: URL
  let version: String

  var switches: NovaPluginSwitches { NovaPluginSwitches(defaults: defaults) }
  var generation: Int { defaults.integer(forKey: Self.generationKey) }
  var pluginsDir: URL { userRoot.appendingPathComponent("plugins", isDirectory: true) }

  @Published private(set) var plugins = [NovaPlugin]()

  init(defaults: UserDefaults = .standard,
       builtinDir: URL? = NovaPluginStore.builtinDir,
       userRoot: URL = SquirrelApp.userDir,
       novaVersion: String = NovaPluginStore.novaVersion) {
    self.defaults = defaults
    self.builtinRoot = builtinDir
    self.userRoot = userRoot
    self.version = novaVersion
    reload()
  }

  func reload() {
    plugins = NovaPlugins.scan(builtin: builtinRoot, user: pluginsDir, novaVersion: version)
    objectWillChange.send()
  }

  /// 能用的插件（有问题的不算），按设置里的顺序，不管开关。
  func usable(_ type: String) -> [NovaPlugin] { plugins.filter { $0.type == type && $0.usable } }

  func plugin(_ id: String, type: String) -> NovaPlugin? { usable(type).first { $0.id == id } }

  func isEnabled(_ plugin: NovaPlugin) -> Bool {
    switches.isEnabled(plugin.id, builtin: plugin.builtin, type: plugin.type)
  }

  /// 「输入方式」里列出的：能用而且开着的，外加正在用的那个（关不掉，也总要列出来）。
  func choices(_ type: String, current: String) -> [NovaPlugin] {
    usable(type).filter { isEnabled($0) || $0.id == current }
  }

  /// 正在用的插件：打法或辅助码选的就是它（换辅助码编译中时，要换成的那个也算）。
  func inUse(_ plugin: NovaPlugin) -> Bool {
    switch plugin.type {
    case "shuangpin", "table": return NovaOptions.layout == plugin.id
    case "aux": return NovaAux.scheme == plugin.id || (NovaAuxBuilder.shared.running && NovaAuxBuilder.shared.target == plugin.id)
    default: return false
    }
  }

  /// 打开或关掉一个插件。正在用的关不掉，返回 false。
  /// model 插件按 role（primary / reranker）各自单选互斥：可同时启用 1 个主模型 + 1 个重排模型。
  @discardableResult
  func setEnabled(_ plugin: NovaPlugin, _ on: Bool) -> Bool {
    if !on && inUse(plugin) { return false }
    if plugin.type == "model" && on {
      for other in plugins
        where other.type == "model" && other.modelRole == plugin.modelRole && other.id != plugin.id && isEnabled(other) {
        switches.set(other.id, false)
      }
    }
    switches.set(plugin.id, on)
    defaults.set(generation + 1, forKey: Self.generationKey)
    objectWillChange.send()
    NotificationCenter.default.post(name: Self.didChange, object: nil)
    if ["dict", "hook", "keymap", "phrase", "algebra", "model"].contains(plugin.type) {
      NotificationCenter.default.post(name: NovaOptions.changed, object: nil)
    }
    if plugin.type == "theme" {
      NovaThemes.reload()
    }
    return true
  }

  func pluginSettingValues(_ plugin: NovaPlugin) -> [String: String] {
    NovaPluginSettingsIO.load(userRoot: userRoot, pluginID: plugin.id)
  }

  func setPluginSetting(_ plugin: NovaPlugin, key: String, value: String) {
    var vals = pluginSettingValues(plugin)
    vals[key] = value
    NovaPluginSettingsIO.save(userRoot: userRoot, pluginID: plugin.id, values: vals)
    defaults.set(generation + 1, forKey: Self.generationKey)
    NotificationCenter.default.post(name: NovaOptions.changed, object: nil)
  }

  static func formatSizeMB(_ bytes: Int64) -> String {
    let mb = Double(bytes) / (1024.0 * 1024.0)
    return String(format: "%.1f MB", mb)
  }
}
