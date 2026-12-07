//
//  PluginsModel.swift
//  NovaPlugins
//
//  Nova 插件中心核心状态管理：启动参数解析、已安装插件扫描、开关与声明式设置读写、
//  在线市场一键安装/更新、本地 .novaplugin 导入以及与宿主进程的分布式通知同步。
//

import AppKit
import Combine

struct PluginCenterConfig {
  let sharedSupportURL: URL
  let userRootURL: URL
  let novaVersion: String
  var initialTab: String
  var initialImports: [URL]

  static func parse(_ args: [String], defaults: UserDefaults) -> PluginCenterConfig {
    var sharedPath: String?
    var userPath: String?
    var version: String?
    var tab = "installed"
    var imports = [URL]()

    var i = 1
    while i < args.count {
      let arg = args[i]
      switch arg {
      case "--shared-support" where i + 1 < args.count:
        sharedPath = args[i + 1]
        i += 2
      case "--user-dir" where i + 1 < args.count:
        userPath = args[i + 1]
        i += 2
      case "--nova-version" where i + 1 < args.count:
        version = args[i + 1]
        i += 2
      case "--tab" where i + 1 < args.count:
        tab = args[i + 1]
        i += 2
      case "--import" where i + 1 < args.count:
        imports.append(URL(fileURLWithPath: args[i + 1]))
        i += 2
      default:
        if !arg.hasPrefix("-"),
           arg.lowercased().hasSuffix(".novaplugin") || arg.lowercased().hasSuffix(".zip")
           || NovaDictImporter.isRawDictFile(URL(fileURLWithPath: arg)) {
          imports.append(URL(fileURLWithPath: arg))
        }
        i += 1
      }
    }

    // 未通过命令行参数传入时（例如在访达中直接双击 NovaPlugins.app 或 .novaplugin）：
    // NovaPlugins.app 位于 <NovaSquirrel.app>/Contents/Helpers/NovaPlugins.app。
    let resolvedShared: URL = if let sharedPath, !sharedPath.isEmpty {
      URL(fileURLWithPath: sharedPath, isDirectory: true)
    } else {
      Bundle.main.bundleURL
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("SharedSupport", isDirectory: true)
    }

    let resolvedUser: URL = if let userPath, !userPath.isEmpty {
      URL(fileURLWithPath: userPath, isDirectory: true)
    } else if let customDir = defaults.string(forKey: "NovaUserDir"), !customDir.isEmpty {
      URL(fileURLWithPath: customDir, isDirectory: true)
    } else if let pwuid = getpwuid(getuid()) {
      URL(fileURLWithFileSystemRepresentation: pwuid.pointee.pw_dir, isDirectory: true, relativeTo: nil)
        .appendingPathComponent("Library/NovaSquirrel", isDirectory: true)
    } else {
      FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/NovaSquirrel", isDirectory: true)
    }

    let resolvedVersion = version
      ?? (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String)
      ?? NovaPluginCheck.novaVersion

    return PluginCenterConfig(
      sharedSupportURL: resolvedShared,
      userRootURL: resolvedUser,
      novaVersion: resolvedVersion,
      initialTab: tab,
      initialImports: imports
    )
  }
}

final class PluginCenterStore: ObservableObject, @unchecked Sendable {
  static let suiteName = "im.nova.inputmethod.NovaSquirrel"
  static let generationKey = "NovaPluginsGen"
  static let pluginsChangedNote = Notification.Name("NovaSquirrelPluginsChanged")
  static let pluginsImportNote = Notification.Name("NovaSquirrelPluginsImport")
  static let hostStateChangedNote = Notification.Name("NovaSquirrelHostStateChanged")

  enum Tab: Int {
    case installed = 0
    case market = 1
  }

  let defaults: UserDefaults
  let config: PluginCenterConfig
  let marketClient: MarketplaceClient

  var builtinDir: URL { config.sharedSupportURL.appendingPathComponent("plugins", isDirectory: true) }
  var userPluginsDir: URL { config.userRootURL.appendingPathComponent("plugins", isDirectory: true) }
  var switches: NovaPluginSwitches { NovaPluginSwitches(defaults: defaults) }

  @Published var activeTab: Tab = .installed
  @Published private(set) var installedPlugins = [NovaPlugin]()
  @Published private(set) var marketPlugins = [MarketPlugin]()
  @Published private(set) var marketUpdatedAt = ""
  @Published private(set) var marketLoading = false
  @Published private(set) var marketError: String?

  @Published private(set) var downloadingProgress = [String: Double]()
  @Published private(set) var localImporting = false
  @Published var statusMessage: String?
  @Published var statusIsError = false
  @Published var focusPluginID: String?

  weak var hostWindow: NSWindow?

  private let workQueue = DispatchQueue(label: "im.nova.plugins.center", qos: .userInitiated)
  private var pendingLocalImports = [URL]()
  private var cachedSyllables: [String: String]?
  private var didLoadSyllables = false

  init(config: PluginCenterConfig, defaults: UserDefaults) {
    self.config = config
    self.defaults = defaults
    self.marketClient = MarketplaceClient(defaults: defaults)
    if config.initialTab == "market" {
      self.activeTab = .market
    }
    reloadInstalled()
  }

  // MARK: - 宿主状态与版本对比

  var activeLayoutID: String {
    CFPreferencesAppSynchronize(Self.suiteName as CFString)
    return defaults.string(forKey: "NovaLayout") ?? "zrm"
  }

  var activeAuxID: String {
    CFPreferencesAppSynchronize(Self.suiteName as CFString)
    return defaults.string(forKey: "NovaAux") ?? "aux-zrm"
  }

  func reloadFromHostState() {
    CFPreferencesAppSynchronize(Self.suiteName as CFString)
    reloadInstalled()
  }

  func reloadInstalled() {
    installedPlugins = NovaPlugins.scan(
      builtin: builtinDir,
      user: userPluginsDir,
      novaVersion: config.novaVersion
    )
    objectWillChange.send()
  }

  func isEnabled(_ plugin: NovaPlugin) -> Bool {
    switches.isEnabled(plugin.id, builtin: plugin.builtin, type: plugin.type)
  }

  func inUse(_ plugin: NovaPlugin) -> Bool {
    guard plugin.usable else { return false }
    switch plugin.type {
    case "shuangpin", "table":
      return activeLayoutID == plugin.id
    case "aux":
      return activeAuxID == plugin.id
    default:
      return false
    }
  }

  func installedPlugin(id: String) -> NovaPlugin? {
    installedPlugins.first { $0.id == id && $0.usable } ?? installedPlugins.first { $0.id == id }
  }

  static func isNewerVersion(_ candidate: String, than current: String) -> Bool {
    let a = NovaPluginCheck.versionTuple(current)
    let b = NovaPluginCheck.versionTuple(candidate)
    if a.isEmpty || b.isEmpty { return candidate != current && !candidate.isEmpty }
    let n = max(a.count, b.count)
    for idx in 0..<n {
      let va = idx < a.count ? a[idx] : 0
      let vb = idx < b.count ? b[idx] : 0
      if va != vb { return va < vb }
    }
    return false
  }

  func isCompatible(_ entry: MarketPlugin) -> Bool {
    guard !entry.minNovaVersion.isEmpty else { return true }
    return !Self.isNewerVersion(entry.minNovaVersion, than: config.novaVersion)
  }

  /// 已安装的用户插件在市场中有更新版本时返回对应 MarketPlugin。
  func availableUpdate(for plugin: NovaPlugin) -> MarketPlugin? {
    guard !plugin.builtin,
          let market = marketPlugins.first(where: { $0.id == plugin.id }),
          Self.isNewerVersion(market.version, than: plugin.version),
          isCompatible(market) else {
      return nil
    }
    return market
  }

  var updatableCount: Int {
    installedPlugins.reduce(0) { $0 + (availableUpdate(for: $1) != nil ? 1 : 0) }
  }

  // MARK: - 通知宿主进程

  private func bumpGenerationAndNotify(updatedPluginID: String? = nil) {
    let nextGen = defaults.integer(forKey: Self.generationKey) + 1
    defaults.set(nextGen, forKey: Self.generationKey)
    defaults.synchronize()
    CFPreferencesAppSynchronize(Self.suiteName as CFString)

    var info = [String: String]()
    if let updatedPluginID {
      info["updatedPluginID"] = updatedPluginID
    }
    DistributedNotificationCenter.default().postNotificationName(
      Self.pluginsChangedNote,
      object: nil,
      userInfo: info.isEmpty ? nil : info,
      deliverImmediately: true
    )
  }

  // MARK: - 开关与设置

  @discardableResult
  func setEnabled(_ plugin: NovaPlugin, _ on: Bool) -> Bool {
    if !on && inUse(plugin) { return false }
    if plugin.type == "model" && on {
      for other in installedPlugins
        where other.type == "model" && other.modelRole == plugin.modelRole && other.id != plugin.id && isEnabled(other) {
        switches.set(other.id, false)
      }
    }
    switches.set(plugin.id, on)
    bumpGenerationAndNotify()
    objectWillChange.send()
    return true
  }

  func settingValues(for plugin: NovaPlugin) -> [String: String] {
    NovaPluginSettingsIO.load(userRoot: config.userRootURL, pluginID: plugin.id)
  }

  func updateSetting(for plugin: NovaPlugin, key: String, value: String) {
    var vals = settingValues(for: plugin)
    vals[key] = value
    NovaPluginSettingsIO.save(userRoot: config.userRootURL, pluginID: plugin.id, values: vals)
    bumpGenerationAndNotify()
  }

  // MARK: - 在线市场拉取与安装

  func refreshMarket() {
    guard !marketLoading else { return }
    marketLoading = true
    marketError = nil
    Task {
      do {
        let (reg, _) = try await marketClient.fetchRegistry()
        await MainActor.run {
          self.marketPlugins = reg.plugins
          self.marketUpdatedAt = reg.updatedAt
          self.marketLoading = false
          self.marketError = nil
        }
      } catch {
        await MainActor.run {
          self.marketLoading = false
          self.marketError = error.localizedDescription
        }
      }
    }
  }

  func installFromMarket(_ entry: MarketPlugin) {
    guard downloadingProgress[entry.id] == nil else { return }
    downloadingProgress[entry.id] = 0.01
    statusMessage = "正在下载「\(entry.name)」v\(entry.version)…"
    statusIsError = false

    let version = config.novaVersion
    let client = marketClient

    Task {
      do {
        let pkgURL = try await client.downloadVerifiedPackage(entry: entry, novaVersion: version) { frac in
          DispatchQueue.main.async {
            self.downloadingProgress[entry.id] = frac
          }
        }
        await MainActor.run {
          self.stageAndCommitPackage(
            from: pkgURL,
            cleanupDir: pkgURL.deletingLastPathComponent(),
            fromMarket: true
          ) {
            self.downloadingProgress.removeValue(forKey: entry.id)
          }
        }
      } catch {
        await MainActor.run {
          self.downloadingProgress.removeValue(forKey: entry.id)
          self.statusMessage = error.localizedDescription
          self.statusIsError = true
        }
      }
    }
  }

  // MARK: - 本地导入与卸载

  func enqueueImports(_ urls: [URL]) {
    let valid = urls.filter {
      let ext = $0.pathExtension.lowercased()
      return ext == "novaplugin" || ext == "zip" || $0.hasDirectoryPath || NovaDictImporter.isRawDictFile($0)
    }
    guard !valid.isEmpty else { return }
    pendingLocalImports.append(contentsOf: valid)
    if !localImporting {
      processNextLocalImport()
    }
  }

  private func processNextLocalImport() {
    guard !pendingLocalImports.isEmpty else {
      localImporting = false
      return
    }
    localImporting = true
    let nextURL = pendingLocalImports.removeFirst()
    stageAndCommitPackage(from: nextURL, cleanupDir: nil, fromMarket: false) { [weak self] in
      self?.processNextLocalImport()
    }
  }

  private func loadSyllables() -> [String: String]? {
    if !didLoadSyllables {
      didLoadSyllables = true
      let url = config.sharedSupportURL.appendingPathComponent("nova_quanpin.txt")
      cachedSyllables = NovaPlugins.loadSyllables(url)
    }
    return cachedSyllables
  }

  private func loadBaseChars() -> NovaBaseChars? {
    let url = config.sharedSupportURL
      .appendingPathComponent("nova_aux", isDirectory: true)
      .appendingPathComponent("nova_wx.base.xz")
    guard let packed = try? Data(contentsOf: url),
          let base = try? (packed as NSData).decompressed(using: .lzma) as Data else { return nil }
    return NovaBaseChars(base: base)
  }

  private func stageAndCommitPackage(from sourceURL: URL, cleanupDir: URL?, fromMarket: Bool,
                                     completion: @escaping () -> Void) {
    let builtins = installedPlugins.filter(\.builtin)
    let version = config.novaVersion
    let wasUserInstalled = installedPlugins.contains { !$0.builtin && $0.usable && $0.id == sourceURL.deletingPathExtension().lastPathComponent }

    workQueue.async { [weak self] in
      guard let self else { return }
      let syllables = self.loadSyllables()
      var convertedTempRoot: URL?
      let stageResult = Result { () -> NovaPlugins.StagedImport in
        var effectiveSource = sourceURL
        if NovaDictImporter.isRawDictFile(sourceURL) {
          let conv = try NovaDictImporter.convertToPluginFolder(from: sourceURL, syllables: syllables)
          convertedTempRoot = conv.tempRoot
          effectiveSource = conv.pluginDir
        }
        return try NovaPlugins.stageImport(
          from: effectiveSource,
          builtins: builtins,
          syllables: syllables,
          base: self.loadBaseChars,
          novaVersion: version
        )
      }
      if let convertedTempRoot {
        try? FileManager.default.removeItem(at: convertedTempRoot)
      }
      if let cleanupDir {
        try? FileManager.default.removeItem(at: cleanupDir)
      }

      DispatchQueue.main.async {
        switch stageResult {
        case .success(let staged):
          let isUpdate = wasUserInstalled || self.installedPlugins.contains { !$0.builtin && $0.id == staged.id }
          if staged.type == "model" {
            self.confirmModelImport(staged, isUpdate: isUpdate, fromMarket: fromMarket, completion: completion)
          } else {
            self.commitStaged(staged, isUpdate: isUpdate, fromMarket: fromMarket, completion: completion)
          }
        case .failure(let error):
          self.statusMessage = "未安装 \(sourceURL.lastPathComponent)：\n\(error.localizedDescription)"
          self.statusIsError = true
          completion()
        }
      }
    }
  }

  private func confirmModelImport(_ staged: NovaPlugins.StagedImport, isUpdate: Bool, fromMarket: Bool,
                                  completion: @escaping () -> Void) {
    let sizeText = Self.formatBytes(staged.modelSizeBytes)
    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.messageText = "安装语言模型插件"
    alert.informativeText = """
    请确认该模型来自可信来源：

    · 模型文件由引擎直接加载运行，体积较大时可能增加内存占用与响应延迟。
    · 安装完成后模型默认保持停用（更新除外），可在「已安装」列表中手动开启。

    名称：\(staged.name)  作者：\(staged.author)  许可：\(staged.license)  大小：\(sizeText)
    """
    let proceed = alert.addButton(withTitle: "确认安装")
    proceed.keyEquivalent = ""
    let cancel = alert.addButton(withTitle: "取消")
    cancel.keyEquivalent = "\u{1b}"

    let handler: (NSApplication.ModalResponse) -> Void = { [weak self] resp in
      guard let self else { return }
      if resp == .alertFirstButtonReturn {
        self.commitStaged(staged, isUpdate: isUpdate, fromMarket: fromMarket, completion: completion)
      } else {
        self.statusMessage = "已取消安装「\(staged.name)」。"
        self.statusIsError = false
        completion()
      }
    }

    if let window = hostWindow {
      alert.beginSheetModal(for: window, completionHandler: handler)
    } else {
      handler(alert.runModal())
    }
  }

  private func commitStaged(_ staged: NovaPlugins.StagedImport, isUpdate: Bool, fromMarket: Bool,
                            completion: @escaping () -> Void) {
    let destDir = userPluginsDir
    let version = config.novaVersion

    workQueue.async { [weak self] in
      guard let self else { return }
      let result = Result {
        try NovaPlugins.commitImport(staged, to: destDir, novaVersion: version)
      }
      DispatchQueue.main.async {
        switch result {
        case .success(let (plugin, warnings)):
          if plugin.type != "model" {
            if !isUpdate || !fromMarket {
              self.switches.set(plugin.id, true)
            }
          }
          self.reloadInstalled()
          self.bumpGenerationAndNotify(updatedPluginID: plugin.id)
          self.focusPluginID = plugin.id

          let verb = isUpdate ? "已更新" : (fromMarket ? "已安装" : "已导入")
          var msg = "\(verb)「\(plugin.name)」v\(plugin.version)（\(plugin.typeName)）。"
          if plugin.type == "model" && !self.isEnabled(plugin) {
            msg += "模型插件默认关闭，请在「已安装」中手动启用。"
          }
          if !warnings.isEmpty {
            msg += "\n" + warnings.joined(separator: "\n")
          }
          self.statusMessage = msg
          self.statusIsError = false
        case .failure(let error):
          self.statusMessage = "安装失败：\(error.localizedDescription)"
          self.statusIsError = true
        }
        completion()
      }
    }
  }

  func uninstall(_ plugin: NovaPlugin) {
    guard !plugin.builtin else { return }
    do {
      try NovaPlugins.delete(plugin)
    } catch {
      statusMessage = "卸载失败：\(error.localizedDescription)"
      statusIsError = true
      return
    }
    reloadInstalled()
    if !installedPlugins.contains(where: { $0.builtin && $0.id == plugin.id }) {
      switches.forget(plugin.id)
    }
    bumpGenerationAndNotify()
    statusMessage = "已卸载「\(plugin.name)」。"
    statusIsError = false
  }

  static func formatBytes(_ bytes: Int64) -> String {
    guard bytes > 0 else { return "—" }
    if bytes < 1024 {
      return "\(bytes) B"
    } else if bytes < 1024 * 1024 {
      return String(format: "%.1f KB", Double(bytes) / 1024.0)
    } else {
      return String(format: "%.1f MB", Double(bytes) / (1024.0 * 1024.0))
    }
  }
}
