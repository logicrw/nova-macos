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
import UniformTypeIdentifiers

enum NovaOptions {
  static let changed = Notification.Name("NovaOptionsChanged")
  private static let layoutKey = "NovaLayout"
  private static let chosenKey = "NovaLayoutChosen"
  private static let overviewModeKey = "NovaOverviewMode"
  private static let addPhraseKeyCodeKey = "NovaAddPhraseKeyCode"
  private static let addPhraseModifiersKey = "NovaAddPhraseModifiers"

  /// 即时造短语快捷键（仅在预编辑态生效，可在设置页录制修改或清空禁用）。
  struct AddPhraseHotkey: Equatable {
    static let disabledCode: UInt16 = 0xFFFF
    static let relevantMask: NSEvent.ModifierFlags = [.control, .option, .command, .shift]
    static let defaultValue = AddPhraseHotkey(
      keyCode: 35, // P
      modifiers: NSEvent.ModifierFlags([.control, .option]).rawValue
    )
    static let disabled = AddPhraseHotkey(keyCode: disabledCode, modifiers: 0)

    var keyCode: UInt16
    var modifiers: UInt

    var isEnabled: Bool {
      keyCode != Self.disabledCode &&
        !NSEvent.ModifierFlags(rawValue: modifiers).intersection([.control, .option, .command]).isEmpty
    }

    func matches(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> Bool {
      guard isEnabled else { return false }
      return self.keyCode == keyCode &&
        modifiers.intersection(Self.relevantMask).rawValue ==
          NSEvent.ModifierFlags(rawValue: self.modifiers).intersection(Self.relevantMask).rawValue
    }

    var displayString: String {
      guard isEnabled else { return "已禁用" }
      let flags = NSEvent.ModifierFlags(rawValue: modifiers)
      var s = ""
      if flags.contains(.control) { s += "⌃" }
      if flags.contains(.option) { s += "⌥" }
      if flags.contains(.shift) { s += "⇧" }
      if flags.contains(.command) { s += "⌘" }
      s += Self.keyName(keyCode)
      return s
    }

    static func keyName(_ code: UInt16) -> String {
      let map: [UInt16: String] = [
        0: "A", 1: "S", 2: "D", 3: "F", 4: "H", 5: "G", 6: "Z", 7: "X", 8: "C", 9: "V",
        11: "B", 12: "Q", 13: "W", 14: "E", 15: "R", 16: "Y", 17: "T", 18: "1", 19: "2",
        20: "3", 21: "4", 22: "6", 23: "5", 24: "=", 25: "9", 26: "7", 27: "-", 28: "8",
        29: "0", 30: "]", 31: "O", 32: "U", 33: "[", 34: "I", 35: "P", 37: "L", 38: "J",
        39: "'", 40: "K", 41: ";", 42: "\\", 43: ",", 44: "/", 45: "N", 46: "M", 47: "."
      ]
      return map[code] ?? "Key(\(code))"
    }
  }

  static var addPhraseHotkey: AddPhraseHotkey {
    get {
      let ud = UserDefaults.standard
      guard ud.object(forKey: addPhraseKeyCodeKey) != nil else { return .defaultValue }
      let code = UInt16(clamping: ud.integer(forKey: addPhraseKeyCodeKey))
      let mods = UInt(bitPattern: ud.integer(forKey: addPhraseModifiersKey))
      return AddPhraseHotkey(keyCode: code, modifiers: mods)
    }
    set {
      let ud = UserDefaults.standard
      ud.set(Int(newValue.keyCode), forKey: addPhraseKeyCodeKey)
      ud.set(Int(bitPattern: newValue.modifiers), forKey: addPhraseModifiersKey)
    }
  }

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
      // 备选展开策略已迁至插件市场（idle-reveal / last-word-alts），核心固定下发 auto，防止旧版残留幽灵配置。
      return "auto"
    }
    set {
      UserDefaults.standard.set(newValue, forKey: overviewModeKey)
      NotificationCenter.default.post(name: changed, object: nil)
    }
  }

  // 仍保留在本体设置界面的核心开关；已迁入插件市场的旧开关（sp_abbrev、last_alts、quanpin_partial、fuzzy_*）
  // 统一固定下发 false，避免 1.0.5.5 升级用户残留界面无法关闭的幽灵开关。
  private static let coreToggles: Set<String> = ["full_shape", "ascii_punct", "english"]
  // 没设过时默认开的开关。其余没设过就是关。
  private static let defaultOn: Set<String> = ["english"]

  static func toggle(_ id: String) -> Bool {
    guard coreToggles.contains(id) else { return false }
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
    let punctDirs = store.usable("punct").filter { store.isEnabled($0) }.map { $0.url.path + "/" }.joined(separator: "\n")
    let activePrimary = store.usable("model").first { store.isEnabled($0) && $0.modelRole == "primary" }
    let lmModel = activePrimary.map { $0.url.appendingPathComponent("model.gguf").path } ?? ""
    let lmTau = activePrimary?.modelTau ?? ""
    let lmRepickTau = activePrimary?.modelRepickTau ?? ""
    let activeReranker = store.usable("model").first { store.isEnabled($0) && $0.modelRole == "reranker" }
    let lmReranker = activeReranker.map { $0.url.appendingPathComponent("model.gguf").path } ?? ""
    let lmRerankerWeight = activeReranker?.modelRerankerWeight ?? ""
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
            ("nova_punct_dirs", punctDirs),
            ("nova_lm_model", lmModel),
            ("nova_lm_tau", lmTau),
            ("nova_lm_repick_tau", lmRepickTau),
            ("nova_lm_reranker", lmReranker),
            ("nova_lm_reranker_weight", lmRerankerWeight),
            ("nova_overview_mode", overviewMode),
            ("nova_lm_input_style", inputStyle),
            ("nova_lm_auto_fix", String(autoFixChars)),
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
      NovaUI.button("打开插件中心…") { _ in NovaPluginsLauncher.open() },
      NovaUI.label("更多方案与辅助码可在「Nova 插件中心」在线安装", color: .secondaryLabelColor)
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
  private static let coreToggleIDs: Set<String> = ["full_shape", "ascii_punct", "english"]
  private var boxes = [(id: String, button: NSButton)]()
  private let frontend = NovaFrontendSection()
  private let inputStyle = NovaInputStyleSection()
  private var observer: NSObjectProtocol?

  override func build() {
    for toggle in NovaOptions.toggles where Self.coreToggleIDs.contains(toggle.id) {
      let id = toggle.id
      let box = NovaUI.checkbox(toggle.name) { NovaOptions.setToggle(id, $0) }
      stack.addArrangedSubview(box)
      boxes.append((id, box))
    }
    stack.addFullWidth(NovaUI.separator())
    stack.addFullWidth(inputStyle)
    inputStyle.onResize = { [weak self] in self?.refit() }
    stack.addFullWidth(NovaUI.separator())
    stack.addFullWidth(frontend)
    stack.addArrangedSubview(NovaUI.label("中英切换：单按 Shift。", color: .secondaryLabelColor))
    stack.addFullWidth(NovaUI.separator())
    stack.addArrangedSubview(NovaUI.headline("扩展与插件"))
    stack.addArrangedSubview(NovaUI.wrapping(
      "双拼简拼、邻键/顺序纠错、模糊音、五笔/小众双拼、更多辅助码、键位与模型等扩展均可在「Nova 插件中心」在线一键安装。",
      width: NovaUI.contentWidth, color: .secondaryLabelColor))
    stack.addArrangedSubview(NovaUI.button("打开插件中心…") { _ in
      NovaPluginsLauncher.open()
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
    frontend.refresh()
    inputStyle.refresh()
  }
}

// MARK: - 使用说明

private final class NovaHelpPane: NovaSettingsPane {
  private let sections: [(String, [(String, String)])] = [
    ("打字", [
      ("整句", "连着打，空格整句上屏。输入框里是首选整句，面板里是原始字母。"),
      ("整句输入风格", "设置 → 选项里选。「一边输一边选」（默认）：模型照样看整句，但后面接着打字时只自动改最近几个字（「自动改字范围」，默认 2 个字），更早的字不再变，模型有不同看法时只标橙；「输入完再选」：每按一个键模型都可以改整句。"),
      ("没打完的字母", "末尾没打完的音节先不参与整句，前面的词不会跟着闪；打完再一起算。"),
      ("双拼简拼", "插件中心装「双拼简拼」：只打声母也出词（wm 出「我们」），放在备选里，首选不变。装「双拼简拼混输」：声母可以直接混在整句里打（小鹤：avwm 出「按照我们」，句末 tadcl 出「他到了」）。装「双拼单键出字」：只打一个字母也出字（a 出「啊」）。"),
      ("模糊音", "插件中心装「普通话常见模糊音」「南方模糊音」或「川渝模糊音」：平翘舌、前后鼻音、n/l 互通，川渝版另有 f/h。全拼和所有双拼都能用。"),
      ("中英切换", "单按 Shift。以大写字母开头直接打英文。"),
      ("邮箱、网址", "照常打 abc@qq.com、www.x.cn，整段原样上屏。")
    ]),
    ("改错", [
      ("橙色、紫色的词", "紫色是 Nova 结合上下文改过的词；橙色是没把握的词，多是打错了键，或在「一边输一边选」下模型对已显示的字有了不同看法。备选在下面，按数字改；; 等于 1。"),
      ("最后一个词的备选", "插件中心装「最后一个词常显备选」后，正在打的最后一个词下面一直列出同音词，按数字键直接换，不用先按 Tab。"),
      ("移到某个词", "←/→ 逐个字母，⌥←/⌥→ 按音节跳，Tab 往后跳一个词，Shift+Tab 往前。焦点词是黄底。这些键可以在「选项」里换。"),
      ("换焦点词", "↓/↑ 换成下一个、上一个备选；-/= 或滚轮翻页。"),
      ("切分错了", "焦点词上按 [ 让出最后一个字给右边，按 ] 把右边第一个字并进来（可在「选项」里换成 , .）。"),
      ("打错键", "编码不成立时，卡住的那段显示成橙色字母，备选是改一个键后的写法。"),
      ("删掉学错的词", "焦点词上按 Shift+Delete 或 Control+K。")
    ]),
    ("快捷输入", [
      ("日期、符号、表情", "插件中心安装「日期时间」「符号大全」「表情」后，打 orq 日期、ofh 符号、obq 表情；插件设置里可改成 / 引导（/rq、/fh）。"),
      ("自定义短语", "设置 → 高级 →「自定义短语…」可直接增删（如邮箱、地址），保存后 2 秒内生效。")
    ]),
    ("辅助码", [
      ("筛同音字", "音节后面打两个大写字母（形码），在同音字里筛出想要的字；也可以先按 ` 再打两个小写字母。"),
      ("全拼也能用", "全拼打完整个音节再接辅助码：niRE、ni`re 都是「你」。双拼也一样。"),
      ("换辅助码", "默认自然码形码，在「输入方式」页换。虎码、五笔、汉心等可在插件中心一键安装启用。")
    ]),
    ("插件与词库", [
      ("插件中心", "可在插件中心浏览官方市场一键安装双拼方案、辅助码、模糊音、主题、词库与扩展，随时开关或卸载。"),
      ("导入插件/词库", "在插件中心点「导入插件/词库…」或直接把文件拖进窗口，支持 Nova 插件包（.novaplugin），也支持直接转换导入：搜狗细胞词库（.scel）、Rime / 鼠须管 / 小狼毫词库（.dict.yaml）、以及通用文本词库（.tsv / .txt，每行「词条<Tab>空格全拼」）。导入后全拼与所有双拼通用。")
    ]),
    ("反馈问题", [
      ("导出日志", "设置 → 高级 →「导出日志」，桌面上会多一个「Nova-日志-日期.zip」，提 GitHub issue 时附上。"),
      ("zip 里有什么", "最近 7 天的日志（部署、加载、报错），和一份 info.txt：Nova 和 macOS 版本、芯片、内存、显示器、深浅色、双拼方案和各项设置、输入法状态。"),
      ("会抹掉的", "日志里出现的词和编码、家目录路径、机器名和用户名、installation id。"),
      ("不导出的", "用户词库、nova_picked、nova_pairs 和用户文件夹里的其他文件；按键和上屏的文字本来就不进日志。发之前可以先解压看一遍。")
    ]),
    ("颜色", [
      ("蓝", "有把握"),
      ("橙", "没把握：多是打错了键，或模型对已显示的字有不同看法"),
      ("紫", "Nova 结合上下文改过的词，值得看一眼"),
      ("绿", "你选过的词，还能再改"),
      ("黄底", "当前焦点")
    ])
  ]

  override func build() {
    stack.spacing = 16
    // 使用引导：一步步带着打一遍（NovaGuideLauncher.swift）。
    if NovaGuideLauncher.enabled {
      stack.addArrangedSubview(NovaUI.hstack([
        NovaUI.button("使用引导…") { _ in NovaGuideLauncher.open() },
        NovaUI.label("跟着例子亲手打一遍：整句、改错、辅助码、符号。", color: .secondaryLabelColor)
      ]))
    }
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
  private let phraseMessage = NovaUI.wrapping("", width: NovaUI.contentWidth - 32, color: .secondaryLabelColor)
  private let hotkeyRecorder = NovaHotkeyRecorderButton()
  private let exportMessage = NovaUI.wrapping("", width: NovaUI.contentWidth - 32, color: .labelColor, selectable: true)

  override func build() {
    stack.spacing = 16
    let textWidth = NovaUI.contentWidth - 32
    phraseMessage.isHidden = true
    hotkeyRecorder.onChange = { hotkey in
      NovaOptions.addPhraseHotkey = hotkey
    }
    let clearHotkey = NovaUI.button("禁用") { [weak self] _ in
      NovaOptions.addPhraseHotkey = .disabled
      self?.hotkeyRecorder.updateTitle()
    }
    let resetHotkey = NovaUI.button("恢复默认") { [weak self] _ in
      NovaOptions.addPhraseHotkey = .defaultValue
      self?.hotkeyRecorder.updateTitle()
    }
    stack.addFullWidth(group("自定义", [
      NovaUI.wrapping("打字未上屏时按下方快捷键，可一键把当前首选词存为自定义短语；也可点「导入短语文件…」批量导入，或点「自定义短语…」管理。",
                      width: textWidth),
      NovaUI.hstack([
        NovaUI.label("即时造短语快捷键："),
        hotkeyRecorder,
        clearHotkey,
        resetHotkey
      ]),
      NovaUI.hstack([
        NovaUI.button("自定义短语…") { [weak self] _ in self?.openPhrasesEditor() },
        NovaUI.button("导入短语文件…") { [weak self] _ in self?.importPhrasesFile() }
      ]),
      NovaUI.hstack([
        NovaUI.button("打开设置文件夹") { _ in NSWorkspace.shared.open(SquirrelApp.userDir) },
        NovaUI.button("重新加载设置") { _ in NSApp.squirrelAppDelegate.deploy() },
        NovaUI.button("打开日志") { _ in NSWorkspace.shared.open(SquirrelApp.logDir) }
      ]),
      phraseMessage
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
    hotkeyRecorder.updateTitle()
    phraseMessage.stringValue = ""
    phraseMessage.isHidden = true
    exportMessage.stringValue = ""
    exportMessage.isHidden = true
    super.willOpen()
  }

  private func openPhrasesEditor() {
    let url = SquirrelApp.userDir.appendingPathComponent("nova_phrases.txt")
    let editor = NovaPhrasesEditor(fileURL: url)
    if let savedCount = editor.runModal(parent: view.window) {
      phraseMessage.textColor = .secondaryLabelColor
      phraseMessage.stringValue = "已保存 \(savedCount) 条自定义短语（2 秒内自动生效，无需重新加载）。"
      phraseMessage.isHidden = false
      refit()
    }
  }

  private func importPhrasesFile() {
    guard let src = NovaPhraseFileImporter.chooseFile(parent: view.window) else { return }
    let target = SquirrelApp.userDir.appendingPathComponent("nova_phrases.txt")
    do {
      let res = try NovaPhraseFileImporter.importFile(src, into: target)
      phraseMessage.textColor = .secondaryLabelColor
      phraseMessage.stringValue = "已导入 \(res.added) 条短语（跳过 \(res.skipped) 条重复或无效），现有共 \(res.total) 条（2 秒内自动生效，无需重新加载）。"
    } catch {
      phraseMessage.textColor = .systemRed
      phraseMessage.stringValue = "导入失败：\(error.localizedDescription)"
    }
    phraseMessage.isHidden = false
    refit()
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

// MARK: - 自定义短语编辑器（读写用户目录 nova_phrases.txt）

private enum NovaPhraseFileImporter {
  static let maxFileBytes = 10 * 1024 * 1024

  enum ImportError: LocalizedError {
    case tooLarge
    case unreadableEncoding
    case emptyValidEntries

    var errorDescription: String? {
      switch self {
      case .tooLarge: return "短语文件不能超过 10 MB。"
      case .unreadableEncoding: return "无法识别文件编码（支持 UTF-8 / UTF-16 / GB18030）。"
      case .emptyValidEntries: return "未解析出有效短语（支持「短语<Tab>编码」「编码<Tab>短语」「编码=短语」）。"
      }
    }
  }

  static func isASCIILetters(_ s: String) -> Bool {
    !s.isEmpty && s.unicodeScalars.allSatisfy { $0.value >= 97 && $0.value <= 122 }
  }

  static func isASCIIDigits(_ s: String) -> Bool {
    !s.isEmpty && s.unicodeScalars.allSatisfy { $0.value >= 48 && $0.value <= 57 }
  }

  static func sanitizeText(_ s: String) -> String {
    s.replacingOccurrences(of: "\t", with: " ")
      .replacingOccurrences(of: "\r", with: " ")
      .replacingOccurrences(of: "\n", with: " ")
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }

  static func decodeText(from url: URL) throws -> String {
    let vals = try url.resourceValues(forKeys: [.fileSizeKey])
    if let size = vals.fileSize, size > maxFileBytes {
      throw ImportError.tooLarge
    }
    let data = try Data(contentsOf: url)
    if data.count > maxFileBytes {
      throw ImportError.tooLarge
    }
    var decoded: String?
    if data.starts(with: [0xFF, 0xFE]) {
      decoded = String(data: data, encoding: .utf16LittleEndian)
    } else if data.starts(with: [0xFE, 0xFF]) {
      decoded = String(data: data, encoding: .utf16BigEndian)
    } else if let u8 = String(data: data, encoding: .utf8) {
      decoded = u8
    } else {
      let gb = CFStringConvertEncodingToNSStringEncoding(
        CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
      )
      decoded = String(data: data, encoding: String.Encoding(rawValue: gb))
    }
    guard var text = decoded else {
      throw ImportError.unreadableEncoding
    }
    if text.hasPrefix("\u{FEFF}") {
      text.removeFirst()
    }
    return text
  }

  static func parseLines(_ raw: String) -> (entries: [NovaPhrasesEditor.Entry], skipped: Int) {
    var out: [NovaPhrasesEditor.Entry] = []
    var skipped = 0
    for rawLine in raw.components(separatedBy: .newlines) {
      let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
      if trimmed.isEmpty || trimmed.hasPrefix("#") || trimmed.hasPrefix(";") {
        continue
      }
      if rawLine.contains("\t") {
        let cols = rawLine.split(separator: "\t", omittingEmptySubsequences: false)
        if cols.count >= 2 {
          let c0 = String(cols[0])
          let c1 = String(cols[1])
          let c1Code = c1.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
          let c0Text = sanitizeText(c0)
          if isASCIILetters(c1Code) && !c0Text.isEmpty {
            out.append(.init(code: c1Code, text: c0Text))
            continue
          }
          let c0Code = c0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
          let c1Text = sanitizeText(c1)
          if isASCIILetters(c0Code) && !c1Text.isEmpty {
            out.append(.init(code: c0Code, text: c1Text))
            continue
          }
        }
        skipped += 1
        continue
      }
      if let eq = trimmed.firstIndex(of: "=") {
        let lhs = trimmed[..<eq].trimmingCharacters(in: .whitespacesAndNewlines)
        let rhs = sanitizeText(String(trimmed[trimmed.index(after: eq)...]))
        let codeRaw: String
        if let comma = lhs.firstIndex(of: ",") {
          let idxPart = String(lhs[lhs.index(after: comma)...]).trimmingCharacters(in: .whitespacesAndNewlines)
          if isASCIIDigits(idxPart) {
            codeRaw = String(lhs[..<comma]).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
          } else {
            codeRaw = ""
          }
        } else {
          codeRaw = String(lhs).lowercased()
        }
        if isASCIILetters(codeRaw) && !rhs.isEmpty {
          out.append(.init(code: codeRaw, text: rhs))
          continue
        }
      }
      skipped += 1
    }
    return (out, skipped)
  }

  static func merge(_ incoming: [NovaPhrasesEditor.Entry], into target: inout [NovaPhrasesEditor.Entry]) -> (added: Int, duplicates: Int) {
    struct Key: Hashable {
      let code: String
      let text: String
    }
    var seen = Set(target.map { Key(code: $0.code, text: $0.text) })
    var added = 0
    var duplicates = 0
    for entry in incoming {
      let key = Key(code: entry.code, text: entry.text)
      if seen.insert(key).inserted {
        target.append(entry)
        added += 1
      } else {
        duplicates += 1
      }
    }
    return (added, duplicates)
  }

  static func chooseFile(parent: NSWindow?) -> URL? {
    _ = parent
    let panel = NSOpenPanel()
    panel.title = "选择自定义短语文件"
    panel.prompt = "导入"
    panel.canChooseFiles = true
    panel.canChooseDirectories = false
    panel.allowsMultipleSelection = false
    var types: [UTType] = [.plainText, .tabSeparatedText]
    if let iniType = UTType(filenameExtension: "ini") {
      types.append(iniType)
    }
    panel.allowedContentTypes = types
    return panel.runModal() == .OK ? panel.url : nil
  }

  static func importFile(_ sourceURL: URL, into targetURL: URL) throws -> (added: Int, skipped: Int, total: Int) {
    let raw = try decodeText(from: sourceURL)
    let parsed = parseLines(raw)
    guard !parsed.entries.isEmpty else {
      throw ImportError.emptyValidEntries
    }
    let editor = NovaPhrasesEditor(fileURL: targetURL)
    let result = editor.appendUnique(parsed.entries)
    try editor.save()
    return (result.added, parsed.skipped + result.duplicates, editor.entryCount)
  }
}

private final class NovaPhrasesEditor: NSObject, NSTableViewDataSource, NSTableViewDelegate {
  struct Entry {
    var code: String
    var text: String
  }

  private let fileURL: URL
  private var headerComments: [String] = []
  private var entries: [Entry] = []
  private var savedCount: Int?

  private let tableView = NSTableView()
  private let codeField = NSTextField()
  private let textField = NSTextField()
  private let statusLabel = NSTextField(labelWithString: "")
  private let deleteButton = NSButton(title: "删除选中", target: nil, action: nil)
  private let emptyLabel = NSTextField(labelWithString: "还没有自定义短语，在下方输入编码和内容点「添加」即可。")

  init(fileURL: URL) {
    self.fileURL = fileURL
    super.init()
    load()
  }

  private func load() {
    guard let raw = try? String(contentsOf: fileURL, encoding: .utf8) else { return }
    var seenEntry = false
    for line in raw.components(separatedBy: .newlines) {
      let trimmed = line.trimmingCharacters(in: .whitespaces)
      if trimmed.isEmpty { continue }
      if trimmed.hasPrefix("#") {
        if !seenEntry { headerComments.append(line) }
        continue
      }
      let parts = line.split(separator: "\t", omittingEmptySubsequences: false)
      guard parts.count >= 2 else { continue }
      let text = String(parts[0])
      let code = String(parts[1]).trimmingCharacters(in: .whitespaces)
      if !text.isEmpty && !code.isEmpty {
        seenEntry = true
        entries.append(Entry(code: code, text: text))
      }
    }
  }

  var entryCount: Int { entries.count }

  func appendUnique(_ incoming: [Entry]) -> (added: Int, duplicates: Int) {
    NovaPhraseFileImporter.merge(incoming, into: &entries)
  }

  fileprivate func save() throws {
    try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    var lines = headerComments
    if lines.isEmpty {
      lines.append("# Nova 自定义短语：每行「文字<Tab>编码」（编码仅限小写字母），保存后 2 秒内自动生效。")
    }
    for e in entries {
      lines.append("\(e.text)\t\(e.code)")
    }
    let content = lines.joined(separator: "\n") + "\n"
    let tmp = fileURL.appendingPathExtension("tmp")
    try content.write(to: tmp, atomically: true, encoding: .utf8)
    _ = try? FileManager.default.replaceItemAt(fileURL, withItemAt: tmp)
    if FileManager.default.fileExists(atPath: tmp.path) {
      try? FileManager.default.removeItem(at: fileURL)
      try FileManager.default.moveItem(at: tmp, to: fileURL)
    }
  }

  func runModal(parent: NSWindow?) -> Int? {
    let win = NSPanel(
      contentRect: NSRect(x: 0, y: 0, width: 540, height: 390),
      styleMask: [.titled, .closable],
      backing: .buffered,
      defer: false
    )
    win.title = "自定义短语（nova_phrases.txt）"

    let root = NSView(frame: NSRect(x: 0, y: 0, width: 540, height: 390))
    win.contentView = root

    let hint = NSTextField(labelWithString: "整串输入正好等于编码时短语排第一位；编码仅限小写英文字母（如 yx、dz、dh）。")
    hint.font = .systemFont(ofSize: 12)
    hint.textColor = .secondaryLabelColor
    hint.frame = NSRect(x: 16, y: 356, width: 508, height: 18)
    root.addSubview(hint)

    let colCode = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("code"))
    colCode.title = "编码"
    colCode.width = 110
    let colText = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("text"))
    colText.title = "短语内容"
    colText.width = 380
    tableView.addTableColumn(colCode)
    tableView.addTableColumn(colText)
    tableView.usesAlternatingRowBackgroundColors = true
    tableView.rowHeight = 22
    tableView.dataSource = self
    tableView.delegate = self

    let scroll = NSScrollView(frame: NSRect(x: 16, y: 128, width: 508, height: 218))
    scroll.hasVerticalScroller = true
    scroll.borderType = .bezelBorder
    scroll.documentView = tableView
    root.addSubview(scroll)

    emptyLabel.font = .systemFont(ofSize: 12)
    emptyLabel.textColor = .tertiaryLabelColor
    emptyLabel.alignment = .center
    emptyLabel.frame = NSRect(x: 32, y: 222, width: 476, height: 20)
    root.addSubview(emptyLabel)

    codeField.placeholderString = "编码（如 yx）"
    codeField.frame = NSRect(x: 16, y: 88, width: 120, height: 24)
    root.addSubview(codeField)

    textField.placeholderString = "短语内容（如 my@email.com）"
    textField.frame = NSRect(x: 144, y: 88, width: 292, height: 24)
    root.addSubview(textField)

    let addButton = NSButton(title: "添加", target: self, action: #selector(onAdd))
    addButton.bezelStyle = .rounded
    addButton.frame = NSRect(x: 444, y: 86, width: 80, height: 28)
    root.addSubview(addButton)

    statusLabel.font = .systemFont(ofSize: 11.5)
    statusLabel.textColor = .systemRed
    statusLabel.frame = NSRect(x: 16, y: 58, width: 508, height: 18)
    root.addSubview(statusLabel)

    deleteButton.bezelStyle = .rounded
    deleteButton.target = self
    deleteButton.action = #selector(onDelete)
    deleteButton.frame = NSRect(x: 16, y: 16, width: 96, height: 28)
    root.addSubview(deleteButton)

    let importButton = NSButton(title: "导入文件…", target: self, action: #selector(onImport))
    importButton.bezelStyle = .rounded
    importButton.frame = NSRect(x: 120, y: 16, width: 96, height: 28)
    root.addSubview(importButton)

    let cancelButton = NSButton(title: "取消", target: self, action: #selector(onCancel))
    cancelButton.bezelStyle = .rounded
    cancelButton.keyEquivalent = "\u{1b}"
    cancelButton.frame = NSRect(x: 356, y: 16, width: 80, height: 28)
    root.addSubview(cancelButton)

    let saveButton = NSButton(title: "保存", target: self, action: #selector(onSave))
    saveButton.bezelStyle = .rounded
    saveButton.keyEquivalent = "\r"
    saveButton.frame = NSRect(x: 444, y: 16, width: 80, height: 28)
    root.addSubview(saveButton)

    refreshUI()
    if let parent {
      let pf = parent.frame
      win.setFrameOrigin(NSPoint(x: pf.midX - 270, y: pf.midY - 195))
    } else {
      win.center()
    }
    NSApp.runModal(for: win)
    win.orderOut(nil)
    return savedCount
  }

  private func refreshUI() {
    tableView.reloadData()
    emptyLabel.isHidden = !entries.isEmpty
    deleteButton.isEnabled = tableView.selectedRow >= 0 && tableView.selectedRow < entries.count
  }

  @objc private func onAdd() {
    let code = codeField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let text = textField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
      .replacingOccurrences(of: "\t", with: " ")
      .replacingOccurrences(of: "\n", with: " ")
      .replacingOccurrences(of: "\r", with: " ")
    guard !code.isEmpty, code.unicodeScalars.allSatisfy({ $0.value >= 97 && $0.value <= 122 }) else {
      statusLabel.stringValue = "编码只能包含小写英文字母（a–z）。"
      return
    }
    guard !text.isEmpty else {
      statusLabel.stringValue = "短语内容不能为空。"
      return
    }
    statusLabel.stringValue = ""
    entries.append(Entry(code: code, text: text))
    codeField.stringValue = ""
    textField.stringValue = ""
    refreshUI()
    tableView.scrollRowToVisible(entries.count - 1)
  }

  @objc private func onDelete() {
    let row = tableView.selectedRow
    guard row >= 0 && row < entries.count else { return }
    entries.remove(at: row)
    refreshUI()
  }

  @objc private func onImport() {
    guard let src = NovaPhraseFileImporter.chooseFile(parent: tableView.window) else { return }
    do {
      let raw = try NovaPhraseFileImporter.decodeText(from: src)
      let parsed = NovaPhraseFileImporter.parseLines(raw)
      guard !parsed.entries.isEmpty else {
        throw NovaPhraseFileImporter.ImportError.emptyValidEntries
      }
      let merged = appendUnique(parsed.entries)
      refreshUI()
      if !entries.isEmpty {
        tableView.scrollRowToVisible(entries.count - 1)
      }
      statusLabel.textColor = .secondaryLabelColor
      statusLabel.stringValue = "已导入 \(merged.added) 条（跳过 \(parsed.skipped + merged.duplicates) 条重复或无效），点「保存」生效。"
    } catch {
      statusLabel.textColor = .systemRed
      statusLabel.stringValue = "导入失败：\(error.localizedDescription)"
    }
  }

  @objc private func onCancel() {
    savedCount = nil
    NSApp.stopModal()
  }

  @objc private func onSave() {
    do {
      try save()
      savedCount = entries.count
      NSApp.stopModal()
    } catch {
      statusLabel.stringValue = "保存失败：\(error.localizedDescription)"
    }
  }

  func numberOfRows(in tableView: NSTableView) -> Int { entries.count }

  func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
    guard row >= 0 && row < entries.count else { return nil }
    let id = tableColumn?.identifier ?? NSUserInterfaceItemIdentifier("cell")
    let cell = (tableView.makeView(withIdentifier: id, owner: self) as? NSTextField)
      ?? NSTextField(labelWithString: "")
    cell.identifier = id
    cell.lineBreakMode = .byTruncatingTail
    cell.stringValue = id.rawValue == "code" ? entries[row].code : entries[row].text
    return cell
  }

  func tableViewSelectionDidChange(_ notification: Notification) {
    deleteButton.isEnabled = tableView.selectedRow >= 0 && tableView.selectedRow < entries.count
  }
}

// MARK: - 快捷键录制按钮与即时造短语小弹窗

private final class NovaHotkeyRecorderButton: NSButton {
  var onChange: ((NovaOptions.AddPhraseHotkey) -> Void)?
  private var recording = false
  private var monitor: Any?

  init() {
    super.init(frame: .zero)
    bezelStyle = .rounded
    target = self
    action = #selector(toggleRecord)
    updateTitle()
  }

  required init?(coder: NSCoder) { fatalError() }

  deinit { stopRecording() }

  func updateTitle() {
    title = recording ? "请按下组合键（Esc 取消）…" : NovaOptions.addPhraseHotkey.displayString
  }

  @objc private func toggleRecord() {
    if recording {
      stopRecording()
    } else {
      startRecording()
    }
  }

  private func startRecording() {
    recording = true
    updateTitle()
    monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
      guard let self else { return event }
      if event.keyCode == 53 { // Escape
        self.stopRecording()
        return nil
      }
      let mods = event.modifierFlags.intersection(NovaOptions.AddPhraseHotkey.relevantMask)
      // 要求至少带 Control / Option / Command 之一，避免单字母劫持正常打字。
      guard !mods.intersection([.control, .option, .command]).isEmpty else {
        NSSound.beep()
        return nil
      }
      let hk = NovaOptions.AddPhraseHotkey(keyCode: event.keyCode, modifiers: mods.rawValue)
      self.onChange?(hk)
      self.stopRecording()
      return nil
    }
  }

  private func stopRecording() {
    recording = false
    if let monitor {
      NSEvent.removeMonitor(monitor)
      self.monitor = nil
    }
    updateTitle()
  }
}

enum NovaQuickAddPhrase {
  private static var activeController: QuickAddController?

  static func present(initialText: String, onSaved: @escaping (String) -> Void) {
    activeController?.close()
    let ctrl = QuickAddController(initialText: initialText, onSaved: { saved in
      activeController = nil
      onSaved(saved)
    }, onCancel: {
      activeController = nil
    })
    activeController = ctrl
    ctrl.show()
  }

  private final class QuickAddController: NSObject, NSWindowDelegate {
    private let panel: NSPanel
    private let textField = NSTextField()
    private let codeField = NSTextField()
    private let errorLabel = NSTextField(labelWithString: "")
    private let onSaved: (String) -> Void
    private let onCancel: () -> Void

    init(initialText: String, onSaved: @escaping (String) -> Void, onCancel: @escaping () -> Void) {
      self.onSaved = onSaved
      self.onCancel = onCancel
      self.panel = NSPanel(
        contentRect: NSRect(x: 0, y: 0, width: 420, height: 168),
        styleMask: [.titled, .closable],
        backing: .buffered,
        defer: false
      )
      super.init()
      panel.title = "添加自定义短语"
      panel.level = .floating
      panel.delegate = self

      let root = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 168))
      panel.contentView = root

      let l1 = NSTextField(labelWithString: "短语内容：")
      l1.frame = NSRect(x: 16, y: 124, width: 72, height: 20)
      root.addSubview(l1)

      textField.stringValue = initialText
      textField.frame = NSRect(x: 92, y: 122, width: 312, height: 24)
      root.addSubview(textField)

      let l2 = NSTextField(labelWithString: "自定义编码：")
      l2.frame = NSRect(x: 16, y: 86, width: 80, height: 20)
      root.addSubview(l2)

      codeField.placeholderString = "仅小写字母（如 yx、dz），回车保存"
      codeField.frame = NSRect(x: 92, y: 84, width: 312, height: 24)
      root.addSubview(codeField)

      errorLabel.font = .systemFont(ofSize: 11.5)
      errorLabel.textColor = .systemRed
      errorLabel.frame = NSRect(x: 16, y: 54, width: 388, height: 18)
      root.addSubview(errorLabel)

      let cancelBtn = NSButton(title: "取消", target: self, action: #selector(handleCancel))
      cancelBtn.bezelStyle = .rounded
      cancelBtn.keyEquivalent = "\u{1b}"
      cancelBtn.frame = NSRect(x: 240, y: 14, width: 76, height: 28)
      root.addSubview(cancelBtn)

      let saveBtn = NSButton(title: "保存并上屏", target: self, action: #selector(handleSave))
      saveBtn.bezelStyle = .rounded
      saveBtn.keyEquivalent = "\r"
      saveBtn.frame = NSRect(x: 324, y: 14, width: 80, height: 28)
      root.addSubview(saveBtn)
    }

    func show() {
      panel.center()
      NSApp.activate(ignoringOtherApps: true)
      panel.makeKeyAndOrderFront(nil)
      panel.makeFirstResponder(codeField)
    }

    func close() {
      panel.orderOut(nil)
    }

    func windowWillClose(_ notification: Notification) {
      onCancel()
    }

    @objc private func handleCancel() {
      panel.orderOut(nil)
      onCancel()
    }

    @objc private func handleSave() {
      let code = codeField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      let text = textField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        .replacingOccurrences(of: "\t", with: " ")
        .replacingOccurrences(of: "\n", with: " ")
        .replacingOccurrences(of: "\r", with: " ")
      guard !code.isEmpty, code.unicodeScalars.allSatisfy({ $0.value >= 97 && $0.value <= 122 }) else {
        errorLabel.stringValue = "编码只能包含小写英文字母（a–z）。"
        return
      }
      guard !text.isEmpty else {
        errorLabel.stringValue = "短语内容不能为空。"
        return
      }
      do {
        let fileURL = SquirrelApp.userDir.appendingPathComponent("nova_phrases.txt")
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        var existing = (try? String(contentsOf: fileURL, encoding: .utf8)) ?? ""
        if existing.isEmpty {
          existing = "# Nova 自定义短语：每行「文字<Tab>编码」（编码仅限小写字母），保存后立即生效。\n"
        } else if !existing.hasSuffix("\n") {
          existing += "\n"
        }
        existing += "\(text)\t\(code)\n"
        let tmp = fileURL.appendingPathExtension("tmp")
        try existing.write(to: tmp, atomically: true, encoding: .utf8)
        _ = try? FileManager.default.replaceItemAt(fileURL, withItemAt: tmp)
        if FileManager.default.fileExists(atPath: tmp.path) {
          try? FileManager.default.removeItem(at: fileURL)
          try FileManager.default.moveItem(at: tmp, to: fileURL)
        }
        panel.orderOut(nil)
        onSaved(text)
      } catch {
        errorLabel.stringValue = "保存失败：\(error.localizedDescription)"
      }
    }
  }
}
