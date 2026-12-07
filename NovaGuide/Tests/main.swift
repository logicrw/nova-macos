//
//  NovaGuide/Tests/main.swift
//  使用引导的单元测试：scripts/test-guide.sh 把它和 GuideCore.swift、PracticeTextView.swift 一起编成命令行程序跑。
//  不碰输入法、不发按键：练习框的测试直接调 NSTextView 的 setMarkedText / insertText，
//  这正是输入法（IMK）往客户端送字时调的方法。
//

import AppKit

var failures = 0
var checks = 0

func expect(_ condition: @autoclosure () -> Bool, _ message: String, line: Int = #line) {
  checks += 1
  if !condition() {
    failures += 1
    print("FAIL (line \(line)): \(message)")
  }
}

func equal<T: Equatable>(_ a: T, _ b: T, _ message: String, line: Int = #line) {
  expect(a == b, "\(message): got \(a), want \(b)", line: line)
}

let root = URL(fileURLWithPath: CommandLine.arguments[1])
let doc = try! GuideDoc.load(root.appendingPathComponent("nova-schema/guide/guide.json"))
let plugins = root.appendingPathComponent("plugins")

func layoutKeys(_ id: String) -> GuideKeys {
  if id == "quanpin" { return .quanpin }
  return GuideKeys.load(plugins.appendingPathComponent("\(id)/keys.tsv").path)!
}

// MARK: 音节 → 按键

equal(layoutKeys("zrm").keys("jin tian tian qi hen hao"), "jntmtmqihfhk", "自然码：今天天气很好")
equal(layoutKeys("quanpin").keys("jin tian tian qi hen hao"), "jintiantianqihenhao", "全拼")
equal(layoutKeys("flypy").keys("jin tian tian qi hen hao"), "jbtmtmqihfhc", "小鹤")
equal(layoutKeys("mspy").keys("wo xiang qu bei jing"), "woxdqubzj;", "微软：ing 是 ;")
equal(layoutKeys("sogou").keys("wo xiang qu bei jing"), "woxdqubzj;", "搜狗：ing 是 ;")
equal(layoutKeys("zrm").keys("jin tian tian qi*o hen hao"), "jntmtmqohfhk", "打错的例子：最后一个键换掉")
equal(layoutKeys("quanpin").keys("hen*j"), "hej", "全拼打错的例子")
equal(layoutKeys("zrm").keys("ang"), "ah", "零声母：没有和音节相同的键法时用表里的")
equal(layoutKeys("zrm").keys("ai"), "ai", "零声母：优先和音节相同的键法")
expect(layoutKeys("zrm").keys("xyz") == nil, "查不到的音节返回 nil")

// 每个内置双拼插件都能打出文案里用到的全部音节。
let syllables = GuideText.syllables(in: doc)
expect(syllables.contains("jin") && syllables.contains("jing"), "文案里的音节：\(syllables)")
let shuangpin = (try? FileManager.default.contentsOfDirectory(atPath: plugins.path))?
  .filter { FileManager.default.fileExists(atPath: plugins.appendingPathComponent("\($0)/keys.tsv").path) }.sorted() ?? []
expect(shuangpin.count >= 4, "内置双拼插件：\(shuangpin)")
for id in shuangpin {
  let keys = layoutKeys(id)
  for s in syllables {
    expect(keys.keys(s) != nil, "\(id) 打不出 \(s)")
    expect(keys.keys(s)?.count == 2, "\(id) 的 \(s) 不是两个键")
  }
}

// 打错的例子（音节*键）在每种打法下都必须真的是错的：换掉的两个键不能正好是别的音节，否则面板不出橙色。
let typoRe = try! NSRegularExpression(pattern: "\\{keys:([^}]+)\\}")
var typos = Set<String>()
for step in doc.steps {
  for text in step.body + (step.tasks ?? []).map(\.text) + [step.example?.keys ?? ""] {
    for m in typoRe.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
      for token in text[Range(m.range(at: 1), in: text)!].split(separator: " ") where token.contains("*") {
        typos.insert(String(token))
      }
    }
  }
}
equal(typos.sorted(), ["hen*j", "qi*o"], "文案里打错的例子")
for id in shuangpin {
  let codes = Set((try! String(contentsOf: plugins.appendingPathComponent("\(id)/keys.tsv"), encoding: .utf8))
    .split(whereSeparator: \.isNewline).compactMap { $0.split(separator: "\t").first.map(String.init) })
  for typo in typos where typo == "qi*o" {
    let pair = layoutKeys(id).keys(typo)!
    expect(!codes.contains(pair), "\(id)：\(typo) 打成 \(pair)，正好是别的音节，不会标橙")
  }
  for typo in typos {
    expect(layoutKeys(id).keys(typo) != layoutKeys(id).keys(String(typo.split(separator: "*")[0])),
           "\(id)：\(typo) 和正确的键一样，等于没打错")
  }
}

// MARK: 文案

let defaults = doc.hotkeyDefaults
func text(_ layout: String, hotkeys: [String: String] = defaults, aux: GuideAux? = nil) -> GuideText {
  GuideText(doc: doc, keys: layoutKeys(layout), aux: aux ?? GuideAux(name: doc.auxFallback.name, codes: doc.auxFallback.codes),
            hotkeys: hotkeys, layoutName: layout)
}

let zrm = text("zrm")
equal(zrm.expand("打 {keys:jin tian tian qi hen hao}（今天天气很好），然后按 {key:space}。"),
      [.text("打 "), .key("jntmtmqihfhk"), .text("（今天天气很好），然后按 "), .key("空格"), .text("。")], "展开 keys 和 key")
equal(zrm.expand("{keys:shi}{aux:诗}"), [.key("uiYS")], "相邻键帽并成一个")
equal(text("quanpin").expand("{keys:ni}{aux:你}"), [.key("niRE")], "全拼也能用辅助码：niRE")
equal(text("quanpin").expand("{keys:ni}{auxtick:你}"), [.key("ni`re")], "ni`re")
equal(zrm.expand("{hotkey:focus.next} {hotkey:focus.prev}"), [.key("Tab"), .text(" "), .key("⇧Tab")], "默认快捷键")
let custom = text("zrm", hotkeys: ["focus": "alt", "letter": "shift", "resize": "comma", "syllable": "plain"])
equal(custom.plain("{hotkey:focus.next}|{hotkey:letter.prev}|{hotkey:resize.prev}{hotkey:resize.next}"), "⌥→|⇧←|,.",
      "按用户设置的快捷键显示")
equal(text("zrm", hotkeys: ["focus": "bogus"]).plain("{hotkey:focus.next}"), "Tab", "不认识的预设用默认")
equal(zrm.plain("QQ 群 {qq}"), "QQ 群 1130358110", "QQ 群号")
equal(zrm.plain("{auxname}"), "自然码形码", "辅助码名字")
for step in doc.steps {
  for template in step.body + (step.tasks ?? []).map(\.text) + [step.example?.keys ?? ""] + (step.example?.then ?? []) {
    expect(!zrm.plain(template).contains("{"), "\(step.id) 有没换掉的占位：\(zrm.plain(template))")
  }
}

// 辅助码表：只读要用的字，取第一个码。
let aux = GuideAux(name: "小鹤形码", tsv: "你\tri,rn\n好\tnz\n诗\tyt\n", wanted: ["你", "诗"])
equal(aux.codes, ["你": "ri", "诗": "yt"], "codes.tsv")
equal(text("flypy", aux: aux).plain("{keys:shi}{aux:诗}"), "uiYT", "小鹤双拼 + 小鹤形码")
equal(GuideText.auxChars(in: doc), ["你", "诗"], "文案里用到的辅助码字")

// Nova 传来的设置文件（docs/onboarding.md 的格式）：小鹤双拼、小鹤形码、改过的快捷键、中英混输关着。
do {
  let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("guide-test-\(getpid())")
  try! FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: tmp) }
  try! "你\tri,rn\n诗\tyt\n".write(to: tmp.appendingPathComponent("codes.tsv"), atomically: true, encoding: .utf8)
  let fixture = try! String(contentsOf: root.appendingPathComponent("NovaGuide/Tests/context.json"), encoding: .utf8)
    .replacingOccurrences(of: "@PLUGINS@", with: plugins.path).replacingOccurrences(of: "@TMP@", with: tmp.path)
  let file = tmp.appendingPathComponent("context.json")
  try! fixture.write(to: file, atomically: true, encoding: .utf8)
  let context = try? GuideContext.load(file)
  expect(context != nil, "设置文件读得了")
  if let context {
    let t = GuideText.make(doc, context)
    equal(t.layoutName, "小鹤双拼", "当前打法")
    equal(t.plain("{keys:jin tian tian qi hen hao}"), "jbtmtmqihfhc", "按小鹤换算")
    equal(t.plain("{keys:shi}{aux:诗}|{hotkey:focus.next}|{hotkey:resize.next}|{auxname}"), "uiYT|⌥→|.|小鹤形码",
          "辅助码表、快捷键都按设置文件")
    equal(context.mode, "whatsnew", "模式")
    equal(context.since, "1.0.5.4", "从哪个版本起算新功能")
    let p = GuideProgress(doc: doc, text: t, options: context.options)
    expect(!p.applies(doc.steps.first { $0.id == "english" }!.tasks![1]), "中英混输关着：不要求打 github")
  }
  // 码表路径不对时按全拼显示，不崩。
  var broken = context!
  broken.layouts = broken.layouts.map { var l = $0; l.keys = "/nonexistent/keys.tsv"; return l }
  equal(GuideText.make(doc, broken).plain("{keys:ni hao}"), "nihao", "码表读不了时按全拼")
}

// MARK: 练习判断

let steps = Dictionary(uniqueKeysWithValues: doc.steps.map { ($0.id, $0) })
func progress(options: [String: Bool] = ["english": true], hotkeys: [String: String] = defaults, date: Date = Date()) -> GuideProgress {
  GuideProgress(doc: doc, text: text("zrm", hotkeys: hotkeys), options: options, now: { date })
}

do {
  let p = progress()
  let s = steps["sentence"]!
  expect(!p.isComplete(s), "开始时没完成")
  p.record(.commit("今天天气"), in: s)
  expect(!p.isComplete(s), "只上屏一半不算")
  let finished = p.record(.commit("很好"), in: s)
  expect(p.isComplete(s), "分两次上屏也算")
  equal(finished.map(\.id), ["type"], "刚完成的练习")
}

do {
  let p = progress()
  let s = steps["cursor"]!
  let tab = GuideKey(key: "tab")
  p.record(.key(tab, composing: false), in: s)
  p.record(.commit("我想去背景"), in: s)
  expect(!p.isDone(s, s.tasks![0]), "没在组字时按 Tab 不算")
  p.record(.key(tab, composing: true), in: s)
  expect(p.isDone(s, s.tasks![0]), "组字时按了 Tab，上屏「我想去背景」")
  expect(!p.isComplete(s), "还有两项")
  p.record(.key(GuideKey(key: "left"), composing: true), in: s)
  p.record(.commit("今天天气很好"), in: s)
  expect(p.isDone(s, s.tasks![1]), "逐字母移")
  p.record(.key(GuideKey(key: "bracketright"), composing: true), in: s)
  expect(p.isComplete(s), "调整切分（上屏过「我」）")
}

do {
  // 用户把「移到后一个词」换成 ⌥→：按 Tab 不算，按 ⌥→ 才算。
  let p = progress(hotkeys: ["focus": "alt", "letter": "plain", "syllable": "shift", "resize": "comma"])
  let s = steps["cursor"]!
  p.record(.commit("我想去背景"), in: s)
  p.record(.key(GuideKey(key: "tab"), composing: true), in: s)
  expect(!p.isDone(s, s.tasks![0]), "快捷键换了以后 Tab 不算")
  p.record(.key(GuideKey(mods: ["alt"], key: "right"), composing: true), in: s)
  expect(p.isDone(s, s.tasks![0]), "⌥→ 算")
  p.record(.key(GuideKey(key: "bracketleft"), composing: true), in: s)
  expect(!p.isDone(s, s.tasks![2]), "切分换成 , . 以后 [ 不算")
  p.record(.key(GuideKey(key: "comma"), composing: true), in: s)
  expect(p.isDone(s, s.tasks![2]), ", 算")
}

do {
  let date = DateComponents(calendar: Calendar(identifier: .gregorian), year: 2026, month: 12, day: 1).date!
  equal(GuideProgress.dateTexts(date), ["2026-12-01", "2026年12月1日", "2026/12/01", "12月1日", "20261201", "二〇二六年十二月一日"],
        "orq 的日期")
  let p = progress(date: date)
  let s = steps["symbols"]!
  p.record(.commit("①"), in: s)
  p.record(.commit("→"), in: s)
  p.record(.commit("±"), in: s)
  p.record(.commit("2025-12-01"), in: s)
  expect(!p.isDone(s, s.tasks![3]), "别的日期不算")
  p.record(.commit("2026年12月1日"), in: s)
  expect(!p.isComplete(s), "还差表情")
  p.record(.commit("☹️"), in: s)
  expect(p.isComplete(s), "符号和日期都打了")
  expect(doc.symbolSets["obq"]?.first == "😂", "obq 第一个是 😂")
}

do {
  let s = steps["english"]!
  let p = progress()
  p.record(.commit("hello"), in: s)
  expect(!p.isDone(s, s.tasks![0]), "没按 Shift 不算")
  p.record(.shiftTap, in: s)
  expect(p.isDone(s, s.tasks![0]), "按了 Shift")
  expect(!p.isComplete(s), "中英混输开着时还要打 github")
  let off = progress(options: ["english": false])
  off.record(.shiftTap, in: s)
  off.record(.commit("hello"), in: s)
  expect(off.isComplete(s), "中英混输关着时不要求打 github")
}

do {
  let p = progress()
  for id in ["layout", "plugins", "help"] { expect(p.isComplete(steps[id]!), "\(id) 没有练习，直接算完成") }
}

// MARK: 什么时候打开

equal(GuidePlan.compare("1.0.5.4-plugin", "1.0.5.4"), 0, "版本号的后缀不算")
equal(GuidePlan.compare("1.0.5.10", "1.0.5.9"), 1, "按数字比")
equal(GuidePlan.compare("1.0.6", "1.0.5.5"), 1, "位数不同")
equal(GuidePlan.atLogin(doc, lastVersion: nil, layoutChosen: false, current: "1.0.5.5"), .full, "新装：全部")
equal(GuidePlan.atLogin(doc, lastVersion: nil, layoutChosen: true, current: "1.0.5.5"), .whatsNew(since: "1.0.5.4"),
      "从没有引导的旧版升级：从 baselineVersion 起的新功能")
equal(GuidePlan.atLogin(doc, lastVersion: "1.0.5.5", layoutChosen: true, current: "1.0.5.5"), nil, "同一版本重装：不打开")
equal(GuidePlan.atLogin(doc, lastVersion: "1.0.5.5", layoutChosen: true, current: "1.0.5.6"), nil, "升级但没有新功能：不打开")
equal(GuidePlan.atLogin(doc, lastVersion: nil, layoutChosen: true, current: "1.0.5.4"), nil, "升级到 baseline 本身：没有新功能")
equal(GuidePlan.steps(doc, mode: .whatsNew(since: "1.0.5.4"), current: "1.0.5.5").map(\.id), ["aux", "plugins", "help"],
      "1.0.5.5 的新功能")
equal(GuidePlan.steps(doc, mode: .full, current: "1.0.5.5").map(\.id),
      ["layout", "sentence", "colors", "cursor", "aux", "symbols", "english", "help"], "全部（不含只在新功能里的）")

// MARK: 练习框（输入法往里送字）

let view = PracticeTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 60))
var events = [GuideEvent]()
view.onEvent = { events.append($0) }
view.setMarkedText("今天天气很好", selectedRange: NSRange(location: 6, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
expect(view.hasMarkedText(), "组字时有标记文字")
equal(events, [], "标记文字不算上屏")
view.insertText("今天天气很好", replacementRange: NSRange(location: NSNotFound, length: 0))
expect(!view.hasMarkedText(), "上屏后标记文字没了")
equal(events, [.commit("今天天气很好")], "上屏")
equal(view.string, "今天天气很好", "练习框里的字")
// 默认设置下 Nova 的标记文字是一个全角空格占位，上屏时换成真正的字。
view.setMarkedText("\u{3000}", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
view.insertText(NSAttributedString(string: "①"), replacementRange: NSRange(location: NSNotFound, length: 0))
equal(events.last, .commit("①"), "占位换成上屏的字")
equal(view.string, "今天天气很好①", "占位不留在框里")
view.clear()
equal(view.string, "", "清空")
let pasted = events.count
view.replaceCharacters(in: NSRange(location: 0, length: 0), with: "今天天气很好")
equal(events.count, pasted, "粘贴、程序改字不算上屏")

// 按键：组字时按 Tab。
let tab = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                           characters: "\t", charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48)!
equal(PracticeTextView.guideKey(tab), GuideKey(key: "tab"), "Tab")
let shiftTab = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.shift], timestamp: 0, windowNumber: 0, context: nil,
                                characters: "\t", charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48)!
equal(PracticeTextView.guideKey(shiftTab), GuideKey(mods: ["shift"], key: "tab"), "⇧Tab")
let digit = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                             characters: "3", charactersIgnoringModifiers: "3", isARepeat: false, keyCode: 20)!
equal(PracticeTextView.guideKey(digit), GuideKey(key: "digit"), "数字键")

// 单按 Shift：按下、松开，中间没有别的键。
var tracker = ShiftTapTracker()
expect(!tracker.flagsChanged(shift: true, otherMods: false), "按下不算")
expect(tracker.flagsChanged(shift: false, otherMods: false), "松开算一次")
_ = tracker.flagsChanged(shift: true, otherMods: false)
tracker.keyDown()
expect(!tracker.flagsChanged(shift: false, otherMods: false), "按着 Shift 打了字母不算（那是打大写）")

print("\(checks) checks, \(failures) failed")
exit(failures == 0 ? 0 : 1)
