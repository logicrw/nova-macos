//
//  GuideApp.swift
//  NovaGuide
//
//  Nova 的使用引导：装在 NovaSquirrel.app/Contents/Helpers/NovaGuide.app，是一个普通 app。
//  输入法给不了自己进程里的窗口打字，所以练习窗口放在单独的进程里，系统像对别的 app 一样让 Nova 服务它。
//  不联网，不要辅助功能权限：练习做没做完，看自己练习框里上屏的字和按的键（PracticeTextView.swift）。
//
//  用法（Nova 自己调，见 sources/NovaGuideLauncher.swift）：
//    NovaGuide --context <guide-context.json>       打开引导
//    NovaGuide --check --app-version 1.0.5.5 [--last-version 1.0.5.4] [--layout-chosen]
//                                                    装完第一次登录时问：打开全部（full）、只看新功能（whatsnew <版本>）还是不打开（none）
//    NovaGuide --render <步骤 id|all> <输出目录> [--demo] [--context …]
//                                                    开发用：把每一步画成 PNG，不显示窗口；--demo 先往练习框里模拟输入法上屏
//  开发时没有 context 文件也能开：--plugins <插件目录> --layout <id> 代替。
//

import AppKit
import Carbon
import SwiftUI

// MARK: - 和 Nova 之间的约定

enum NovaLink {
  static let domain = "im.nova.inputmethod.NovaSquirrel" as CFString
  /// 引导 → Nova：选了打法（userInfo: layout）。Nova 校验后改设置，再写一次 context。
  static let setLayout = Notification.Name("NovaSquirrelGuideSetLayout")
  /// 引导 → Nova：打开设置的某一页（userInfo: tab）。
  static let showSettings = Notification.Name("NovaSquirrelGuideShowSettings")
  /// Nova → 引导：设置变了，context 文件已经重写。
  static let contextChanged = Notification.Name("NovaSquirrelGuideContextChanged")

  static func post(_ name: Notification.Name, _ info: [String: String]) {
    DistributedNotificationCenter.default().postNotificationName(name, object: nil, userInfo: info, deliverImmediately: true)
  }

  static var novaIsCurrentInputSource: Bool {
    let source = TISCopyCurrentKeyboardInputSource().takeRetainedValue()
    guard let ref = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else { return false }
    let id = Unmanaged<CFString>.fromOpaque(ref).takeUnretainedValue() as String
    return id.hasPrefix("im.nova.inputmethod.NovaSquirrel")
  }
}

// MARK: - 参数

struct GuideArgs {
  var values = [String: String]()
  var flags = Set<String>()
  var positional = [String]()

  init(_ args: [String]) {
    let valued: Set<String> = ["--context", "--guide", "--plugins", "--layout", "--mode", "--since", "--app-version",
                               "--last-version", "--render", "--hotkeys"]
    var i = 0
    while i < args.count {
      let a = args[i]
      if valued.contains(a), i + 1 < args.count {
        values[a] = args[i + 1]
        i += 2
      } else if a.hasPrefix("--") {
        flags.insert(a)
        i += 1
      } else {
        positional.append(a)
        i += 1
      }
    }
  }
}

// MARK: - 模型

final class GuideModel: ObservableObject {
  let doc: GuideDoc
  let args: GuideArgs
  let contextURL: URL?
  @Published var context: GuideContext
  @Published var steps: [GuideStep]
  @Published var index = 0
  @Published var revision = 0
  @Published var novaActive = true
  @Published var flash = ""
  @Published var actionMessage = ""
  @Published private(set) var whatsNew: Bool
  /// 画预览图时为真：不写 Nova 的设置，不发通知。
  var readOnly = false
  private(set) var text: GuideText
  private(set) var progress: GuideProgress
  let practice: PracticeTextView
  private var shift = ShiftTapTracker()
  private var monitor: Any?
  weak var window: NSWindow?

  init(doc: GuideDoc, context: GuideContext, contextURL: URL?, args: GuideArgs) {
    self.doc = doc
    self.args = args
    self.contextURL = contextURL
    self.context = context
    (whatsNew, steps) = GuideModel.plan(doc, context, args)
    text = GuideModel.makeText(doc, context)
    progress = GuideProgress(doc: doc, text: text, options: context.options)
    practice = PracticeTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 80))
    practice.font = NSFont.systemFont(ofSize: 22)
    practice.isRichText = false
    practice.allowsUndo = true
    practice.textContainerInset = NSSize(width: 8, height: 10)
    practice.isAutomaticQuoteSubstitutionEnabled = false
    practice.isAutomaticTextReplacementEnabled = false
    practice.isAutomaticSpellingCorrectionEnabled = false
    practice.isContinuousSpellCheckingEnabled = false
    practice.onEvent = { [weak self] in self?.record($0) }
  }

  /// 列哪些步骤。「新功能」一个都没有时退回全部（只剩「遇到问题」没有意义）。
  static func plan(_ doc: GuideDoc, _ context: GuideContext, _ args: GuideArgs) -> (Bool, [GuideStep]) {
    let current = context.appVersion ?? ownVersion
    if (args.values["--mode"] ?? context.mode) == "whatsnew" {
      let since = args.values["--since"] ?? context.since ?? doc.baselineVersion
      let steps = GuidePlan.steps(doc, mode: .whatsNew(since: since), current: current)
      if steps.contains(where: { $0.whatsNew != "always" }) { return (true, steps) }
    }
    return (false, GuidePlan.steps(doc, mode: .full, current: current))
  }

  static var ownVersion: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0" }

  static func makeText(_ doc: GuideDoc, _ context: GuideContext) -> GuideText { GuideText.make(doc, context) }

  var step: GuideStep { steps[index] }

  func expand(_ template: String) -> [GuideSegment] { text.expand(template) }

  // 设置变了（Nova 重写了 context，或在引导里选了打法）：按新设置重新换算例子，已做完的练习保留。
  func apply(_ context: GuideContext) {
    // 「新功能」开着时又从菜单打开「使用引导」：换成全部，从头开始。
    if context.mode != self.context.mode {
      (whatsNew, steps) = GuideModel.plan(doc, context, GuideArgs([]))
      index = 0
      window?.title = whatsNew ? "\(doc.title) · 新功能" : doc.title
    }
    self.context = context
    text = GuideModel.makeText(doc, context)
    progress.update(text: text, options: context.options)
    revision += 1
  }

  func reloadContext() {
    guard let url = contextURL, let context = try? GuideContext.load(url) else { return }
    apply(context)
  }

  func chooseLayout(_ id: String) {
    guard id != context.layout, context.layouts.contains(where: { $0.id == id }) else { return }
    var updated = context
    updated.layout = id
    updated.layoutChosen = true
    apply(updated)
    guard !readOnly else { return }
    // Nova 在运行时收到通知自己改；万一没在运行，也先写进它的设置，下次启动按这个。
    CFPreferencesSetAppValue("NovaLayout" as CFString, id as CFString, NovaLink.domain)
    CFPreferencesSetAppValue("NovaLayoutChosen" as CFString, kCFBooleanTrue, NovaLink.domain)
    CFPreferencesAppSynchronize(NovaLink.domain)
    NovaLink.post(NovaLink.setLayout, ["layout": id])
  }

  // 第一次进「欢迎」这一步、没改就点下一步：也当作选了现在这个（和关掉设置窗口一样）。
  func confirmLayout() {
    guard context.layoutChosen != true, !readOnly else { return }
    CFPreferencesSetAppValue("NovaLayout" as CFString, context.layout as CFString, NovaLink.domain)
    CFPreferencesSetAppValue("NovaLayoutChosen" as CFString, kCFBooleanTrue, NovaLink.domain)
    CFPreferencesAppSynchronize(NovaLink.domain)
    NovaLink.post(NovaLink.setLayout, ["layout": context.layout])
    context.layoutChosen = true
  }

  // MARK: 练习

  func record(_ event: GuideEvent) {
    let finished = progress.record(event, in: step)
    if !finished.isEmpty {
      flash = progress.isComplete(step) ? "✓ 这一步完成了" : "✓ 做对了"
      let shown = flash
      DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
        if self?.flash == shown { self?.flash = "" }
      }
    }
    revision += 1
  }

  func startMonitoring() {
    monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] event in
      self?.handle(event)
      return event
    }
    let center = DistributedNotificationCenter.default()
    center.addObserver(forName: Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String), object: nil,
                       queue: .main) { [weak self] _ in self?.novaActive = NovaLink.novaIsCurrentInputSource }
    center.addObserver(forName: NovaLink.contextChanged, object: nil, queue: .main) { [weak self] _ in self?.reloadContext() }
    novaActive = NovaLink.novaIsCurrentInputSource
  }

  private func handle(_ event: NSEvent) {
    guard event.window === window, window?.firstResponder === practice else { return }
    if event.type == .keyDown {
      shift.keyDown()
      if let key = PracticeTextView.guideKey(event) {
        record(.key(key, composing: practice.hasMarkedText()))
      }
    } else if event.type == .flagsChanged {
      let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
      let others = !flags.intersection([.control, .option, .command]).isEmpty
      if shift.flagsChanged(shift: flags.contains(.shift), otherMods: others) { record(.shiftTap) }
    }
  }

  // MARK: 步骤

  func go(to newIndex: Int) {
    guard steps.indices.contains(newIndex) else { return }
    if step.kind == "layout" { confirmLayout() }
    index = newIndex
    flash = ""
    actionMessage = ""
    practice.clear()
    focusPractice()
  }

  func next() {
    if index + 1 < steps.count {
      go(to: index + 1)
    } else {
      if step.kind == "layout" { confirmLayout() }
      NSApp.terminate(nil)
    }
  }

  func focusPractice() {
    DispatchQueue.main.async { [weak self] in
      guard let self, self.step.tasks?.isEmpty == false else { return }
      self.window?.makeFirstResponder(self.practice)
    }
  }

  func isComplete(_ step: GuideStep) -> Bool { progress.isComplete(step) }
  func isDone(_ step: GuideStep, _ task: GuideTask) -> Bool { progress.isDone(step, task) }
  func applies(_ task: GuideTask) -> Bool { progress.applies(task) }

  // MARK: 按钮

  func perform(_ action: GuideStep.Action) {
    guard !readOnly else { return }
    switch action.id {
    case "export_logs": exportLogs()
    case "copy_qq":
      NSPasteboard.general.clearContents()
      NSPasteboard.general.setString(doc.links.qq, forType: .string)
      actionMessage = "已复制 QQ 群号 \(doc.links.qq)。"
    case "open_issues":
      // 引导自己不联网，只是让浏览器打开这个地址。
      if let url = URL(string: doc.links.issues["mac"] ?? "") { NSWorkspace.shared.open(url) }
    case "open_settings":
      NovaLink.post(NovaLink.showSettings, ["tab": action.arg ?? ""])
    default: break
    }
  }

  private func exportLogs() {
    guard let path = context.novaExecutable, FileManager.default.isExecutableFile(atPath: path) else {
      actionMessage = "找不到 Nova，请在设置 → 高级里点「导出日志」。"
      return
    }
    actionMessage = "正在导出…"
    DispatchQueue.global().async {
      let task = Process()
      task.executableURL = URL(fileURLWithPath: path)
      task.arguments = ["--export-logs"]
      let pipe = Pipe()
      task.standardOutput = pipe
      task.standardError = FileHandle.nullDevice
      var first = ""
      if (try? task.run()) != nil {
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        first = String(decoding: data, as: UTF8.self).split(separator: "\n").first.map(String.init) ?? ""
      }
      DispatchQueue.main.async {
        if first.hasSuffix(".zip"), FileManager.default.fileExists(atPath: first) {
          NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: first)])
          self.actionMessage = "已导出到桌面：\((first as NSString).lastPathComponent)。提 issue 时把它拖进去作附件。"
        } else {
          self.actionMessage = first.isEmpty ? "导出失败，请在设置 → 高级里点「导出日志」。" : first
        }
      }
    }
  }
}

extension GuideProgress {
  func update(text: GuideText, options: [String: Bool]) {
    self.text = text
    self.options = options
  }
}

// MARK: - 界面

struct GuideRootView: View {
  @ObservedObject var model: GuideModel

  var body: some View {
    HStack(spacing: 0) {
      Sidebar(model: model)
        .frame(width: 200)
        .background(Color(nsColor: .underPageBackgroundColor).opacity(0.5))
      Divider()
      StepView(model: model, step: model.step)
        .id(model.step.id)
    }
    .frame(width: 820, height: 620)
  }
}

private struct Sidebar: View {
  @ObservedObject var model: GuideModel

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(model.whatsNew ? "新功能" : "使用引导")
        .font(.headline)
        .padding(.bottom, 8)
      ForEach(Array(model.steps.enumerated()), id: \.element.id) { index, step in
        Button {
          model.go(to: index)
        } label: {
          HStack(spacing: 8) {
            Image(systemName: icon(index, step))
              .foregroundColor(model.isComplete(step) && step.tasks?.isEmpty == false ? .green : .secondary)
              .frame(width: 16)
            Text(step.title)
              .lineLimit(1)
              .fontWeight(index == model.index ? .semibold : .regular)
            Spacer(minLength: 0)
          }
          .padding(.vertical, 6)
          .padding(.horizontal, 8)
          .background(RoundedRectangle(cornerRadius: 6).fill(index == model.index ? Color.accentColor.opacity(0.15) : .clear))
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
      }
      Spacer()
      Text("第 \(model.index + 1) / \(model.steps.count) 步")
        .font(.caption)
        .foregroundColor(.secondary)
    }
    .padding(16)
  }

  private func icon(_ index: Int, _ step: GuideStep) -> String {
    if step.tasks?.isEmpty == false && model.isComplete(step) { return "checkmark.circle.fill" }
    return index == model.index ? "circle.inset.filled" : "circle"
  }
}

private struct StepView: View {
  @ObservedObject var model: GuideModel
  let step: GuideStep

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      ScrollView {
        VStack(alignment: .leading, spacing: 14) {
          Text(step.title).font(.system(size: 24, weight: .bold))
          ForEach(Array(step.body.enumerated()), id: \.offset) { _, paragraph in
            RichText(segments: model.expand(paragraph))
              .fixedSize(horizontal: false, vertical: true)
          }
          if step.kind == "layout" { LayoutPicker(model: model) }
          if let legend = step.legend { Legend(items: legend) }
          if let example = step.example { ExampleCard(model: model, example: example) }
          if let tasks = step.tasks, !tasks.isEmpty { TaskList(model: model, step: step, tasks: tasks) }
          if let actions = step.actions, !actions.isEmpty { ActionRow(model: model, actions: actions) }
        }
        .padding(.horizontal, 28)
        .padding(.top, 24)
        .padding(.bottom, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
      }
      if step.tasks?.isEmpty == false {
        PracticeBox(model: model)
          .padding(.horizontal, 28)
          .padding(.bottom, 12)
      }
      Divider()
      BottomBar(model: model, step: step)
        .padding(.horizontal, 28)
        .padding(.vertical, 12)
    }
  }
}

/// 文字里夹着键帽（等宽、加粗、强调色）。
struct RichText: View {
  let segments: [GuideSegment]

  var body: some View {
    segments.reduce(Text("")) { result, segment in
      switch segment {
      case .text(let s):
        return result + Text(s)
      case .key(let s):
        return result + Text("\u{2009}\(s)\u{2009}")
          .font(.system(.body, design: .monospaced).weight(.semibold))
          .foregroundColor(.accentColor)
      }
    }
    .font(.system(size: 14))
    .lineSpacing(3)
  }
}

private struct KeyCap: View {
  let text: String

  var body: some View {
    Text(text)
      .font(.system(size: 22, weight: .semibold, design: .monospaced))
      .padding(.horizontal, 10)
      .padding(.vertical, 5)
      .background(RoundedRectangle(cornerRadius: 7).fill(Color(nsColor: .controlBackgroundColor)))
      .overlay(RoundedRectangle(cornerRadius: 7).stroke(Color.secondary.opacity(0.35)))
      .shadow(color: .black.opacity(0.08), radius: 0.5, y: 1)
  }
}

private struct ExampleCard: View {
  @ObservedObject var model: GuideModel
  let example: GuideStep.Example

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 6) {
        Text("例子").font(.caption).foregroundColor(.secondary)
        Text("（\(model.text.layoutName)）").font(.caption).foregroundColor(.secondary)
        if let note = example.note { Text("· \(note)").font(.caption).foregroundColor(.secondary) }
      }
      HStack(spacing: 14) {
        ForEach(Array(model.expand(example.keys).enumerated()), id: \.offset) { _, segment in
          switch segment {
          case .key(let s): KeyCap(text: s)
          case .text(let s): Text(s)
          }
        }
        ForEach(Array((example.then ?? ["{key:space}"]).enumerated()), id: \.offset) { _, key in
          KeyCap(text: model.text.plain(key))
        }
        Image(systemName: "arrow.right").foregroundColor(.secondary)
        Text(example.result).font(.system(size: 22, weight: .medium))
      }
    }
    .padding(14)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(RoundedRectangle(cornerRadius: 10).fill(Color.accentColor.opacity(0.06)))
  }
}

private struct Legend: View {
  let items: [GuideStep.LegendItem]

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      ForEach(items, id: \.color) { item in
        HStack(spacing: 8) {
          RoundedRectangle(cornerRadius: 3).fill(color(item.color)).frame(width: 26, height: 14)
          Text(item.text).font(.system(size: 13))
        }
      }
    }
    .padding(12)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(RoundedRectangle(cornerRadius: 10).stroke(Color.secondary.opacity(0.2)))
  }

  // 和 Nova 候选面板默认主题的颜色一致（nova-ui/themes）。
  private func color(_ name: String) -> Color {
    switch name {
    case "purple": return Color(red: 0.58, green: 0.35, blue: 0.85)
    case "orange": return Color(red: 0.95, green: 0.55, blue: 0.15)
    case "blue": return Color(red: 0.20, green: 0.48, blue: 0.95)
    case "green": return Color(red: 0.25, green: 0.70, blue: 0.40)
    case "yellow": return Color(red: 1.0, green: 0.85, blue: 0.30)
    default: return .gray
    }
  }
}

private struct LayoutPicker: View {
  @ObservedObject var model: GuideModel

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      Text("打法").font(.headline)
      Picker("", selection: Binding(get: { model.context.layout }, set: { model.chooseLayout($0) })) {
        ForEach(model.context.layouts, id: \.id) { item in
          HStack {
            Text(item.name)
            if let hint = item.hint, !hint.isEmpty { Text(hint).foregroundColor(.secondary) }
          }.tag(item.id)
        }
      }
      .pickerStyle(.radioGroup)
      .labelsHidden()
      Text("更多双拼方案在设置的「插件」页打开。").font(.caption).foregroundColor(.secondary)
    }
  }
}

private struct TaskList: View {
  @ObservedObject var model: GuideModel
  let step: GuideStep
  let tasks: [GuideTask]

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      Text(tasks.count > 1 ? "动手试试（每一项都要做）" : "动手试试").font(.headline)
      ForEach(tasks) { task in
        HStack(alignment: .top, spacing: 10) {
          Image(systemName: symbol(task))
            .foregroundColor(model.isDone(step, task) ? .green : .secondary)
            .font(.system(size: 16))
            .frame(width: 18)
          VStack(alignment: .leading, spacing: 3) {
            RichText(segments: model.expand(task.text))
              .opacity(model.applies(task) ? 1 : 0.45)
              .fixedSize(horizontal: false, vertical: true)
            if !model.applies(task), let hint = task.disabledHint {
              Text(hint).font(.caption).foregroundColor(.secondary)
            } else if let hint = task.hint, !model.isDone(step, task) {
              RichText(segments: model.expand(hint)).font(.caption).foregroundColor(.secondary)
            }
          }
        }
      }
    }
  }

  private func symbol(_ task: GuideTask) -> String {
    if !model.applies(task) { return "minus.circle" }
    return model.isDone(step, task) ? "checkmark.circle.fill" : "circle"
  }
}

private struct ActionRow: View {
  @ObservedObject var model: GuideModel
  let actions: [GuideStep.Action]

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        ForEach(actions, id: \.id) { action in
          Button(action.title) { model.perform(action) }
        }
      }
      if !model.actionMessage.isEmpty {
        Text(model.actionMessage).font(.callout).foregroundColor(.secondary).textSelection(.enabled)
      }
    }
  }
}

private struct PracticeBox: View {
  @ObservedObject var model: GuideModel

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack {
        Text("练习区").font(.caption).foregroundColor(.secondary)
        if !model.flash.isEmpty {
          Text(model.flash).font(.callout.weight(.semibold)).foregroundColor(.green)
        }
        Spacer()
        Button("清空") {
          model.practice.clear()
          model.focusPractice()
        }
        .controlSize(.small)
      }
      PracticeField(view: model.practice)
        .frame(height: 64)
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.accentColor.opacity(0.6), lineWidth: 1.5))
      if !model.novaActive {
        Label("现在的输入法不是 Nova。按 ⌃空格 或在菜单栏切换到 Nova 再打。", systemImage: "exclamationmark.triangle")
          .font(.caption)
          .foregroundColor(.orange)
      }
    }
  }
}

private struct PracticeField: NSViewRepresentable {
  let view: PracticeTextView

  func makeNSView(context: Context) -> NSScrollView {
    let scroll = NSScrollView()
    scroll.hasVerticalScroller = false
    scroll.drawsBackground = true
    scroll.borderType = .noBorder
    view.minSize = NSSize(width: 0, height: 64)
    view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
    view.isVerticallyResizable = true
    view.isHorizontallyResizable = false
    view.autoresizingMask = [.width]
    view.textContainer?.widthTracksTextView = true
    scroll.documentView = view
    return scroll
  }

  func updateNSView(_ nsView: NSScrollView, context: Context) {}
}

private struct BottomBar: View {
  @ObservedObject var model: GuideModel
  let step: GuideStep

  var body: some View {
    HStack {
      if step.tasks?.isEmpty == false && !model.isComplete(step) {
        Button("跳过这一步") { model.next() }
      }
      Spacer()
      if model.index > 0 {
        Button("上一步") { model.go(to: model.index - 1) }
      }
      let last = model.index + 1 == model.steps.count
      Button(last ? "完成" : "下一步") { model.next() }
        .keyboardShortcut(step.tasks?.isEmpty == false ? nil : .defaultAction)
        .buttonStyle(.borderedProminent)
        .disabled(!model.isComplete(step))
    }
  }
}

// MARK: - 启动

final class GuideAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
  let model: GuideModel
  var window: NSWindow!

  init(model: GuideModel) { self.model = model }

  func applicationDidFinishLaunching(_ notification: Notification) {
    window = GuideWindow.make(model)
    window.delegate = self
    window.center()
    model.window = window
    model.startMonitoring()
    NSApp.activate(ignoringOtherApps: true)
    window.makeKeyAndOrderFront(nil)
    model.focusPractice()
  }

  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

  func windowWillClose(_ notification: Notification) {
    if model.step.kind == "layout" { model.confirmLayout() }
  }
}

enum GuideWindow {
  static func make(_ model: GuideModel) -> NSWindow {
    let host = NSHostingView(rootView: GuideRootView(model: model))
    host.frame = NSRect(x: 0, y: 0, width: 820, height: 620)
    let window = NSWindow(contentRect: host.frame, styleMask: [.titled, .closable, .miniaturizable],
                          backing: .buffered, defer: false)
    window.title = model.whatsNew ? "\(model.doc.title) · 新功能" : model.doc.title
    window.isReleasedWhenClosed = false
    window.contentView = host
    return window
  }
}

enum GuideMain {
  static func loadDoc(_ args: GuideArgs) -> GuideDoc {
    let url = args.values["--guide"].map { URL(fileURLWithPath: $0) }
      ?? Bundle.main.url(forResource: "guide", withExtension: "json")
    guard let url, let doc = try? GuideDoc.load(url) else {
      FileHandle.standardError.write(Data("guide.json 读不了\n".utf8))
      exit(2)
    }
    return doc
  }

  /// 没有 context 文件时（开发、预览）：按 --plugins 目录里的双拼插件凑一份。
  static func defaultContext(_ doc: GuideDoc, _ args: GuideArgs) -> GuideContext {
    // 装在 NovaSquirrel.app/Contents/Helpers/ 里时，插件在 Contents/SharedSupport/plugins。
    let bundled = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent("SharedSupport/plugins")
    let plugins = args.values["--plugins"].map { URL(fileURLWithPath: $0) } ?? bundled
    let names = [("zrm", "自然码双拼"), ("flypy", "小鹤双拼"), ("mspy", "微软双拼"), ("sogou", "搜狗双拼")]
    var layouts = names.map { GuideContext.Layout(id: $0.0, name: $0.1, hint: nil,
                                                    keys: plugins.appendingPathComponent("\($0.0)/keys.tsv").path) }
    layouts.append(GuideContext.Layout(id: GuideContext.quanpin, name: "全拼", hint: "可以只打声母，没打完也出候选", keys: nil))
    var hotkeys = doc.hotkeyDefaults
    for pair in (args.values["--hotkeys"] ?? "").split(separator: ",") {
      let kv = pair.split(separator: "=").map(String.init)
      if kv.count == 2 { hotkeys[kv[0]] = kv[1] }
    }
    let auxTable = plugins.appendingPathComponent("aux-zrm/codes.tsv").path
    return GuideContext(mode: args.values["--mode"], since: args.values["--since"], appVersion: args.values["--app-version"],
                        layout: args.values["--layout"] ?? "zrm", layoutChosen: !args.flags.contains("--first-run"),
                        layouts: layouts,
                        aux: GuideContext.Aux(id: "aux-zrm", name: "自然码形码", table: auxTable),
                        hotkeys: hotkeys, options: ["english": !args.flags.contains("--english-off")], novaExecutable: nil)
  }

  static func run() {
    let args = GuideArgs(Array(CommandLine.arguments.dropFirst()))
    let doc = loadDoc(args)

    if args.flags.contains("--check") {
      let current = args.values["--app-version"] ?? GuideModel.ownVersion
      let last = args.values["--last-version"].flatMap { $0.isEmpty ? nil : $0 }
      switch GuidePlan.atLogin(doc, lastVersion: last, layoutChosen: args.flags.contains("--layout-chosen"), current: current) {
      case .full: print("full")
      case .whatsNew(let since): print("whatsnew \(since)")
      case nil: print("none")
      }
      return
    }

    let contextURL = args.values["--context"].map { URL(fileURLWithPath: $0) }
    let context = contextURL.flatMap { try? GuideContext.load($0) } ?? defaultContext(doc, args)
    let model = GuideModel(doc: doc, context: context, contextURL: contextURL, args: args)
    let app = NSApplication.shared

    if let target = args.values["--render"] {
      app.setActivationPolicy(.accessory)
      model.readOnly = true
      GuideRender.run(model, target: target, outDir: args.positional.first ?? ".", demo: args.flags.contains("--demo"))
      return
    }

    let delegate = GuideAppDelegate(model: model)
    app.delegate = delegate
    app.setActivationPolicy(.regular)
    app.mainMenu = GuideMenu.make()
    app.run()
  }
}

/// 最少的菜单：退出、编辑（让练习框能用 ⌘A、⌘Z）。
enum GuideMenu {
  static func make() -> NSMenu {
    let main = NSMenu()
    let appItem = NSMenuItem()
    let appMenu = NSMenu()
    appMenu.addItem(withTitle: "退出使用引导", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    appItem.submenu = appMenu
    main.addItem(appItem)
    let editItem = NSMenuItem()
    let edit = NSMenu(title: "编辑")
    edit.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
    edit.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
    edit.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
    editItem.submenu = edit
    main.addItem(editItem)
    return main
  }
}

/// 开发用：每一步画成 PNG。窗口放在屏幕外，不抢焦点，不激活 app。
enum GuideRender {
  static func run(_ model: GuideModel, target: String, outDir: String, demo: Bool) {
    let window = GuideWindow.make(model)
    window.appearance = NSAppearance(named: .aqua)
    window.setFrameOrigin(NSPoint(x: -4000, y: -4000))
    model.window = window
    window.orderFrontRegardless()
    try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
    for (index, step) in model.steps.enumerated() where target == "all" || target == step.id {
      model.go(to: index)
      pump()
      if demo { simulate(model, step) }
      pump()
      let host = window.contentView!
      host.layoutSubtreeIfNeeded()
      if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
        host.cacheDisplay(in: host.bounds, to: rep)
        let name = String(format: "%02d-%@%@.png", index + 1, step.id, demo ? "-done" : "")
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: outDir).appendingPathComponent(name))
        print(name, model.isComplete(step) ? "complete" : "incomplete")
      }
    }
    window.orderOut(nil)
  }

  private static func pump() {
    for _ in 0..<10 { RunLoop.main.run(until: Date().addingTimeInterval(0.03)) }
  }

  /// 照输入法的做法往练习框里送字：先 setMarkedText（Nova 默认是全角空格占位），再 insertText 上屏。
  /// 按键（组字时按 Tab 这类）直接记成事件：发真的按键会打进用户正在用的 app。
  static func simulate(_ model: GuideModel, _ step: GuideStep) {
    let none = NSRange(location: NSNotFound, length: 0)
    func type(_ s: String) {
      model.practice.setMarkedText("\u{3000}", selectedRange: NSRange(location: 1, length: 0), replacementRange: none)
      model.practice.insertText(s, replacementRange: none)
    }
    for task in step.tasks ?? [] where model.applies(task) {
      for condition in task.done {
        switch condition.kind {
        case "commit_contains": type(condition.text ?? "")
        case "commit_any_of": type(condition.items?.first ?? condition.set.flatMap { model.doc.symbolSets[$0]?[1] } ?? "")
        case "commit_date": type(GuideProgress.dateTexts(Date())[1])
        case "key_while_composing":
          if let ref = condition.keys?.first { model.record(.key(model.text.resolveKey(ref), composing: true)) }
        case "shift_tap": model.record(.shiftTap)
        default: break
        }
      }
    }
  }
}

@main
enum NovaGuideEntry {
  static func main() { GuideMain.run() }
}
