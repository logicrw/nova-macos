//
//  GuideCore.swift
//  NovaGuide
//
//  使用引导的数据和判断，不依赖 AppKit，单元测试直接编它（scripts/test-guide.sh）。
//  - GuideDoc：nova-schema/guide/guide.json，两个平台共用，格式见 docs/onboarding.md。
//  - GuideContext：Nova 启动引导时传来的当前设置（打法、码表路径、快捷键、辅助码、开关）。
//  - GuideKeys：按用户的打法把音节换成要按的键（双拼查插件的 keys.tsv，全拼就是拼音本身）。
//  - GuideText：把文案里的 {keys:…}、{hotkey:…} 这类占位换成文字和键帽。
//  - GuideProgress：记下练习框里发生的事（上屏、组字时按的键、单按 Shift），判断每一项练习做完没有。
//  - GuidePlan：装完第一次登录时要不要打开引导，打开全部还是只看新功能。
//

import Foundation

// MARK: - guide.json

struct GuideDoc: Codable {
  var format: Int
  var title: String
  var baselineVersion: String
  var links: Links
  var keyNames: [String: String]
  var hotkeys: [String: [String: HotkeyPair]]
  var hotkeyDefaults: [String: String]
  var auxFallback: AuxFallback
  var steps: [GuideStep]
  var symbolSets: [String: [String]]

  struct Links: Codable {
    var qq: String
    var issues: [String: String]
  }

  struct HotkeyPair: Codable {
    var prev: String
    var next: String
  }

  struct AuxFallback: Codable {
    var name: String
    var codes: [String: String]
  }

  static func load(_ url: URL) throws -> GuideDoc {
    try JSONDecoder().decode(GuideDoc.self, from: Data(contentsOf: url))
  }
}

struct GuideStep: Codable, Identifiable {
  var id: String
  /// layout：欢迎和选打法；practice：有练习；info：只有说明和按钮。
  var kind: String
  /// 这一步讲的功能是哪个版本加的，升级时只看比上次新的。
  var since: String
  /// only：只在「新功能」里出现；always：「新功能」里总带上（不算新功能）。
  var whatsNew: String?
  var title: String
  var body: [String]
  var example: Example?
  var legend: [LegendItem]?
  var tasks: [GuideTask]?
  var actions: [Action]?

  struct Example: Codable {
    var keys: String
    /// 打完 keys 以后再按的键（带占位），没写时是空格。
    var then: [String]?
    var result: String
    var note: String?
  }

  struct LegendItem: Codable {
    var color: String
    var text: String
  }

  struct Action: Codable {
    var id: String
    var title: String
    var arg: String?
  }
}

struct GuideTask: Codable, Identifiable {
  var id: String
  var text: String
  var hint: String?
  /// 只有这个开关开着时才要求做（比如 english：中英混输）。关着时显示 disabledHint，不算进完成条件。
  var requiresOption: String?
  var disabledHint: String?
  var done: [GuideCondition]
}

struct GuideCondition: Codable {
  /// commit_contains、commit_any_of、commit_date、key_while_composing、shift_tap。
  var kind: String
  var text: String?
  var items: [String]?
  /// commit_any_of 用 guide.json 的 symbolSets 里的一组。
  var set: String?
  /// key_while_composing：快捷键动作（focus.next）或按键（down、digit、shift+tab）。
  var keys: [String]?
}

// MARK: - 运行时的设置（Nova 传来）

struct GuideContext: Codable {
  struct Layout: Codable, Hashable {
    var id: String
    var name: String
    var hint: String?
    /// 双拼插件的 keys.tsv。全拼为空。
    var keys: String?
  }

  struct Aux: Codable {
    var id: String
    var name: String
    /// 辅助码插件的 codes.tsv。
    var table: String?
  }

  /// full：全部；whatsnew：只看 since 之后的新功能。
  var mode: String?
  var since: String?
  var appVersion: String?
  var layout: String
  var layoutChosen: Bool?
  var layouts: [Layout]
  var aux: Aux?
  /// 动作 → 预设（NovaOptions.hotkey），如 focus → tab。
  var hotkeys: [String: String]
  var options: [String: Bool]
  /// Nova 的可执行文件，「导出日志」用它跑 --export-logs。
  var novaExecutable: String?

  static let quanpin = "quanpin"

  static func load(_ url: URL) throws -> GuideContext {
    try JSONDecoder().decode(GuideContext.self, from: Data(contentsOf: url))
  }

  var currentLayout: Layout? { layouts.first { $0.id == layout } }
}

// MARK: - 音节 → 按键

/// 某种打法下，一个音节要按哪几个键。
struct GuideKeys {
  /// nil：全拼，按键就是拼音。
  let table: [String: String]?

  static let quanpin = GuideKeys(table: nil)

  /// keys.tsv：每行「两个键\t音节」。一个音节有几种键法时（零声母），优先用和音节本身相同的那种，
  /// 否则用文件里第一种。
  init(tsv: String) {
    var table = [String: String]()
    for line in tsv.split(whereSeparator: \.isNewline) {
      let parts = line.split(separator: "\t", omittingEmptySubsequences: false)
      guard parts.count >= 2, !line.hasPrefix("#") else { continue }
      let code = String(parts[0]), syllable = String(parts[1])
      if table[syllable] == nil || code == syllable { table[syllable] = code }
    }
    self.table = table
  }

  init(table: [String: String]?) { self.table = table }

  static func load(_ path: String?) -> GuideKeys? {
    guard let path, !path.isEmpty else { return .quanpin }
    guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
    return GuideKeys(tsv: text)
  }

  /// 「jin tian qi*o」→ 要按的键。`音节*键` 表示这个音节的最后一个键故意按成别的键（打错的例子）。
  /// 有音节查不到时返回 nil。
  func keys(_ syllables: String) -> String? {
    var out = ""
    for token in syllables.split(separator: " ") {
      let parts = token.split(separator: "*", maxSplits: 1)
      let syllable = String(parts[0])
      guard var code = table == nil ? syllable : table?[syllable] else { return nil }
      if parts.count == 2, !code.isEmpty {
        code = String(code.dropLast()) + parts[1]
      }
      out += code
    }
    return out
  }
}

/// 辅助码：字 → 码。查当前辅助码插件的 codes.tsv（每行「字\t码,码」），查不到用 guide.json 里的自然码。
struct GuideAux {
  let name: String
  let codes: [String: String]

  init(name: String, codes: [String: String]) {
    self.name = name
    self.codes = codes
  }

  /// 只读要用到的字，codes.tsv 有几万行。
  init(name: String, tsv: String, wanted: Set<String>) {
    var codes = [String: String]()
    for line in tsv.split(whereSeparator: \.isNewline) {
      guard let tab = line.firstIndex(of: "\t") else { continue }
      let char = String(line[..<tab])
      guard wanted.contains(char), codes[char] == nil else { continue }
      let first = line[line.index(after: tab)...].split(separator: ",").first.map(String.init) ?? ""
      if !first.isEmpty { codes[char] = first }
      if codes.count == wanted.count { break }
    }
    self.init(name: name, codes: codes)
  }

  static func load(_ aux: GuideContext.Aux?, doc: GuideDoc) -> GuideAux {
    let fallback = GuideAux(name: doc.auxFallback.name, codes: doc.auxFallback.codes)
    guard let aux, let path = aux.table, let text = try? String(contentsOfFile: path, encoding: .utf8) else {
      return fallback
    }
    let wanted = Set(GuideText.auxChars(in: doc))
    let table = GuideAux(name: aux.name, tsv: text, wanted: wanted)
    return table.codes.isEmpty ? fallback : table
  }
}

// MARK: - 按键

/// 一个按键：修饰键 + 键名（tab、left、bracketleft、digit……）。写法「shift+tab」「alt+left」。
struct GuideKey: Hashable {
  var mods: Set<String>
  var key: String

  init(mods: Set<String> = [], key: String) {
    self.mods = mods
    self.key = key
  }

  init(spec: String) {
    var parts = spec.split(separator: "+").map(String.init)
    key = parts.popLast() ?? ""
    mods = Set(parts)
  }

  static let modSymbols: [(String, String)] = [("ctrl", "⌃"), ("alt", "⌥"), ("shift", "⇧"), ("cmd", "⌘")]

  /// Mac 的写法：⇧Tab、⌥←。
  func label(_ names: [String: String]) -> String {
    let prefix = Self.modSymbols.filter { mods.contains($0.0) }.map(\.1).joined()
    return prefix + (names[key] ?? key)
  }

  /// 按下的键算不算这一个。digit 匹配 1–9。
  func matches(_ pressed: GuideKey) -> Bool {
    mods == pressed.mods && key == pressed.key
  }
}

// MARK: - 文案

enum GuideSegment: Equatable {
  case text(String)
  /// 要按的键（显示成键帽）。
  case key(String)
}

/// 把文案换成要显示的样子。占位：
///   {keys:jin tian}  按当前打法要按的键；音节写成 qi*o 表示最后一个键按错成 o
///   {aux:诗}          诗的辅助码，大写（YS）
///   {auxtick:诗}      ` 加小写辅助码（`ys）
///   {hotkey:focus.next}  用户在设置里为这个动作选的键
///   {key:space}       固定的键（guide.json 的 keyNames）
///   {code:oszq}       原样要按的编码
///   {auxname} {layout} {qq}  文字
struct GuideText {
  let doc: GuideDoc
  let keys: GuideKeys
  let aux: GuideAux
  let hotkeys: [String: String]
  let layoutName: String

  /// 按 Nova 传来的设置：当前打法的码表、辅助码表、快捷键。码表读不了时按全拼显示。
  static func make(_ doc: GuideDoc, _ context: GuideContext) -> GuideText {
    let layout = context.currentLayout
    let keys = GuideKeys.load(layout?.keys) ?? GuideKeys.quanpin
    return GuideText(doc: doc, keys: keys, aux: GuideAux.load(context.aux, doc: doc), hotkeys: context.hotkeys,
                     layoutName: layout?.name ?? context.layout)
  }

  /// 用户为某个动作（focus.next）选的那个键。
  func hotkey(_ ref: String) -> GuideKey? {
    let parts = ref.split(separator: ".").map(String.init)
    guard parts.count == 2, let presets = doc.hotkeys[parts[0]] else { return nil }
    let preset = hotkeys[parts[0]].flatMap { presets[$0] == nil ? nil : $0 }
      ?? doc.hotkeyDefaults[parts[0]] ?? ""
    guard let pair = presets[preset] else { return nil }
    return GuideKey(spec: parts[1] == "prev" ? pair.prev : pair.next)
  }

  /// key_while_composing 的 keys：动作或按键写法。
  func resolveKey(_ ref: String) -> GuideKey {
    if ref.contains("."), let key = hotkey(ref) { return key }
    return GuideKey(spec: ref)
  }

  func expand(_ template: String) -> [GuideSegment] {
    var out = [GuideSegment]()
    var rest = Substring(template)
    while let open = rest.firstIndex(of: "{"), let close = rest[open...].firstIndex(of: "}") {
      if open > rest.startIndex { append(.text(String(rest[..<open])), to: &out) }
      let token = rest[rest.index(after: open)..<close]
      append(resolve(token), to: &out)
      rest = rest[rest.index(after: close)...]
    }
    if !rest.isEmpty { append(.text(String(rest)), to: &out) }
    return out
  }

  /// 不分键帽，整段文字（窗口标题、测试用）。
  func plain(_ template: String) -> String {
    expand(template).map { segment -> String in
      switch segment {
      case .text(let s), .key(let s): return s
      }
    }.joined()
  }

  private func resolve(_ token: Substring) -> GuideSegment {
    let parts = token.split(separator: ":", maxSplits: 1).map(String.init)
    let name = parts[0], arg = parts.count > 1 ? parts[1] : ""
    switch name {
    case "keys": return .key(keys.keys(arg) ?? arg.replacingOccurrences(of: " ", with: ""))
    case "aux": return .key((aux.codes[arg] ?? "").uppercased())
    case "auxtick": return .key("`" + (aux.codes[arg] ?? "").lowercased())
    case "hotkey": return .key(hotkey(arg)?.label(doc.keyNames) ?? arg)
    case "key": return .key(doc.keyNames[arg] ?? arg)
    case "code": return .key(arg)
    case "auxname": return .text(aux.name)
    case "layout": return .text(layoutName)
    case "qq": return .text(doc.links.qq)
    default: return .text("{\(token)}")
    }
  }

  /// 相邻的键帽并成一个（{keys:shi}{aux:诗} → shiYS）。
  private func append(_ segment: GuideSegment, to out: inout [GuideSegment]) {
    if case .key(let new) = segment, case .key(let old)? = out.last {
      out[out.count - 1] = .key(old + new)
    } else if case .text(let new) = segment, case .text(let old)? = out.last {
      out[out.count - 1] = .text(old + new)
    } else {
      out.append(segment)
    }
  }

  /// 文案里用到的辅助码字，GuideAux 只查这些。
  static func auxChars(in doc: GuideDoc) -> [String] {
    var texts = [String]()
    for step in doc.steps {
      texts += step.body
      texts += (step.tasks ?? []).map(\.text)
      if let example = step.example { texts.append(example.keys) }
    }
    let re = try! NSRegularExpression(pattern: "\\{aux(?:tick)?:([^}]+)\\}")
    var chars = [String]()
    for text in texts {
      for m in re.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
        if let r = Range(m.range(at: 1), in: text) { chars.append(String(text[r])) }
      }
    }
    return Array(Set(chars)).sorted()
  }

  /// 文案里 {keys:…} 用到的全部音节（去掉 *键），测试检查每种打法都查得到。
  static func syllables(in doc: GuideDoc) -> [String] {
    var texts = [String]()
    for step in doc.steps {
      texts += step.body
      texts += (step.tasks ?? []).map(\.text)
      if let example = step.example { texts.append(example.keys) }
    }
    let re = try! NSRegularExpression(pattern: "\\{keys:([^}]+)\\}")
    var out = Set<String>()
    for text in texts {
      for m in re.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
        guard let r = Range(m.range(at: 1), in: text) else { continue }
        for token in text[r].split(separator: " ") {
          out.insert(String(token.split(separator: "*")[0]))
        }
      }
    }
    return out.sorted()
  }
}

// MARK: - 练习进度

/// 练习框里发生的事。
enum GuideEvent: Equatable {
  /// 文字进了练习框（输入法上屏，或英文状态直接打的字）。粘贴不算。
  case commit(String)
  /// 按了一个键；composing：按下时输入法正在组字（练习框里有标记文字）。
  case key(GuideKey, composing: Bool)
  /// 单按了一下 Shift（按下、松开，中间没按别的键）。
  case shiftTap
}

final class GuideProgress {
  let doc: GuideDoc
  /// 设置变了（换了打法、快捷键）时换掉；已做完的练习不变。
  var text: GuideText
  var options: [String: Bool]
  let now: () -> Date
  /// 每一步从开始到现在的事。换步骤不清空，回到上一步还算数。
  private(set) var events = [String: [GuideEvent]]()
  private(set) var done = Set<String>()

  init(doc: GuideDoc, text: GuideText, options: [String: Bool], now: @escaping () -> Date = Date.init) {
    self.doc = doc
    self.text = text
    self.options = options
    self.now = now
  }

  static func key(_ step: GuideStep, _ task: GuideTask) -> String { step.id + "/" + task.id }

  /// 这一项要不要做：要求的开关关着时不做。
  func applies(_ task: GuideTask) -> Bool {
    guard let option = task.requiresOption else { return true }
    return options[option] ?? false
  }

  func isDone(_ step: GuideStep, _ task: GuideTask) -> Bool { done.contains(Self.key(step, task)) }

  /// 这一步要做的练习都做完了。没有练习的一步总算完成。
  func isComplete(_ step: GuideStep) -> Bool {
    (step.tasks ?? []).filter(applies).allSatisfy { isDone(step, $0) }
  }

  /// 记下一件事，返回因此刚做完的练习。
  @discardableResult
  func record(_ event: GuideEvent, in step: GuideStep) -> [GuideTask] {
    events[step.id, default: []].append(event)
    var finished = [GuideTask]()
    for task in step.tasks ?? [] where applies(task) && !isDone(step, task) {
      if satisfied(task, events[step.id] ?? []) {
        done.insert(Self.key(step, task))
        finished.append(task)
      }
    }
    return finished
  }

  func satisfied(_ task: GuideTask, _ events: [GuideEvent]) -> Bool {
    let committed = events.compactMap { event -> String? in
      if case .commit(let s) = event { return s }
      return nil
    }.joined()
    return task.done.allSatisfy { condition in
      switch condition.kind {
      case "commit_contains":
        return committed.contains(condition.text ?? "\u{0}")
      case "commit_any_of":
        let items = condition.items ?? condition.set.flatMap { doc.symbolSets[$0] } ?? []
        return items.contains { !$0.isEmpty && committed.contains($0) }
      case "commit_date":
        return Self.dateTexts(now()).contains { committed.contains($0) }
      case "key_while_composing":
        let wanted = (condition.keys ?? []).map(text.resolveKey)
        return events.contains { event in
          guard case .key(let key, let composing) = event, composing else { return false }
          return wanted.contains { $0.matches(key) }
        }
      case "shift_tap":
        return events.contains(.shiftTap)
      default:
        return false
      }
    }
  }

  /// orq 出的日期（和 lua/nova_phrases.lua 的 date_texts 相同）。
  static func dateTexts(_ date: Date) -> [String] {
    let c = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day], from: date)
    let y = c.year ?? 0, m = c.month ?? 0, d = c.day ?? 0
    let digits = ["〇", "一", "二", "三", "四", "五", "六", "七", "八", "九"]
    func chineseNumber(_ n: Int) -> String {
      if n < 10 { return digits[n] }
      return (n / 10 > 1 ? digits[n / 10] : "") + "十" + (n % 10 > 0 ? digits[n % 10] : "")
    }
    let year = String(y).map { digits[Int(String($0)) ?? 0] }.joined()
    return [
      String(format: "%04d-%02d-%02d", y, m, d),
      "\(y)年\(m)月\(d)日",
      String(format: "%04d/%02d/%02d", y, m, d),
      "\(m)月\(d)日",
      String(format: "%04d%02d%02d", y, m, d),
      "\(year)年\(chineseNumber(m))月\(chineseNumber(d))日"
    ]
  }
}

// MARK: - 什么时候打开、打开哪些

enum GuidePlan {
  enum Mode: Equatable {
    case full
    /// 只看 since 之后加的功能。
    case whatsNew(since: String)
  }

  /// 「1.0.5.4-plugin」→ [1, 0, 5, 4]。
  static func version(_ v: String) -> [Int] {
    let head = v.prefix { $0.isNumber || $0 == "." }
    return head.split(separator: ".").map { Int($0) ?? 0 }
  }

  static func compare(_ a: String, _ b: String) -> Int {
    let x = version(a), y = version(b)
    for i in 0..<max(x.count, y.count) {
      let l = i < x.count ? x[i] : 0, r = i < y.count ? y[i] : 0
      if l != r { return l < r ? -1 : 1 }
    }
    return 0
  }

  /// 这一模式下列出的步骤。
  static func steps(_ doc: GuideDoc, mode: Mode, current: String) -> [GuideStep] {
    switch mode {
    case .full:
      return doc.steps.filter { $0.whatsNew != "only" }
    case .whatsNew(let since):
      return doc.steps.filter { step in
        step.whatsNew == "always" || isNew(step, since: since, current: current)
      }
    }
  }

  static func isNew(_ step: GuideStep, since: String, current: String) -> Bool {
    compare(step.since, since) > 0 && compare(step.since, current) <= 0
  }

  /// 装完第一次登录（Squirrel --login-setup）时要不要打开引导。
  /// lastVersion：上次打开引导时 Nova 的版本（NovaGuideLastVersion），没打开过为 nil。
  /// layoutChosen：用户选过打法，说明以前装过 Nova（引导出现之前的版本）。
  static func atLogin(_ doc: GuideDoc, lastVersion: String?, layoutChosen: Bool, current: String) -> Mode? {
    guard let since = lastVersion ?? (layoutChosen ? doc.baselineVersion : nil) else { return .full }
    guard compare(since, current) < 0 else { return nil }
    let fresh = doc.steps.contains { $0.whatsNew != "always" && isNew($0, since: since, current: current) }
    return fresh ? .whatsNew(since: since) : nil
  }
}
