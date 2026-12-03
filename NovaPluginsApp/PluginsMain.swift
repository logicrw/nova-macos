//
//  PluginsMain.swift
//  NovaPlugins
//
//  Nova 插件中心独立伴侣应用入口（NovaSquirrel.app/Contents/Helpers/NovaPlugins.app）。
//  拥有独立 Dock 图标、标准 macOS 菜单栏（支持 ⌘C/⌘V/⌘A/⌘W/⌘Q/⌘F/⌘R/⌘O）及 .novaplugin 文件打开处理。
//

import AppKit

final class PluginsAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
  let store: PluginCenterStore
  private var window: NSWindow?
  private var controller: PluginsCenterViewController?

  init(store: PluginCenterStore) {
    self.store = store
    super.init()
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    setupDistributedObservers()
    showMainWindow()

    if !store.config.initialImports.isEmpty {
      store.activeTab = .installed
      store.enqueueImports(store.config.initialImports)
    }

    // 启动后异步拉取一次市场元数据，便于「已安装」页立即提示可更新插件。
    store.refreshMarket()
  }

  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    true
  }

  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    if !flag {
      showMainWindow()
    }
    return true
  }

  func application(_ application: NSApplication, open urls: [URL]) {
    showMainWindow()
    store.activeTab = .installed
    store.enqueueImports(urls)
  }

  private func showMainWindow() {
    if let existing = window {
      NSApp.activate(ignoringOtherApps: true)
      existing.makeKeyAndOrderFront(nil)
      return
    }
    let vc = PluginsCenterViewController(store: store)
    let win = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 920, height: 600),
      styleMask: [.titled, .closable, .miniaturizable, .resizable],
      backing: .buffered,
      defer: false
    )
    win.title = "Nova 插件中心"
    win.minSize = NSSize(width: 840, height: 560)
    win.isReleasedWhenClosed = false
    win.delegate = self
    win.contentViewController = vc
    if !win.setFrameUsingName("NovaPluginsCenterWindow") {
      win.setContentSize(NSSize(width: 920, height: 600))
      win.center()
    }
    win.setFrameAutosaveName("NovaPluginsCenterWindow")
    store.hostWindow = win
    self.controller = vc
    self.window = win

    NSApp.activate(ignoringOtherApps: true)
    win.makeKeyAndOrderFront(nil)
  }

  private func setupDistributedObservers() {
    let center = DistributedNotificationCenter.default()
    center.addObserver(
      self,
      selector: #selector(handleImportNotification(_:)),
      name: PluginCenterStore.pluginsImportNote,
      object: nil,
      suspensionBehavior: .deliverImmediately
    )
    center.addObserver(
      self,
      selector: #selector(handleHostStateChanged(_:)),
      name: PluginCenterStore.hostStateChangedNote,
      object: nil,
      suspensionBehavior: .deliverImmediately
    )
  }

  @objc private func handleImportNotification(_ note: Notification) {
    let tabRaw = note.userInfo?["tab"] as? String ?? ""
    let paths = note.userInfo?["paths"] as? [String] ?? []
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.showMainWindow()
      if tabRaw == "market" {
        self.store.activeTab = .market
      } else if tabRaw == "installed" || !paths.isEmpty {
        self.store.activeTab = .installed
      }
      if !paths.isEmpty {
        self.store.enqueueImports(paths.map { URL(fileURLWithPath: $0) })
      }
      self.controller?.refresh(autoSelect: false)
    }
  }

  @objc private func handleHostStateChanged(_ note: Notification) {
    DispatchQueue.main.async { [weak self] in
      self?.store.reloadFromHostState()
    }
  }

  @objc func menuImportLocal(_ sender: Any?) {
    showMainWindow()
    controller?.chooseLocalPackages()
  }

  @objc func menuRefreshMarket(_ sender: Any?) {
    store.refreshMarket()
  }

  @objc func menuFocusSearch(_ sender: Any?) {
    showMainWindow()
    controller?.focusSearch()
  }
}

enum PluginsMainMenu {
  static func build(target: PluginsAppDelegate) -> NSMenu {
    let main = NSMenu()

    // App Menu
    let appItem = NSMenuItem()
    let appMenu = NSMenu()
    appMenu.addItem(withTitle: "隐藏 Nova 插件中心", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
    let hideOthers = appMenu.addItem(withTitle: "隐藏其他", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
    hideOthers.keyEquivalentModifierMask = [.command, .option]
    appMenu.addItem(withTitle: "全部显示", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
    appMenu.addItem(.separator())
    appMenu.addItem(withTitle: "退出 Nova 插件中心", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    appItem.submenu = appMenu
    main.addItem(appItem)

    // File Menu
    let fileItem = NSMenuItem()
    let fileMenu = NSMenu(title: "文件")
    let importItem = NSMenuItem(title: "导入本地包…", action: #selector(PluginsAppDelegate.menuImportLocal(_:)), keyEquivalent: "o")
    importItem.target = target
    fileMenu.addItem(importItem)
    let refreshItem = NSMenuItem(title: "刷新市场", action: #selector(PluginsAppDelegate.menuRefreshMarket(_:)), keyEquivalent: "r")
    refreshItem.target = target
    fileMenu.addItem(refreshItem)
    fileMenu.addItem(.separator())
    fileMenu.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
    fileItem.submenu = fileMenu
    main.addItem(fileItem)

    // Edit Menu (enables Cmd+Z/X/C/V/A/F in search field & custom URL sheet)
    let editItem = NSMenuItem()
    let editMenu = NSMenu(title: "编辑")
    editMenu.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
    let redo = editMenu.addItem(withTitle: "重做", action: Selector(("redo:")), keyEquivalent: "z")
    redo.keyEquivalentModifierMask = [.command, .shift]
    editMenu.addItem(.separator())
    editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
    editMenu.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
    editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
    editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
    editMenu.addItem(.separator())
    let findItem = NSMenuItem(title: "搜索插件", action: #selector(PluginsAppDelegate.menuFocusSearch(_:)), keyEquivalent: "f")
    findItem.target = target
    editMenu.addItem(findItem)
    editItem.submenu = editMenu
    main.addItem(editItem)

    // Window Menu
    let winItem = NSMenuItem()
    let winMenu = NSMenu(title: "窗口")
    winMenu.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
    winMenu.addItem(withTitle: "缩放", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
    winItem.submenu = winMenu
    main.addItem(winItem)

    return main
  }
}

@main
enum NovaPluginsMain {
  static func main() {
    let suiteDefaults = UserDefaults(suiteName: PluginCenterStore.suiteName) ?? .standard
    let config = PluginCenterConfig.parse(CommandLine.arguments, defaults: suiteDefaults)
    let store = PluginCenterStore(config: config, defaults: suiteDefaults)

    let app = NSApplication.shared
    let delegate = PluginsAppDelegate(store: store)
    app.delegate = delegate
    app.setActivationPolicy(.regular)
    app.mainMenu = PluginsMainMenu.build(target: delegate)
    app.run()
  }
}
