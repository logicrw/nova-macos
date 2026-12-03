//
//  NovaSettings.swift
//  Squirrel
//
//  Nova 的设置面板（AppKit）：输入方式、选项、使用说明、高级（设置文件夹、重新加载）、关于。Rime 的方案选单不再露出来（Nova 只有一个方案），
//  原来放在选单里的开关都在这里改。
//
//  面板里的选择记在 UserDefaults，是唯一的来源：每个会话建好时、面板里改了之后，都按它设 Rime 的选项
//  （SquirrelInputController.applyNovaOptions）。第一次切到 Nova 时自动打开面板，先选输入方式。
//  高级用户照旧可以在用户目录里写 nova.custom.yaml，「重新加载设置」之后生效。
//

import AppKit

enum NovaOptions {
  static let changed = Notification.Name("NovaOptionsChanged")
  private static let layoutKey = "NovaLayout"
  private static let chosenKey = "NovaLayoutChosen"
  private static let overviewModeKey = "NovaOverviewMode"

  // 输入方式：双拼方案都是插件（NovaPluginStore，内置的和导入的），只列开着的和正在用的（「插件」页里开关）。
  // 全拼是 Nova 自己的，总列出来，排在自然码、小鹤、微软、搜狗后面。
  // 设给 Rime 的是开关 zrm、quanpin 和会话属性 nova_layout（插件 id），见 all、properties。
  static let quanpin = (id: "quanpin", name: "全拼", hint: "可以只打声母，没打完也出候选")
  // 旧版的单选开关。lua 还认它们，这里一律设成关，免得和 nova_layout 打架。
  private static let legacyLayouts = ["flypy", "mspy", "sogou"]

  static var layouts: [(id: String, name: String, hint: String)] {
    let current = layout
    var list = NovaPluginStore.shared.choices("shuangpin", current: current)
      .map { (id: $0.id, name: $0.name, hint: $0.description) }
    if current == "zrm" && !list.contains(where: { $0.id == "zrm" }) {
      list.insert((id: "zrm", name: "自然码双拼", hint: "Nova 的原生方案"), at: 0)
    }
    let classic = ["zrm", "flypy", "mspy", "sogou"]
    let at = (list.lastIndex { classic.contains($0.id) }).map { $0 + 1 } ?? list.count
    list.insert(quanpin, at: at)
    list += NovaPluginStore.shared.choices("table", current: current)
      .map { (id: $0.id, name: $0.name, hint: $0.description) }
    return list
  }

  // 面板里的开关：Rime 选项名、说明。
  static let toggles: [(id: String, name: String)] = [
    ("full_shape", "全角字符"),
    ("ascii_punct", "中文状态下用英文标点"),
    ("english", "中英混输：打英文单词出英文（github、readme）"),
    ("quanpin_partial", "全拼补全：没打完也出候选"),
    ("sp_abbrev", "双拼简拼：只打一个声母也出字（l 出「了」，句末的 l 也算）"),
    ("last_alts", "始终列出最后一个词的备选：数字键直接选，不用先移过去"),
    ("fuzzy_zcs", "模糊音：平翘舌（zh/z、ch/c、sh/s）"),
    ("fuzzy_nasal", "模糊音：前后鼻音（an/ang、en/eng、in/ing、ian/iang、uan/uang）"),
    ("fuzzy_nl", "模糊音：n/l"),
    ("fuzzy_fh", "模糊音：f/h"),
    ("fuzzy_rl", "模糊音：r/l")
  ]

  // 只用来分组显示；模糊音和全拼补全都默认关，用户在设置里打开。
  private static let fuzzyToggles: Set<String> = ["fuzzy_zcs", "fuzzy_nasal", "fuzzy_nl", "fuzzy_fh", "fuzzy_rl"]

  static func isFuzzy(_ id: String) -> Bool { fuzzyToggles.contains(id) }

  /// 存着的打法，不管插件还在不在。
  static var storedLayout: String { UserDefaults.standard.string(forKey: layoutKey) ?? "zrm" }

  /// 现在的打法：存着的那个插件没了（删掉了、文件坏了）时用自然码。
  static var layout: String {
    get {
      let id = storedLayout
      if id == "zrm" || id == quanpin.id
          || NovaPluginStore.shared.plugin(id, type: "shuangpin") != nil
          || NovaPluginStore.shared.plugin(id, type: "table") != nil {
        return id
      }
      return "zrm"
    }
    set {
      UserDefaults.standard.set(newValue, forKey: layoutKey)
      UserDefaults.standard.set(true, forKey: chosenKey)
      NotificationCenter.default.post(name: changed, object: nil)
    }
  }

  static var layoutChosen: Bool { UserDefaults.standard.bool(forKey: chosenKey) }

  static let overviewModes: [(id: String, name: String)] = [
    ("auto", "自动（默认）"),
    ("focus_only", "仅焦点词"),
    ("off", "关闭")
  ]

  static var overviewMode: String {
    get {
      let saved = UserDefaults.standard.string(forKey: overviewModeKey) ?? ""
      return overviewModes.contains { $0.id == saved } ? saved : "auto"
    }
    set {
      UserDefaults.standard.set(newValue, forKey: overviewModeKey)
      NotificationCenter.default.post(name: changed, object: nil)
    }
  }

  // 没设过时默认开的开关。其余没设过就是关。
  private static let defaultOn: Set<String> = ["english"]

  static func toggle(_ id: String) -> Bool {
    let key = "NovaOption.\(id)"
    guard UserDefaults.standard.object(forKey: key) != nil else { return defaultOn.contains(id) }
    return UserDefaults.standard.bool(forKey: key)
  }

  static func setToggle(_ id: String, _ value: Bool) {
    UserDefaults.standard.set(value, forKey: "NovaOption.\(id)")
    NotificationCenter.default.post(name: changed, object: nil)
  }

  // 候选里的光标移动：每个动作从几组键里选一组，存在 NovaHotkey.<动作>，设给 Rime 的是 kb_<动作>_<预设>，
  // 见 lua/nova_hotkeys.lua。不提供 Control+←/→：macOS 用它切桌面。
  struct HotkeyAction {
    let id: String
    let name: String
    let presets: [(id: String, name: String)]
    let fallback: String
    // lua 认的全部预设（包括这里不提供的），没选的都设成假，Rime 才不会用 lua 里的默认。
    let rimePresets: [String]
  }

  static let hotkeyActions: [HotkeyAction] = [
    HotkeyAction(id: "letter", name: "移一个字母",
                 presets: [("plain", "← →"), ("alt", "⌥← ⌥→"), ("shift", "⇧← ⇧→")],
                 fallback: "plain", rimePresets: ["plain", "alt", "ctrl", "shift"]),
    HotkeyAction(id: "syllable", name: "移一个音节",
                 presets: [("plain", "← →"), ("alt", "⌥← ⌥→"), ("shift", "⇧← ⇧→")],
                 fallback: "alt", rimePresets: ["plain", "alt", "ctrl", "shift"]),
    HotkeyAction(id: "focus", name: "移到后一个 / 前一个词",
                 presets: [("tab", "Tab ⇧Tab"), ("plain", "→ ←"), ("alt", "⌥→ ⌥←"), ("shift", "⇧→ ⇧←")],
                 fallback: "tab", rimePresets: ["tab", "shift", "alt", "ctrl", "plain"]),
    HotkeyAction(id: "resize", name: "候选列中词组切分调整",
                 presets: [("brackets", "[ ]"), ("comma", ", .（这时 , . 不翻页）")],
                 fallback: "brackets", rimePresets: ["brackets", "comma", "shift"])
  ]

  // 几组方向键之间会撞：plain、alt、shift 是同一组键时不能分给两个动作。
  static func hotkey(_ action: String) -> String {
    guard let item = hotkeyActions.first(where: { $0.id == action }) else { return "" }
    let saved = UserDefaults.standard.string(forKey: "NovaHotkey.\(action)") ?? ""
    return item.presets.contains { $0.id == saved } ? saved : item.fallback
  }

  // 被别的动作占着时返回那个动作的名字，不改。
  @discardableResult
  static func setHotkey(_ action: String, _ preset: String) -> String? {
    if let other = hotkeyActions.first(where: { $0.id != action && hotkey($0.id) == preset }) {
      return other.name
    }
    UserDefaults.standard.set(preset, forKey: "NovaHotkey.\(action)")
    NotificationCenter.default.post(name: changed, object: nil)
    return nil
  }

  static func hotkeyName(_ action: String, _ preset: String) -> String {
    hotkeyActions.first { $0.id == action }?.presets.first { $0.id == preset }?.name ?? preset
  }

  // 要设给 Rime 的所有选项。单选组每一项都设，选中的为真。
  static var all: [(String, Bool)] {
    let current = layout
    let keys = hotkeyActions.flatMap { item in
      let chosen = hotkey(item.id)
      return item.rimePresets.map { ("kb_\(item.id)_\($0)", $0 == chosen) }
    }
    let layoutOptions = [("zrm", current == "zrm"), (quanpin.id, current == quanpin.id)] + legacyLayouts.map { ($0, false) }
    return layoutOptions + toggles.map { ($0.id, toggle($0.id)) } + keys
  }

  // 要设给 Rime 的会话属性：nova_layout 是双拼插件的 id（lua/nova_quanpin.lua 按它读 plugins/<id>/keys.tsv），
  // nova_layout_dir 是校验过的那份插件的文件夹（以 / 结尾，自然码、全拼时为空），
  // nova_plugins_gen 变了说明插件导入、删除过，lua 重读表。
  static var properties: [(String, String)] {
    let current = layout
    let store = NovaPluginStore.shared
    let tablePlugin = store.plugin(current, type: "table")
    let spPlugin = store.plugin(current, type: "shuangpin")
    let dir = (tablePlugin ?? spPlugin).map { $0.url.path + "/" } ?? ""
    let layoutType = tablePlugin != nil ? "table" : ""
    let dictDirs = store.usable("dict").filter { store.isEnabled($0) }.map { $0.url.path + "/" }.joined(separator: "\n")
    let hookDirs = store.usable("hook").filter { store.isEnabled($0) }.map { $0.url.path + "/" }.joined(separator: "\n")
    let phraseDirs = store.usable("phrase").filter { store.isEnabled($0) }.map { $0.url.path + "/" }.joined(separator: "\n")
    let keymapDirs = store.usable("keymap").filter { store.isEnabled($0) }.map { $0.url.path + "/" }.joined(separator: "\n")
    let algebraDirs = store.usable("algebra").filter { store.isEnabled($0) }.map { $0.url.path + "/" }.joined(separator: "\n")
    let activeModel = store.usable("model").first { store.isEnabled($0) }
    let lmModel = activeModel.map { $0.url.appendingPathComponent("model.gguf").path } ?? ""
    let lmTau = activeModel?.modelTau ?? ""
    let lmRepickTau = activeModel?.modelRepickTau ?? ""
    let userRoot = SquirrelApp.userDir
    if !hookDirs.isEmpty {
      try? FileManager.default.createDirectory(at: userRoot.appendingPathComponent("plugin_data", isDirectory: true),
                                               withIntermediateDirectories: true)
      try? FileManager.default.createDirectory(at: userRoot.appendingPathComponent("plugin_settings", isDirectory: true),
                                               withIntermediateDirectories: true)
    }
    return [("nova_layout", current), ("nova_layout_type", layoutType),
            ("nova_layout_dir", current == "zrm" || current == quanpin.id ? "" : dir),
            ("nova_user_lua_dir", userRoot.path + "/"),
            ("nova_dicts", dictDirs),
            ("nova_hooks", hookDirs),
            ("nova_phrases_dirs", phraseDirs),
            ("nova_keymap_dirs", keymapDirs),
            ("nova_algebra_dirs", algebraDirs),
            ("nova_lm_model", lmModel),
            ("nova_lm_tau", lmTau),
            ("nova_lm_repick_tau", lmRepickTau),
            ("nova_overview_mode", overviewMode),
            ("nova_plugins_gen", String(NovaPluginStore.generation))]
  }
}

// 设置窗口：系统设置样式，顶上工具栏六个页签（NSTabViewController 的 toolbar 样式），全部显示，不收进「»」。
// 每一页只建一次（窗口第一次打开时全部建好），切页只是换显示的视图，不读文件、不重排别的页。
// 窗口高度跟着当前页的内容走（NovaSettingsPane.refit 设 preferredContentSize，系统带动画改窗口，顶边不动），
// 最高到屏幕可用高度，超出的在页内滚动。
final class NovaSettingsWindow: NSObject, NSWindowDelegate {
  enum Tab: Int, CaseIterable { case layout, options, appearance, help, advanced, about }

  static let shared = NovaSettingsWindow()
  private(set) var window: NSWindow?
  private var tabs: NovaSettingsTabs?
  private var layoutPane: NovaLayoutPane?

  private static let items: [(tab: Tab, title: String, symbol: String)] = [
    (.layout, "输入方式", "keyboard"), (.options, "选项", "switch.2"), (.appearance, "外观", "paintpalette"),
    (.help, "使用说明", "questionmark.circle"), (.advanced, "高级", "gearshape.2"), (.about, "关于", "info.circle")]

  func show(tab: Tab = .layout) {
    let window = prepare(tab: tab)
    NSApp.activate(ignoringOtherApps: true)
    window.makeKeyAndOrderFront(nil)
  }

  /// 建好窗口、切到 tab，不显示。--settings-preview 也用它。
  @discardableResult
  func prepare(tab: Tab) -> NSWindow {
    let window = window ?? makeWindow()
    let opening = !window.isVisible
    if opening {
      // 插件文件夹可能在别处改过：每次打开窗口重新扫一遍，切页时不扫。
      NovaPluginStore.shared.reload()
      // 第一次用（还没选过打法）时「输入方式」页顶上是欢迎语。每次打开窗口时定，选了以后这次不收起来。
      layoutPane?.showWelcome(!NovaOptions.layoutChosen)
      tabs?.willOpen()
    }
    select(tab)
    if opening {
      // 窗口没显示时改高度不带动画、也不会马上生效：先按要打开的那一页定好大小再居中，不然高的页会从屏幕底下伸出去。
      if let size = tabs?.selectedSize { window.setContentSize(size) }
      window.center()
    }
    return window
  }

  func select(_ tab: Tab) {
    tabs?.selectedTabViewItemIndex = tab.rawValue
    // 选的就是当前页时 NSTabView 不发 didSelect：这里再对一次哪一页露出来。
    tabs?.showSelectedPane()
  }

  var selectedTab: Tab { Tab(rawValue: tabs?.selectedTabViewItemIndex ?? 0) ?? .layout }

  private func makeWindow() -> NSWindow {
    let tabs = NovaSettingsTabs()
    tabs.tabStyle = .toolbar
    // 不淡入淡出：切页立即换好，只有窗口高度带系统的动画。
    tabs.transitionOptions = [.allowUserInteraction]
    tabs.canPropagateSelectedChildViewControllerTitle = false
    let layoutPane = NovaLayoutPane(title: "输入方式")
    let panes: [Tab: NovaSettingsPane] = [
      .layout: layoutPane, .options: NovaOptionsPane(title: "选项"), .appearance: NovaAppearancePane(title: "外观"),
      .help: NovaHelpPane(title: "使用说明"), .advanced: NovaAdvancedPane(title: "高级"), .about: NovaAboutPane(title: "关于")]
    for item in Self.items { tabs.add(panes[item.tab]!, label: item.title, symbol: item.symbol) }
    let window = NSWindow(contentViewController: tabs)
    window.styleMask = [.titled, .closable, .miniaturizable]
    window.toolbarStyle = .preference
    window.title = "Nova 设置"
    window.isReleasedWhenClosed = false
    window.delegate = self
    window.level = .floating
    tabs.installPanes()
    self.tabs = tabs
    self.layoutPane = layoutPane
    self.window = window
    return window
  }

  // 第一次打开时没选就关掉，不算选过：以前这里会把默认的自然码记成「已选」，
  // 习惯全拼的用户直接关掉窗口后就一直在用双拼，打 nihao 出「你哈」还不知道为什么。
  // 现在关掉不记，Nova 下次启动（重新登录、重新加载）后第一次切过来会再问一次；同一次运行里不重复弹。
  func windowWillClose(_ notification: Notification) {}
}

// MARK: - 输入方式

// 输入方式：打法（开着的双拼插件和全拼）、辅助码（开着的辅助码插件），更多方案在「插件」页打开。
// 两个列表跟着插件的导入、删除、开关和 NovaOptions.changed 刷新。
private final class NovaLayoutPane: NovaSettingsPane {
  private let welcome = NovaUI.vstack([
    NovaUI.label("欢迎使用 Nova", font: NovaUI.titleFont),
    NovaUI.wrapping("先选你习惯的打法。以后随时可以在菜单栏的 Nova 菜单 → 设置里改。", width: NovaUI.contentWidth)
  ], spacing: 6)
  private let radios = NovaUI.vstack([], spacing: 6)
  private var radioHeight: NSLayoutConstraint?
  private var shown = [(id: String, button: NSButton)]()
  private let aux = NovaAuxSectionView()
  private var observers = [NSObjectProtocol]()

  override func build() {
    welcome.isHidden = true
    stack.addArrangedSubview(welcome)
    stack.addArrangedSubview(NovaUI.headline("打法"))
    let list = NovaUI.scrolling(radios)
    stack.addFullWidth(list)
    radioHeight = list.heightAnchor.constraint(equalToConstant: 100)
    radioHeight?.isActive = true
    stack.addArrangedSubview(NovaUI.wrapping(
      "试一下：选好后打「你好世界」。双拼和全拼学到的词互通，切换不会丢。键位记不住时，菜单栏的 Nova 菜单里有「双拼键位图」。",
      width: NovaUI.contentWidth))
    stack.addFullWidth(NovaUI.separator())
    stack.addFullWidth(aux)
    stack.addFullWidth(NovaUI.separator())
    stack.addArrangedSubview(NovaUI.hstack([
      NovaUI.button("管理插件…") { _ in NovaPluginsWindow.shared.show() },
      NovaUI.label("更多方案在「插件」窗口打开", color: .secondaryLabelColor)
    ]))
    aux.onResize = { [weak self] in self?.refit() }
    reloadLayouts()
    for name in [NovaOptions.changed, NovaPluginStore.didChange] {
      observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        self?.reloadLayouts()
      })
    }
  }

  override func willOpen() {
    reloadLayouts()
    aux.reload()
    super.willOpen()
  }

  func showWelcome(_ show: Bool) {
    guard welcome.isHidden == show else { return }
    welcome.isHidden = !show
    refit()
  }

  // 按行数定高，全部列出来；打开的方案特别多（超过 300 点高，约 13 个）时才在列表里滚动。
  // 以前窗口定高，列表最高 200，十个方案就要滚动才看得到最后一个。
  private func updateRadioHeight() {
    radios.layoutSubtreeIfNeeded()
    radioHeight?.constant = min(ceil(radios.fittingSize.height) + 2, 300)
  }

  private func reloadLayouts() {
    let layouts = NovaOptions.layouts
    let current = NovaOptions.layout
    if layouts.map(\.id) != shown.map(\.id) {
      radios.arrangedSubviews.forEach { $0.removeFromSuperview() }
      shown = layouts.map { item in
        let button = NSButton(radioButtonWithTitle: item.name, target: nil, action: nil)
        let title = NSMutableAttributedString(string: item.name, attributes: [.foregroundColor: NSColor.labelColor, .font: NovaUI.bodyFont])
        if !item.hint.isEmpty {
          title.append(NSAttributedString(string: "  " + item.hint,
                                          attributes: [.foregroundColor: NSColor.secondaryLabelColor, .font: NovaUI.bodyFont]))
        }
        button.attributedTitle = title
        let id = item.id
        button.onAction { [weak self] _ in
          if id != NovaOptions.layout { NovaOptions.layout = id }
          self?.updateRadios()
        }
        radios.addArrangedSubview(button)
        return (id, button)
      }
      updateRadioHeight()
      refit()
    }
    for item in shown { item.button.state = item.id == current ? .on : .off }
  }

  private func updateRadios() {
    let current = NovaOptions.layout
    for item in shown { item.button.state = item.id == current ? .on : .off }
  }
}

// MARK: - 选项

private final class NovaOptionsPane: NovaSettingsPane {
  private var boxes = [(id: String, button: NSButton)]()
  private let overviewPopup = NSPopUpButton(frame: .zero, pullsDown: false)
  private let frontend = NovaFrontendSection()
  private var observer: NSObjectProtocol?

  override func build() {
    overviewPopup.onAction { control in
      if let id = (control as? NSPopUpButton)?.selectedItem?.representedObject as? String,
         id != NovaOptions.overviewMode {
        NovaOptions.overviewMode = id
      }
    }
    for mode in NovaOptions.overviewModes {
      overviewPopup.addItem(withTitle: mode.name)
      overviewPopup.lastItem?.representedObject = mode.id
    }

    for toggle in NovaOptions.toggles where !NovaOptions.isFuzzy(toggle.id) {
      let id = toggle.id
      let box = NovaUI.checkbox(toggle.name) { NovaOptions.setToggle(id, $0) }
      stack.addArrangedSubview(box)
      boxes.append((id, box))
    }
    stack.addArrangedSubview(NovaUI.hstack([NovaUI.fixedWidth(NovaUI.label("自动展开备选"), 190),
                                            NovaUI.fixedWidth(overviewPopup, 220)], alignment: .centerY))
    stack.addFullWidth(NovaUI.separator())
    stack.addFullWidth(frontend)
    stack.addArrangedSubview(NovaUI.label("中英切换：单按 Shift。", color: .secondaryLabelColor))
    stack.addFullWidth(NovaUI.separator())
    stack.addArrangedSubview(NovaUI.headline("键位与模糊音"))
    stack.addArrangedSubview(NovaUI.wrapping(
      "方言模糊音与候选光标键位（如 Vim 键位）可在「插件」窗口按需启用。",
      width: NovaUI.contentWidth, color: .secondaryLabelColor))
    stack.addArrangedSubview(NovaUI.button("在插件页配置（方言模糊音 / Vim 键位）…") { _ in
      NovaPluginsWindow.shared.show()
    })
    refresh()
    observer = NotificationCenter.default.addObserver(forName: NovaOptions.changed, object: nil, queue: .main) { [weak self] _ in
      self?.refresh()
    }
  }

  override func willOpen() {
    refresh()
    super.willOpen()
  }

  private func refresh() {
    for box in boxes { box.button.state = NovaOptions.toggle(box.id) ? .on : .off }
    let mode = NovaOptions.overviewMode
    if let index = NovaOptions.overviewModes.firstIndex(where: { $0.id == mode }) {
      overviewPopup.selectItem(at: index)
    }
    frontend.refresh()
  }
}

// MARK: - 使用说明

private final class NovaHelpPane: NovaSettingsPane {
  private let sections: [(String, [(String, String)])] = [
    ("打字", [
      ("整句", "连着打，空格整句上屏。输入框里是首选整句，面板里是原始字母。"),
      ("没打完的音节", "全拼在设置 → 选项打开「全拼补全」后，可以只打一半：m、muq、zhon 都出候选，空格直接上屏补全结果。"),
      ("双拼简拼", "双拼在设置 → 选项打开「双拼简拼」后，单打一个声母也出字：l 出「了」，小鹤 iifjl 出「吃饭了」。再打一个键就变回完整音节。"),
      ("模糊音", "全拼支持平翘舌、前后鼻音、n/l、f/h、r/l，在设置 → 选项里可以打开。"),
      ("中英切换", "单按 Shift。以大写字母开头直接打英文。"),
      ("邮箱、网址", "照常打 abc@qq.com、www.x.cn，整段原样上屏。")
    ]),
    ("改错", [
      ("橙色、紫色的词", "紫色是 Nova 替你改过的词，橙色多是打错了键。备选在下面，按数字改；; 等于 1。"),
      ("最后一个词的备选", "在设置 → 选项打开「始终列出最后一个词的备选」后，正在打的最后一个词下面总有备选，数字键选它；这时橙色、紫色的词不再列备选，按 Tab 移过去改。"),
      ("移到某个词", "←/→ 逐个字母，⌥←/⌥→ 按音节跳，Tab 往后跳一个词，Shift+Tab 往前。焦点词是黄底。这些键可以在「选项」里换。"),
      ("换焦点词", "↓/↑ 换成下一个、上一个备选；-/= 或滚轮翻页。"),
      ("切分错了", "焦点词上按 [ 让出最后一个字给右边，按 ] 把右边第一个字并进来（可在「选项」里换成 , .）。"),
      ("打错键", "编码不成立时，卡住的那段显示成橙色字母，备选是改一个键后的写法。"),
      ("删掉学错的词", "焦点词上按 Shift+Delete 或 Control+K。")
    ]),
    ("快捷输入", [
      ("日期、时间、星期", "orq、osj、oxq"),
      ("表情", "obq"),
      ("符号", "o 加类别名，如 ofh、osx、ojt；也可以打 /fh、/sx。")
    ]),
    ("辅助码", [
      ("筛同音字", "音节后面打两个大写字母（形码），在同音字里筛出想要的字；也可以先按 ` 再打两个小写字母。"),
      ("全拼也能用", "全拼打完整个音节再接辅助码：niRE、ni`re 都是「你」。双拼也一样。"),
      ("换辅助码", "默认自然码形码，在「输入方式」页换。虎码、五笔、汉心等先在「插件」页打开，也可以导入别的。")
    ]),
    ("插件", [
      ("打开、关掉", "「插件」页里每个双拼方案、辅助码都有开关，打开的才出现在「输入方式」里。正在用的关不掉。"),
      ("导入", "双击 .novaplugin 文件，或在「插件」页点「导入插件…」。插件只含码表，不带程序。")
    ]),
    ("反馈问题", [
      ("导出日志", "设置 → 高级 →「导出日志」，桌面上会多一个「Nova-日志-日期.zip」，提 GitHub issue 时附上。"),
      ("zip 里有什么", "最近 7 天的日志（部署、加载、报错），和一份 info.txt：Nova 和 macOS 版本、芯片、内存、显示器、深浅色、双拼方案和各项设置、输入法状态。"),
      ("会抹掉的", "日志里出现的词和编码、家目录路径、机器名和用户名、installation id。"),
      ("不导出的", "用户词库、nova_picked、nova_pairs 和用户文件夹里的其他文件；按键和上屏的文字本来就不进日志。发之前可以先解压看一遍。")
    ]),
    ("颜色", [
      ("蓝", "有把握"),
      ("橙", "没把握，多在打错键时出现"),
      ("紫", "Nova 结合上下文改过的词，值得看一眼"),
      ("绿", "你选过的词，还能再改"),
      ("黄底", "当前焦点")
    ])
  ]

  override func build() {
    stack.spacing = 16
    // 使用引导：一步步带着打一遍（NovaGuideLauncher.swift）。
    stack.addArrangedSubview(NovaUI.hstack([
      NovaUI.button("使用引导…") { _ in NovaGuideLauncher.open() },
      NovaUI.label("跟着例子亲手打一遍：整句、改错、辅助码、符号。", color: .secondaryLabelColor)
    ]))
    let nameWidth: CGFloat = 110, gap: CGFloat = 12
    for section in sections {
      let rows = section.1.map { row in
        NovaUI.hstack([NovaUI.fixedWidth(NovaUI.label(row.0, color: .secondaryLabelColor), nameWidth),
                       NovaUI.wrapping(row.1, width: NovaUI.contentWidth - nameWidth - gap, color: .labelColor)], spacing: gap)
      }
      stack.addArrangedSubview(NovaUI.vstack([NovaUI.headline(section.0)] + rows, spacing: 6))
    }
  }
}

// MARK: - 高级

private final class NovaAdvancedPane: NovaSettingsPane {
  private let exportMessage = NovaUI.wrapping("", width: NovaUI.contentWidth - 32, color: .labelColor, selectable: true)

  override func build() {
    stack.spacing = 16
    let textWidth = NovaUI.contentWidth - 32
    stack.addFullWidth(group("自定义", [
      NovaUI.wrapping("设置文件夹里的 nova.custom.yaml 可以覆盖方案的任何设置，nova_phrases.txt 是自定义短语。改完点「重新加载设置」。",
                      width: textWidth),
      NovaUI.hstack([
        NovaUI.button("打开设置文件夹") { _ in NSWorkspace.shared.open(SquirrelApp.userDir) },
        NovaUI.button("重新加载设置") { _ in NSApp.squirrelAppDelegate.deploy() },
        NovaUI.button("打开日志") { _ in NSWorkspace.shared.open(SquirrelApp.logDir) }
      ])
    ]))
    let export = NovaUI.button("导出日志") { [weak self] _ in self?.exportLogs() }
    exportMessage.isHidden = true
    stack.addFullWidth(group("反馈问题", [
      NovaUI.wrapping("把最近 7 天的日志和系统信息（版本、显示器、各项设置）打成一个 zip 放到桌面。日志里出现的词、家目录路径和机器名会被抹掉；用户词库和打过的字不导出。发之前可以先解压看一遍。",
                      width: textWidth),
      export,
      exportMessage
    ]))
  }

  override func willOpen() {
    exportMessage.stringValue = ""
    exportMessage.isHidden = true
    super.willOpen()
  }

  private func group(_ title: String, _ views: [NSView]) -> NSBox {
    let box = NSBox()
    box.title = title
    box.titlePosition = .atTop
    let inner = NovaUI.vstack(views, spacing: 8)
    inner.translatesAutoresizingMaskIntoConstraints = false
    box.contentView?.addSubview(inner)
    if let content = box.contentView {
      NSLayoutConstraint.activate([
        inner.topAnchor.constraint(equalTo: content.topAnchor, constant: 8),
        inner.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 8),
        inner.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -8),
        inner.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -8)
      ])
    }
    return box
  }

  // 日志一般只有几百 KB，直接在主线程做（要读 NSScreen），按钮按下到出结果不到一秒。
  private func exportLogs() {
    let text: String
    do {
      let result = try NovaLogExport.export()
      NSWorkspace.shared.activateFileViewerSelecting([result.zip])
      text = "已导出到桌面：\(result.zip.lastPathComponent)。提 GitHub issue 时把它拖进去作附件。"
    } catch {
      text = error.localizedDescription
    }
    exportMessage.stringValue = text
    exportMessage.isHidden = text.isEmpty
    refit()
  }
}

// MARK: - 关于

// 关于（issue #32）：版本、链接、QQ 群、许可、致谢。Nova 自己不联网，也不检查更新：这里只有链接，
// 点了由浏览器打开；查新版本用 nova-update 脚本。
private final class NovaAboutPane: NovaSettingsPane {
  private static let qq = "1130358110"
  private let links: [(name: String, url: String, note: String)] = [
    ("nova-macos", "https://github.com/nova-ime/nova-macos", "macOS 版：源码、下载、提问题"),
    ("nova-windows", "https://github.com/nova-ime/nova-windows", "Windows 版"),
    ("nova-update", "https://github.com/nova-ime/nova-update", "检查和下载新版本的脚本"),
    ("nova-model", "https://github.com/nova-ime/nova-model", "GPT-2 模型")
  ]
  private let credits: [(name: String, url: String, note: String)] = [
    ("Rime / librime", "https://github.com/rime/librime", "输入法引擎"),
    ("鼠须管", "https://github.com/rime/squirrel", "macOS 前端，Nova 从 1.1.2 分叉"),
    ("万象拼音", "https://github.com/amzxyz/rime-wanxiang", "词库和辅助码（CC-BY-4.0）"),
    ("uer/gpt2-chinese-cluecorpussmall", "https://huggingface.co/uer/gpt2-chinese-cluecorpussmall", "GPT-2 的初始模型"),
    ("ggml", "https://github.com/ggml-org/ggml", "在本机运行模型（MIT）"),
    ("jieba", "https://github.com/fxsjy/jieba", "分词词表（MIT）"),
    ("魔然", "https://github.com/rimeinn/rime-moran", "default.yaml 的底子"),
    ("雾凇拼音", "https://github.com/iDvel/rime-ice", "搜狗双拼键位、英文词库（GPL-3.0）")
  ]

  private var copyButton: NSButton?

  override func willOpen() {
    copyButton?.title = "复制"
    super.willOpen()
  }

  override func build() {
    stack.spacing = 14
    let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
    let icon = NSImageView(image: NSApp.applicationIconImage)
    icon.imageScaling = .scaleProportionallyUpOrDown
    icon.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([icon.widthAnchor.constraint(equalToConstant: 48), icon.heightAnchor.constraint(equalToConstant: 48)])
    stack.addArrangedSubview(NovaUI.hstack([
      icon,
      NovaUI.vstack([NovaUI.label("Nova 输入法", font: NovaUI.titleFont),
                     NovaUI.label("版本 \(version)", color: .secondaryLabelColor, selectable: true)], spacing: 2)
    ], spacing: 12, alignment: .centerY))
    stack.addArrangedSubview(section("更新", [
      NovaUI.wrapping("Nova 不联网，也不会自己检查更新。想看有没有新版本，运行 nova-update 脚本，或者打开下载页。",
                      width: NovaUI.contentWidth, color: .labelColor),
      NovaUI.hstack([NovaUI.link("nova-update", "https://github.com/nova-ime/nova-update"),
                     NovaUI.link("下载页（Releases）", "https://github.com/nova-ime/nova-macos/releases/latest")], spacing: 16)
    ]))
    stack.addArrangedSubview(section("链接", links.map(row)))
    let copy = NovaUI.button("复制") { button in
      NSPasteboard.general.clearContents()
      NSPasteboard.general.setString(Self.qq, forType: .string)
      button.title = "已复制"
    }
    copyButton = copy
    stack.addArrangedSubview(section("交流", [
      NovaUI.hstack([NovaUI.fixedWidth(NovaUI.label("QQ 群"), 230), NovaUI.label(Self.qq, selectable: true), copy])
    ]))
    stack.addArrangedSubview(section("许可", [
      NovaUI.hstack([NovaUI.label("Nova 以 GPL-3.0 发布，"),
                     NovaUI.link("许可全文", "https://github.com/nova-ime/nova-macos/blob/master/LICENSE.txt")], spacing: 4)
    ]))
    stack.addArrangedSubview(section("致谢", credits.map(row)))
  }

  private func section(_ title: String, _ views: [NSView]) -> NSStackView {
    NovaUI.vstack([NovaUI.headline(title)] + views, spacing: 4)
  }

  private func row(_ item: (name: String, url: String, note: String)) -> NSView {
    NovaUI.hstack([NovaUI.fixedWidth(NovaUI.link(item.name, item.url), 230), NovaUI.label(item.note, color: .secondaryLabelColor)])
  }
}
