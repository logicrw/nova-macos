//
//  NovaPluginsView.swift
//  Squirrel
//
//  插件在 app 里的一面：列出、导入、删除、开关（NovaPluginStore）和独立的插件管理窗口（NovaPluginsWindow）。
//  格式、校验、开关的默认值和老用户的迁移见 NovaPlugins.swift、docs/plugins.md。
//

import AppKit
import Combine
import UniformTypeIdentifiers

final class NovaPluginStore: ObservableObject {
  static let shared = NovaPluginStore()
  private static let generationKey = "NovaPluginsGen"

  static var builtinDir: URL? { Bundle.main.sharedSupportURL?.appendingPathComponent("plugins", isDirectory: true) }
  static var userDir: URL { SquirrelApp.userDir.appendingPathComponent("plugins", isDirectory: true) }
  static var switches: NovaPluginSwitches { NovaPluginSwitches(defaults: .standard) }
  /// 插件列表、开关变了（导入、删除、开关）。设置里的「输入方式」按它刷新。
  static let didChange = Notification.Name("NovaPluginsChanged")
  static var novaVersion: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0" }

  /// 导入、删除一次加一。设给 Rime 的会话属性 nova_plugins_gen，lua/nova_quanpin.lua 看到变了就重读双拼表。
  static var generation: Int { UserDefaults.standard.integer(forKey: generationKey) }

  @Published private(set) var plugins = [NovaPlugin]()
  @Published private(set) var importing = false
  /// 上一次导入、删除的结果，显示在插件管理窗口。
  @Published var message: String?
  @Published var messageIsError = false
  /// 最近一次导入成功的插件 key，便于窗口自动选中。
  @Published var lastImportedKey: String?

  private let queue = DispatchQueue(label: "im.nova.plugins")
  private var pendingImports = [URL]()

  init() { reload() }

  func reload() {
    plugins = NovaPlugins.scan(builtin: Self.builtinDir, user: Self.userDir, novaVersion: Self.novaVersion)
  }

  /// 能用的插件（有问题的不算），按设置里的顺序，不管开关。
  func usable(_ type: String) -> [NovaPlugin] { plugins.filter { $0.type == type && $0.usable } }

  func plugin(_ id: String, type: String) -> NovaPlugin? { usable(type).first { $0.id == id } }

  func isEnabled(_ plugin: NovaPlugin) -> Bool {
    Self.switches.isEnabled(plugin.id, builtin: plugin.builtin, type: plugin.type)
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
  /// model 插件单选互斥：打开一个 model 插件时先关掉其他已打开的 model 插件。
  @discardableResult
  func setEnabled(_ plugin: NovaPlugin, _ on: Bool) -> Bool {
    if !on && inUse(plugin) { return false }
    if plugin.type == "model" && on {
      for other in plugins where other.type == "model" && other.id != plugin.id && isEnabled(other) {
        Self.switches.set(other.id, false)
      }
    }
    Self.switches.set(plugin.id, on)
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
    NovaPluginSettingsIO.load(userRoot: SquirrelApp.userDir, pluginID: plugin.id)
  }

  func setPluginSetting(_ plugin: NovaPlugin, key: String, value: String) {
    var vals = pluginSettingValues(plugin)
    vals[key] = value
    NovaPluginSettingsIO.save(userRoot: SquirrelApp.userDir, pluginID: plugin.id, values: vals)
    UserDefaults.standard.set(Self.generation + 1, forKey: Self.generationKey)
    NotificationCenter.default.post(name: NovaOptions.changed, object: nil)
  }

  private func changed() {
    UserDefaults.standard.set(Self.generation + 1, forKey: Self.generationKey)
    reload()
    NotificationCenter.default.post(name: Self.didChange, object: nil)
    NotificationCenter.default.post(name: NovaOptions.changed, object: nil)
    NovaThemes.reload()
  }

  func importPlugin(_ url: URL) {
    pendingImports.append(url)
    if !importing {
      processNextImport()
    }
  }

  private func processNextImport() {
    guard !pendingImports.isEmpty else {
      importing = false
      return
    }
    let url = pendingImports.removeFirst()
    importing = true
    let builtins = plugins.filter(\.builtin)
    let version = Self.novaVersion
    queue.async {
      let shared = Bundle.main.sharedSupportURL
      let syllables = shared.flatMap { NovaPlugins.loadSyllables($0.appendingPathComponent("nova_quanpin.txt")) }
      let stageResult = Result {
        try NovaPlugins.stageImport(from: url, builtins: builtins, syllables: syllables,
                                    base: Self.loadBase, novaVersion: version)
      }
      DispatchQueue.main.async {
        switch stageResult {
        case .success(let staged):
          if staged.type == "model" {
            self.confirmModelImport(staged, sourceURL: url, novaVersion: version)
          } else {
            self.commitStagedImport(staged, sourceURL: url, novaVersion: version)
          }
        case .failure(let error):
          self.message = "没有导入 \(url.lastPathComponent)：\n" + error.localizedDescription
          self.messageIsError = true
          self.processNextImport()
        }
      }
    }
  }

  private func confirmModelImport(_ staged: NovaPlugins.StagedImport, sourceURL: URL, novaVersion: String) {
    if NovaPluginsWindow.shared.window?.isVisible != true {
      NovaPluginsWindow.shared.show()
    }
    let sizeText = Self.formatSizeMB(staged.modelSizeBytes)
    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.messageText = "导入第三方模型"
    alert.informativeText = """
    这个模型不是 Nova 官方提供的，请确认它来自你信任的来源。

    · 模型文件由 Nova 直接读取并运行。来源不明的文件可能有安全风险。
    · 模型越大，占用的内存越多，打字也可能变慢。Nova 不会替你限制。
    · 模型的许可、效果和安全性，由模型作者和你自己负责，与 Nova 无关。
    · 建议先用 nova-eval 跑分，和默认模型比较后再决定。

    模型：\(staged.name)  作者：\(staged.author)  许可：\(staged.license)  大小：\(sizeText)
    """
    let proceed = alert.addButton(withTitle: "我了解风险，导入")
    proceed.keyEquivalent = ""
    let cancel = alert.addButton(withTitle: "取消")
    cancel.keyEquivalent = "\u{1b}"

    let handleResponse: (NSApplication.ModalResponse) -> Void = { [weak self] response in
      guard let self else { return }
      if response == .alertFirstButtonReturn {
        self.commitStagedImport(staged, sourceURL: sourceURL, novaVersion: novaVersion)
      } else {
        self.message = "已取消导入「\(staged.name)」。"
        self.messageIsError = false
        self.processNextImport()
      }
    }

    if let window = NovaPluginsWindow.shared.window {
      alert.beginSheetModal(for: window, completionHandler: handleResponse)
    } else {
      handleResponse(alert.runModal())
    }
  }

  private func commitStagedImport(_ staged: NovaPlugins.StagedImport, sourceURL: URL, novaVersion: String) {
    queue.async {
      let result = Result {
        try NovaPlugins.commitImport(staged, to: Self.userDir, novaVersion: novaVersion)
      }
      DispatchQueue.main.async {
        switch result {
        case .success(let (plugin, warnings)):
          // 模型插件默认关闭，需用户确认后手动开启；其余导入的插件默认开着（重新导入以前关掉的也一样）。
          if plugin.type != "model" {
            Self.switches.set(plugin.id, true)
          }
          self.changed()
          self.lastImportedKey = plugin.key
          var msg = "已导入「\(plugin.name)」（\(plugin.typeName)）。"
          if plugin.type == "model" {
            msg += "模型插件默认关闭，请在列表中手动开启。"
          }
          if !warnings.isEmpty {
            msg += "\n" + warnings.joined(separator: "\n")
          }
          self.message = msg
          self.messageIsError = false
          // 正在用的辅助码换了新版：按新表重新生成词库。
          if plugin.type == "aux" && plugin.id == NovaAux.scheme && plugin.id != NovaAux.native {
            NovaAuxBuilder.shared.switchTo(plugin.id)
          }
        case .failure(let error):
          self.message = "没有导入 \(sourceURL.lastPathComponent)：\n" + error.localizedDescription
          self.messageIsError = true
        }
        self.processNextImport()
      }
    }
  }

  func delete(_ plugin: NovaPlugin) {
    do {
      try NovaPlugins.delete(plugin)
    } catch {
      message = "删除失败：\(error.localizedDescription)"
      messageIsError = true
      return
    }
    message = "已删除「\(plugin.name)」。"
    messageIsError = false
    if !plugins.contains(where: { $0.builtin && $0.id == plugin.id }) { Self.switches.forget(plugin.id) }
    changed()
    // 正在用的被删了：有同 id 的内置插件就回到内置的，没有就回到自然码。
    if (plugin.type == "shuangpin" || plugin.type == "table")
        && NovaOptions.storedLayout == plugin.id && self.plugin(plugin.id, type: plugin.type) == nil {
      NovaOptions.layout = "zrm"
    }
    if plugin.type == "aux" && NovaAux.scheme == plugin.id {
      NovaAuxBuilder.shared.switchTo(self.plugin(plugin.id, type: "aux") == nil ? NovaAux.native : plugin.id)
    }
  }

  static func formatSizeMB(_ bytes: Int64) -> String {
    let mb = Double(bytes) / (1024.0 * 1024.0)
    return String(format: "%.1f MB", mb)
  }

  /// 辅助码覆盖率按 app 自带的词条表算（nova_wx.base.xz，解压后约 39 MB）。
  private static func loadBase() -> NovaBaseChars? {
    let url = NovaAux.dataDir.appendingPathComponent("nova_wx.base.xz")
    guard let packed = try? Data(contentsOf: url),
          let base = try? (packed as NSData).decompressed(using: .lzma) as Data else { return nil }
    return NovaBaseChars(base: base)
  }
}

// MARK: - 独立插件管理窗口

final class NovaPluginsWindow: NSObject, NSWindowDelegate {
  static let shared = NovaPluginsWindow()
  private(set) var window: NSWindow?
  private var controller: NovaPluginsViewController?

  func show() {
    let window = prepare()
    NSApp.activate(ignoringOtherApps: true)
    window.makeKeyAndOrderFront(nil)
  }

  /// 建好窗口并刷新数据，不显示。--settings-preview plugins 也用它。
  @discardableResult
  func prepare() -> NSWindow {
    let window = window ?? makeWindow()
    if !window.isVisible {
      NovaPluginStore.shared.reload()
      controller?.willOpen()
    }
    return window
  }

  private func makeWindow() -> NSWindow {
    let controller = NovaPluginsViewController()
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 860, height: 560),
      styleMask: [.titled, .closable, .miniaturizable, .resizable],
      backing: .buffered,
      defer: false
    )
    window.title = "Nova 插件"
    window.minSize = NSSize(width: 720, height: 440)
    window.isReleasedWhenClosed = false
    window.level = .floating
    window.delegate = self
    window.contentViewController = controller
    if !window.setFrameUsingName("NovaPluginsWindow") {
      window.setContentSize(NSSize(width: 860, height: 560))
      window.center()
    }
    window.setFrameAutosaveName("NovaPluginsWindow")
    self.controller = controller
    self.window = window
    return window
  }

  func windowWillClose(_ notification: Notification) {}
}

// MARK: - 辅助视图

private final class NovaPluginsFlippedView: NSView {
  override var isFlipped: Bool { true }
}

private final class NovaPluginRowView: NSTableRowView {
  override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }

  override func drawSelection(in dirtyRect: NSRect) {
    guard selectionHighlightStyle != .none else { return }
    let rect = bounds.insetBy(dx: 6, dy: 1)
    NSColor.controlAccentColor.withAlphaComponent(0.16).setFill()
    NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6).fill()
  }
}

private final class NovaBadgeView: NSView {
  private let label = NSTextField(labelWithString: "")
  private var fillColor: NSColor

  init(_ text: String, textColor: NSColor = .secondaryLabelColor, fill: NSColor = NSColor.quaternaryLabelColor) {
    self.fillColor = fill
    super.init(frame: .zero)
    wantsLayer = true
    layer?.cornerRadius = 4
    label.stringValue = text
    label.font = NSFont.systemFont(ofSize: 10, weight: .medium)
    label.textColor = textColor
    label.lineBreakMode = .byClipping
    label.translatesAutoresizingMaskIntoConstraints = false
    addSubview(label)
    NSLayoutConstraint.activate([
      label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 5),
      label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -5),
      label.topAnchor.constraint(equalTo: topAnchor, constant: 1.5),
      label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -1.5)
    ])
    setContentHuggingPriority(.required, for: .horizontal)
    setContentCompressionResistancePriority(.required, for: .horizontal)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func draw(_ dirtyRect: NSRect) {
    fillColor.setFill()
    NSBezierPath(roundedRect: bounds, xRadius: 4, yRadius: 4).fill()
  }
}

/// 自适应宽度的只读 NSTextView，用于渲染 README.md（支持自动链接与复制）。
private final class NovaAutoSizingTextView: NSTextView {
  private var lastWidth: CGFloat = 0

  override init(frame frameRect: NSRect, textContainer container: NSTextContainer?) {
    super.init(frame: frameRect, textContainer: container)
    configure()
  }

  convenience init() {
    let storage = NSTextStorage()
    let layoutManager = NSLayoutManager()
    storage.addLayoutManager(layoutManager)
    let container = NSTextContainer(size: NSSize(width: 400, height: CGFloat.greatestFiniteMagnitude))
    container.widthTracksTextView = true
    container.heightTracksTextView = false
    container.lineFragmentPadding = 2
    layoutManager.addTextContainer(container)
    self.init(frame: NSRect(x: 0, y: 0, width: 400, height: 100), textContainer: container)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  private func configure() {
    isEditable = false
    isSelectable = true
    drawsBackground = false
    isVerticallyResizable = true
    isHorizontallyResizable = false
    textContainerInset = NSSize(width: 10, height: 10)
    linkTextAttributes = [
      .foregroundColor: NSColor.linkColor,
      .underlineStyle: NSUnderlineStyle.single.rawValue,
      .cursor: NSCursor.pointingHand
    ]
  }

  override var intrinsicContentSize: NSSize {
    guard let layoutManager, let textContainer else {
      return NSSize(width: NSView.noIntrinsicMetric, height: 0)
    }
    let width = bounds.width > 20 ? bounds.width : 400
    let containerWidth = max(40, width - textContainerInset.width * 2)
    if abs(textContainer.containerSize.width - containerWidth) > 0.5 {
      textContainer.containerSize = NSSize(width: containerWidth, height: .greatestFiniteMagnitude)
    }
    layoutManager.ensureLayout(for: textContainer)
    let used = layoutManager.usedRect(for: textContainer)
    return NSSize(width: NSView.noIntrinsicMetric, height: ceil(used.height + textContainerInset.height * 2))
  }

  override func layout() {
    super.layout()
    if abs(bounds.width - lastWidth) > 0.5 {
      lastWidth = bounds.width
      invalidateIntrinsicContentSize()
    }
  }
}

// MARK: - 插件管理主视图控制器

private final class NovaPluginsViewController: NSViewController,
  NSSplitViewDelegate, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate
{
  private enum Row {
    case header(String)
    case plugin(NovaPlugin)
  }

  private static let groupOrder: [(title: String, type: String)] = [
    ("双拼方案", "shuangpin"),
    ("形码方案", "table"),
    ("辅助码", "aux"),
    ("语言模型", "model"),
    ("词库", "dict"),
    ("主题", "theme"),
    ("键位映射", "keymap"),
    ("短语", "phrase"),
    ("规则", "algebra"),
    ("Lua 钩子", "hook")
  ]
  private static let knownTypes = Set(groupOrder.map(\.type))
  private static let linkDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

  private let store = NovaPluginStore.shared
  private var rows = [Row]()
  private var shownSignature = [String]()
  private var selectedKey: String?
  private var detailSignature = ""
  private var pendingDelete: NovaPlugin?

  // SplitView
  private let splitView = NSSplitView()
  private let leftPane = NSView()
  private let rightPane = NSView()
  private var didSetInitialSplit = false

  // Left pane
  private let searchField = NSSearchField()
  private let table = NSTableView()
  private let emptySearchLabel = NovaUI.label("没有匹配的插件", color: .secondaryLabelColor)
  private let importButton = NSButton(title: "导入插件…", target: nil, action: nil)
  private let folderButton = NSButton(title: "打开插件文件夹", target: nil, action: nil)
  private let spinner = NSProgressIndicator()
  private let checkingLabel = NovaUI.label("正在校验…", font: NovaUI.captionFont, color: .secondaryLabelColor)

  // Right pane
  private let detailScroll = NSScrollView()
  private let detailDocument = NovaPluginsFlippedView()
  private let detailStack = NovaUI.vstack([], spacing: 14)
  private let emptyDetailLabel = NovaUI.label("从左侧选择一个插件查看详情", color: .secondaryLabelColor)

  private let messageSeparator = NovaUI.separator()
  private let messageContainer = NSView()
  private let messageField = NSTextField(wrappingLabelWithString: "")
  private let messageScroll = NSScrollView()
  private let messageDismiss = NSButton()
  private var messageHeightConstraint: NSLayoutConstraint?

  private let openFolderButton = NSButton(title: "打开所在文件夹", target: nil, action: nil)
  private let deleteButton = NSButton(title: "删除", target: nil, action: nil)

  private var subscriptions = Set<AnyCancellable>()
  private var observers = [NSObjectProtocol]()
  private var scheduled = false

  private var selected: NovaPlugin? { store.plugins.first { $0.key == selectedKey } }

  private static func rowSignature(_ row: Row) -> String {
    switch row {
    case .header(let title): return "#" + title
    case .plugin(let plugin):
      let store = NovaPluginStore.shared
      return [
        plugin.key, plugin.name, plugin.version, String(plugin.overrides),
        String(plugin.usable), String(plugin.usable && store.inUse(plugin)),
        String(store.isEnabled(plugin))
      ].joined(separator: "\u{1f}")
    }
  }

  private static func pluginDetailSignature(_ plugin: NovaPlugin?) -> String {
    guard let plugin else { return "<none>" }
    let store = NovaPluginStore.shared
    return [
      plugin.key, plugin.name, plugin.type, plugin.version, plugin.author, plugin.license,
      plugin.homepage, plugin.source, plugin.description, plugin.readme,
      plugin.modelArch, plugin.modelTau, plugin.modelRepickTau, String(plugin.modelSizeBytes), plugin.modelEval,
      String(plugin.overrides), String(plugin.usable && store.inUse(plugin)), String(store.isEnabled(plugin)),
      plugin.settings.map { "\($0.key):\($0.type):\($0.defaultValue)" }.joined(separator: ","),
      plugin.problems.joined(separator: "\u{1f}")
    ].joined(separator: "\u{1e}")
  }

  override func loadView() {
    let root = NSView(frame: NSRect(x: 0, y: 0, width: 860, height: 560))
    view = root

    splitView.isVertical = true
    splitView.dividerStyle = .thin
    splitView.delegate = self
    splitView.translatesAutoresizingMaskIntoConstraints = false
    root.addSubview(splitView)
    NSLayoutConstraint.activate([
      splitView.topAnchor.constraint(equalTo: root.topAnchor),
      splitView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
      splitView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
      splitView.bottomAnchor.constraint(equalTo: root.bottomAnchor)
    ])

    buildLeftPane()
    buildRightPane()
    splitView.addArrangedSubview(leftPane)
    splitView.addArrangedSubview(rightPane)
    splitView.setHoldingPriority(.init(260), forSubviewAt: 0)
    splitView.setHoldingPriority(.init(240), forSubviewAt: 1)

    refresh(autoSelectIfNeeded: true)
    bindEvents()
  }

  override func viewDidLayout() {
    super.viewDidLayout()
    if !didSetInitialSplit && splitView.bounds.width >= 660 {
      didSetInitialSplit = true
      splitView.setPosition(300, ofDividerAt: 0)
    }
  }

  func willOpen() {
    refresh(autoSelectIfNeeded: true)
  }

  // MARK: - Build UI

  private func buildLeftPane() {
    leftPane.translatesAutoresizingMaskIntoConstraints = false

    searchField.placeholderString = "搜索插件…"
    searchField.delegate = self
    searchField.sendsSearchStringImmediately = true
    searchField.sendsWholeSearchString = false
    searchField.controlSize = .regular
    searchField.translatesAutoresizingMaskIntoConstraints = false
    searchField.onAction { [weak self] _ in self?.refresh(autoSelectIfNeeded: false) }

    let topSep = NovaUI.separator()
    topSep.translatesAutoresizingMaskIntoConstraints = false

    let column = NSTableColumn(identifier: .init("plugin"))
    column.resizingMask = .autoresizingMask
    table.addTableColumn(column)
    table.headerView = nil
    table.usesAutomaticRowHeights = false
    table.floatsGroupRows = false
    table.style = .plain
    table.backgroundColor = .clear
    table.intercellSpacing = NSSize(width: 0, height: 0)
    table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
    table.dataSource = self
    table.delegate = self

    let listScroll = NSScrollView()
    listScroll.documentView = table
    listScroll.hasVerticalScroller = true
    listScroll.autohidesScrollers = true
    listScroll.borderType = .noBorder
    listScroll.drawsBackground = false
    listScroll.translatesAutoresizingMaskIntoConstraints = false

    emptySearchLabel.isHidden = true
    emptySearchLabel.translatesAutoresizingMaskIntoConstraints = false

    let bottomSep = NovaUI.separator()
    bottomSep.translatesAutoresizingMaskIntoConstraints = false

    importButton.bezelStyle = .rounded
    importButton.controlSize = .small
    importButton.onAction { [weak self] _ in self?.choose() }

    folderButton.bezelStyle = .rounded
    folderButton.controlSize = .small
    folderButton.onAction { _ in
      try? FileManager.default.createDirectory(at: NovaPluginStore.userDir, withIntermediateDirectories: true)
      NSWorkspace.shared.open(NovaPluginStore.userDir)
    }

    spinner.style = .spinning
    spinner.controlSize = .small
    spinner.isDisplayedWhenStopped = false

    checkingLabel.lineBreakMode = .byTruncatingTail
    checkingLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    checkingLabel.isHidden = true

    let leftBar = NovaUI.hstack([importButton, spinner, checkingLabel, NovaUI.spacer(), folderButton],
                                spacing: 6, alignment: .centerY)
    leftBar.translatesAutoresizingMaskIntoConstraints = false

    leftPane.addSubview(searchField)
    leftPane.addSubview(topSep)
    leftPane.addSubview(listScroll)
    leftPane.addSubview(emptySearchLabel)
    leftPane.addSubview(bottomSep)
    leftPane.addSubview(leftBar)

    NSLayoutConstraint.activate([
      searchField.topAnchor.constraint(equalTo: leftPane.topAnchor, constant: 10),
      searchField.leadingAnchor.constraint(equalTo: leftPane.leadingAnchor, constant: 10),
      searchField.trailingAnchor.constraint(equalTo: leftPane.trailingAnchor, constant: -10),

      topSep.topAnchor.constraint(equalTo: searchField.bottomAnchor, constant: 10),
      topSep.leadingAnchor.constraint(equalTo: leftPane.leadingAnchor),
      topSep.trailingAnchor.constraint(equalTo: leftPane.trailingAnchor),

      listScroll.topAnchor.constraint(equalTo: topSep.bottomAnchor),
      listScroll.leadingAnchor.constraint(equalTo: leftPane.leadingAnchor),
      listScroll.trailingAnchor.constraint(equalTo: leftPane.trailingAnchor),
      listScroll.bottomAnchor.constraint(equalTo: bottomSep.topAnchor),

      emptySearchLabel.centerXAnchor.constraint(equalTo: listScroll.centerXAnchor),
      emptySearchLabel.centerYAnchor.constraint(equalTo: listScroll.centerYAnchor),

      bottomSep.leadingAnchor.constraint(equalTo: leftPane.leadingAnchor),
      bottomSep.trailingAnchor.constraint(equalTo: leftPane.trailingAnchor),
      bottomSep.bottomAnchor.constraint(equalTo: leftBar.topAnchor, constant: -8),

      leftBar.leadingAnchor.constraint(equalTo: leftPane.leadingAnchor, constant: 10),
      leftBar.trailingAnchor.constraint(equalTo: leftPane.trailingAnchor, constant: -10),
      leftBar.bottomAnchor.constraint(equalTo: leftPane.bottomAnchor, constant: -8),
      leftBar.heightAnchor.constraint(equalToConstant: 24)
    ])
  }

  private func buildRightPane() {
    rightPane.translatesAutoresizingMaskIntoConstraints = false

    detailScroll.drawsBackground = false
    detailScroll.hasVerticalScroller = true
    detailScroll.autohidesScrollers = true
    detailScroll.borderType = .noBorder
    detailScroll.translatesAutoresizingMaskIntoConstraints = false

    detailDocument.translatesAutoresizingMaskIntoConstraints = false
    detailStack.translatesAutoresizingMaskIntoConstraints = false
    detailDocument.addSubview(detailStack)
    detailScroll.documentView = detailDocument

    let clip = detailScroll.contentView
    NSLayoutConstraint.activate([
      detailDocument.topAnchor.constraint(equalTo: clip.topAnchor),
      detailDocument.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
      detailDocument.widthAnchor.constraint(equalTo: clip.widthAnchor),
      detailStack.topAnchor.constraint(equalTo: detailDocument.topAnchor, constant: 20),
      detailStack.leadingAnchor.constraint(equalTo: detailDocument.leadingAnchor, constant: 22),
      detailStack.trailingAnchor.constraint(equalTo: detailDocument.trailingAnchor, constant: -22),
      detailStack.bottomAnchor.constraint(equalTo: detailDocument.bottomAnchor, constant: -20)
    ])

    emptyDetailLabel.translatesAutoresizingMaskIntoConstraints = false

    // Status message bar (collapsible)
    messageSeparator.translatesAutoresizingMaskIntoConstraints = false
    messageSeparator.isHidden = true

    messageContainer.translatesAutoresizingMaskIntoConstraints = false
    messageContainer.isHidden = true

    messageField.font = NovaUI.captionFont
    messageField.textColor = .secondaryLabelColor
    messageField.isSelectable = true
    messageField.lineBreakMode = .byWordWrapping
    messageField.usesSingleLineMode = false
    messageField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    messageField.translatesAutoresizingMaskIntoConstraints = false

    let msgDoc = NovaPluginsFlippedView()
    msgDoc.translatesAutoresizingMaskIntoConstraints = false
    msgDoc.addSubview(messageField)

    messageScroll.drawsBackground = false
    messageScroll.hasVerticalScroller = true
    messageScroll.autohidesScrollers = true
    messageScroll.borderType = .noBorder
    messageScroll.documentView = msgDoc
    messageScroll.translatesAutoresizingMaskIntoConstraints = false

    let msgClip = messageScroll.contentView
    NSLayoutConstraint.activate([
      msgDoc.topAnchor.constraint(equalTo: msgClip.topAnchor),
      msgDoc.leadingAnchor.constraint(equalTo: msgClip.leadingAnchor),
      msgDoc.widthAnchor.constraint(equalTo: msgClip.widthAnchor),
      messageField.topAnchor.constraint(equalTo: msgDoc.topAnchor),
      messageField.leadingAnchor.constraint(equalTo: msgDoc.leadingAnchor),
      messageField.trailingAnchor.constraint(equalTo: msgDoc.trailingAnchor),
      messageField.bottomAnchor.constraint(equalTo: msgDoc.bottomAnchor)
    ])

    messageDismiss.bezelStyle = .inline
    messageDismiss.isBordered = false
    messageDismiss.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "关闭提示")
    messageDismiss.contentTintColor = .secondaryLabelColor
    messageDismiss.translatesAutoresizingMaskIntoConstraints = false
    messageDismiss.onAction { [weak self] _ in
      self?.store.message = nil
      self?.store.messageIsError = false
    }

    messageContainer.addSubview(messageScroll)
    messageContainer.addSubview(messageDismiss)
    let msgHeight = messageScroll.heightAnchor.constraint(equalToConstant: 0)
    messageHeightConstraint = msgHeight
    NSLayoutConstraint.activate([
      msgHeight,
      messageScroll.topAnchor.constraint(equalTo: messageContainer.topAnchor, constant: 6),
      messageScroll.leadingAnchor.constraint(equalTo: messageContainer.leadingAnchor, constant: 14),
      messageScroll.trailingAnchor.constraint(equalTo: messageDismiss.leadingAnchor, constant: -6),
      messageScroll.bottomAnchor.constraint(equalTo: messageContainer.bottomAnchor, constant: -6),
      messageDismiss.trailingAnchor.constraint(equalTo: messageContainer.trailingAnchor, constant: -10),
      messageDismiss.topAnchor.constraint(equalTo: messageContainer.topAnchor, constant: 6),
      messageDismiss.widthAnchor.constraint(equalToConstant: 16),
      messageDismiss.heightAnchor.constraint(equalToConstant: 16)
    ])

    // Bottom action bar (aligned with left bottom bar)
    let actionSep = NovaUI.separator()
    actionSep.translatesAutoresizingMaskIntoConstraints = false

    openFolderButton.bezelStyle = .rounded
    openFolderButton.controlSize = .small
    openFolderButton.onAction { [weak self] _ in
      guard let plugin = self?.selected else { return }
      NSWorkspace.shared.activateFileViewerSelecting([plugin.url])
    }

    deleteButton.bezelStyle = .rounded
    deleteButton.controlSize = .small
    deleteButton.onAction { [weak self] _ in self?.confirmDelete() }

    let rightBar = NovaUI.hstack([openFolderButton, NovaUI.spacer(), deleteButton], spacing: 8, alignment: .centerY)
    rightBar.translatesAutoresizingMaskIntoConstraints = false

    let statusStack = NSStackView(views: [messageSeparator, messageContainer])
    statusStack.orientation = .vertical
    statusStack.alignment = .leading
    statusStack.spacing = 0
    statusStack.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
      messageSeparator.widthAnchor.constraint(equalTo: statusStack.widthAnchor),
      messageContainer.widthAnchor.constraint(equalTo: statusStack.widthAnchor)
    ])

    rightPane.addSubview(detailScroll)
    rightPane.addSubview(emptyDetailLabel)
    rightPane.addSubview(statusStack)
    rightPane.addSubview(actionSep)
    rightPane.addSubview(rightBar)

    NSLayoutConstraint.activate([
      detailScroll.topAnchor.constraint(equalTo: rightPane.topAnchor),
      detailScroll.leadingAnchor.constraint(equalTo: rightPane.leadingAnchor),
      detailScroll.trailingAnchor.constraint(equalTo: rightPane.trailingAnchor),
      detailScroll.bottomAnchor.constraint(equalTo: statusStack.topAnchor),

      emptyDetailLabel.centerXAnchor.constraint(equalTo: detailScroll.centerXAnchor),
      emptyDetailLabel.centerYAnchor.constraint(equalTo: detailScroll.centerYAnchor),

      statusStack.leadingAnchor.constraint(equalTo: rightPane.leadingAnchor),
      statusStack.trailingAnchor.constraint(equalTo: rightPane.trailingAnchor),
      statusStack.bottomAnchor.constraint(equalTo: actionSep.topAnchor),

      actionSep.leadingAnchor.constraint(equalTo: rightPane.leadingAnchor),
      actionSep.trailingAnchor.constraint(equalTo: rightPane.trailingAnchor),
      actionSep.bottomAnchor.constraint(equalTo: rightBar.topAnchor, constant: -8),

      rightBar.leadingAnchor.constraint(equalTo: rightPane.leadingAnchor, constant: 14),
      rightBar.trailingAnchor.constraint(equalTo: rightPane.trailingAnchor, constant: -14),
      rightBar.bottomAnchor.constraint(equalTo: rightPane.bottomAnchor, constant: -8),
      rightBar.heightAnchor.constraint(equalToConstant: 24)
    ])
  }

  private func bindEvents() {
    store.objectWillChange.sink { [weak self] _ in self?.scheduleRefresh() }.store(in: &subscriptions)
    store.$lastImportedKey.compactMap { $0 }.sink { [weak self] key in
      guard let self else { return }
      self.selectedKey = key
      self.scheduleRefresh()
    }.store(in: &subscriptions)

    let builder = NovaAuxBuilder.shared
    builder.$running.dropFirst().sink { [weak self] _ in self?.scheduleRefresh() }.store(in: &subscriptions)
    builder.$target.dropFirst().sink { [weak self] _ in self?.scheduleRefresh() }.store(in: &subscriptions)
    for name in [NovaOptions.changed, NovaAux.changed, NovaPluginStore.didChange] {
      observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        self?.scheduleRefresh()
      })
    }
  }

  deinit {
    for observer in observers { NotificationCenter.default.removeObserver(observer) }
  }

  private func scheduleRefresh() {
    guard !scheduled else { return }
    scheduled = true
    DispatchQueue.main.async {
      self.scheduled = false
      self.refresh(autoSelectIfNeeded: false)
    }
  }

  // MARK: - Refresh & Filtering

  private func filteredPlugins() -> [NovaPlugin] {
    let query = searchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !query.isEmpty else { return store.plugins }
    return store.plugins.filter { plugin in
      plugin.name.lowercased().contains(query)
        || plugin.id.lowercased().contains(query)
        || plugin.description.lowercased().contains(query)
        || plugin.author.lowercased().contains(query)
        || plugin.typeName.lowercased().contains(query)
    }
  }

  private func refresh(autoSelectIfNeeded: Bool) {
    let plugins = filteredPlugins()
    var newRows = [Row]()
    for group in Self.groupOrder {
      let items = plugins.filter { $0.type == group.type }
      if !items.isEmpty {
        newRows.append(.header(group.title))
        newRows += items.map { .plugin($0) }
      }
    }
    let others = plugins.filter { !Self.knownTypes.contains($0.type) }
    if !others.isEmpty {
      newRows.append(.header("其他"))
      newRows += others.map { .plugin($0) }
    }

    emptySearchLabel.isHidden = !newRows.isEmpty

    let signature = newRows.map(Self.rowSignature)
    if signature != shownSignature {
      shownSignature = signature
      rows = newRows
      table.reloadData()
    }

    if let key = selectedKey,
       let index = rows.firstIndex(where: { if case .plugin(let p) = $0 { return p.key == key } else { return false } }) {
      if table.selectedRow != index {
        table.selectRowIndexes([index], byExtendingSelection: false)
      }
    } else if autoSelectIfNeeded || (selectedKey != nil && selected == nil) {
      if let firstIdx = rows.firstIndex(where: { if case .plugin = $0 { return true } else { return false } }),
         case .plugin(let first) = rows[firstIdx] {
        selectedKey = first.key
        table.selectRowIndexes([firstIdx], byExtendingSelection: false)
      } else {
        selectedKey = nil
        table.deselectAll(nil)
      }
    } else if selectedKey == nil {
      table.deselectAll(nil)
    }

    updateControls()
    updateDetail()
  }

  private func updateControls() {
    importButton.isEnabled = !store.importing
    checkingLabel.isHidden = !store.importing
    if store.importing { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }

    openFolderButton.isEnabled = selected != nil
    deleteButton.isEnabled = selected.map { !$0.builtin } == true && pendingDelete == nil

    let text = store.message ?? ""
    if messageField.currentEditor() != nil { messageField.abortEditing() }
    if messageField.stringValue != text { messageField.stringValue = text }
    messageField.textColor = store.messageIsError ? .systemRed : .secondaryLabelColor

    let empty = text.isEmpty
    messageSeparator.isHidden = empty
    messageContainer.isHidden = empty
    if !empty {
      let availWidth = max(200, rightPane.bounds.width - 52)
      messageField.preferredMaxLayoutWidth = availWidth
      let needed = min(ceil(messageField.fittingSize.height) + 4, 72)
      messageHeightConstraint?.constant = max(18, needed)
    } else {
      messageHeightConstraint?.constant = 0
    }
  }

  // MARK: - Right Detail Pane

  private func updateDetail() {
    let plugin = selected
    let sig = Self.pluginDetailSignature(plugin)
    guard sig != detailSignature else { return }
    detailSignature = sig

    detailStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
    guard let plugin else {
      emptyDetailLabel.isHidden = false
      detailScroll.isHidden = true
      return
    }
    emptyDetailLabel.isHidden = true
    detailScroll.isHidden = false

    let inUse = plugin.usable && store.inUse(plugin)

    // Header: Title + subtitle/badges on left, NSSwitch on right
    let titleLabel = NSTextField(wrappingLabelWithString: plugin.name)
    titleLabel.font = NSFont.boldSystemFont(ofSize: 18)
    titleLabel.textColor = .labelColor
    titleLabel.isSelectable = true
    titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

    var subItems: [NSView] = [NovaUI.label(plugin.typeName, font: NovaUI.captionFont, color: .secondaryLabelColor)]
    if !plugin.version.isEmpty {
      subItems.append(NovaUI.label("v\(plugin.version)", font: NovaUI.captionFont, color: .secondaryLabelColor))
    }
    subItems.append(badge(for: plugin))
    if !plugin.usable {
      subItems.append(NovaBadgeView("校验未通过", textColor: .systemRed, fill: NSColor.systemRed.withAlphaComponent(0.12)))
    }
    let subtitleRow = NovaUI.hstack(subItems, spacing: 6, alignment: .centerY)
    let titleBlock = NovaUI.vstack([titleLabel, subtitleRow], spacing: 4)
    titleBlock.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

    let detailSwitch = NSSwitch()
    detailSwitch.controlSize = .regular
    detailSwitch.state = inUse || store.isEnabled(plugin) ? .on : .off
    detailSwitch.isEnabled = !inUse && plugin.usable
    detailSwitch.setContentHuggingPriority(.required, for: .horizontal)
    detailSwitch.setContentCompressionResistancePriority(.required, for: .horizontal)
    detailSwitch.onAction { [weak self] control in
      let on = (control as? NSSwitch)?.state == .on
      if !(self?.store.setEnabled(plugin, on) ?? false) {
        self?.scheduleRefresh()
      }
    }

    let headerRow = NovaUI.hstack([titleBlock, NovaUI.spacer(), detailSwitch], spacing: 12, alignment: .centerY)
    detailStack.addFullWidth(headerRow)

    if inUse {
      let note = NovaUI.label("正在使用，先在「输入方式」里换一个再关", font: NovaUI.captionFont, color: .secondaryLabelColor)
      detailStack.addArrangedSubview(note)
    }

    if !plugin.description.isEmpty {
      let desc = NSTextField(wrappingLabelWithString: plugin.description)
      desc.font = NovaUI.bodyFont
      desc.textColor = .labelColor
      desc.isSelectable = true
      desc.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
      detailStack.addFullWidth(desc)
    }

    // Metadata block
    var metaRows = [NSView]()
    metaRows.append(metaRow("ID", value: plugin.id, monospace: true))
    if !plugin.author.isEmpty { metaRows.append(metaRow("作者", value: plugin.author)) }
    if !plugin.license.isEmpty { metaRows.append(metaRow("许可", value: plugin.license)) }
    if !plugin.source.isEmpty { metaRows.append(metaRow("来源", value: plugin.source)) }
    if let url = validHTTPURL(plugin.homepage) {
      let link = NovaLinkButton(title: url.absoluteString, url: url.absoluteString)
      link.attributedTitle = NSAttributedString(string: url.absoluteString, attributes: [
        .foregroundColor: NSColor.linkColor,
        .font: NovaUI.calloutFont
      ])
      link.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
      metaRows.append(metaRow("主页", view: link))
    }
    if plugin.type == "model" {
      if !plugin.modelArch.isEmpty {
        metaRows.append(metaRow("架构", value: plugin.modelArch, monospace: true))
      }
      metaRows.append(metaRow("大小", value: NovaPluginStore.formatSizeMB(plugin.modelSizeBytes)))
      if !plugin.modelEval.isEmpty {
        metaRows.append(metaRow("自报评测", value: plugin.modelEval))
      }
      var taus = [String]()
      if !plugin.modelTau.isEmpty { taus.append("tau \(plugin.modelTau)") }
      if !plugin.modelRepickTau.isEmpty { taus.append("repick_tau \(plugin.modelRepickTau)") }
      if !taus.isEmpty {
        metaRows.append(metaRow("阈值", value: taus.joined(separator: " · "), monospace: true))
      }
    }

    if !metaRows.isEmpty {
      let card = NovaRoundedBox()
      card.radius = 8
      card.fill = { NSColor.secondaryLabelColor.withAlphaComponent(0.06) }
      let inner = NovaUI.vstack([], spacing: 6)
      for row in metaRows { inner.addFullWidth(row) }
      inner.translatesAutoresizingMaskIntoConstraints = false
      card.addSubview(inner)
      NSLayoutConstraint.activate([
        inner.topAnchor.constraint(equalTo: card.topAnchor, constant: 10),
        inner.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 12),
        inner.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -12),
        inner.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -10)
      ])
      detailStack.addFullWidth(card)
    }

    // Problems block
    if !plugin.problems.isEmpty {
      let box = NovaRoundedBox()
      box.radius = 8
      box.fill = { NSColor.systemRed.withAlphaComponent(0.08) }
      var items: [NSView] = [NovaUI.label("校验问题", font: NovaUI.headlineFont, color: .systemRed)]
      for problem in plugin.problems {
        let p = NSTextField(wrappingLabelWithString: "• " + problem)
        p.font = NovaUI.calloutFont
        p.textColor = .systemRed
        p.isSelectable = true
        p.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        items.append(p)
      }
      let inner = NovaUI.vstack(items, spacing: 4)
      inner.translatesAutoresizingMaskIntoConstraints = false
      box.addSubview(inner)
      NSLayoutConstraint.activate([
        inner.topAnchor.constraint(equalTo: box.topAnchor, constant: 10),
        inner.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 12),
        inner.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -12),
        inner.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -10)
      ])
      detailStack.addFullWidth(box)
    }

    // Declarative plugin settings block
    if !plugin.settings.isEmpty && plugin.usable {
      detailStack.addFullWidth(NovaUI.separator())
      detailStack.addArrangedSubview(NovaUI.headline("插件设置"))
      let saved = store.pluginSettingValues(plugin)
      let settingsCard = NovaRoundedBox()
      settingsCard.radius = 8
      settingsCard.fill = { NSColor.secondaryLabelColor.withAlphaComponent(0.06) }
      let settingsStack = NovaUI.vstack([], spacing: 10)
      for item in plugin.settings {
        let cur = saved[item.key] ?? item.defaultValue
        if item.type == "bool" {
          let cb = NSButton(checkboxWithTitle: item.label, target: nil, action: nil)
          cb.font = NovaUI.calloutFont
          cb.state = (cur == "true" || cur == "1") ? .on : .off
          cb.onAction { [weak self] ctrl in
            let on = (ctrl as? NSButton)?.state == .on
            self?.store.setPluginSetting(plugin, key: item.key, value: on ? "true" : "false")
          }
          if !item.hint.isEmpty {
            let hint = NSTextField(wrappingLabelWithString: item.hint)
            hint.font = NovaUI.captionFont
            hint.textColor = .secondaryLabelColor
            hint.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            settingsStack.addFullWidth(NovaUI.vstack([cb, hint], spacing: 2))
          } else {
            settingsStack.addFullWidth(cb)
          }
        } else if item.type == "slider" {
          let rawVal = Double(cur) ?? Double(item.defaultValue) ?? item.minValue
          let clamped = min(max(rawVal, item.minValue), item.maxValue)
          let step = item.step > 0 ? item.step : 0
          let formatVal: (Double) -> String = { v in
            let snapped = step > 0 ? ((v - item.minValue) / step).rounded() * step + item.minValue : v
            let bounded = min(max(snapped, item.minValue), item.maxValue)
            if step >= 1 && step.truncatingRemainder(dividingBy: 1) == 0 {
              return String(Int(bounded.rounded()))
            }
            return String(format: "%.1f", bounded)
          }
          let valLabel = NovaUI.label(formatVal(clamped) + (item.unit.isEmpty ? "" : " \(item.unit)"),
                                      font: NovaUI.calloutFont, color: .secondaryLabelColor)
          valLabel.alignment = .right
          valLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 56).isActive = true

          let slider = NSSlider(value: clamped, minValue: item.minValue, maxValue: item.maxValue, target: nil, action: nil)
          slider.isContinuous = true
          slider.onAction { [weak self] ctrl in
            guard let sl = ctrl as? NSSlider else { return }
            let formatted = formatVal(sl.doubleValue)
            if let num = Double(formatted) { sl.doubleValue = num }
            valLabel.stringValue = formatted + (item.unit.isEmpty ? "" : " \(item.unit)")
            self?.store.setPluginSetting(plugin, key: item.key, value: formatted)
          }
          let titleLbl = NovaUI.label(item.label, font: NovaUI.calloutFont)
          let row = NovaUI.hstack([titleLbl, slider, valLabel], spacing: 10, alignment: .centerY)
          if !item.hint.isEmpty {
            let hint = NSTextField(wrappingLabelWithString: item.hint)
            hint.font = NovaUI.captionFont
            hint.textColor = .secondaryLabelColor
            hint.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            settingsStack.addFullWidth(NovaUI.vstack([row, hint], spacing: 3))
          } else {
            settingsStack.addFullWidth(row)
          }
        } else if item.type == "select" {
          let popup = NSPopUpButton(frame: .zero, pullsDown: false)
          popup.controlSize = .regular
          var selectedIdx = 0
          for (idx, opt) in item.options.enumerated() {
            popup.addItem(withTitle: opt.title)
            if opt.value == cur { selectedIdx = idx }
          }
          if !item.options.isEmpty { popup.selectItem(at: selectedIdx) }
          popup.onAction { [weak self] ctrl in
            guard let pb = ctrl as? NSPopUpButton else { return }
            let idx = pb.indexOfSelectedItem
            guard idx >= 0 && idx < item.options.count else { return }
            self?.store.setPluginSetting(plugin, key: item.key, value: item.options[idx].value)
          }
          let titleLbl = NovaUI.label(item.label, font: NovaUI.calloutFont)
          let row = NovaUI.hstack([titleLbl, NovaUI.spacer(), popup], spacing: 10, alignment: .centerY)
          if !item.hint.isEmpty {
            let hint = NSTextField(wrappingLabelWithString: item.hint)
            hint.font = NovaUI.captionFont
            hint.textColor = .secondaryLabelColor
            hint.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            settingsStack.addFullWidth(NovaUI.vstack([row, hint], spacing: 3))
          } else {
            settingsStack.addFullWidth(row)
          }
        }
      }
      settingsStack.translatesAutoresizingMaskIntoConstraints = false
      settingsCard.addSubview(settingsStack)
      NSLayoutConstraint.activate([
        settingsStack.topAnchor.constraint(equalTo: settingsCard.topAnchor, constant: 10),
        settingsStack.leadingAnchor.constraint(equalTo: settingsCard.leadingAnchor, constant: 12),
        settingsStack.trailingAnchor.constraint(equalTo: settingsCard.trailingAnchor, constant: -12),
        settingsStack.bottomAnchor.constraint(equalTo: settingsCard.bottomAnchor, constant: -10)
      ])
      detailStack.addFullWidth(settingsCard)
    }

    // README.md section
    detailStack.addFullWidth(NovaUI.separator())
    detailStack.addArrangedSubview(NovaUI.headline("README.md"))
    if plugin.readme.isEmpty {
      let fallback = NovaUI.label("这个插件没有附带 README.md 说明。", font: NovaUI.calloutFont, color: .secondaryLabelColor)
      detailStack.addArrangedSubview(fallback)
    } else {
      let box = NovaRoundedBox()
      box.radius = 8
      box.fill = { NSColor.textBackgroundColor.withAlphaComponent(0.55) }
      let textView = NovaAutoSizingTextView()
      textView.textStorage?.setAttributedString(Self.attributedReadme(plugin.readme))
      textView.translatesAutoresizingMaskIntoConstraints = false
      box.addSubview(textView)
      NSLayoutConstraint.activate([
        textView.topAnchor.constraint(equalTo: box.topAnchor, constant: 2),
        textView.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 2),
        textView.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -2),
        textView.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -2)
      ])
      detailStack.addFullWidth(box)
    }

    // 切插件后滚回顶部。
    detailScroll.contentView.scroll(to: .zero)
    detailScroll.reflectScrolledClipView(detailScroll.contentView)
  }

  private func badge(for plugin: NovaPlugin) -> NovaBadgeView {
    if plugin.builtin {
      return NovaBadgeView("内置", textColor: .secondaryLabelColor, fill: NSColor.quaternaryLabelColor)
    } else if plugin.overrides {
      return NovaBadgeView("替换内置", textColor: .controlAccentColor, fill: NSColor.controlAccentColor.withAlphaComponent(0.14))
    } else {
      return NovaBadgeView("已导入", textColor: .controlAccentColor, fill: NSColor.controlAccentColor.withAlphaComponent(0.14))
    }
  }

  private func metaRow(_ title: String, value: String, monospace: Bool = false) -> NSView {
    let field = NSTextField(wrappingLabelWithString: value)
    field.font = monospace ? .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize + 1, weight: .regular) : NovaUI.calloutFont
    field.textColor = .labelColor
    field.isSelectable = true
    field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    return metaRow(title, view: field)
  }

  private func metaRow(_ title: String, view content: NSView) -> NSView {
    let container = NSView()
    container.translatesAutoresizingMaskIntoConstraints = false
    let keyLabel = NovaUI.label(title, font: NovaUI.calloutFont, color: .secondaryLabelColor)
    keyLabel.alignment = .left
    keyLabel.translatesAutoresizingMaskIntoConstraints = false
    content.translatesAutoresizingMaskIntoConstraints = false
    content.setContentHuggingPriority(.init(1), for: .horizontal)
    container.addSubview(keyLabel)
    container.addSubview(content)
    NSLayoutConstraint.activate([
      keyLabel.leadingAnchor.constraint(equalTo: container.leadingAnchor),
      keyLabel.widthAnchor.constraint(equalToConstant: 60),
      keyLabel.firstBaselineAnchor.constraint(equalTo: content.firstBaselineAnchor),
      content.leadingAnchor.constraint(equalTo: keyLabel.trailingAnchor, constant: 10),
      content.trailingAnchor.constraint(equalTo: container.trailingAnchor),
      content.topAnchor.constraint(equalTo: container.topAnchor),
      content.bottomAnchor.constraint(equalTo: container.bottomAnchor)
    ])
    return container
  }

  private func validHTTPURL(_ raw: String) -> URL? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty,
          let url = URL(string: trimmed),
          let scheme = url.scheme?.lowercased(),
          scheme == "http" || scheme == "https",
          url.host != nil else { return nil }
    return url
  }

  private static func attributedReadme(_ text: String) -> NSAttributedString {
    let style = NSMutableParagraphStyle()
    style.lineSpacing = 3
    let base = NSMutableAttributedString(string: text, attributes: [
      .font: NSFont.systemFont(ofSize: 12.5),
      .foregroundColor: NSColor.labelColor,
      .paragraphStyle: style
    ])
    let fullRange = NSRange(location: 0, length: (text as NSString).length)
    linkDetector?.enumerateMatches(in: text, options: [], range: fullRange) { match, _, _ in
      guard let match, let url = match.url,
            let scheme = url.scheme?.lowercased(),
            scheme == "http" || scheme == "https" else { return }
      base.addAttributes([
        .link: url,
        .foregroundColor: NSColor.linkColor,
        .underlineStyle: NSUnderlineStyle.single.rawValue
      ], range: match.range)
    }
    return base
  }

  // MARK: - NSSplitViewDelegate

  func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposedMinimumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
    240
  }

  func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposedMaximumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
    min(420, max(240, splitView.bounds.width - 420))
  }

  func splitView(_ splitView: NSSplitView, shouldAdjustSizeOfSubview view: NSView) -> Bool {
    if view === leftPane {
      return splitView.bounds.width < leftPane.frame.width + 420
    }
    return true
  }

  // MARK: - NSSearchFieldDelegate

  func controlTextDidChange(_ obj: Notification) {
    refresh(autoSelectIfNeeded: false)
  }

  // MARK: - NSTableViewDataSource / Delegate

  func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

  func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool {
    if case .header = rows[row] { return true }
    return false
  }

  func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
    if case .plugin = rows[row] { return true }
    return false
  }

  func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
    switch rows[row] {
    case .header: return 26
    case .plugin(let plugin):
      let hasCaption = (plugin.usable && store.inUse(plugin)) || !plugin.usable
      return hasCaption ? 46 : 34
    }
  }

  func tableViewSelectionDidChange(_ notification: Notification) {
    let row = table.selectedRow
    if row >= 0, row < rows.count, case .plugin(let plugin) = rows[row] {
      selectedKey = plugin.key
    } else {
      selectedKey = nil
    }
    updateControls()
    updateDetail()
  }

  func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
    NovaPluginRowView()
  }

  func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
    switch rows[row] {
    case .header(let title):
      let cell = NSTableCellView()
      let label = NovaUI.label(title, font: NSFont.systemFont(ofSize: 11, weight: .semibold), color: .secondaryLabelColor)
      label.translatesAutoresizingMaskIntoConstraints = false
      cell.addSubview(label)
      NSLayoutConstraint.activate([
        label.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 12),
        label.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -12),
        label.bottomAnchor.constraint(equalTo: cell.bottomAnchor, constant: -3)
      ])
      return cell

    case .plugin(let plugin):
      return compactCell(plugin)
    }
  }

  private func compactCell(_ plugin: NovaPlugin) -> NSView {
    let inUse = plugin.usable && store.inUse(plugin)

    let nameLabel = NovaUI.label(plugin.name, font: NSFont.systemFont(ofSize: 13, weight: .medium), color: .labelColor)
    nameLabel.lineBreakMode = .byTruncatingTail
    nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

    let titleLine = NovaUI.hstack([nameLabel, badge(for: plugin)], spacing: 6, alignment: .centerY)
    titleLine.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

    var lines: [NSView] = [titleLine]
    if inUse {
      let caption = NovaUI.label("正在使用", font: NSFont.systemFont(ofSize: 10.5), color: .secondaryLabelColor)
      caption.lineBreakMode = .byTruncatingTail
      lines.append(caption)
    } else if !plugin.usable {
      let caption = NovaUI.label("校验未通过", font: NSFont.systemFont(ofSize: 10.5), color: .systemRed)
      caption.lineBreakMode = .byTruncatingTail
      lines.append(caption)
    }

    let leftCol = NovaUI.vstack(lines, spacing: 2)
    leftCol.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

    let toggle = NSSwitch()
    toggle.controlSize = .small
    toggle.state = inUse || store.isEnabled(plugin) ? .on : .off
    toggle.isEnabled = !inUse && plugin.usable
    toggle.setContentHuggingPriority(.required, for: .horizontal)
    toggle.setContentCompressionResistancePriority(.required, for: .horizontal)
    toggle.onAction { [weak self] control in
      let on = (control as? NSSwitch)?.state == .on
      if !(self?.store.setEnabled(plugin, on) ?? false) {
        self?.scheduleRefresh()
      }
    }

    let rowStack = NovaUI.hstack([leftCol, NovaUI.spacer(), toggle], spacing: 8, alignment: .centerY)
    rowStack.translatesAutoresizingMaskIntoConstraints = false

    let cell = NSTableCellView()
    cell.addSubview(rowStack)
    NSLayoutConstraint.activate([
      rowStack.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 12),
      rowStack.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -12),
      rowStack.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
    ])
    return cell
  }

  // MARK: - Import / Delete

  private func confirmDelete() {
    guard pendingDelete == nil, let plugin = selected, !plugin.builtin,
          let window = view.window ?? NovaPluginsWindow.shared.window else { return }
    pendingDelete = plugin
    updateControls()
    let alert = NSAlert()
    alert.messageText = "删除插件「\(plugin.name)」？"
    if plugin.overrides {
      alert.informativeText = "删除后回到内置的同名方案。"
    } else if plugin.type == "model" {
      alert.informativeText = "删除后将回到 Nova 默认模型。"
    } else {
      alert.informativeText = "正在用它的话，会换回自然码。"
    }
    alert.addButton(withTitle: "删除").hasDestructiveAction = true
    alert.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"
    alert.beginSheetModal(for: window) { [weak self] response in
      guard let self else { return }
      self.pendingDelete = nil
      if response == .alertFirstButtonReturn {
        self.store.delete(plugin)
        self.selectedKey = nil
      }
      self.scheduleRefresh()
    }
  }

  private func choose() {
    let panel = NSOpenPanel()
    panel.title = "导入插件"
    panel.message = "选 .novaplugin 文件，或者解开后的插件文件夹。"
    panel.canChooseFiles = true
    panel.canChooseDirectories = true
    panel.allowsMultipleSelection = true
    panel.allowedContentTypes = [UTType(filenameExtension: "novaplugin"), .zip, .folder].compactMap { $0 }
    NSApp.activate(ignoringOtherApps: true)
    guard panel.runModal() == .OK else { return }
    for url in panel.urls { store.importPlugin(url) }
  }
}
