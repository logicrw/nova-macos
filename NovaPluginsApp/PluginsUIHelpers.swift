//
//  PluginsUIHelpers.swift
//  NovaPlugins
//
//  Nova 插件中心通用 AppKit 视图组件：排版工具、状态药丸徽章、圆角卡片、Markdown README 自适应视图与拖放容器。
//

import AppKit

enum PluginsUI {
  static var bodyFont: NSFont { .systemFont(ofSize: NSFont.systemFontSize) }
  static var headlineFont: NSFont { .boldSystemFont(ofSize: NSFont.systemFontSize) }
  static var titleFont: NSFont { .boldSystemFont(ofSize: 18) }
  static var captionFont: NSFont { .systemFont(ofSize: NSFont.smallSystemFontSize) }
  static var calloutFont: NSFont { .systemFont(ofSize: 12.5) }

  static func label(_ text: String, font: NSFont = bodyFont, color: NSColor = .labelColor, selectable: Bool = false) -> NSTextField {
    let field = NSTextField(labelWithString: text)
    field.font = font
    field.textColor = color
    field.isSelectable = selectable
    return field
  }

  static func vstack(_ views: [NSView], spacing: CGFloat = 8) -> NSStackView {
    let stack = NSStackView(views: views)
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = spacing
    return stack
  }

  static func hstack(_ views: [NSView], spacing: CGFloat = 8, alignment: NSLayoutConstraint.Attribute = .centerY) -> NSStackView {
    let stack = NSStackView(views: views)
    stack.orientation = .horizontal
    stack.alignment = alignment
    stack.spacing = spacing
    return stack
  }

  static func separator() -> NSBox {
    let box = NSBox()
    box.boxType = .separator
    return box
  }

  static func spacer() -> NSView {
    let view = NSView()
    view.setContentHuggingPriority(.init(1), for: .horizontal)
    view.setContentCompressionResistancePriority(.init(1), for: .horizontal)
    return view
  }
}

extension NSStackView {
  @discardableResult
  func addFullWidthItem(_ view: NSView) -> NSView {
    addArrangedSubview(view)
    view.translatesAutoresizingMaskIntoConstraints = false
    view.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
    return view
  }
}

private final class ActionClosureTarget: NSObject {
  let handler: (NSControl) -> Void
  init(_ handler: @escaping (NSControl) -> Void) { self.handler = handler }
  @objc func invoke(_ sender: NSControl) { handler(sender) }
}

private var actionClosureAssocKey: UInt8 = 0

extension NSControl {
  func onControlAction(_ handler: @escaping (NSControl) -> Void) {
    let targetObj = ActionClosureTarget(handler)
    objc_setAssociatedObject(self, &actionClosureAssocKey, targetObj, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    self.target = targetObj
    self.action = #selector(ActionClosureTarget.invoke(_:))
  }
}

final class PluginsFlippedView: NSView {
  override var isFlipped: Bool { true }
}

final class PluginsRoundedCard: NSView {
  var radius: CGFloat = 8
  var fillProvider: () -> NSColor = { NSColor.secondaryLabelColor.withAlphaComponent(0.06) }

  override func draw(_ dirtyRect: NSRect) {
    fillProvider().setFill()
    NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
  }
}

final class PluginsPillBadge: NSView {
  private let label = NSTextField(labelWithString: "")
  private var fillColor: NSColor

  init(_ text: String, textColor: NSColor = .secondaryLabelColor, fill: NSColor = NSColor.quaternaryLabelColor) {
    self.fillColor = fill
    super.init(frame: .zero)
    label.stringValue = text
    label.font = NSFont.systemFont(ofSize: 10.5, weight: .medium)
    label.textColor = textColor
    label.lineBreakMode = .byClipping
    label.translatesAutoresizingMaskIntoConstraints = false
    addSubview(label)
    NSLayoutConstraint.activate([
      label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
      label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
      label.topAnchor.constraint(equalTo: topAnchor, constant: 2),
      label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2)
    ])
    setContentHuggingPriority(.required, for: .horizontal)
    setContentCompressionResistancePriority(.required, for: .horizontal)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func draw(_ dirtyRect: NSRect) {
    fillColor.setFill()
    NSBezierPath(roundedRect: bounds, xRadius: 4.5, yRadius: 4.5).fill()
  }
}

final class PluginsTableRowView: NSTableRowView {
  override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }

  override func drawSelection(in dirtyRect: NSRect) {
    guard selectionHighlightStyle != .none else { return }
    let rect = bounds.insetBy(dx: 6, dy: 1.5)
    NSColor.controlAccentColor.withAlphaComponent(0.16).setFill()
    NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6).fill()
  }
}

/// 支持拖放 .novaplugin / .zip / 插件文件夹到整个窗口的根视图。
final class PluginsDropContainerView: NSView {
  var onDropURLs: (([URL]) -> Void)?
  private var isDragInside = false {
    didSet { needsDisplay = true }
  }

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    registerForDraggedTypes([.fileURL])
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  private func extractPluginURLs(from info: NSDraggingInfo) -> [URL] {
    guard let urls = info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [
      .urlReadingFileURLsOnly: true
    ]) as? [URL] else { return [] }
    return urls.filter { url in
      let ext = url.pathExtension.lowercased()
      return ext == "novaplugin" || ext == "zip" || url.hasDirectoryPath || NovaDictImporter.isRawDictFile(url)
    }
  }

  override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
    let valid = !extractPluginURLs(from: sender).isEmpty
    isDragInside = valid
    return valid ? .copy : []
  }

  override func draggingExited(_ sender: NSDraggingInfo?) {
    isDragInside = false
  }

  override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
    isDragInside = false
    let urls = extractPluginURLs(from: sender)
    guard !urls.isEmpty else { return false }
    onDropURLs?(urls)
    return true
  }

  override func draw(_ dirtyRect: NSRect) {
    super.draw(dirtyRect)
    guard isDragInside else { return }
    let rect = bounds.insetBy(dx: 4, dy: 4)
    NSColor.controlAccentColor.withAlphaComponent(0.08).setFill()
    let path = NSBezierPath(roundedRect: rect, xRadius: 8, yRadius: 8)
    path.fill()
    NSColor.controlAccentColor.withAlphaComponent(0.65).setStroke()
    path.lineWidth = 2
    path.stroke()
  }
}

/// 自适应高度的只读富文本视图，用于渲染插件说明文档（README.md）。
final class PluginsReadmeTextView: NSTextView {
  private static let linkDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
  private var lastWidth: CGFloat = 0

  override init(frame frameRect: NSRect, textContainer container: NSTextContainer?) {
    super.init(frame: frameRect, textContainer: container)
    configure()
  }

  convenience init() {
    let storage = NSTextStorage()
    let layoutManager = NSLayoutManager()
    storage.addLayoutManager(layoutManager)
    let container = NSTextContainer(size: NSSize(width: 420, height: CGFloat.greatestFiniteMagnitude))
    container.widthTracksTextView = true
    container.heightTracksTextView = false
    container.lineFragmentPadding = 2
    layoutManager.addTextContainer(container)
    self.init(frame: NSRect(x: 0, y: 0, width: 420, height: 100), textContainer: container)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  private func configure() {
    isEditable = false
    isSelectable = true
    drawsBackground = false
    isVerticallyResizable = true
    isHorizontallyResizable = false
    textContainerInset = NSSize(width: 12, height: 10)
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
    let width = bounds.width > 20 ? bounds.width : 420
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

  static func renderMarkdown(_ raw: String) -> NSAttributedString {
    let out = NSMutableAttributedString()
    let lines = raw.replacingOccurrences(of: "\r", with: "").components(separatedBy: "\n")
    var inCodeBlock = false

    let bodyPara = NSMutableParagraphStyle()
    bodyPara.lineSpacing = 3.5
    bodyPara.paragraphSpacing = 4

    let codePara = NSMutableParagraphStyle()
    codePara.lineSpacing = 2

    let headingPara = NSMutableParagraphStyle()
    headingPara.paragraphSpacingBefore = 6
    headingPara.paragraphSpacing = 4

    for (idx, line) in lines.enumerated() {
      let suffix = idx + 1 < lines.count ? "\n" : ""
      let trimmed = line.trimmingCharacters(in: .whitespaces)
      if trimmed.hasPrefix("```") {
        inCodeBlock.toggle()
        continue
      }
      if inCodeBlock {
        out.append(NSAttributedString(string: line + suffix, attributes: [
          .font: NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular),
          .foregroundColor: NSColor.secondaryLabelColor,
          .paragraphStyle: codePara
        ]))
        continue
      }
      if line.hasPrefix("# ") {
        out.append(NSAttributedString(string: String(line.dropFirst(2)) + suffix, attributes: [
          .font: NSFont.boldSystemFont(ofSize: 15.5),
          .foregroundColor: NSColor.labelColor,
          .paragraphStyle: headingPara
        ]))
      } else if line.hasPrefix("## ") {
        out.append(NSAttributedString(string: String(line.dropFirst(3)) + suffix, attributes: [
          .font: NSFont.boldSystemFont(ofSize: 13.5),
          .foregroundColor: NSColor.labelColor,
          .paragraphStyle: headingPara
        ]))
      } else if line.hasPrefix("### ") {
        out.append(NSAttributedString(string: String(line.dropFirst(4)) + suffix, attributes: [
          .font: NSFont.semiboldSystemFont(ofSize: 12.5),
          .foregroundColor: NSColor.labelColor,
          .paragraphStyle: headingPara
        ]))
      } else {
        out.append(styledInlineLine(line + suffix, paragraphStyle: bodyPara))
      }
    }

    let fullText = out.string
    let fullRange = NSRange(location: 0, length: (fullText as NSString).length)
    linkDetector?.enumerateMatches(in: fullText, options: [], range: fullRange) { match, _, _ in
      guard let match, let url = match.url,
            let scheme = url.scheme?.lowercased(),
            scheme == "http" || scheme == "https" else { return }
      out.addAttributes([
        .link: url,
        .foregroundColor: NSColor.linkColor,
        .underlineStyle: NSUnderlineStyle.single.rawValue
      ], range: match.range)
    }
    return out
  }

  private static func styledInlineLine(_ line: String, paragraphStyle: NSParagraphStyle) -> NSAttributedString {
    let result = NSMutableAttributedString()
    let baseAttrs: [NSAttributedString.Key: Any] = [
      .font: NSFont.systemFont(ofSize: 12.5),
      .foregroundColor: NSColor.labelColor,
      .paragraphStyle: paragraphStyle
    ]
    let codeAttrs: [NSAttributedString.Key: Any] = [
      .font: NSFont.monospacedSystemFont(ofSize: 11.5, weight: .medium),
      .foregroundColor: NSColor.labelColor,
      .backgroundColor: NSColor.quaternaryLabelColor.withAlphaComponent(0.35),
      .paragraphStyle: paragraphStyle
    ]
    var inTick = false
    var buf = ""
    for ch in line {
      if ch == "`" {
        if !buf.isEmpty {
          result.append(NSAttributedString(string: buf, attributes: inTick ? codeAttrs : baseAttrs))
          buf.removeAll(keepingCapacity: true)
        }
        inTick.toggle()
      } else {
        buf.append(ch)
      }
    }
    if !buf.isEmpty {
      result.append(NSAttributedString(string: buf, attributes: baseAttrs))
    }
    return result
  }
}

private extension NSFont {
  static func semiboldSystemFont(ofSize size: CGFloat) -> NSFont {
    .systemFont(ofSize: size, weight: .semibold)
  }
}
