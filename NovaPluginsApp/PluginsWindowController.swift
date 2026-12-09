//
//  PluginsWindowController.swift
//  NovaPlugins
//
//  Nova 插件中心主窗口与双栏视图控制器：顶栏分段切换（已安装 / 插件市场）、分类筛选、搜索、
//  源设置、本地导入，左栏列表状态药丸，右栏插件详情、声明式设置卡片、下载进度与 README 预览。
//

import AppKit
import Combine
import UniformTypeIdentifiers

final class PluginsCenterViewController: NSViewController,
  NSSplitViewDelegate, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate
{
  private enum ListRow {
    case header(String)
    case installed(NovaPlugin)
    case market(MarketPlugin)
  }

  private static let categories: [(title: String, type: String)] = [
    ("全部", ""),
    ("双拼方案", "shuangpin"),
    ("码表方案", "table"),
    ("辅助码", "aux"),
    ("功能钩子", "hook"),
    ("词库", "dict"),
    ("短语", "phrase"),
    ("拼写规则", "algebra"),
    ("按键映射", "keymap"),
    ("语言模型", "model"),
    ("外观主题", "theme")
  ]

  private static let groupOrder: [(title: String, type: String)] = Array(categories.dropFirst())
  private static let knownTypes = Set(groupOrder.map(\.type))

  let store: PluginCenterStore

  // Top Header Bar
  private let tabControl = NSSegmentedControl()
  private let categoryPopup = NSPopUpButton(frame: .zero, pullsDown: false)
  private let searchField = NSSearchField()
  private let refreshSpinner = NSProgressIndicator()
  private let refreshButton = NSButton(title: "刷新市场", target: nil, action: nil)
  private let sourceButton = NSButton(title: "源设置…", target: nil, action: nil)
  private let importButton = NSButton(title: "导入插件/词库…", target: nil, action: nil)

  // Split View
  private let splitView = NSSplitView()
  private let leftPane = NSView()
  private let rightPane = NSView()
  private var didSetInitialSplit = false

  // Left List
  private let table = NSTableView()
  private let emptyStateStack = PluginsUI.vstack([], spacing: 8)
  private let emptyStateLabel = NSTextField(wrappingLabelWithString: "")
  private let emptyRetryButton = NSButton(title: "重新加载市场", target: nil, action: nil)
  private let openPluginsDirButton = NSButton(title: "打开插件文件夹", target: nil, action: nil)
  private let submitPluginButton = NSButton(title: "提交插件…", target: nil, action: nil)

  // Right Detail
  private let detailScroll = NSScrollView()
  private let detailDoc = PluginsFlippedView()
  private let detailStack = PluginsUI.vstack([], spacing: 14)
  private let emptyDetailLabel = PluginsUI.label("从左侧选择一个插件查看详情", color: .secondaryLabelColor)

  // Live download progress references inside detailStack
  private weak var activeProgressBar: NSProgressIndicator?
  private weak var activeProgressText: NSTextField?
  private var activeProgressID: String?

  // Collapsible status banner at bottom of right pane
  private let statusSeparator = PluginsUI.separator()
  private let statusBarContainer = NSView()
  private let statusField = NSTextField(wrappingLabelWithString: "")
  private let statusDismiss = NSButton()

  // State
  private var selectedCategoryType = ""
  private var rows = [ListRow]()
  private var shownRowSignatures = [String]()
  private var selectedInstalledKey: String?
  private var selectedMarketID: String?
  private var detailSignature = ""
  private var scheduledRefresh = false
  private var subscriptions = Set<AnyCancellable>()

  init(store: PluginCenterStore) {
    self.store = store
    super.init(nibName: nil, bundle: nil)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func loadView() {
    let root = PluginsDropContainerView(frame: NSRect(x: 0, y: 0, width: 920, height: 600))
    root.onDropURLs = { [weak self] urls in
      guard let self else { return }
      self.store.activeTab = .installed
      self.store.enqueueImports(urls)
    }
    view = root

    let topBar = buildTopBar()
    let topSep = PluginsUI.separator()
    topSep.translatesAutoresizingMaskIntoConstraints = false

    splitView.isVertical = true
    splitView.dividerStyle = .thin
    splitView.delegate = self
    splitView.translatesAutoresizingMaskIntoConstraints = false

    buildLeftPane()
    buildRightPane()
    splitView.addArrangedSubview(leftPane)
    splitView.addArrangedSubview(rightPane)
    splitView.setHoldingPriority(.init(260), forSubviewAt: 0)
    splitView.setHoldingPriority(.init(240), forSubviewAt: 1)

    root.addSubview(topBar)
    root.addSubview(topSep)
    root.addSubview(splitView)

    NSLayoutConstraint.activate([
      topBar.topAnchor.constraint(equalTo: root.topAnchor, constant: 10),
      topBar.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
      topBar.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),

      topSep.topAnchor.constraint(equalTo: topBar.bottomAnchor, constant: 10),
      topSep.leadingAnchor.constraint(equalTo: root.leadingAnchor),
      topSep.trailingAnchor.constraint(equalTo: root.trailingAnchor),

      splitView.topAnchor.constraint(equalTo: topSep.bottomAnchor),
      splitView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
      splitView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
      splitView.bottomAnchor.constraint(equalTo: root.bottomAnchor)
    ])

    bindStore()
    refresh(autoSelect: true)
  }

  override func viewDidLayout() {
    super.viewDidLayout()
    if !didSetInitialSplit && splitView.bounds.width >= 760 {
      didSetInitialSplit = true
      splitView.setPosition(310, ofDividerAt: 0)
    }
  }

  func focusSearch() {
    view.window?.makeFirstResponder(searchField)
  }

  // MARK: - Build Header / Left / Right

  private func buildTopBar() -> NSView {
    tabControl.segmentCount = 2
    tabControl.segmentStyle = .rounded
    tabControl.trackingMode = .selectOne
    tabControl.setLabel("已安装", forSegment: 0)
    tabControl.setLabel("插件市场", forSegment: 1)
    tabControl.selectedSegment = store.activeTab.rawValue
    tabControl.setContentHuggingPriority(.required, for: .horizontal)
    tabControl.onControlAction { [weak self] ctrl in
      guard let self, let seg = ctrl as? NSSegmentedControl,
            let tab = PluginCenterStore.Tab(rawValue: seg.selectedSegment) else { return }
      if self.store.activeTab != tab {
        self.store.activeTab = tab
        if tab == .market && self.store.marketPlugins.isEmpty && !self.store.marketLoading {
          self.store.refreshMarket()
        }
        self.refresh(autoSelect: true)
      }
    }

    for item in Self.categories {
      categoryPopup.addItem(withTitle: item.title)
      categoryPopup.lastItem?.representedObject = item.type
    }
    categoryPopup.controlSize = .regular
    categoryPopup.setContentHuggingPriority(.required, for: .horizontal)
    categoryPopup.widthAnchor.constraint(greaterThanOrEqualToConstant: 108).isActive = true
    categoryPopup.onControlAction { [weak self] ctrl in
      guard let self, let pb = ctrl as? NSPopUpButton else { return }
      self.selectedCategoryType = pb.selectedItem?.representedObject as? String ?? ""
      self.refresh(autoSelect: true)
    }

    searchField.placeholderString = "搜索名称、ID、说明、作者…"
    searchField.delegate = self
    searchField.sendsSearchStringImmediately = true
    searchField.sendsWholeSearchString = false
    searchField.widthAnchor.constraint(greaterThanOrEqualToConstant: 160).isActive = true
    searchField.widthAnchor.constraint(lessThanOrEqualToConstant: 240).isActive = true
    searchField.onControlAction { [weak self] _ in self?.refresh(autoSelect: false) }

    refreshSpinner.style = .spinning
    refreshSpinner.controlSize = .small
    refreshSpinner.isDisplayedWhenStopped = false

    refreshButton.bezelStyle = .rounded
    refreshButton.onControlAction { [weak self] _ in self?.store.refreshMarket() }

    sourceButton.bezelStyle = .rounded
    sourceButton.onControlAction { [weak self] _ in self?.presentSourceSettingsSheet() }

    importButton.bezelStyle = .rounded
    importButton.onControlAction { [weak self] _ in self?.chooseLocalPackages() }

    let bar = PluginsUI.hstack([
      tabControl,
      categoryPopup,
      searchField,
      PluginsUI.spacer(),
      refreshSpinner,
      refreshButton,
      sourceButton,
      importButton
    ], spacing: 8, alignment: .centerY)
    bar.translatesAutoresizingMaskIntoConstraints = false
    return bar
  }

  private func buildLeftPane() {
    leftPane.translatesAutoresizingMaskIntoConstraints = false

    let column = NSTableColumn(identifier: .init("plugin_col"))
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

    emptyStateLabel.font = PluginsUI.calloutFont
    emptyStateLabel.textColor = .secondaryLabelColor
    emptyStateLabel.alignment = .center
    emptyStateLabel.preferredMaxLayoutWidth = 240

    emptyRetryButton.bezelStyle = .rounded
    emptyRetryButton.controlSize = .small
    emptyRetryButton.onControlAction { [weak self] _ in self?.store.refreshMarket() }

    emptyStateStack.alignment = .centerX
    emptyStateStack.addArrangedSubview(emptyStateLabel)
    emptyStateStack.addArrangedSubview(emptyRetryButton)
    emptyStateStack.isHidden = true
    emptyStateStack.translatesAutoresizingMaskIntoConstraints = false

    let bottomSep = PluginsUI.separator()
    bottomSep.translatesAutoresizingMaskIntoConstraints = false

    openPluginsDirButton.bezelStyle = .rounded
    openPluginsDirButton.controlSize = .small
    openPluginsDirButton.onControlAction { [weak self] _ in
      guard let dir = self?.store.userPluginsDir else { return }
      try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
      NSWorkspace.shared.open(dir)
    }

    // 投稿走 nova-plugins 的「提交插件」Issue 表单，由 GitHub Action 自动校验并开 PR（在浏览器里打开，本应用不联网提交）。
    submitPluginButton.bezelStyle = .rounded
    submitPluginButton.controlSize = .small
    submitPluginButton.toolTip = "在浏览器里打开插件投稿页：填写插件包下载地址，自动校验后由维护者收录"
    submitPluginButton.onControlAction { _ in
      if let url = URL(string: "https://github.com/nova-ime/nova-plugins/issues/new?template=submit-plugin.yml") { NSWorkspace.shared.open(url) }
    }

    let hintLabel = PluginsUI.label("支持拖入 .novaplugin 安装", font: PluginsUI.captionFont, color: .tertiaryLabelColor)
    let bottomBar = PluginsUI.hstack([openPluginsDirButton, submitPluginButton, PluginsUI.spacer(), hintLabel], spacing: 6, alignment: .centerY)
    bottomBar.translatesAutoresizingMaskIntoConstraints = false

    leftPane.addSubview(listScroll)
    leftPane.addSubview(emptyStateStack)
    leftPane.addSubview(bottomSep)
    leftPane.addSubview(bottomBar)

    NSLayoutConstraint.activate([
      listScroll.topAnchor.constraint(equalTo: leftPane.topAnchor),
      listScroll.leadingAnchor.constraint(equalTo: leftPane.leadingAnchor),
      listScroll.trailingAnchor.constraint(equalTo: leftPane.trailingAnchor),
      listScroll.bottomAnchor.constraint(equalTo: bottomSep.topAnchor),

      emptyStateStack.centerXAnchor.constraint(equalTo: listScroll.centerXAnchor),
      emptyStateStack.centerYAnchor.constraint(equalTo: listScroll.centerYAnchor),
      emptyStateStack.leadingAnchor.constraint(greaterThanOrEqualTo: leftPane.leadingAnchor, constant: 16),
      emptyStateStack.trailingAnchor.constraint(lessThanOrEqualTo: leftPane.trailingAnchor, constant: -16),

      bottomSep.leadingAnchor.constraint(equalTo: leftPane.leadingAnchor),
      bottomSep.trailingAnchor.constraint(equalTo: leftPane.trailingAnchor),
      bottomSep.bottomAnchor.constraint(equalTo: bottomBar.topAnchor, constant: -8),

      bottomBar.leadingAnchor.constraint(equalTo: leftPane.leadingAnchor, constant: 10),
      bottomBar.trailingAnchor.constraint(equalTo: leftPane.trailingAnchor, constant: -10),
      bottomBar.bottomAnchor.constraint(equalTo: leftPane.bottomAnchor, constant: -8),
      bottomBar.heightAnchor.constraint(equalToConstant: 24)
    ])
  }

  private func buildRightPane() {
    rightPane.translatesAutoresizingMaskIntoConstraints = false

    detailScroll.drawsBackground = false
    detailScroll.hasVerticalScroller = true
    detailScroll.autohidesScrollers = true
    detailScroll.borderType = .noBorder
    detailScroll.translatesAutoresizingMaskIntoConstraints = false

    detailDoc.translatesAutoresizingMaskIntoConstraints = false
    detailStack.translatesAutoresizingMaskIntoConstraints = false
    detailDoc.addSubview(detailStack)
    detailScroll.documentView = detailDoc

    let clip = detailScroll.contentView
    NSLayoutConstraint.activate([
      detailDoc.topAnchor.constraint(equalTo: clip.topAnchor),
      detailDoc.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
      detailDoc.widthAnchor.constraint(equalTo: clip.widthAnchor),
      detailStack.topAnchor.constraint(equalTo: detailDoc.topAnchor, constant: 20),
      detailStack.leadingAnchor.constraint(equalTo: detailDoc.leadingAnchor, constant: 24),
      detailStack.trailingAnchor.constraint(equalTo: detailDoc.trailingAnchor, constant: -24),
      detailStack.bottomAnchor.constraint(equalTo: detailDoc.bottomAnchor, constant: -20)
    ])

    emptyDetailLabel.translatesAutoresizingMaskIntoConstraints = false

    statusSeparator.translatesAutoresizingMaskIntoConstraints = false
    statusSeparator.isHidden = true

    statusBarContainer.translatesAutoresizingMaskIntoConstraints = false
    statusBarContainer.isHidden = true

    statusField.font = PluginsUI.captionFont
    statusField.textColor = .secondaryLabelColor
    statusField.isSelectable = true
    statusField.lineBreakMode = .byWordWrapping
    statusField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    statusField.translatesAutoresizingMaskIntoConstraints = false

    statusDismiss.bezelStyle = .inline
    statusDismiss.isBordered = false
    statusDismiss.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "关闭提示")
    statusDismiss.contentTintColor = .secondaryLabelColor
    statusDismiss.translatesAutoresizingMaskIntoConstraints = false
    statusDismiss.onControlAction { [weak self] _ in
      self?.store.statusMessage = nil
      self?.store.statusIsError = false
    }

    statusBarContainer.addSubview(statusField)
    statusBarContainer.addSubview(statusDismiss)
    NSLayoutConstraint.activate([
      statusField.topAnchor.constraint(equalTo: statusBarContainer.topAnchor, constant: 8),
      statusField.leadingAnchor.constraint(equalTo: statusBarContainer.leadingAnchor, constant: 16),
      statusField.trailingAnchor.constraint(equalTo: statusDismiss.leadingAnchor, constant: -8),
      statusField.bottomAnchor.constraint(equalTo: statusBarContainer.bottomAnchor, constant: -8),
      statusDismiss.trailingAnchor.constraint(equalTo: statusBarContainer.trailingAnchor, constant: -12),
      statusDismiss.centerYAnchor.constraint(equalTo: statusBarContainer.centerYAnchor),
      statusDismiss.widthAnchor.constraint(equalToConstant: 16),
      statusDismiss.heightAnchor.constraint(equalToConstant: 16)
    ])

    let bottomStack = PluginsUI.vstack([statusSeparator, statusBarContainer], spacing: 0)
    bottomStack.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
      statusSeparator.widthAnchor.constraint(equalTo: bottomStack.widthAnchor),
      statusBarContainer.widthAnchor.constraint(equalTo: bottomStack.widthAnchor)
    ])

    rightPane.addSubview(detailScroll)
    rightPane.addSubview(emptyDetailLabel)
    rightPane.addSubview(bottomStack)

    NSLayoutConstraint.activate([
      detailScroll.topAnchor.constraint(equalTo: rightPane.topAnchor),
      detailScroll.leadingAnchor.constraint(equalTo: rightPane.leadingAnchor),
      detailScroll.trailingAnchor.constraint(equalTo: rightPane.trailingAnchor),
      detailScroll.bottomAnchor.constraint(equalTo: bottomStack.topAnchor),

      emptyDetailLabel.centerXAnchor.constraint(equalTo: detailScroll.centerXAnchor),
      emptyDetailLabel.centerYAnchor.constraint(equalTo: detailScroll.centerYAnchor),

      bottomStack.leadingAnchor.constraint(equalTo: rightPane.leadingAnchor),
      bottomStack.trailingAnchor.constraint(equalTo: rightPane.trailingAnchor),
      bottomStack.bottomAnchor.constraint(equalTo: rightPane.bottomAnchor)
    ])
  }

  // MARK: - Bindings & Scheduling

  private func bindStore() {
    store.objectWillChange.sink { [weak self] _ in
      self?.scheduleRefresh()
    }.store(in: &subscriptions)

    store.$focusPluginID.compactMap { $0 }.sink { [weak self] pluginID in
      guard let self else { return }
      if let plugin = self.store.installedPlugin(id: pluginID) {
        self.selectedInstalledKey = plugin.key
      }
      self.selectedMarketID = pluginID
      self.scheduleRefresh()
    }.store(in: &subscriptions)
  }

  private func scheduleRefresh() {
    guard !scheduledRefresh else { return }
    scheduledRefresh = true
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.scheduledRefresh = false
      self.refresh(autoSelect: false)
    }
  }

  // MARK: - Filtering & Refresh

  private func matchesQuery(_ name: String, _ id: String, _ desc: String, _ author: String, _ typeName: String) -> Bool {
    let query = searchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !query.isEmpty else { return true }
    return name.lowercased().contains(query)
      || id.lowercased().contains(query)
      || desc.lowercased().contains(query)
      || author.lowercased().contains(query)
      || typeName.lowercased().contains(query)
  }

  private func buildRows() -> [ListRow] {
    var out = [ListRow]()
    let cat = selectedCategoryType
    switch store.activeTab {
    case .installed:
      let list = store.installedPlugins.filter { plugin in
        (cat.isEmpty || plugin.type == cat)
          && matchesQuery(plugin.name, plugin.id, plugin.description, plugin.author, plugin.typeName)
      }
      if !cat.isEmpty {
        return list.map { .installed($0) }
      }
      for group in Self.groupOrder {
        let items = list.filter { $0.type == group.type }
        if !items.isEmpty {
          out.append(.header(group.title))
          out += items.map { .installed($0) }
        }
      }
      let others = list.filter { !Self.knownTypes.contains($0.type) }
      if !others.isEmpty {
        out.append(.header("其他"))
        out += others.map { .installed($0) }
      }

    case .market:
      let list = store.marketPlugins.filter { entry in
        (cat.isEmpty || entry.type == cat)
          && matchesQuery(entry.name, entry.id, entry.description, entry.author, entry.typeName)
      }
      if !cat.isEmpty {
        return list.map { .market($0) }
      }
      for group in Self.groupOrder {
        let items = list.filter { $0.type == group.type }
        if !items.isEmpty {
          out.append(.header(group.title))
          out += items.map { .market($0) }
        }
      }
      let others = list.filter { !Self.knownTypes.contains($0.type) }
      if !others.isEmpty {
        out.append(.header("其他"))
        out += others.map { .market($0) }
      }
    }
    return out
  }

  private func rowSignature(_ row: ListRow) -> String {
    switch row {
    case .header(let title):
      return "H:" + title
    case .installed(let p):
      let hasUpd = store.availableUpdate(for: p) != nil
      return "I:\(p.key)|\(p.version)|\(store.inUse(p))|\(store.isEnabled(p))|\(p.usable)|\(hasUpd)"
    case .market(let m):
      let inst = store.installedPlugin(id: m.id)
      let inUse = inst.map { store.inUse($0) } ?? false
      let upd = inst.map { !$0.builtin && PluginCenterStore.isNewerVersion(m.version, than: $0.version) } ?? false
      let dl = store.downloadingProgress[m.id] != nil
      return "M:\(m.id)|\(m.version)|\(inst?.version ?? "-")|\(inUse)|\(upd)|\(dl)"
    }
  }

  func refresh(autoSelect: Bool) {
    // Update top tabs & counts
    let instCount = store.installedPlugins.count
    let mktCount = store.marketPlugins.count
    let updCount = store.updatableCount
    let instLabel = updCount > 0 ? "已安装 (\(instCount) · \(updCount) 可更新)" : "已安装 (\(instCount))"
    let mktLabel = mktCount > 0
      ? (updCount > 0 ? "插件市场 (\(mktCount) · \(updCount) 可更新)" : "插件市场 (\(mktCount))")
      : "插件市场"
    tabControl.setLabel(instLabel, forSegment: 0)
    tabControl.setLabel(mktLabel, forSegment: 1)
    if tabControl.selectedSegment != store.activeTab.rawValue {
      tabControl.selectedSegment = store.activeTab.rawValue
    }

    refreshButton.isEnabled = !store.marketLoading
    importButton.isEnabled = !store.localImporting
    if store.marketLoading || store.localImporting {
      refreshSpinner.startAnimation(nil)
    } else {
      refreshSpinner.stopAnimation(nil)
    }

    let newRows = buildRows()
    let sigs = newRows.map(rowSignature)
    if sigs != shownRowSignatures {
      shownRowSignatures = sigs
      rows = newRows
      table.reloadData()
    }

    updateEmptyState()
    syncTableSelection(autoSelect: autoSelect)
    updateStatusBanner()
    updateDetailPane()
  }

  private func updateEmptyState() {
    guard rows.isEmpty else {
      emptyStateStack.isHidden = true
      return
    }
    emptyStateStack.isHidden = false
    if store.activeTab == .market {
      if store.marketLoading {
        emptyStateLabel.stringValue = "正在加载插件市场…"
        emptyRetryButton.isHidden = true
      } else if let err = store.marketError {
        emptyStateLabel.stringValue = err
        emptyRetryButton.isHidden = false
      } else {
        emptyStateLabel.stringValue = "没有匹配的插件"
        emptyRetryButton.isHidden = true
      }
    } else {
      emptyStateLabel.stringValue = "没有匹配的已安装插件"
      emptyRetryButton.isHidden = true
    }
  }

  private func syncTableSelection(autoSelect: Bool) {
    switch store.activeTab {
    case .installed:
      if let key = selectedInstalledKey,
         let idx = rows.firstIndex(where: { if case .installed(let p) = $0 { return p.key == key } else { return false } }) {
        if table.selectedRow != idx { table.selectRowIndexes([idx], byExtendingSelection: false) }
      } else if autoSelect || selectedInstalledKey != nil {
        if let firstIdx = rows.firstIndex(where: { if case .installed = $0 { return true } else { return false } }),
           case .installed(let first) = rows[firstIdx] {
          selectedInstalledKey = first.key
          table.selectRowIndexes([firstIdx], byExtendingSelection: false)
        } else {
          selectedInstalledKey = nil
          table.deselectAll(nil)
        }
      }
    case .market:
      if let id = selectedMarketID,
         let idx = rows.firstIndex(where: { if case .market(let m) = $0 { return m.id == id } else { return false } }) {
        if table.selectedRow != idx { table.selectRowIndexes([idx], byExtendingSelection: false) }
      } else if autoSelect || selectedMarketID != nil {
        if let firstIdx = rows.firstIndex(where: { if case .market = $0 { return true } else { return false } }),
           case .market(let first) = rows[firstIdx] {
          selectedMarketID = first.id
          table.selectRowIndexes([firstIdx], byExtendingSelection: false)
        } else {
          selectedMarketID = nil
          table.deselectAll(nil)
        }
      }
    }
  }

  private func updateStatusBanner() {
    let msg = store.statusMessage ?? ""
    statusField.stringValue = msg
    statusField.textColor = store.statusIsError ? .systemRed : .secondaryLabelColor
    statusField.preferredMaxLayoutWidth = max(240, rightPane.bounds.width - 56)
    let hidden = msg.isEmpty
    statusSeparator.isHidden = hidden
    statusBarContainer.isHidden = hidden
  }

  // MARK: - Detail Pane

  private var selectedInstalled: NovaPlugin? {
    guard let key = selectedInstalledKey else { return nil }
    return store.installedPlugins.first { $0.key == key }
  }

  private var selectedMarket: MarketPlugin? {
    guard let id = selectedMarketID else { return nil }
    return store.marketPlugins.first { $0.id == id }
  }

  private func currentDetailSignature() -> String {
    switch store.activeTab {
    case .installed:
      guard let p = selectedInstalled else { return "I:<none>" }
      let updVer = store.availableUpdate(for: p)?.version ?? ""
      let dl = store.downloadingProgress[p.id] != nil
      return [
        "I", p.key, p.name, p.version, p.type, p.author, p.license, p.homepage, p.description, p.readme,
        String(store.inUse(p)), String(store.isEnabled(p)), String(p.usable), updVer, String(dl),
        p.settings.map { "\($0.key):\($0.type):\($0.defaultValue)" }.joined(separator: ","),
        p.problems.joined(separator: "|")
      ].joined(separator: "\u{1e}")

    case .market:
      guard let m = selectedMarket else { return "M:<none>" }
      let inst = store.installedPlugin(id: m.id)
      let dl = store.downloadingProgress[m.id] != nil
      return [
        "M", m.id, m.name, m.version, m.type, m.author, m.license, m.homepage, m.description, m.readme,
        m.sha256, String(m.sizeBytes), m.minNovaVersion,
        inst?.version ?? "-", String(inst?.builtin ?? false), String(dl)
      ].joined(separator: "\u{1e}")
    }
  }

  private func updateLiveDownloadProgressIfNeeded() {
    guard let id = activeProgressID, let frac = store.downloadingProgress[id] else { return }
    activeProgressBar?.doubleValue = frac
    activeProgressText?.stringValue = String(format: "正在下载并校验… %.0f%%", frac * 100)
  }

  private func updateDetailPane() {
    let sig = currentDetailSignature()
    if sig == detailSignature {
      updateLiveDownloadProgressIfNeeded()
      return
    }
    detailSignature = sig
    activeProgressBar = nil
    activeProgressText = nil
    activeProgressID = nil
    detailStack.arrangedSubviews.forEach { $0.removeFromSuperview() }

    switch store.activeTab {
    case .installed:
      guard let plugin = selectedInstalled else {
        emptyDetailLabel.isHidden = false
        detailScroll.isHidden = true
        return
      }
      emptyDetailLabel.isHidden = true
      detailScroll.isHidden = false
      renderInstalledDetail(plugin)

    case .market:
      guard let entry = selectedMarket else {
        emptyDetailLabel.isHidden = false
        detailScroll.isHidden = true
        return
      }
      emptyDetailLabel.isHidden = true
      detailScroll.isHidden = false
      renderMarketDetail(entry)
    }

    detailScroll.contentView.scroll(to: .zero)
    detailScroll.reflectScrolledClipView(detailScroll.contentView)
  }

  private func renderInstalledDetail(_ plugin: NovaPlugin) {
    let inUse = store.inUse(plugin)
    let updateEntry = store.availableUpdate(for: plugin)

    let titleLabel = NSTextField(wrappingLabelWithString: plugin.name)
    titleLabel.font = PluginsUI.titleFont
    titleLabel.textColor = .labelColor
    titleLabel.isSelectable = true
    titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

    var subViews: [NSView] = [
      PluginsPillBadge(plugin.typeName, textColor: .secondaryLabelColor, fill: NSColor.quaternaryLabelColor)
    ]
    if !plugin.version.isEmpty {
      subViews.append(PluginsUI.label("v\(plugin.version)", font: PluginsUI.captionFont, color: .secondaryLabelColor, selectable: true))
    }
    if plugin.builtin {
      subViews.append(PluginsPillBadge("核心内置", textColor: .secondaryLabelColor, fill: NSColor.quaternaryLabelColor))
    } else if plugin.overrides {
      subViews.append(PluginsPillBadge("覆盖内置", textColor: .controlAccentColor, fill: NSColor.controlAccentColor.withAlphaComponent(0.14)))
    } else {
      subViews.append(PluginsPillBadge("用户安装", textColor: .controlAccentColor, fill: NSColor.controlAccentColor.withAlphaComponent(0.14)))
    }
    if !plugin.usable {
      subViews.append(PluginsPillBadge("校验未通过", textColor: .systemRed, fill: NSColor.systemRed.withAlphaComponent(0.14)))
    }
    let titleCol = PluginsUI.vstack([titleLabel, PluginsUI.hstack(subViews, spacing: 6)], spacing: 5)
    titleCol.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

    var rightControls = [NSView]()
    if let upd = updateEntry {
      let updateBtn = NSButton(title: "更新到 v\(upd.version)", target: nil, action: nil)
      updateBtn.bezelStyle = .rounded
      updateBtn.bezelColor = .controlAccentColor
      updateBtn.isEnabled = store.downloadingProgress[plugin.id] == nil
      updateBtn.onControlAction { [weak self] _ in
        self?.store.installFromMarket(upd)
      }
      rightControls.append(updateBtn)
    }

    let enableSwitch = NSSwitch()
    enableSwitch.state = (inUse || store.isEnabled(plugin)) ? .on : .off
    enableSwitch.isEnabled = !inUse && plugin.usable
    enableSwitch.onControlAction { [weak self] ctrl in
      let on = (ctrl as? NSSwitch)?.state == .on
      if !(self?.store.setEnabled(plugin, on) ?? false) {
        self?.scheduleRefresh()
      }
    }
    rightControls.append(enableSwitch)

    let headerRow = PluginsUI.hstack([titleCol, PluginsUI.spacer()] + rightControls, spacing: 10, alignment: .centerY)
    detailStack.addFullWidthItem(headerRow)

    if inUse {
      detailStack.addArrangedSubview(
        PluginsUI.label("正在使用该方案；如需停用或卸载，请先在 Nova 设置「输入方式」中切换其他方案。",
                        font: PluginsUI.captionFont, color: .secondaryLabelColor)
      )
    }

    if let frac = store.downloadingProgress[plugin.id] {
      detailStack.addFullWidthItem(makeProgressCard(pluginID: plugin.id, fraction: frac))
    }

    if !plugin.description.isEmpty {
      let desc = NSTextField(wrappingLabelWithString: plugin.description)
      desc.font = PluginsUI.bodyFont
      desc.textColor = .labelColor
      desc.isSelectable = true
      desc.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
      detailStack.addFullWidthItem(desc)
    }

    // Action buttons row
    let finderBtn = NSButton(title: "在访达中显示", target: nil, action: nil)
    finderBtn.bezelStyle = .rounded
    finderBtn.controlSize = .small
    finderBtn.onControlAction { _ in
      NSWorkspace.shared.activateFileViewerSelecting([plugin.url])
    }
    var actionItems: [NSView] = [finderBtn]

    if let homeURL = validHTTPURL(plugin.homepage) {
      let homeBtn = NSButton(title: "项目主页", target: nil, action: nil)
      homeBtn.bezelStyle = .rounded
      homeBtn.controlSize = .small
      homeBtn.toolTip = homeURL.absoluteString
      homeBtn.onControlAction { _ in NSWorkspace.shared.open(homeURL) }
      actionItems.append(homeBtn)
    }

    if !plugin.builtin {
      actionItems.append(PluginsUI.spacer())
      let uninstallBtn = NSButton(title: "卸载", target: nil, action: nil)
      uninstallBtn.bezelStyle = .rounded
      uninstallBtn.controlSize = .small
      uninstallBtn.contentTintColor = .systemRed
      uninstallBtn.onControlAction { [weak self] _ in self?.confirmUninstall(plugin) }
      actionItems.append(uninstallBtn)
    }
    detailStack.addFullWidthItem(PluginsUI.hstack(actionItems, spacing: 8, alignment: .centerY))

    // Metadata card
    var metaRows: [NSView] = [metaRow("ID", value: plugin.id, monospace: true)]
    if !plugin.author.isEmpty { metaRows.append(metaRow("作者", value: plugin.author)) }
    if !plugin.license.isEmpty { metaRows.append(metaRow("许可", value: plugin.license)) }
    if !plugin.source.isEmpty { metaRows.append(metaRow("来源", value: plugin.source)) }
    if plugin.type == "model" {
      if !plugin.modelArch.isEmpty { metaRows.append(metaRow("架构", value: plugin.modelArch, monospace: true)) }
      metaRows.append(metaRow("大小", value: PluginCenterStore.formatBytes(plugin.modelSizeBytes)))
      if !plugin.modelEval.isEmpty { metaRows.append(metaRow("评测", value: plugin.modelEval)) }
    }
    detailStack.addFullWidthItem(wrapInCard(metaRows))

    // Problems card
    if !plugin.problems.isEmpty {
      detailStack.addFullWidthItem(buildProblemsCard(plugin.problems))
    }

    // Declarative settings card
    if !plugin.settings.isEmpty && plugin.usable {
      detailStack.addFullWidthItem(PluginsUI.separator())
      detailStack.addArrangedSubview(PluginsUI.label("插件设置", font: PluginsUI.headlineFont))
      detailStack.addFullWidthItem(buildSettingsCard(for: plugin))
    }

    // README card
    detailStack.addFullWidthItem(PluginsUI.separator())
    detailStack.addArrangedSubview(PluginsUI.label("说明文档", font: PluginsUI.headlineFont))
    let docText = plugin.readme.isEmpty ? plugin.description : plugin.readme
    if docText.isEmpty {
      detailStack.addArrangedSubview(PluginsUI.label("该插件未附带 README.md 说明。", font: PluginsUI.calloutFont, color: .secondaryLabelColor))
    } else {
      detailStack.addFullWidthItem(buildReadmeBox(docText))
    }
  }

  private func renderMarketDetail(_ entry: MarketPlugin) {
    let installed = store.installedPlugin(id: entry.id)
    let compatible = store.isCompatible(entry)
    let isDownloading = store.downloadingProgress[entry.id] != nil
    let hasNewer = installed.map { !$0.builtin && PluginCenterStore.isNewerVersion(entry.version, than: $0.version) } ?? false

    let titleLabel = NSTextField(wrappingLabelWithString: entry.name)
    titleLabel.font = PluginsUI.titleFont
    titleLabel.textColor = .labelColor
    titleLabel.isSelectable = true
    titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

    var subViews: [NSView] = [
      PluginsPillBadge(entry.typeName, textColor: .secondaryLabelColor, fill: NSColor.quaternaryLabelColor)
    ]
    if !entry.version.isEmpty {
      subViews.append(PluginsUI.label("v\(entry.version)", font: PluginsUI.captionFont, color: .secondaryLabelColor, selectable: true))
    }
    if let inst = installed {
      if hasNewer {
        subViews.append(PluginsPillBadge("已装 v\(inst.version)", textColor: .systemOrange, fill: NSColor.systemOrange.withAlphaComponent(0.14)))
      } else {
        subViews.append(PluginsPillBadge("已安装", textColor: .systemGreen, fill: NSColor.systemGreen.withAlphaComponent(0.14)))
      }
    }
    let titleCol = PluginsUI.vstack([titleLabel, PluginsUI.hstack(subViews, spacing: 6)], spacing: 5)
    titleCol.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

    let primaryBtn = NSButton(title: "", target: nil, action: nil)
    primaryBtn.bezelStyle = .rounded
    primaryBtn.controlSize = .regular

    if !compatible {
      primaryBtn.title = "需要 Nova \(entry.minNovaVersion)"
      primaryBtn.isEnabled = false
    } else if isDownloading {
      primaryBtn.title = "正在安装…"
      primaryBtn.isEnabled = false
    } else if hasNewer {
      primaryBtn.title = "更新到 v\(entry.version)"
      primaryBtn.bezelColor = .controlAccentColor
      primaryBtn.onControlAction { [weak self] _ in self?.store.installFromMarket(entry) }
    } else if let inst = installed {
      primaryBtn.title = "已安装 · 查看设置"
      primaryBtn.onControlAction { [weak self] _ in
        guard let self else { return }
        self.selectedInstalledKey = inst.key
        self.store.activeTab = .installed
        self.refresh(autoSelect: false)
      }
    } else {
      primaryBtn.title = "一键安装"
      primaryBtn.bezelColor = .controlAccentColor
      primaryBtn.onControlAction { [weak self] _ in self?.store.installFromMarket(entry) }
    }

    let headerRow = PluginsUI.hstack([titleCol, PluginsUI.spacer(), primaryBtn], spacing: 12, alignment: .centerY)
    detailStack.addFullWidthItem(headerRow)

    if let frac = store.downloadingProgress[entry.id] {
      detailStack.addFullWidthItem(makeProgressCard(pluginID: entry.id, fraction: frac))
    }

    if !entry.description.isEmpty {
      let desc = NSTextField(wrappingLabelWithString: entry.description)
      desc.font = PluginsUI.bodyFont
      desc.textColor = .labelColor
      desc.isSelectable = true
      desc.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
      detailStack.addFullWidthItem(desc)
    }

    if let homeURL = validHTTPURL(entry.homepage) {
      let homeBtn = NSButton(title: "项目主页", target: nil, action: nil)
      homeBtn.bezelStyle = .rounded
      homeBtn.controlSize = .small
      homeBtn.toolTip = homeURL.absoluteString
      homeBtn.onControlAction { _ in NSWorkspace.shared.open(homeURL) }
      detailStack.addArrangedSubview(homeBtn)
    }

    var metaRows: [NSView] = [metaRow("ID", value: entry.id, monospace: true)]
    if !entry.author.isEmpty { metaRows.append(metaRow("作者", value: entry.author)) }
    if !entry.license.isEmpty { metaRows.append(metaRow("许可", value: entry.license)) }
    if entry.sizeBytes > 0 { metaRows.append(metaRow("包大小", value: PluginCenterStore.formatBytes(entry.sizeBytes))) }
    if !entry.sha256.isEmpty {
      let prefix = String(entry.sha256.prefix(16)) + (entry.sha256.count > 16 ? "…" : "")
      let shaField = PluginsUI.label(prefix, font: .monospacedSystemFont(ofSize: 11.5, weight: .regular), selectable: true)
      shaField.toolTip = entry.sha256
      let copyBtn = NSButton(title: "复制完整校验值", target: nil, action: nil)
      copyBtn.bezelStyle = .inline
      copyBtn.controlSize = .mini
      copyBtn.onControlAction { btn in
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(entry.sha256, forType: .string)
        (btn as? NSButton)?.title = "已复制"
      }
      metaRows.append(metaRow("SHA-256", view: PluginsUI.hstack([shaField, copyBtn], spacing: 8)))
    }
    if !entry.minNovaVersion.isEmpty {
      metaRows.append(metaRow("最低版本", value: "Nova \(entry.minNovaVersion)"))
    }
    detailStack.addFullWidthItem(wrapInCard(metaRows))

    detailStack.addFullWidthItem(PluginsUI.separator())
    detailStack.addArrangedSubview(PluginsUI.label("说明文档", font: PluginsUI.headlineFont))
    let docText = entry.readme.isEmpty ? entry.description : entry.readme
    if docText.isEmpty {
      detailStack.addArrangedSubview(PluginsUI.label("暂无说明文档。", font: PluginsUI.calloutFont, color: .secondaryLabelColor))
    } else {
      detailStack.addFullWidthItem(buildReadmeBox(docText))
    }
  }

  // MARK: - Detail Subviews

  private func makeProgressCard(pluginID: String, fraction: Double) -> NSView {
    let card = PluginsRoundedCard()
    card.fillProvider = { NSColor.controlAccentColor.withAlphaComponent(0.08) }

    let bar = NSProgressIndicator()
    bar.style = .bar
    bar.isIndeterminate = false
    bar.minValue = 0
    bar.maxValue = 1
    bar.doubleValue = fraction

    let label = PluginsUI.label(String(format: "正在下载并校验 SHA-256… %.0f%%", fraction * 100),
                                font: PluginsUI.captionFont, color: .secondaryLabelColor)

    activeProgressID = pluginID
    activeProgressBar = bar
    activeProgressText = label

    let inner = PluginsUI.vstack([], spacing: 6)
    inner.addFullWidthItem(bar)
    inner.addArrangedSubview(label)
    inner.translatesAutoresizingMaskIntoConstraints = false
    card.addSubview(inner)
    NSLayoutConstraint.activate([
      inner.topAnchor.constraint(equalTo: card.topAnchor, constant: 10),
      inner.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 12),
      inner.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -12),
      inner.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -10)
    ])
    return card
  }

  private func buildSettingsCard(for plugin: NovaPlugin) -> NSView {
    let saved = store.settingValues(for: plugin)
    var rows = [NSView]()
    for item in plugin.settings {
      let cur = saved[item.key] ?? item.defaultValue
      if item.type == "bool" {
        let cb = NSButton(checkboxWithTitle: item.label, target: nil, action: nil)
        cb.font = PluginsUI.calloutFont
        cb.state = (cur == "true" || cur == "1") ? .on : .off
        cb.onControlAction { [weak self] ctrl in
          let on = (ctrl as? NSButton)?.state == .on
          self?.store.updateSetting(for: plugin, key: item.key, value: on ? "true" : "false")
        }
        rows.append(withOptionalHint(cb, hint: item.hint))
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
        let unitSuffix = item.unit.isEmpty ? "" : " \(item.unit)"
        let valLabel = PluginsUI.label(formatVal(clamped) + unitSuffix, font: PluginsUI.calloutFont, color: .secondaryLabelColor)
        valLabel.alignment = .right
        valLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 60).isActive = true

        let slider = NSSlider(value: clamped, minValue: item.minValue, maxValue: item.maxValue, target: nil, action: nil)
        slider.isContinuous = true
        slider.onControlAction { [weak self] ctrl in
          guard let sl = ctrl as? NSSlider else { return }
          let formatted = formatVal(sl.doubleValue)
          if let num = Double(formatted) { sl.doubleValue = num }
          valLabel.stringValue = formatted + unitSuffix
          self?.store.updateSetting(for: plugin, key: item.key, value: formatted)
        }
        let row = PluginsUI.hstack([PluginsUI.label(item.label, font: PluginsUI.calloutFont), slider, valLabel], spacing: 10)
        rows.append(withOptionalHint(row, hint: item.hint))
      } else if item.type == "select" {
        let popup = NSPopUpButton(frame: .zero, pullsDown: false)
        var selectedIdx = 0
        for (idx, opt) in item.options.enumerated() {
          popup.addItem(withTitle: opt.title)
          if opt.value == cur { selectedIdx = idx }
        }
        if !item.options.isEmpty { popup.selectItem(at: selectedIdx) }
        popup.onControlAction { [weak self] ctrl in
          guard let pb = ctrl as? NSPopUpButton else { return }
          let idx = pb.indexOfSelectedItem
          guard idx >= 0 && idx < item.options.count else { return }
          self?.store.updateSetting(for: plugin, key: item.key, value: item.options[idx].value)
        }
        let row = PluginsUI.hstack([PluginsUI.label(item.label, font: PluginsUI.calloutFont), PluginsUI.spacer(), popup], spacing: 10)
        rows.append(withOptionalHint(row, hint: item.hint))
      }
    }
    return wrapInCard(rows, spacing: 10)
  }

  private func withOptionalHint(_ control: NSView, hint: String) -> NSView {
    guard !hint.isEmpty else { return control }
    let hintField = NSTextField(wrappingLabelWithString: hint)
    hintField.font = PluginsUI.captionFont
    hintField.textColor = .secondaryLabelColor
    hintField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    let box = PluginsUI.vstack([], spacing: 3)
    box.addFullWidthItem(control)
    box.addFullWidthItem(hintField)
    return box
  }

  private func buildProblemsCard(_ problems: [String]) -> NSView {
    let card = PluginsRoundedCard()
    card.fillProvider = { NSColor.systemRed.withAlphaComponent(0.08) }
    var items: [NSView] = [PluginsUI.label("校验问题", font: PluginsUI.headlineFont, color: .systemRed)]
    for problem in problems {
      let field = NSTextField(wrappingLabelWithString: "• " + problem)
      field.font = PluginsUI.calloutFont
      field.textColor = .systemRed
      field.isSelectable = true
      field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
      items.append(field)
    }
    let inner = PluginsUI.vstack(items, spacing: 4)
    inner.translatesAutoresizingMaskIntoConstraints = false
    card.addSubview(inner)
    NSLayoutConstraint.activate([
      inner.topAnchor.constraint(equalTo: card.topAnchor, constant: 10),
      inner.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 12),
      inner.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -12),
      inner.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -10)
    ])
    return card
  }

  private func buildReadmeBox(_ markdown: String) -> NSView {
    let card = PluginsRoundedCard()
    card.fillProvider = { NSColor.textBackgroundColor.withAlphaComponent(0.55) }
    let textView = PluginsReadmeTextView()
    textView.textStorage?.setAttributedString(PluginsReadmeTextView.renderMarkdown(markdown))
    textView.translatesAutoresizingMaskIntoConstraints = false
    card.addSubview(textView)
    NSLayoutConstraint.activate([
      textView.topAnchor.constraint(equalTo: card.topAnchor, constant: 2),
      textView.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 2),
      textView.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -2),
      textView.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -2)
    ])
    return card
  }

  private func wrapInCard(_ views: [NSView], spacing: CGFloat = 6) -> NSView {
    let card = PluginsRoundedCard()
    let inner = PluginsUI.vstack([], spacing: spacing)
    for v in views { inner.addFullWidthItem(v) }
    inner.translatesAutoresizingMaskIntoConstraints = false
    card.addSubview(inner)
    NSLayoutConstraint.activate([
      inner.topAnchor.constraint(equalTo: card.topAnchor, constant: 10),
      inner.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 12),
      inner.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -12),
      inner.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -10)
    ])
    return card
  }

  private func metaRow(_ key: String, value: String, monospace: Bool = false) -> NSView {
    let field = NSTextField(wrappingLabelWithString: value)
    field.font = monospace ? .monospacedSystemFont(ofSize: 11.5, weight: .regular) : PluginsUI.calloutFont
    field.textColor = .labelColor
    field.isSelectable = true
    field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    return metaRow(key, view: field)
  }

  private func metaRow(_ key: String, view content: NSView) -> NSView {
    let row = NSView()
    row.translatesAutoresizingMaskIntoConstraints = false
    let keyLabel = PluginsUI.label(key, font: PluginsUI.calloutFont, color: .secondaryLabelColor)
    keyLabel.translatesAutoresizingMaskIntoConstraints = false
    content.translatesAutoresizingMaskIntoConstraints = false
    row.addSubview(keyLabel)
    row.addSubview(content)
    NSLayoutConstraint.activate([
      keyLabel.leadingAnchor.constraint(equalTo: row.leadingAnchor),
      keyLabel.widthAnchor.constraint(equalToConstant: 68),
      keyLabel.topAnchor.constraint(equalTo: row.topAnchor),
      content.leadingAnchor.constraint(equalTo: keyLabel.trailingAnchor, constant: 8),
      content.trailingAnchor.constraint(equalTo: row.trailingAnchor),
      content.topAnchor.constraint(equalTo: row.topAnchor),
      content.bottomAnchor.constraint(equalTo: row.bottomAnchor)
    ])
    return row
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

  // MARK: - Sheets & Dialogs

  func chooseLocalPackages() {
    let panel = NSOpenPanel()
    panel.title = "导入本地插件包或词库"
    panel.message = "选择 Nova 插件包（.novaplugin）、插件文件夹，或直接导入搜狗细胞词库（.scel）、Rime 词库（.dict.yaml）与文本词库（.tsv / .txt）。"
    panel.canChooseFiles = true
    panel.canChooseDirectories = true
    panel.allowsMultipleSelection = true
    panel.allowedContentTypes = [
      UTType(filenameExtension: "novaplugin"),
      .zip,
      .folder,
      UTType(filenameExtension: "scel"),
      UTType(filenameExtension: "yaml"),
      UTType(filenameExtension: "tsv"),
      .plainText,
    ].compactMap { $0 }
    NSApp.activate(ignoringOtherApps: true)
    guard panel.runModal() == .OK else { return }
    store.activeTab = .installed
    store.enqueueImports(panel.urls)
  }

  private func presentSourceSettingsSheet() {
    let alert = NSAlert()
    alert.messageText = "插件市场源设置"
    alert.informativeText = "默认自动依次尝试 GitHub Raw 与 jsDelivr 镜像。如需使用自建源或内网镜像，可填入包含 registry.json 的根地址或完整 URL："

    let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 420, height: 24))
    input.placeholderString = MarketplaceClient.defaultMirrors[0]
    input.stringValue = store.marketClient.customRegistryURL
    alert.accessoryView = input

    alert.addButton(withTitle: "保存并刷新")
    alert.addButton(withTitle: "恢复默认源")
    alert.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"

    let handle: (NSApplication.ModalResponse) -> Void = { [weak self] resp in
      guard let self else { return }
      if resp == .alertFirstButtonReturn {
        self.store.marketClient.customRegistryURL = input.stringValue
        self.store.refreshMarket()
      } else if resp == .alertSecondButtonReturn {
        self.store.marketClient.customRegistryURL = ""
        self.store.refreshMarket()
      }
    }

    if let window = view.window {
      alert.beginSheetModal(for: window, completionHandler: handle)
      DispatchQueue.main.async { window.makeFirstResponder(input) }
    } else {
      handle(alert.runModal())
    }
  }

  private func confirmUninstall(_ plugin: NovaPlugin) {
    let alert = NSAlert()
    alert.messageText = "卸载插件「\(plugin.name)」？"
    if plugin.overrides {
      alert.informativeText = "卸载后将恢复使用同名的核心内置插件。"
    } else if store.inUse(plugin) {
      alert.informativeText = "该插件当前正在使用，卸载后将自动切回默认自然码方案。"
    } else {
      alert.informativeText = "插件文件将从用户目录移除，此操作不可撤销。"
    }
    alert.addButton(withTitle: "卸载").hasDestructiveAction = true
    alert.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"

    let handle: (NSApplication.ModalResponse) -> Void = { [weak self] resp in
      guard let self, resp == .alertFirstButtonReturn else { return }
      self.store.uninstall(plugin)
      self.selectedInstalledKey = nil
      self.refresh(autoSelect: true)
    }

    if let window = view.window {
      alert.beginSheetModal(for: window, completionHandler: handle)
    } else {
      handle(alert.runModal())
    }
  }

  // MARK: - NSSplitViewDelegate & NSSearchFieldDelegate

  func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposedMinimumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
    260
  }

  func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposedMaximumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
    min(420, max(260, splitView.bounds.width - 460))
  }

  func splitView(_ splitView: NSSplitView, shouldAdjustSizeOfSubview view: NSView) -> Bool {
    if view === leftPane {
      return splitView.bounds.width < leftPane.frame.width + 460
    }
    return true
  }

  func controlTextDidChange(_ obj: Notification) {
    refresh(autoSelect: false)
  }

  // MARK: - NSTableViewDataSource / Delegate

  func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

  func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool {
    if case .header = rows[row] { return true }
    return false
  }

  func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
    if case .header = rows[row] { return false }
    return true
  }

  func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
    switch rows[row] {
    case .header: return 26
    case .installed, .market: return 48
    }
  }

  func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
    PluginsTableRowView()
  }

  func tableViewSelectionDidChange(_ notification: Notification) {
    let idx = table.selectedRow
    guard idx >= 0 && idx < rows.count else {
      if store.activeTab == .installed { selectedInstalledKey = nil } else { selectedMarketID = nil }
      updateDetailPane()
      return
    }
    switch rows[idx] {
    case .installed(let p): selectedInstalledKey = p.key
    case .market(let m): selectedMarketID = m.id
    case .header: break
    }
    updateDetailPane()
  }

  func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
    switch rows[row] {
    case .header(let title):
      let cell = NSTableCellView()
      let label = PluginsUI.label(title, font: .systemFont(ofSize: 11, weight: .semibold), color: .secondaryLabelColor)
      label.translatesAutoresizingMaskIntoConstraints = false
      cell.addSubview(label)
      NSLayoutConstraint.activate([
        label.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 12),
        label.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -12),
        label.bottomAnchor.constraint(equalTo: cell.bottomAnchor, constant: -3)
      ])
      return cell

    case .installed(let plugin):
      return buildInstalledCell(plugin)

    case .market(let entry):
      return buildMarketCell(entry)
    }
  }

  private func buildInstalledCell(_ plugin: NovaPlugin) -> NSView {
    let nameLabel = PluginsUI.label(plugin.name, font: .systemFont(ofSize: 13, weight: .medium))
    nameLabel.lineBreakMode = .byTruncatingTail
    nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

    let subText = plugin.description.isEmpty ? "\(plugin.typeName) · v\(plugin.version)" : plugin.description
    let subLabel = PluginsUI.label(subText, font: .systemFont(ofSize: 11), color: .secondaryLabelColor)
    subLabel.lineBreakMode = .byTruncatingTail
    subLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

    let pill: PluginsPillBadge
    if store.availableUpdate(for: plugin) != nil {
      pill = PluginsPillBadge("可更新", textColor: .systemOrange, fill: NSColor.systemOrange.withAlphaComponent(0.15))
    } else if !plugin.usable {
      pill = PluginsPillBadge("异常", textColor: .systemRed, fill: NSColor.systemRed.withAlphaComponent(0.14))
    } else if store.inUse(plugin) {
      pill = PluginsPillBadge("使用中", textColor: .systemGreen, fill: NSColor.systemGreen.withAlphaComponent(0.15))
    } else if store.isEnabled(plugin) {
      pill = PluginsPillBadge("已启用", textColor: .controlAccentColor, fill: NSColor.controlAccentColor.withAlphaComponent(0.14))
    } else {
      pill = PluginsPillBadge("已停用", textColor: .secondaryLabelColor, fill: NSColor.quaternaryLabelColor)
    }

    let leftCol = PluginsUI.vstack([nameLabel, subLabel], spacing: 2)
    leftCol.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

    let row = PluginsUI.hstack([leftCol, PluginsUI.spacer(), pill], spacing: 8, alignment: .centerY)
    row.translatesAutoresizingMaskIntoConstraints = false
    let cell = NSTableCellView()
    cell.addSubview(row)
    NSLayoutConstraint.activate([
      row.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 12),
      row.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -12),
      row.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
    ])
    return cell
  }

  private func buildMarketCell(_ entry: MarketPlugin) -> NSView {
    let nameLabel = PluginsUI.label(entry.name, font: .systemFont(ofSize: 13, weight: .medium))
    nameLabel.lineBreakMode = .byTruncatingTail
    nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

    let subText = entry.description.isEmpty ? "\(entry.typeName) · \(entry.author)" : entry.description
    let subLabel = PluginsUI.label(subText, font: .systemFont(ofSize: 11), color: .secondaryLabelColor)
    subLabel.lineBreakMode = .byTruncatingTail
    subLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

    let pill: PluginsPillBadge
    if store.downloadingProgress[entry.id] != nil {
      pill = PluginsPillBadge("下载中", textColor: .controlAccentColor, fill: NSColor.controlAccentColor.withAlphaComponent(0.14))
    } else if let inst = store.installedPlugin(id: entry.id) {
      if !inst.builtin && PluginCenterStore.isNewerVersion(entry.version, than: inst.version) {
        pill = PluginsPillBadge("可更新", textColor: .systemOrange, fill: NSColor.systemOrange.withAlphaComponent(0.15))
      } else if store.inUse(inst) {
        pill = PluginsPillBadge("使用中", textColor: .systemGreen, fill: NSColor.systemGreen.withAlphaComponent(0.15))
      } else {
        pill = PluginsPillBadge("已安装", textColor: .systemGreen, fill: NSColor.systemGreen.withAlphaComponent(0.14))
      }
    } else {
      pill = PluginsPillBadge("v\(entry.version)", textColor: .secondaryLabelColor, fill: NSColor.quaternaryLabelColor)
    }

    let leftCol = PluginsUI.vstack([nameLabel, subLabel], spacing: 2)
    leftCol.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

    let row = PluginsUI.hstack([leftCol, PluginsUI.spacer(), pill], spacing: 8, alignment: .centerY)
    row.translatesAutoresizingMaskIntoConstraints = false
    let cell = NSTableCellView()
    cell.addSubview(row)
    NSLayoutConstraint.activate([
      row.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 12),
      row.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -12),
      row.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
    ])
    return cell
  }
}
