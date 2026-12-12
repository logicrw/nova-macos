//
//  NovaFrontendOptions.swift
//  Squirrel
//
//  设置面板「选项」里由前端自己处理、不是 Rime 选项的开关，都默认关：
//  - 内嵌候选（nova-macos#26）：首选直接显示在输入框里，代替全角空格占位。等于 squirrel.yaml / nova.schema.yaml
//    的 style/inline_candidate，面板里没动过时照旧按 yaml，动过以后按面板。切换马上生效，不用重新加载设置。
//  - 大写锁定时单按 Shift 关大写、切中文（nova-macos#27，NovaCapsShift.swift）。
//  都记在 UserDefaults，和 NovaOptions 其他选择一样。
//

import AppKit

extension NovaOptions {
  private static let inlineCandidateKey = "NovaInlineCandidate"
  private static let capsShiftKey = "NovaCapsShiftToChinese"

  // nil：面板里没设过，按 yaml 的 style/inline_candidate。
  static var inlineCandidate: Bool? {
    get { UserDefaults.standard.object(forKey: inlineCandidateKey) == nil ? nil : UserDefaults.standard.bool(forKey: inlineCandidateKey) }
    set {
      UserDefaults.standard.set(newValue, forKey: inlineCandidateKey)
      NotificationCenter.default.post(name: changed, object: nil)
    }
  }

  static var capsShiftToChinese: Bool {
    get { UserDefaults.standard.bool(forKey: capsShiftKey) }
    set { UserDefaults.standard.set(newValue, forKey: capsShiftKey) }
  }

  // 整句输入风格，设给会话属性 nova_lm_input_style（nova-lm/nova_lm.cc 每一键读）。没设过时是「一边输一边选」。
  // 设置里只显示名字，点「说明」才展开优点、缺点。
  static let inputStyles: [(id: String, name: String, pros: String, cons: String)] = [
    ("edit_as_you_go", "一边输一边选", "已经显示的字不会被后文改错", "后文能纠正的错，要你看橙色自己选"),
    ("pick_at_end", "输入完再选", "后文能自动纠正前面的错字", "前面对的字偶尔会被改错，要回头检查")
  ]
  static let autoFixNote = "更早的字不自动改，模型有不同看法时标橙"
  private static let inputStyleKey = "NovaInputStyle"

  // 自动改字范围：一边输一边选时，后文还能自动改最近几个字（会话属性 nova_lm_auto_fix）。更早的字只标橙。
  static let autoFixChoices: [(chars: Int, name: String)] = [
    (2, "最近 2 个字（默认）"),
    (3, "最近 3 个字"),
    (4, "最近 4 个字"),
    (6, "最近 6 个字")
  ]
  private static let autoFixKey = "NovaAutoFixChars"

  static var autoFixChars: Int {
    get {
      let saved = UserDefaults.standard.integer(forKey: autoFixKey)
      return autoFixChoices.contains { $0.chars == saved } ? saved : autoFixChoices[0].chars
    }
    set {
      UserDefaults.standard.set(newValue, forKey: autoFixKey)
      NotificationCenter.default.post(name: changed, object: nil)
    }
  }

  static var inputStyle: String {
    get {
      let saved = UserDefaults.standard.string(forKey: inputStyleKey) ?? ""
      return inputStyles.contains { $0.id == saved } ? saved : inputStyles[0].id
    }
    set {
      UserDefaults.standard.set(newValue, forKey: inputStyleKey)
      NotificationCenter.default.post(name: changed, object: nil)
    }
  }
}

// 「选项」页的「整句输入风格」一栏：两个单选只显示名字，旁边的「说明」点开才列出优点、缺点（树状，带徽标）。
// 「一边输一边选」下面是 自动改字范围的下拉框。展开、收起时调 onResize，让设置页重新定高。
final class NovaInputStyleSection: NSStackView {
  var onResize: (() -> Void)?
  private var radios = [(id: String, button: NSButton)]()
  private let autoFix = NSPopUpButton(frame: .zero, pullsDown: false)
  private let autoFixLabel = NovaUI.label("自动改字范围", font: NovaUI.calloutFont)
  private let autoFixNote = NovaUI.label(NovaOptions.autoFixNote, font: NovaUI.calloutFont, color: .secondaryLabelColor)

  init() {
    super.init(frame: .zero)
    orientation = .vertical
    alignment = .leading
    spacing = 6
    addArrangedSubview(NovaUI.headline("整句输入风格"))
    for item in NovaOptions.inputStyles {
      let id = item.id
      let button = NSButton(radioButtonWithTitle: item.name, target: nil, action: nil)
      button.onAction { [weak self] _ in
        NovaOptions.inputStyle = id
        self?.refresh()
      }
      radios.append((id, button))
      let details = NovaUI.vstack([
        Self.treeRow("├", badge: "优点", color: .systemGreen, text: item.pros),
        Self.treeRow("└", badge: "缺点", color: .systemOrange, text: item.cons)
      ], spacing: 4)
      details.isHidden = true
#if DEBUG
      // --settings-preview 截展开后的样子用。
      if ProcessInfo.processInfo.environment["NOVA_PREVIEW_EXPAND"] != nil { details.isHidden = false }
#endif
      let toggle = NSButton(title: "", target: nil, action: nil)
      toggle.isBordered = false
      Self.setToggleTitle(toggle, open: !details.isHidden)
      toggle.onAction { [weak self] control in
        details.isHidden.toggle()
        Self.setToggleTitle(control as! NSButton, open: !details.isHidden)
        self?.onResize?()
      }
      addArrangedSubview(NovaUI.hstack([button, toggle], spacing: 10))
      addArrangedSubview(NovaUI.hstack([NovaUI.fixedWidth(NSView(), 14), details], spacing: 0, alignment: .top))
      if id == "edit_as_you_go" {
        for choice in NovaOptions.autoFixChoices {
          autoFix.addItem(withTitle: choice.name)
          autoFix.lastItem?.representedObject = choice.chars
        }
        autoFix.onAction { control in
          if let chars = (control as? NSPopUpButton)?.selectedItem?.representedObject as? Int { NovaOptions.autoFixChars = chars }
        }
        addArrangedSubview(NovaUI.hstack([NovaUI.fixedWidth(NSView(), 18), autoFixLabel, autoFix, autoFixNote], spacing: 8,
                                         alignment: .centerY))
      }
    }
    refresh()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  private static func setToggleTitle(_ button: NSButton, open: Bool) {
    button.attributedTitle = NSAttributedString(string: open ? "收起 ▾" : "说明 ▸",
                                                attributes: [.foregroundColor: NSColor.linkColor, .font: NovaUI.calloutFont])
  }

  /// 树的一行：├ / └，彩色徽标，说明文字。
  private static func treeRow(_ branch: String, badge: String, color: NSColor, text: String) -> NSView {
    let glyph = NovaUI.label(branch, font: NovaUI.calloutFont, color: .tertiaryLabelColor)
    let tag = NovaUI.label(badge, font: .boldSystemFont(ofSize: NSFont.smallSystemFontSize), color: .white)
    let pill = NSView()
    pill.wantsLayer = true
    pill.layer?.backgroundColor = color.cgColor
    pill.layer?.cornerRadius = 4
    tag.translatesAutoresizingMaskIntoConstraints = false
    pill.addSubview(tag)
    NSLayoutConstraint.activate([
      tag.leadingAnchor.constraint(equalTo: pill.leadingAnchor, constant: 6),
      tag.trailingAnchor.constraint(equalTo: pill.trailingAnchor, constant: -6),
      tag.topAnchor.constraint(equalTo: pill.topAnchor, constant: 1),
      tag.bottomAnchor.constraint(equalTo: pill.bottomAnchor, constant: -1)
    ])
    return NovaUI.hstack([glyph, pill, NovaUI.label(text, font: NovaUI.calloutFont, color: .secondaryLabelColor)],
                         spacing: 6, alignment: .centerY)
  }

  func refresh() {
    let current = NovaOptions.inputStyle
    for radio in radios { radio.button.state = radio.id == current ? .on : .off }
    let chars = NovaOptions.autoFixChars
    if let index = NovaOptions.autoFixChoices.firstIndex(where: { $0.chars == chars }) { autoFix.selectItem(at: index) }
    let on = current == "edit_as_you_go"
    autoFix.isEnabled = on
    autoFixLabel.textColor = on ? .labelColor : .tertiaryLabelColor
    autoFixNote.textColor = on ? .secondaryLabelColor : .tertiaryLabelColor
  }
}

// 「选项」页底部的「输入框与按键」一栏。
final class NovaFrontendSection: NSStackView {
  private let inlineCandidate = NovaUI.checkbox("内嵌候选：首选直接显示在输入框里（代替全角空格占位）") { NovaOptions.inlineCandidate = $0 }
  private let capsShift = NovaUI.checkbox("大写锁定时单按 Shift：关掉大写锁定，切回中文") { NovaOptions.capsShiftToChinese = $0 }

  init() {
    super.init(frame: .zero)
    orientation = .vertical
    alignment = .leading
    spacing = 10
    addArrangedSubview(NovaUI.headline("输入框与按键"))
    addArrangedSubview(inlineCandidate)
    addArrangedSubview(capsShift)
    refresh()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  /// 按存着的值设勾。面板里没设过内嵌候选时，按 yaml 读出来的（候选面板里记着）。
  func refresh() {
    // 不用 NSApp.squirrelAppDelegate：--settings-preview 没有 app delegate，强转会崩。
    let yaml = (NSApp.delegate as? SquirrelApplicationDelegate)?.panel?.inlineCandidate ?? false
    inlineCandidate.state = (NovaOptions.inlineCandidate ?? yaml) ? .on : .off
    capsShift.state = NovaOptions.capsShiftToChinese ? .on : .off
  }
}
