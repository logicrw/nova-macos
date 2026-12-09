//
//  NovaPlugins.swift
//  Squirrel
//
//  插件（docs/plugins.md）：读 manifest、校验、列出、导入、删除。插件只是数据：双拼方案（keys.tsv）、
//  辅助码（codes.tsv）。内置插件在 SharedSupport/plugins/<id>/，用户插件在用户目录的 plugins/<id>/，
//  id 相同时用户的优先。
//
//  校验规则和 scripts/novaplugin.py 一样（nova-plugins 仓库的 CI 用那个），改一边要改另一边。
//  只用 Foundation，可以单独编译测试：swiftc sources/NovaPlugins.swift <测试 main.swift>。
//  路径由调用方给（NovaPluginStore，在 NovaPluginsView.swift），这里不碰 app 的单例。
//

import CommonCrypto
import Foundation

// MARK: - manifest.yaml

/// manifest.yaml 只用 YAML 的一个子集：顶层「键: 值」，值可以是标量、[a, b] 或 {a: b}；
/// 「键:」后面没有值时，下一层缩进两个空格，是「名: 值」的映射或「- 项」的列表。# 后面是注释。
struct NovaManifest {
  var scalars = [String: String]()
  var lists = [String: [String]]()
  var maps = [String: [String: String]]()
  var mapKeys = [String: [String]]()
  var keys = [String]()

  subscript(_ key: String) -> String? { scalars[key] }

  fileprivate static func asciiTrim(_ s: Substring) -> String {
    let us = s.unicodeScalars
    var a = us.startIndex
    var b = us.endIndex
    while a < b && (us[a].value == 0x20 || us[a].value == 0x09) { a = us.index(after: a) }
    while b > a {
      let prev = us.index(before: b)
      if us[prev].value == 0x20 || us[prev].value == 0x09 { b = prev } else { break }
    }
    return String(us[a..<b])
  }

  fileprivate static func asciiTrim(_ s: String) -> String {
    asciiTrim(s[...])
  }

  fileprivate static func hasNonASCIIWhitespace(_ s: String) -> Bool {
    for sc in s.unicodeScalars {
      switch sc.value {
      case 0x0085, 0x00A0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000:
        return true
      default:
        break
      }
    }
    return false
  }

  fileprivate static func stripComment(_ line: String) -> String {
    var out = ""
    var quote: Character?
    var previous: Character = " "
    for c in line {
      if let q = quote {
        if c == q { quote = nil }
      } else if c == "\"" || c == "'" {
        quote = c
      } else if c == "#" && (previous == " " || previous == "\t") {
        break
      }
      out.append(c)
      previous = c
    }
    while let last = out.last, last == " " || last == "\t" { out.removeLast() }
    return out
  }

  fileprivate static func scalar(_ s: Substring) -> String {
    let t = asciiTrim(s)
    if t.count >= 2, let f = t.first, f == t.last, f == "\"" || f == "'" {
      return String(t.dropFirst().dropLast())
    }
    return t
  }

  private enum Flow { case scalar(String), list([String]), map([String: String]) }

  private static func splitFlowItems(_ s: Substring) -> [Substring] {
    var items = [Substring]()
    var quote: Character?
    var start = s.startIndex
    var idx = s.startIndex
    while idx < s.endIndex {
      let c = s[idx]
      if let q = quote {
        if c == q { quote = nil }
      } else if c == "\"" || c == "'" {
        quote = c
      } else if c == "," {
        items.append(s[start..<idx])
        start = s.index(after: idx)
      }
      idx = s.index(after: idx)
    }
    items.append(s[start..<s.endIndex])
    return items
  }

  private static func flow(_ s: Substring) -> Flow? {
    let t = asciiTrim(s)
    if t.hasPrefix("[") && t.hasSuffix("]") {
      let inner = asciiTrim(t.dropFirst().dropLast())
      return .list(inner.isEmpty ? [] : splitFlowItems(inner[...]).map { scalar($0) })
    }
    if t.hasPrefix("{") && t.hasSuffix("}") {
      let inner = asciiTrim(t.dropFirst().dropLast())
      var map = [String: String]()
      if !inner.isEmpty {
        for part in splitFlowItems(inner[...]) {
          guard let colon = part.firstIndex(of: ":") else { return nil }
          map[scalar(part[..<colon])] = scalar(part[part.index(after: colon)...])
        }
      }
      return .map(map)
    }
    return .scalar(scalar(t[...]))
  }

  /// 「名:」下一层记成字符串的值（keymap 的 initials: {zh: v}）按 {a: b} 解开；不是映射时返回 nil。
  static func inlineMap(_ text: String) -> [String: String]? {
    if case .map(let map)? = flow(text[...]) { return map }
    return nil
  }

  static func parse(_ text: String) -> (NovaManifest, [String]) {
    var m = NovaManifest()
    var errors = [String]()
    var parent: String?
    var pending = Set<String>()  // 「键:」后面还没有内容的
    var cleaned = text
    if cleaned.hasPrefix("\u{FEFF}") { cleaned.removeFirst() }
    let lines = cleaned.replacingOccurrences(of: "\r", with: "").components(separatedBy: "\n")
    for (index, raw) in lines.enumerated() {
      let n = index + 1
      let line = stripComment(raw)
      if asciiTrim(line).isEmpty { continue }
      if hasNonASCIIWhitespace(line) {
        errors.append("manifest.yaml 第 \(n) 行：不能包含非 ASCII 空白字符")
      }
      let lead = line.prefix { $0 == " " || $0 == "\t" }
      if lead.contains("\t") {
        errors.append("manifest.yaml 第 \(n) 行：缩进不能用 Tab")
        continue
      }
      let indent = lead.count
      let body = asciiTrim(line)
      if indent == 0 {
        guard let colon = body.firstIndex(of: ":"), !asciiTrim(body[..<colon]).isEmpty else {
          errors.append("manifest.yaml 第 \(n) 行：应为「键: 值」")
          parent = nil
          continue
        }
        let key = scalar(body[..<colon])
        let value = body[body.index(after: colon)...]
        if m.keys.contains(key) { errors.append("manifest.yaml 第 \(n) 行：\(key) 重复") }
        m.keys.append(key)
        if asciiTrim(value).isEmpty {
          parent = key
          pending.insert(key)
          continue
        }
        parent = nil
        switch flow(value) {
        case .scalar(let s): m.scalars[key] = s
        case .list(let l): m.lists[key] = l
        case .map(let d): m.maps[key] = d
        case nil: errors.append("manifest.yaml 第 \(n) 行：看不懂 \(value)")
        }
        continue
      }
      guard indent == 2, let p = parent else {
        errors.append("manifest.yaml 第 \(n) 行：缩进只能是 0 或 2 个空格，且要跟在「键:」后面")
        continue
      }
      if body == "-" || body.hasPrefix("- ") {
        if pending.remove(p) != nil { m.lists[p] = [] }
        guard m.lists[p] != nil else {
          errors.append("manifest.yaml 第 \(n) 行：\(p) 下混了列表和映射")
          continue
        }
        m.lists[p]!.append(scalar(body.dropFirst()))
        continue
      }
      guard let colon = body.firstIndex(of: ":"), !asciiTrim(body[..<colon]).isEmpty else {
        errors.append("manifest.yaml 第 \(n) 行：应为「键: 值」")
        continue
      }
      if pending.remove(p) != nil {
        m.maps[p] = [:]
        m.mapKeys[p] = []
      }
      guard m.maps[p] != nil else {
        errors.append("manifest.yaml 第 \(n) 行：\(p) 下混了列表和映射")
        continue
      }
      // 映射的值原样记成字符串（keymap 里的 {zh: v} 只给键位图用，这里不展开）。
      let subKey = scalar(body[..<colon])
      if m.maps[p]![subKey] == nil {
        m.mapKeys[p, default: []].append(subKey)
      }
      m.maps[p]![subKey] = scalar(body[body.index(after: colon)...])
    }
    for key in pending { m.scalars[key] = "" }
    return (m, errors)
  }
}

// MARK: - 校验

/// 词条表里每个字出现的次数（辅助码覆盖率按它算）和按词频加权的次数（列缺码的常用字）。
struct NovaBaseChars {
  var occurrences = [UInt32: Int]()
  var frequency = [UInt32: Int]()

  /// nova_wx.base.txt：词\t音节连写\t词频。
  init(base: Data) {
    base.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
      let bytes = raw.bindMemory(to: UInt8.self)
      let total = bytes.count
      var start = 0
      while start < total {
        var end = start
        while end < total && bytes[end] != 0x0A { end += 1 }
        var tab = start
        while tab < end && bytes[tab] != 0x09 { tab += 1 }
        var weightStart = end
        while weightStart > tab && bytes[weightStart - 1] != 0x09 { weightStart -= 1 }
        var weight = 0
        var i = weightStart
        while i < end, bytes[i] >= 0x30, bytes[i] <= 0x39 {
          weight = weight * 10 + Int(bytes[i] - 0x30)
          i += 1
        }
        let word = String(decoding: UnsafeBufferPointer(rebasing: bytes[start..<tab]), as: UTF8.self)
        for s in word.unicodeScalars where s.value != 0xB7 {
          occurrences[s.value, default: 0] += 1
          frequency[s.value, default: 0] += weight
        }
        start = end + 1
      }
    }
  }
}

struct NovaPluginCheck {
  static let idPattern = try! NSRegularExpression(pattern: "^[a-z0-9_-]{1,64}$")
  static let filePattern = try! NSRegularExpression(pattern: "^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$")
  static let types = ["shuangpin", "aux", "table", "dict", "theme", "keymap", "phrase", "hook", "algebra", "model", "punct"]
  static let required = ["id", "type", "name", "version", "author", "license", "files"]
  static let needs = [
    "shuangpin": "keys.tsv",
    "aux": "codes.tsv",
    "table": "table.tsv",
    "dict": "words.tsv",
    "theme": "theme.yaml",
    "keymap": "keys.yaml",
    "phrase": "phrases.tsv",
    "hook": "hook.lua",
    "algebra": "rules.tsv",
    "model": "model.gguf",
    "punct": "symbols.yaml",
  ]
  static let commonManifestKeys: Set<String> = [
    "id", "type", "name", "version", "author", "license", "files",
    "description", "homepage", "source", "min_nova", "api_version", "settings",
  ]
  static let typeManifestKeys: [String: Set<String>] = [
    "shuangpin": ["semicolon", "keymap", "unreachable"],
    "aux": ["label"],
    "table": ["max_code_len", "alphabet", "delimiter"],
    "dict": ["lang"],
    "theme": ["appearance"],
    "keymap": ["bindings"],
    "phrase": [],
    "hook": ["priority", "hook_point", "capabilities"],
    "algebra": ["mode"],
    "model": ["arch", "role", "tokenizer", "context", "tau", "repick_tau", "reranker_weight", "eval", "charmap", "rare"],
    "punct": [],
  ]
  static let allowedCapabilities: Set<String> = ["clear_composition", "override_empty_tree"]
  static let allowedHookPoints: Set<String> = [
    "key", "translate", "filter", "commit", "idle",
    "on_key", "on_translate", "on_filter", "on_commit", "on_idle",
  ]
  static let themeTopKeys: Set<String> = ["version", "name", "author", "appearance", "font", "shape", "colors"]
  static let themeSectionKeys: [String: Set<String>] = [
    "font": ["face", "mono", "size"],
    "shape": ["card_radius", "chip_radius", "edge", "chip_padding", "column_gap", "row_height", "chip_height"],
    "colors": [
      "blue", "purple", "orange", "green", "chip_text", "focus", "focus_text",
      "alt_fill", "alt_hover", "card", "text", "dim", "share", "branch",
    ],
  ]
  static let keymapNoModKeys: Set<String> = [
    "left", "right", "up", "down",
    "home", "end",
    "page_up", "pageup", "pgup", "page_down", "pagedown", "pgdn",
    "delete", "del",
    "f1", "f2", "f3", "f4", "f5", "f6", "f7", "f8", "f9", "f10", "f11", "f12",
  ]
  static let keymapModRequiredKeys: Set<String> = [
    "tab", "iso_left_tab", "return", "enter", "backspace", "escape", "esc", "space",
    "comma", "period",
    "bracketleft", "bracket_left", "bracketright", "bracket_right",
    "semicolon", "minus", "equal", "slash", "backslash",
  ]
  static let keymapActions: Set<String> = [
    "letter", "syllable", "focus", "resize",
    "toggle_ascii", "toggle_punct", "toggle_full_shape",
    "page", "select_char", "commit", "select_num",
    "delete_word", "home", "end", "cycle_alt",
    "backspace", "delete_char", "cancel", "kill_line", "transpose", "kill_block",
  ]
  static let keymapDirectionalActions: Set<String> = [
    "letter", "syllable", "focus", "resize", "page", "select_char", "cycle_alt", "kill_block",
  ]
  /// Windows 保留设备名（无论是否带扩展名都不能在 Windows 上创建文件）。
  static let winReservedNames: Set<String> = [
    "con", "prn", "aux", "nul",
    "com1", "com2", "com3", "com4", "com5", "com6", "com7", "com8", "com9",
    "lpt1", "lpt2", "lpt3", "lpt4", "lpt5", "lpt6", "lpt7", "lpt8", "lpt9",
  ]

  static func isWinReservedName(_ name: String) -> Bool {
    let stem = name.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? name
    return winReservedNames.contains(stem.lowercased())
  }
  /// 插件只是数据：带这些扩展名的文件一律拒绝。
  static let forbidden: Set<String> = ["lua", "py", "pyc", "sh", "bash", "zsh", "command", "js", "mjs", "rb", "pl",
                                       "so", "dylib", "dll", "exe", "bat", "cmd", "ps1", "app", "jar", "scpt", "bin"]
  /// 只有模型插件可以带这些扩展名。
  static let modelOnlyExtensions: Set<String> = ["gguf", "json"]
  /// 可选 README.md 上限：256 KB。
  static let readmeMaxBytes = 256 * 1024
  /// 默认版本号（与 novaplugin.py 的 NOVA_VERSION、NovaPlugins.h 的 kNovaVersion 保持一致）。
  static let novaVersion = "1.0.6"
  /// 打包工具顺手带进来的，忽略。
  static let ignored: Set<String> = [".DS_Store", "__MACOSX"]
  /// 不能用作插件 id：全拼是 Nova 自己的输入方式。
  static let reservedIDs: Set<String> = ["quanpin"]
  static let auxCoverage = 0.99

  var manifest = NovaManifest()
  var errors = [String]()
  var warnings = [String]()

  static func matches(_ re: NSRegularExpression, _ s: String) -> Bool {
    re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
  }

  static func sha256(_ data: Data) -> String { NovaSHA256.hex(data) }

  static func versionTuple(_ v: String) -> [Int] {
    var out = [Int]()
    var digits = ""
    for b in v.utf8 {
      if b >= 0x30 && b <= 0x39 {
        digits.append(Character(UnicodeScalar(b)))
      } else if !digits.isEmpty {
        if let n = Int(digits) { out.append(n) }
        digits.removeAll(keepingCapacity: true)
      }
    }
    if !digits.isEmpty, let n = Int(digits) { out.append(n) }
    return out
  }

  static func lines(_ data: Data, _ name: String, _ errors: inout [String]) -> [String] {
    guard var text = String(data: data, encoding: .utf8) else {
      errors.append("\(name) 不是 UTF-8")
      return []
    }
    if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
    var lines = text.components(separatedBy: "\n")
    if lines.last == "" { lines.removeLast() }
    return lines.map { $0.hasSuffix("\r") ? String($0.dropLast()) : $0 }
  }

  /// files：插件里除 manifest.yaml 以外的文件。syllables：nova_quanpin.txt 的「音节 → 自然码编码」。
  init(files: [String: Data], manifestText: String, folderName: String? = nil,
       syllables: [String: String]?, base: NovaBaseChars?, novaVersion: String = NovaPluginCheck.novaVersion) {
    let (m, parseErrors) = NovaManifest.parse(manifestText)
    manifest = m
    errors = parseErrors
    for key in Self.required where !m.keys.contains(key) || (key != "files" && (m[key] ?? "").isEmpty) {
      errors.append("manifest 缺少 \(key)")
    }
    let id = m["id"] ?? ""
    if !id.isEmpty && !Self.matches(Self.idPattern, id) { errors.append("id 只能用小写字母、数字、- 和 _：\(id)") }
    if Self.reservedIDs.contains(id) { errors.append("id 不能是 \(id)（Nova 保留）") }
    if let folderName, !id.isEmpty, folderName != id { errors.append("文件夹名 \(folderName) 和 id \(id) 不一致") }
    let type = m["type"] ?? ""
    if !Self.types.contains(type) {
      errors.append("type 只能是 shuangpin | aux | table | dict | theme | keymap | phrase | hook | algebra | model | punct")
    } else {
      let allowedKeys = Self.commonManifestKeys.union(Self.typeManifestKeys[type] ?? [])
      for k in m.keys where !allowedKeys.contains(k) && (m.scalars[k] != nil || m.lists[k] != nil || m.maps[k] != nil) {
        errors.append("manifest 含有未知字段：\(k)")
      }
    }
    if m.keys.contains("api_version") {
      let av = m["api_version"] ?? ""
      if av != "1" && av != "2" {
        errors.append("api_version 应为 1 或 2，现在是 \(av)")
      }
    }
    if type == "hook" {
      if m.keys.contains("priority") {
        let pr = m["priority"] ?? ""
        let prBytes = Array(pr.utf8)
        let prOK: Bool = {
          if prBytes == [0x30] { return true }
          guard !prBytes.isEmpty else { return false }
          let idx = prBytes[0] == 0x2D ? 1 : 0
          let digits = prBytes.count - idx
          guard digits >= 1 && digits <= 4 else { return false }
          guard prBytes[idx] >= 0x31 && prBytes[idx] <= 0x39 else { return false }
          for i in (idx + 1)..<prBytes.count {
            if prBytes[i] < 0x30 || prBytes[i] > 0x39 { return false }
          }
          guard let v = Int(pr) else { return false }
          return v >= -1000 && v <= 1000
        }()
        if !prOK {
          errors.append("priority 应为 -1000 到 1000 的整数，现在是 \(pr)")
        }
      }
      if m.keys.contains("hook_point") {
        if m.maps["hook_point"] != nil {
          errors.append("hook_point 应为列表或逗号分隔字符串")
        } else {
          let items: [String] = m.lists["hook_point"] ?? (m["hook_point"] ?? "").split(separator: ",").map { NovaManifest.asciiTrim($0) }.filter { !$0.isEmpty }
          for item in items where !Self.allowedHookPoints.contains(item) {
            errors.append("hook_point 含有无效回调：\(item)")
          }
        }
      }
      if m.keys.contains("capabilities") {
        if m.maps["capabilities"] != nil {
          errors.append("capabilities 应为列表或逗号分隔字符串")
        } else {
          let items: [String] = m.lists["capabilities"] ?? (m["capabilities"] ?? "").split(separator: ",").map { NovaManifest.asciiTrim($0) }.filter { !$0.isEmpty }
          for item in items where !Self.allowedCapabilities.contains(item) {
            errors.append("capabilities 含有未知能力：\(item)")
          }
        }
      }
    }
    if type == "algebra", m.keys.contains("mode") {
      let mode = m["mode"] ?? ""
      if mode != "append" && mode != "replace" {
        errors.append("mode 只能是 append 或 replace，现在是 \(mode)")
      }
    }
    if type == "theme", m.keys.contains("appearance") {
      let av = m["appearance"] ?? ""
      if av != "light" && av != "dark" {
        errors.append("appearance 只能是 light 或 dark，现在是 \(av)")
      }
    }
    if let minNova = m["min_nova"], Self.versionTuple(novaVersion).lexicographicallyPrecedes(Self.versionTuple(minNova)) {
      errors.append("要 Nova \(minNova) 以上")
    }
    for name in files.keys.sorted() {
      if !Self.matches(Self.filePattern, name) {
        errors.append("文件名 \(name) 不合规（不能有子文件夹）")
      } else if Self.isWinReservedName(name) {
        errors.append("文件名 \(name) 是 Windows 保留设备名，跨平台插件不能使用")
      }
    }
    checkFiles(files)
    checkSettings()
    if let need = Self.needs[type] {
      if let data = files[need] {
        if type == "shuangpin" { checkShuangpin(data, syllables) }
        else if type == "aux" { checkAux(data, base) }
        else if type == "table" { checkTable(data) }
        else if type == "dict" { checkDict(data, syllables) }
        else if type == "theme" { checkTheme(data) }
        else if type == "keymap" { checkKeymap(data) }
        else if type == "phrase" { checkPhrase(data) }
        else if type == "hook" { checkHook(data) }
        else if type == "algebra" { checkAlgebra(data) }
        else if type == "model" { checkModel(data) }
        else if type == "punct" { checkPunct(data) }
      } else {
        errors.append("\(type) 插件要有 \(need)")
      }
    }
  }

  private mutating func checkFiles(_ files: [String: Data]) {
    guard let listed = manifest.maps["files"] else {
      errors.append("files 应是「文件名: SHA-256」的映射")
      return
    }
    let type = manifest["type"] ?? ""
    for name in files.keys.sorted() {
      let data = files[name]!
      let ext = (name as NSString).pathExtension.lowercased()
      if Self.forbidden.contains(ext) && !(type == "hook" && name == "hook.lua") {
        errors.append("\(name)：插件只能带数据，不能带脚本或可执行文件")
      } else if Self.modelOnlyExtensions.contains(ext) && type != "model" {
        errors.append("\(name)：只有模型插件可以带 .\(ext) 文件")
      } else if let hash = listed[name] {
        if hash.lowercased() != Self.sha256(data) { errors.append("\(name) 的 SHA-256 和 manifest 不符") }
      } else {
        errors.append("\(name) 不在 manifest 的 files 里")
      }
      if name == "README.md" {
        if data.count > Self.readmeMaxBytes {
          errors.append("README.md 太大（不能超过 256 KB）")
        } else if String(data: data, encoding: .utf8) == nil {
          errors.append("README.md 不是 UTF-8")
        }
      }
    }
    for name in listed.keys.sorted() where files[name] == nil {
      errors.append("manifest 的 files 里有 \(name)，但插件里没有这个文件")
    }
  }

  private mutating func checkShuangpin(_ data: Data, _ syllables: [String: String]?) {
    var semicolon = false
    switch manifest["semicolon"] ?? "false" {
    case "true": semicolon = true
    case "false": break
    case let other: errors.append("semicolon 只能是 true 或 false，现在是 \(other)")
    }
    if manifest.keys.contains("keymap") && manifest.maps["keymap"] == nil { errors.append("keymap 应是映射") }
    var unreachable = [String]()
    if manifest.keys.contains("unreachable") {
      if let list = manifest.lists["unreachable"] { unreachable = list } else { errors.append("unreachable 应是列表") }
    }
    var table = [String: String]()
    var usesSemicolon = false
    let keyChars = Set("abcdefghijklmnopqrstuvwxyz;")
    for (index, line) in Self.lines(data, "keys.tsv", &errors).enumerated() {
      let n = index + 1
      let parts = line.components(separatedBy: "\t")
      guard parts.count == 2 else {
        errors.append("keys.tsv 第 \(n) 行：应为「两个键<Tab>音节」")
        continue
      }
      let keys = parts[0], syllable = parts[1]
      guard keys.count == 2, keys.allSatisfy({ keyChars.contains($0) }) else {
        errors.append("keys.tsv 第 \(n) 行：键只能是两个 a–z 或 ;，现在是 \(keys)")
        continue
      }
      if keys.first == ";" {
        errors.append("keys.tsv 第 \(n) 行：\(keys) 和 Nova 保留的键冲突（; 开头是选第一个候选）")
        continue
      }
      if keys.last == ";" {
        usesSemicolon = true
        if !semicolon { errors.append("keys.tsv 第 \(n) 行：用到了 ; 键，manifest 里要写 semicolon: true") }
      }
      if let syllables, syllables[syllable] == nil {
        errors.append("keys.tsv 第 \(n) 行：\(syllable) 不是 Nova 的音节（ü 写成 v）")
        continue
      }
      if let old = table[keys] {
        errors.append("keys.tsv 第 \(n) 行：\(keys) 重复（已经是 \(old)）")
        continue
      }
      table[keys] = syllable
    }
    if semicolon && !usesSemicolon { errors.append("semicolon: true，但 keys.tsv 里没有用到 ; 键") }
    guard let syllables else {
      warnings.append("没有音节表，没查覆盖")
      return
    }
    // 覆盖：Nova 内部的每个自然码编码都要打得出。lo 和 luo 在自然码里都是 lo，有一个就行。
    let reached = Set(table.values.compactMap { syllables[$0] })
    let missing = syllables.keys.filter { !reached.contains(syllables[$0]!) }.sorted()
    for s in unreachable {
      if syllables[s] == nil {
        errors.append("unreachable 里的 \(s) 不是 Nova 的音节")
      } else if !missing.contains(s) {
        errors.append("unreachable 里的 \(s) 其实打得出，删掉它")
      }
    }
    let really = missing.filter { !unreachable.contains($0) }
    if !really.isEmpty { errors.append("打不出这些音节：\(really.joined(separator: " "))") }
    let declared = missing.filter { unreachable.contains($0) }
    if !declared.isEmpty { warnings.append("方案本身分不开、打不出的音节：\(declared.joined(separator: " "))") }
  }

  private mutating func checkAux(_ data: Data, _ base: NovaBaseChars?) {
    var table = Set<UInt32>()
    let letters = Set("abcdefghijklmnopqrstuvwxyz")
    for (index, line) in Self.lines(data, "codes.tsv", &errors).enumerated() {
      let n = index + 1
      let parts = line.components(separatedBy: "\t")
      guard parts.count == 2, parts[0].unicodeScalars.count == 1, let ch = parts[0].unicodeScalars.first else {
        errors.append("codes.tsv 第 \(n) 行：应为「一个字<Tab>辅助码[,辅助码…]」")
        continue
      }
      let bad = parts[1].components(separatedBy: ",").filter { $0.count != 2 || !$0.allSatisfy { letters.contains($0) } }
      if !bad.isEmpty {
        errors.append("codes.tsv 第 \(n) 行：辅助码要是两个小写字母，\(bad.joined(separator: ",")) 不是")
        continue
      }
      if !table.insert(ch.value).inserted { errors.append("codes.tsv 第 \(n) 行：\(parts[0]) 重复") }
    }
    guard let base else {
      warnings.append("没有词条表，没查覆盖率")
      return
    }
    let total = base.occurrences.values.reduce(0, +)
    let covered = base.occurrences.reduce(0) { $0 + (table.contains($1.key) ? $1.value : 0) }
    let share = total > 0 ? Double(covered) / Double(total) : 0
    let percent = String(format: "%.2f%%", share * 100)
    if share < Self.auxCoverage {
      errors.append("只覆盖词库里 \(percent) 的字（要 99% 以上）")
    } else {
      warnings.append("覆盖词库里 \(percent) 的字")
    }
    let top = base.frequency.filter { !table.contains($0.key) }
      .sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
      .prefix(20).compactMap { Unicode.Scalar($0.key).map { String(Character($0)) } }
    if !top.isEmpty { warnings.append("缺码的常用字：\(top.joined())") }
  }

  private mutating func checkTable(_ data: Data) {
    let maxLenRaw = manifest["max_code_len"] ?? "4"
    let maxLen: Int
    // 与 novaplugin.py / NovaPlugins.h 一致：只接受单个数字字符 1–6（拒绝 04、+4 等写法）。
    if maxLenRaw.utf8.count == 1, let v = Int(maxLenRaw), v >= 1, v <= 6 {
      maxLen = v
    } else {
      errors.append("max_code_len 应为 1–6 的整数，现在是 \(maxLenRaw)")
      maxLen = 4
    }
    var alphabet = manifest["alphabet"] ?? "abcdefghijklmnopqrstuvwxy"
    if alphabet.isEmpty || !alphabet.allSatisfy({ $0 >= "a" && $0 <= "z" }) {
      errors.append("alphabet 应为非空小写字母，现在是 \(alphabet)")
      alphabet = "abcdefghijklmnopqrstuvwxy"
    }
    let alphaBytes = Set(alphabet.utf8)
    let delimiter = manifest["delimiter"] ?? ";"
    // 空字符串同样报错（与 Python / C++ 一致）。
    let delimBytes = Array(delimiter.utf8)
    if delimBytes.count != 1 || alphaBytes.contains(delimBytes[0]) || delimBytes[0] < 33 || delimBytes[0] > 126 {
      errors.append("delimiter 应为不在 alphabet 里的单个 ASCII 符号，现在是 \(delimiter)")
    }
    var count = 0
    var badLines = 0
    for (index, line) in Self.lines(data, "table.tsv", &errors).enumerated() where !line.isEmpty {
      let n = index + 1
      let parts = line.components(separatedBy: "\t")
      guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else {
        badLines += 1
        if badLines <= 5 { errors.append("table.tsv 第 \(n) 行：应为「编码<Tab>字词」") }
        continue
      }
      let code = parts[0]
      if code.utf8.count > maxLen || !code.utf8.allSatisfy({ alphaBytes.contains($0) }) {
        badLines += 1
        if badLines <= 5 { errors.append("table.tsv 第 \(n) 行：编码 \(code) 超出长度或字母表") }
        continue
      }
      count += 1
    }
    if badLines > 5 { errors.append("table.tsv 另有 \(badLines - 5) 行格式不对") }
    if count < 100 { errors.append("table.tsv 词条太少（\(count) 条，至少 100 条）") }
  }

  private mutating func checkDict(_ data: Data, _ syllables: [String: String]?) {
    var lang = "zh"
    if manifest.keys.contains("lang") {
      if let raw = manifest.scalars["lang"], raw == "zh" || raw == "en" {
        lang = raw
      } else {
        errors.append("lang 只能是 zh 或 en")
      }
    }
    var count = 0
    var badLines = 0
    var unknownSyl = 0
    for (index, line) in Self.lines(data, "words.tsv", &errors).enumerated() where !line.isEmpty && !line.hasPrefix("#") {
      let n = index + 1
      let parts = line.components(separatedBy: "\t")
      if lang == "en" {
        guard (parts.count == 1 || parts.count == 2), !parts[0].isEmpty else {
          badLines += 1
          if badLines <= 5 { errors.append("words.tsv 第 \(n) 行：英文词库应为「单词[<Tab>权重]」") }
          continue
        }
        let w = parts[0]
        let bytes = Array(w.utf8)
        let firstOK = !bytes.isEmpty && ((bytes[0] >= 0x41 && bytes[0] <= 0x5A) || (bytes[0] >= 0x61 && bytes[0] <= 0x7A))
        let restOK = bytes.count <= 64 && bytes.allSatisfy { b in
          (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) || (b >= 0x30 && b <= 0x39) || b == 0x27 || b == 0x2E || b == 0x2D
        }
        if !firstOK || !restOK {
          badLines += 1
          if badLines <= 5 { errors.append("words.tsv 第 \(n) 行：英文词条格式不对：\(w)") }
          continue
        }
        if parts.count == 2, !parts[1].isEmpty, !parts[1].utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) {
          badLines += 1
          if badLines <= 5 { errors.append("words.tsv 第 \(n) 行：权重应为非负整数，现在是 \(parts[1])") }
          continue
        }
        count += 1
        continue
      }
      guard (parts.count == 2 || parts.count == 3), !parts[0].isEmpty, !parts[1].isEmpty else {
        badLines += 1
        if badLines <= 5 { errors.append("words.tsv 第 \(n) 行：应为「词<Tab>空格分隔拼音[<Tab>权重]」") }
        continue
      }
      if parts.count == 3, !parts[2].isEmpty, !parts[2].utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) {
        badLines += 1
        if badLines <= 5 { errors.append("words.tsv 第 \(n) 行：权重应为非负整数，现在是 \(parts[2])") }
        continue
      }
      let word = parts[0]
      let syls = parts[1].split(separator: " ", omittingEmptySubsequences: false)
      if syls.isEmpty || syls.contains(where: { $0.isEmpty || !$0.utf8.allSatisfy({ $0 >= 0x61 && $0 <= 0x7a }) }) {
        badLines += 1
        if badLines <= 5 { errors.append("words.tsv 第 \(n) 行：拼音应为空格分隔的小写字母，现在是 \(parts[1])") }
        continue
      }
      // 按 Unicode 码点计字数（与 Python len() / C++ 一致），不按字素簇。
      let wordLen = word.unicodeScalars.count
      if syls.count != wordLen {
        badLines += 1
        if badLines <= 5 { errors.append("words.tsv 第 \(n) 行：字数（\(wordLen)）和音节数（\(syls.count)）不符：\(word)") }
        continue
      }
      if let syllables, syls.contains(where: { syllables[String($0)] == nil }) { unknownSyl += 1 }
      count += 1
    }
    if badLines > 5 { errors.append("words.tsv 另有 \(badLines - 5) 行格式不对") }
    if count == 0 { errors.append("words.tsv 没有有效词条") }
    if unknownSyl > 0 { warnings.append("有 \(unknownSyl) 条含非标准音节，加载时会跳过") }
  }

  private mutating func checkTheme(_ data: Data) {
    let before = errors.count
    let lines = Self.lines(data, "theme.yaml", &errors)
    if errors.count > before { return }
    var hasContent = false
    var hasName = false
    var section = ""
    var badFields = [String]()
    for line in lines {
      let raw = NovaManifest.stripComment(line)
      let s = NovaManifest.asciiTrim(raw)
      if s.isEmpty { continue }
      hasContent = true
      let indent = raw.prefix(while: { $0 == " " }).count
      guard let colon = s.firstIndex(of: ":") else { continue }
      let key = NovaManifest.scalar(s[..<colon])
      let val = NovaManifest.asciiTrim(s[s.index(after: colon)...])
      if indent == 0 {
        if key == "name" { hasName = true }
        if key == "appearance" {
          let av = NovaManifest.scalar(val[...])
          if av != "light" && av != "dark" {
            errors.append("theme.yaml 的 appearance 只能是 light 或 dark，现在是 \(av)")
          }
        }
        if !Self.themeTopKeys.contains(key) {
          badFields.append(key)
          section = ""
        } else if Self.themeSectionKeys[key] != nil && val.isEmpty {
          section = key
        } else {
          section = ""
        }
      } else if let allowed = Self.themeSectionKeys[section] {
        if !allowed.contains(key) {
          badFields.append("\(section)/\(key)")
        }
      }
    }
    if !hasContent {
      errors.append("theme.yaml 为空")
      return
    }
    if !hasName { errors.append("theme.yaml 缺少 name:") }
    for f in badFields.prefix(5) { errors.append("theme.yaml 含有未知字段：\(f)") }
    if badFields.count > 5 { errors.append("theme.yaml 另有 \(badFields.count - 5) 个未知字段") }
  }

  private mutating func checkPunct(_ data: Data) {
    let before = errors.count
    let lines = Self.lines(data, "symbols.yaml", &errors)
    if errors.count > before { return }
    var count = 0
    var bad = 0
    for line in lines {
      let raw = NovaManifest.stripComment(line)
      let s = NovaManifest.asciiTrim(raw)
      if s.isEmpty { continue }
      let indent = raw.prefix(while: { $0 == " " }).count
      if indent > 0 { continue }
      guard let colon = s.firstIndex(of: ":") else { continue }
      let k = NovaManifest.scalar(s[..<colon])
      let kb = Array(k.utf8)
      let validKey = kb.count >= 2 && kb.count <= 17 && kb[0] == 0x2F && kb.dropFirst().allSatisfy { $0 >= 0x61 && $0 <= 0x7A }
      if !validKey {
        bad += 1
        if bad <= 5 { errors.append("symbols.yaml 键名必须以 / 加小写字母开头：\(k)") }
        continue
      }
      if kb[1] == 0x6F || kb[1] == 0x75 {
        bad += 1
        if bad <= 5 { errors.append("symbols.yaml 键名不能以 /o 或 /u 开头：\(k)") }
        continue
      }
      count += 1
    }
    if count == 0 && bad == 0 {
      errors.append("symbols.yaml 为空")
    }
  }

  private static func asciiLower(_ s: String) -> String {
    String(decoding: s.utf8.map { ($0 >= 0x41 && $0 <= 0x5A) ? ($0 + 0x20) : $0 }, as: UTF8.self)
  }

  private static func isValidKeymapStep(_ act: String, hasStep: Bool, step: Substring) -> Bool {
    if act == "select_num" {
      guard hasStep, step.utf8.count == 1, let b = step.utf8.first else { return false }
      return b >= 0x31 && b <= 0x39
    }
    if keymapDirectionalActions.contains(act) {
      return !hasStep || step == "1" || step == "-1"
    }
    return !hasStep
  }

  private mutating func checkKeymap(_ data: Data) {
    let before = errors.count
    let lines = Self.lines(data, "keys.yaml", &errors)
    if errors.count > before { return }
    var hasContent = false
    var inBindings = false
    for (index, line) in lines.enumerated() {
      let n = index + 1
      let raw = NovaManifest.stripComment(line)
      let s = NovaManifest.asciiTrim(raw)
      if s.isEmpty { continue }
      hasContent = true
      let lead = raw.prefix { $0 == " " || $0 == "\t" }
      if lead.contains("\t") {
        errors.append("keys.yaml 第 \(n) 行：缩进不能用 Tab")
        continue
      }
      let indent = lead.count
      guard let colon = s.firstIndex(of: ":") else { continue }
      let key = NovaManifest.scalar(s[..<colon])
      let valSub = s[s.index(after: colon)...]
      let valRaw = NovaManifest.asciiTrim(valSub)
      let val = NovaManifest.scalar(valSub)
      if indent == 0 {
        inBindings = (key == "bindings" && valRaw.isEmpty)
      } else if inBindings {
        let spec = NovaManifest.asciiTrim(key)
        if spec.isEmpty {
          errors.append("keys.yaml 第 \(n) 行：无法识别的按键：\(key)")
        } else {
          let parts: [Substring] = (spec == "+") ? [spec[...]] : spec.split(separator: "+", omittingEmptySubsequences: false)
          var hasCtrl = false
          var hasAlt = false
          var modOK = true
          if parts.count > 1 {
            for part in parts.dropLast() {
              let mod = Self.asciiLower(NovaManifest.asciiTrim(part))
              if mod == "ctrl" || mod == "control" {
                hasCtrl = true
              } else if mod == "alt" || mod == "option" || mod == "opt" || mod == "meta" {
                hasAlt = true
              } else if mod == "shift" {
              } else {
                errors.append("keys.yaml 第 \(n) 行：未知修饰键 \(mod)（\(key)）")
                modOK = false
                break
              }
            }
          }
          if modOK {
            let keyPart = NovaManifest.asciiTrim(parts.last!)
            let kl = Self.asciiLower(keyPart)
            let isNoMod = Self.keymapNoModKeys.contains(kl)
            let kb = Array(keyPart.utf8)
            let isModReq = Self.keymapModRequiredKeys.contains(kl) || (kb.count == 1 && kb[0] >= 0x21 && kb[0] <= 0x7E)
            if !isNoMod && !isModReq {
              errors.append("keys.yaml 第 \(n) 行：无法识别的按键：\(key)")
            } else if isModReq && !(hasCtrl || hasAlt) {
              errors.append("keys.yaml 第 \(n) 行：按键 \(key) 必须搭配 ctrl 或 alt 修饰键")
            }
          }
        }
        let vColon = val.firstIndex(of: ":")
        let hasStep = vColon != nil
        let act = vColon.map { String(val[..<$0]) } ?? val
        let step = vColon.map { val[val.index(after: $0)...] } ?? val[val.endIndex...]
        if !Self.keymapActions.contains(act) {
          errors.append("keys.yaml 第 \(n) 行：未知动作：\(act)")
        } else if !Self.isValidKeymapStep(act, hasStep: hasStep, step: step) {
          errors.append("keys.yaml 第 \(n) 行：动作 \(act) 的参数不合法：\(val)")
        }
      }
    }
    if !hasContent {
      errors.append("keys.yaml 为空")
    }
  }

  private mutating func checkPhrase(_ data: Data) {
    var count = 0
    var badLines = 0
    for (index, line) in Self.lines(data, "phrases.tsv", &errors).enumerated() where !line.isEmpty && !line.hasPrefix("#") {
      let n = index + 1
      let parts = line.components(separatedBy: "\t")
      guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else {
        badLines += 1
        if badLines <= 5 { errors.append("phrases.tsv 第 \(n) 行：应为「短语<Tab>编码」") }
        continue
      }
      let code = parts[1]
      if !code.utf8.allSatisfy({ $0 >= 0x61 && $0 <= 0x7a }) {
        badLines += 1
        if badLines <= 5 { errors.append("phrases.tsv 第 \(n) 行：编码应为小写英文字母，现在是 \(code)") }
        continue
      }
      count += 1
    }
    if badLines > 5 { errors.append("phrases.tsv 另有 \(badLines - 5) 行格式不对") }
    if count == 0 { errors.append("phrases.tsv 没有有效词条") }
  }

  private mutating func checkAlgebra(_ data: Data) {
    var count = 0
    var badLines = 0
    for (index, line) in Self.lines(data, "rules.tsv", &errors).enumerated() where !line.isEmpty && !line.hasPrefix("#") {
      let n = index + 1
      let parts = line.components(separatedBy: "\t")
      guard (parts.count == 3 || parts.count == 4), !parts[0].isEmpty, !parts[1].isEmpty, !parts[2].isEmpty else {
        badLines += 1
        if badLines <= 5 { errors.append("rules.tsv 第 \(n) 行：应为「类型<Tab>原拼写<Tab>目标拼写[<Tab>代价]」") }
        continue
      }
      let kind = parts[0], src = parts[1], dst = parts[2]
      if kind != "initial" && kind != "final" && kind != "syllable" {
        badLines += 1
        if badLines <= 5 { errors.append("rules.tsv 第 \(n) 行：类型应为 initial、final 或 syllable，现在是 \(kind)") }
        continue
      }
      let isLowerASCII: (String) -> Bool = { s in !s.isEmpty && s.utf8.allSatisfy { $0 >= 0x61 && $0 <= 0x7a } }
      if !isLowerASCII(src) || !isLowerASCII(dst) {
        badLines += 1
        if badLines <= 5 { errors.append("rules.tsv 第 \(n) 行：拼写应为小写英文字母，现在是 \(src) -> \(dst)") }
        continue
      }
      if parts.count == 4 && !parts[3].isEmpty {
        let costStr = parts[3]
        var dots = 0
        var numOK = !costStr.isEmpty && costStr.first != "." && costStr.last != "."
        for b in costStr.utf8 {
          if b == 0x2E { dots += 1; if dots > 1 { numOK = false; break } }
          else if b < 0x30 || b > 0x39 { numOK = false; break }
        }
        if !numOK || (Double(costStr) ?? 0) <= 0 {
          badLines += 1
          if badLines <= 5 { errors.append("rules.tsv 第 \(n) 行：代价应为正数，现在是 \(costStr)") }
          continue
        }
      }
      count += 1
    }
    if badLines > 5 { errors.append("rules.tsv 另有 \(badLines - 5) 行格式不对") }
    if count == 0 { errors.append("rules.tsv 没有有效规则") }
  }

  private static func stripLuaCommentsAndStrings(_ text: String) -> String {
    let b = Array(text.utf8)
    let n = b.count
    var out = [UInt8]()
    out.reserveCapacity(n)
    var i = 0
    while i < n {
      let c = b[i]
      if c == 0x2D, i + 1 < n, b[i + 1] == 0x2D {  // --
        let j = i + 2
        if j < n, b[j] == 0x5B {  // [
          var k = j + 1
          while k < n && b[k] == 0x3D { k += 1 }  // =
          if k < n && b[k] == 0x5B {
            let eq = k - (j + 1)
            i = k + 1
            while i < n {
              if b[i] == 0x5D {  // ]
                var m = i + 1
                while m < n && m - (i + 1) < eq && b[m] == 0x3D { m += 1 }
                if m - (i + 1) == eq && m < n && b[m] == 0x5D {
                  i = m + 1
                  break
                }
              }
              i += 1
            }
            out.append(0x20)
            continue
          }
        }
        i += 2
        while i < n && b[i] != 0x0A { i += 1 }
        out.append(0x20)
      } else if c == 0x5B {  // [
        var k = i + 1
        while k < n && b[k] == 0x3D { k += 1 }
        if k < n && b[k] == 0x5B {
          let eq = k - (i + 1)
          i = k + 1
          while i < n {
            if b[i] == 0x5D {
              var m = i + 1
              while m < n && m - (i + 1) < eq && b[m] == 0x3D { m += 1 }
              if m - (i + 1) == eq && m < n && b[m] == 0x5D {
                i = m + 1
                break
              }
            }
            i += 1
          }
          out.append(0x20)
          continue
        }
        out.append(c)
        i += 1
      } else if c == 0x22 || c == 0x27 {  // " or '
        let q = c
        i += 1
        while i < n {
          if b[i] == 0x5C {  // backslash
            i += 2
          } else if b[i] == q {
            i += 1
            break
          } else {
            i += 1
          }
        }
        out.append(0x20)
      } else {
        out.append(c)
        i += 1
      }
    }
    return String(decoding: out, as: UTF8.self)
  }

  private static let bannedHookPatterns: [(String, NSRegularExpression)] = [
    ("os.", try! NSRegularExpression(pattern: "(?<![A-Za-z0-9_])os\\s*\\.")),
    ("io.", try! NSRegularExpression(pattern: "(?<![A-Za-z0-9_])io\\s*\\.")),
    ("package.", try! NSRegularExpression(pattern: "(?<![A-Za-z0-9_])package\\s*\\.")),
    ("require(", try! NSRegularExpression(pattern: "(?<![A-Za-z0-9_])require\\s*\\(")),
    ("dofile(", try! NSRegularExpression(pattern: "(?<![A-Za-z0-9_])dofile\\s*\\(")),
    ("loadfile(", try! NSRegularExpression(pattern: "(?<![A-Za-z0-9_])loadfile\\s*\\(")),
    ("debug.", try! NSRegularExpression(pattern: "(?<![A-Za-z0-9_])debug\\s*\\.")),
  ]

  private mutating func checkHook(_ data: Data) {
    guard var text = String(data: data, encoding: .utf8) else {
      errors.append("hook.lua 不是 UTF-8")
      return
    }
    if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
    let stripped = Self.stripLuaCommentsAndStrings(text)
    if stripped.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      errors.append("hook.lua 为空")
      return
    }
    for (label, re) in Self.bannedHookPatterns where Self.matches(re, stripped) {
      errors.append("hook.lua 禁止使用沙盒外全局符号：\(label)")
    }
  }

  private static let settingKeyPattern = try! NSRegularExpression(pattern: "^[A-Za-z0-9_]{1,64}$")
  private static let finiteNumPattern = try! NSRegularExpression(pattern: "^-?[0-9]+(\\.[0-9]+)?$")

  fileprivate static func parseFiniteNumber(_ s: String?) -> Double? {
    guard let s, !s.isEmpty, matches(finiteNumPattern, s) else { return nil }
    return Double(s)
  }

  private mutating func checkSettings() {
    guard manifest.keys.contains("settings") else { return }
    guard let raw = manifest.maps["settings"], !raw.isEmpty else {
      errors.append("settings 应为非空映射")
      return
    }
    let orderedKeys = manifest.mapKeys["settings"] ?? raw.keys.sorted()
    for key in orderedKeys {
      guard let rawSpec = raw[key] else { continue }
      guard Self.matches(Self.settingKeyPattern, key) else {
        errors.append("settings 的键只能用字母、数字和 _：\(key)")
        continue
      }
      guard let spec = NovaManifest.inlineMap(rawSpec) else {
        errors.append("settings.\(key) 应为 {...} 映射")
        continue
      }
      let stype = spec["type"] ?? ""
      guard stype == "bool" || stype == "slider" || stype == "select" else {
        errors.append("settings.\(key) 的 type 只能是 bool、slider 或 select，现在是 \(stype)")
        continue
      }
      let label = spec["label"] ?? ""
      if label.isEmpty {
        errors.append("settings.\(key) 缺少 label")
      }
      if stype == "bool" {
        let dval = spec["default"] ?? ""
        if dval != "true" && dval != "false" {
          errors.append("settings.\(key) 的 default 只能是 true 或 false，现在是 \(dval)")
        }
      } else if stype == "slider" {
        let vmin = Self.parseFiniteNumber(spec["min"])
        let vmax = Self.parseFiniteNumber(spec["max"])
        let vdef = Self.parseFiniteNumber(spec["default"])
        if vmin == nil || vmax == nil || vdef == nil || !(vmin! < vmax!) || vdef! < vmin! || vdef! > vmax! {
          errors.append("settings.\(key) 的 min、max、default 应为有效数字且满足 min <= default <= max")
        }
        let stepRaw = spec["step"] ?? ""
        if !stepRaw.isEmpty {
          if let vstep = Self.parseFiniteNumber(stepRaw), vstep > 0 {
          } else {
            errors.append("settings.\(key) 的 step 应为正数，现在是 \(stepRaw)")
          }
        }
      } else if stype == "select" {
        let optsRaw = spec["options"] ?? ""
        var seenVals = Set<String>()
        var ok = !optsRaw.isEmpty
        if ok {
          for item in optsRaw.split(separator: "|", omittingEmptySubsequences: false) {
            guard let colon = item.firstIndex(of: ":") else { ok = false; break }
            let ov = NovaManifest.asciiTrim(item[..<colon])
            let ot = NovaManifest.asciiTrim(item[item.index(after: colon)...])
            if ov.isEmpty || ot.isEmpty || seenVals.contains(ov) { ok = false; break }
            seenVals.insert(ov)
          }
        }
        if !ok {
          errors.append("settings.\(key) 的 options 应为「值:名称|值:名称」")
        } else {
          let dval = spec["default"] ?? ""
          if !seenVals.contains(dval) {
            errors.append("settings.\(key) 的 default 不在 options 里：\(dval)")
          }
        }
      }
    }
  }

  private static func isUnitOpenFloat(_ s: String) -> Bool {
    let parts = s.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { return false }
    guard parts[0].utf8.allSatisfy({ $0 == 0x30 }) else { return false }
    var hasNonZero = false
    for b in parts[1].utf8 {
      if b < 0x30 || b > 0x39 { return false }
      if b != 0x30 { hasNonZero = true }
    }
    return hasNonZero
  }

  private static func isRerankerWeight(_ s: String) -> Bool {
    guard !s.isEmpty else { return false }
    let parts = s.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count == 1 || parts.count == 2 else { return false }
    guard parts.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) }) else { return false }
    guard let v = Double(s), v.isFinite else { return false }
    return v >= 0.0 && v <= 5.0
  }

  private mutating func checkModel(_ data: Data) {
    if data.isEmpty {
      errors.append("model.gguf 为空")
    } else if data.count < 4 || data.prefix(4) != Data([0x47, 0x47, 0x55, 0x46]) {
      errors.append("model.gguf 不是有效的 GGUF 文件（文件头不是 GGUF）")
    }
    if manifest.keys.contains("arch") {
      let arch = manifest["arch"] ?? ""
      if !["gpt2", "llama", "qwen2", "qwen3", "qwen35"].contains(arch) {
        errors.append("arch 只能是 gpt2、llama、qwen2、qwen3 或 qwen35，现在是 \(arch)")
      }
    }
    if manifest.keys.contains("role") {
      let role = manifest["role"] ?? ""
      if role != "primary" && role != "reranker" {
        errors.append("role 只能是 primary 或 reranker，现在是 \(role)")
      }
    }
    if manifest.keys.contains("tokenizer") {
      let tok = manifest["tokenizer"] ?? ""
      if tok.isEmpty || !Self.matches(Self.filePattern, tok) {
        errors.append("tokenizer 应为插件内的文件名，现在是 \(tok)")
      } else if manifest.maps["files"]?[tok] == nil {
        errors.append("tokenizer 指定的 \(tok) 不在 manifest 的 files 里")
      }
    }
    if manifest.keys.contains("context") {
      let ctx = manifest["context"] ?? ""
      let allDigits = !ctx.isEmpty && ctx.utf8.allSatisfy { $0 >= 0x30 && $0 <= 0x39 }
      let hasNonZero = ctx.utf8.contains { $0 >= 0x31 && $0 <= 0x39 }
      if !allDigits || !hasNonZero {
        errors.append("context 应为正整数，现在是 \(ctx)")
      }
    }
    for key in ["tau", "repick_tau"] where manifest.keys.contains(key) {
      let val = manifest[key] ?? ""
      if !Self.isUnitOpenFloat(val) {
        errors.append("\(key) 应为 0 到 1 之间的小数，现在是 \(val)")
      }
    }
    if manifest.keys.contains("reranker_weight") {
      let val = manifest["reranker_weight"] ?? ""
      if !Self.isRerankerWeight(val) {
        errors.append("reranker_weight 应为 0 到 5 之间的数字，现在是 \(val)")
      }
    }
  }
}

// MARK: - SHA-256

enum NovaSHA256 {
  static func hex(_ data: Data) -> String {
    var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
    data.withUnsafeBytes { _ = CC_SHA256($0.baseAddress, CC_LONG(data.count), &digest) }
    return digest.map { String(format: "%02x", $0) }.joined()
  }
}

// MARK: - 插件

struct NovaPluginSettingOption: Hashable {
  let value: String
  let title: String
}

struct NovaPluginSetting: Hashable {
  let key: String
  let type: String  // "bool" | "slider" | "select"
  let label: String
  let defaultValue: String
  let minValue: Double
  let maxValue: Double
  let step: Double
  let unit: String
  let hint: String
  let options: [NovaPluginSettingOption]

  static func parseAll(from m: NovaManifest) -> [NovaPluginSetting] {
    guard let raw = m.maps["settings"], !raw.isEmpty else { return [] }
    let orderedKeys = m.mapKeys["settings"] ?? raw.keys.sorted()
    var out = [NovaPluginSetting]()
    for key in orderedKeys {
      guard let rawSpec = raw[key], let spec = NovaManifest.inlineMap(rawSpec) else { continue }
      let stype = spec["type"] ?? ""
      let label = spec["label"] ?? ""
      guard !label.isEmpty, stype == "bool" || stype == "slider" || stype == "select" else { continue }
      var options = [NovaPluginSettingOption]()
      if stype == "select", let optsRaw = spec["options"] {
        for item in optsRaw.split(separator: "|", omittingEmptySubsequences: false) {
          guard let colon = item.firstIndex(of: ":") else { continue }
          let ov = item[..<colon].trimmingCharacters(in: .whitespaces)
          let ot = item[item.index(after: colon)...].trimmingCharacters(in: .whitespaces)
          if !ov.isEmpty && !ot.isEmpty {
            options.append(NovaPluginSettingOption(value: ov, title: ot))
          }
        }
      }
      out.append(NovaPluginSetting(
        key: key,
        type: stype,
        label: label,
        defaultValue: spec["default"] ?? "",
        minValue: NovaPluginCheck.parseFiniteNumber(spec["min"]) ?? 0,
        maxValue: NovaPluginCheck.parseFiniteNumber(spec["max"]) ?? 1,
        step: NovaPluginCheck.parseFiniteNumber(spec["step"]) ?? 0,
        unit: spec["unit"] ?? "",
        hint: spec["hint"] ?? "",
        options: options))
    }
    return out
  }
}

struct NovaPlugin: Identifiable, Hashable {
  let id: String
  let type: String
  let name: String
  let version: String
  let author: String
  let license: String
  let homepage: String
  let source: String
  /// 设置里名字后面的一句说明（可选，manifest 的 description）。
  let description: String
  /// 辅助码插件生成词库时写在文件头里的名字（可选，manifest 的 label，没有时用 name）。
  let label: String
  let url: URL
  let builtin: Bool
  /// 可选的插件说明文档（README.md）。
  var readme = ""
  /// 声明式插件设置项（manifest 的 settings:）。
  var settings = [NovaPluginSetting]()
  /// 模型插件元数据（type == "model" 时有效）。
  var modelArch = ""
  var modelRole = "primary"
  var modelTau = ""
  var modelRepickTau = ""
  var modelRerankerWeight = ""
  var modelSizeBytes: Int64 = 0
  var modelEval = ""
  /// 用户插件，id 和某个内置插件相同（盖住了它）。
  var overrides = false
  /// 不能用的原因（文件缺了、改过）。非空时不出现在输入方式、辅助码的选项里。
  var problems = [String]()

  var usable: Bool { problems.isEmpty }
  /// 列表里的唯一键：同 id 的内置、用户插件可能同时列出（用户的有问题时）。
  var key: String { (builtin ? "builtin/" : "user/") + id }
  var typeName: String {
    switch type {
    case "shuangpin": return "双拼方案"
    case "aux": return "辅助码"
    case "table": return "码表方案"
    case "dict": return "词库"
    case "theme": return "外观主题"
    case "keymap": return "按键映射"
    case "phrase": return "短语"
    case "hook": return "功能钩子"
    case "algebra": return "拼写规则"
    case "model": return "语言模型"
    case "punct": return "符号标点"
    default: return type
    }
  }
}

enum NovaPlugins {
  /// 内置插件的排列顺序；其余的（用户导入的）按名字排在后面。
  static let builtinOrder = ["zrm", "flypy", "mspy", "sogou", "aux-zrm", "aux-flypy", "aux-moqi"]

  /// 文件夹里的文件（不含 manifest.yaml）。子文件夹、链接算错误。
  static func readFolder(_ dir: URL) -> (files: [String: Data], manifest: String?, errors: [String]) {
    var files = [String: Data](), errors = [String]()
    let fm = FileManager.default
    let names = (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []
    for name in names.sorted() where !NovaPluginCheck.ignored.contains(name) && name != "manifest.yaml" {
      let url = dir.appendingPathComponent(name)
      let attrs = try? fm.attributesOfItem(atPath: url.path)
      guard attrs?[.type] as? FileAttributeType == .typeRegular else {
        errors.append("\(name)：插件里只能有普通文件，不能有文件夹或链接")
        continue
      }
      if let data = try? Data(contentsOf: url, options: .mappedIfSafe) { files[name] = data } else { errors.append("\(name) 读不出来") }
    }
    let manifestURL = dir.appendingPathComponent("manifest.yaml")
    let attrs = try? fm.attributesOfItem(atPath: manifestURL.path)
    var manifest: String?
    if attrs?[.type] as? FileAttributeType == .typeRegular {
      manifest = (try? Data(contentsOf: manifestURL)).flatMap { String(data: $0, encoding: .utf8) }
    }
    return (files, manifest, errors)
  }

  /// 列出 builtin、user 两个目录下的插件，用户的盖住同 id 的内置。只核对文件和 SHA-256，不查覆盖率。
  /// 1.0.5.5 及更早的辅助码插件用 aux.tsv（Windows 保留设备名，装不上），1.0.6 起统一为 codes.tsv。
  /// 升级用户目录里的旧插件、以及导入旧 .novaplugin 时，在校验前把 aux.tsv 改名为 codes.tsv，
  /// 并把 manifest.yaml 里 files: 下的 aux.tsv 键同步改名（内容与 SHA-256 不变）。
  static func migrateLegacyAux(files: inout [String: Data], manifestText: inout String) -> Bool {
    guard NovaManifest.parse(manifestText).0["type"] == "aux",
          let data = files["aux.tsv"], files["codes.tsv"] == nil else { return false }
    files["codes.tsv"] = data
    files["aux.tsv"] = nil
    let lines = manifestText.components(separatedBy: "\n").map { line -> String in
      let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
      guard trimmed.hasPrefix("aux.tsv:"), trimmed.count < line.count else { return line }
      return String(line.prefix(line.count - trimmed.count)) + "codes.tsv:" + trimmed.dropFirst("aux.tsv:".count)
    }
    manifestText = lines.joined(separator: "\n")
    return true
  }

  static func scan(builtin: URL?, user: URL?, novaVersion: String = NovaPluginCheck.novaVersion) -> [NovaPlugin] {
    var byID = [String: NovaPlugin]()
    for (root, isBuiltin) in [(builtin, true), (user, false)] {
      guard let root, let names = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { continue }
      for name in names.sorted() where !name.hasPrefix(".") {
        let dir = root.appendingPathComponent(name, isDirectory: true)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue else { continue }
        var (files, text, readErrors) = readFolder(dir)
        guard var text else { continue }
        if !isBuiltin, migrateLegacyAux(files: &files, manifestText: &text) {
          let fm = FileManager.default
          let oldURL = dir.appendingPathComponent("aux.tsv"), newURL = dir.appendingPathComponent("codes.tsv")
          if (try? fm.moveItem(at: oldURL, to: newURL)) != nil {
            try? text.write(to: dir.appendingPathComponent("manifest.yaml"), atomically: true, encoding: .utf8)
          }
        }
        let check = NovaPluginCheck(files: files, manifestText: text, folderName: name, syllables: nil, base: nil,
                                    novaVersion: novaVersion)
        let m = check.manifest
        var plugin = NovaPlugin(id: name, type: m["type"] ?? "", name: m["name"] ?? name, version: m["version"] ?? "",
                                author: m["author"] ?? "", license: m["license"] ?? "", homepage: m["homepage"] ?? "",
                                source: m["source"] ?? "", description: m["description"] ?? "",
                                label: m["label"] ?? m["name"] ?? name, url: dir, builtin: isBuiltin)
        if let readmeData = files["README.md"], readmeData.count <= NovaPluginCheck.readmeMaxBytes,
           var readmeText = String(data: readmeData, encoding: .utf8) {
          if readmeText.hasPrefix("\u{FEFF}") { readmeText.removeFirst() }
          plugin.readme = readmeText
        }
        plugin.settings = NovaPluginSetting.parseAll(from: m)
        if plugin.type == "model" {
          plugin.modelArch = m["arch"] ?? "gpt2"
          plugin.modelRole = (m["role"] == "reranker") ? "reranker" : "primary"
          plugin.modelTau = m["tau"] ?? ""
          plugin.modelRepickTau = m["repick_tau"] ?? ""
          plugin.modelRerankerWeight = m["reranker_weight"] ?? ""
          plugin.modelSizeBytes = Int64(files["model.gguf"]?.count ?? 0)
          if let evalMap = m.maps["eval"] {
            var parts = [String]()
            if let d = evalMap["dataset"], !d.isEmpty { parts.append(d) }
            if let e = evalMap["exact"], !e.isEmpty { parts.append("exact \(e)") }
            if let s = evalMap["strict"], !s.isEmpty { parts.append("strict \(s)") }
            plugin.modelEval = parts.joined(separator: " · ")
          }
        }
        plugin.problems = readErrors + check.errors
        if !isBuiltin, let old = byID[name], old.builtin {
          // 内置插件改不了类型：同 id 不同类型的用户插件不用。
          if old.type != plugin.type {
            plugin.problems.append("和内置的「\(old.name)」同 id，类型却不同")
          }
          plugin.overrides = true
          // 有问题的用户插件不盖住内置的，两个都列出来，用户的显示问题。
          if !plugin.usable { byID["user/" + name] = plugin; continue }
        }
        byID[name] = plugin
      }
    }
    return byID.values.sorted { a, b in
      let ia = builtinOrder.firstIndex(of: a.id) ?? Int.max, ib = builtinOrder.firstIndex(of: b.id) ?? Int.max
      if ia != ib { return ia < ib }
      if a.name != b.name { return a.name < b.name }
      if a.id != b.id { return a.id < b.id }
      return a.builtin != b.builtin ? a.builtin : a.key < b.key
    }
  }

  enum ImportError: LocalizedError {
    case invalid([String])
    case failed(String)

    var errorDescription: String? {
      switch self {
      case .invalid(let problems): return problems.joined(separator: "\n")
      case .failed(let message): return message
      }
    }
  }

  /// zip 里的文件名：有 .. 或绝对路径就不解。
  private static func zipEntries(_ url: URL) throws -> [String] {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/zipinfo")
    process.arguments = ["-1", url.path]
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    try process.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else { throw ImportError.failed("不是有效的 .novaplugin（zip）文件") }
    return String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init)
  }

  private static func unzip(_ url: URL, to dir: URL) throws {
    for entry in try zipEntries(url) where entry.hasPrefix("/") || entry.split(separator: "/").contains("..") {
      throw ImportError.invalid(["\(entry)：zip 里的路径不合规"])
    }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
    process.arguments = ["-x", "-k", url.path, dir.path]
    process.standardError = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else { throw ImportError.failed("解不开 \(url.lastPathComponent)") }
  }

  /// 解开后的根：manifest.yaml 在根上；Finder「压缩」出来的 zip 外面多一层同名文件夹，也认。
  private static func pluginRoot(_ dir: URL) -> URL {
    if FileManager.default.fileExists(atPath: dir.appendingPathComponent("manifest.yaml").path) { return dir }
    let names = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
      .filter { !NovaPluginCheck.ignored.contains($0) }
    if names.count == 1 {
      let inner = dir.appendingPathComponent(names[0], isDirectory: true)
      if FileManager.default.fileExists(atPath: inner.appendingPathComponent("manifest.yaml").path) { return inner }
    }
    return dir
  }

  struct StagedImport {
    let id: String
    let type: String
    let name: String
    let author: String
    let license: String
    let modelSizeBytes: Int64
    let manifestText: String
    let files: [String: Data]
    let warnings: [String]
  }

  /// 解压并校验一个插件（.novaplugin、.zip 或文件夹），但不写入 user 目录。
  static func stageImport(from source: URL, builtins: [NovaPlugin], syllables: [String: String]?,
                          base: () -> NovaBaseChars?, novaVersion: String = NovaPluginCheck.novaVersion) throws -> StagedImport {
    let fm = FileManager.default
    let temp = fm.temporaryDirectory.appendingPathComponent("nova-plugin-\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(at: temp, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: temp) }
    var isDir: ObjCBool = false
    guard fm.fileExists(atPath: source.path, isDirectory: &isDir) else { throw ImportError.failed("找不到 \(source.path)") }
    let root: URL
    if isDir.boolValue {
      root = source
    } else {
      try unzip(source, to: temp)
      root = pluginRoot(temp)
    }
    var (files, text, readErrors) = readFolder(root)
    guard var text else { throw ImportError.invalid(readErrors + ["没有 manifest.yaml"]) }
    _ = migrateLegacyAux(files: &files, manifestText: &text)
    let check = NovaPluginCheck(files: files, manifestText: text, syllables: syllables,
                                base: (NovaManifest.parse(text).0["type"] == "aux") ? base() : nil, novaVersion: novaVersion)
    var problems = readErrors + check.errors
    let id = check.manifest["id"] ?? ""
    let type = check.manifest["type"] ?? ""
    if let old = builtins.first(where: { $0.builtin && $0.id == id }), old.type != type {
      problems.append("和内置的「\(old.name)」同 id，类型却不同")
    }
    if !problems.isEmpty { throw ImportError.invalid(problems) }
    return StagedImport(
      id: id,
      type: type,
      name: check.manifest["name"] ?? id,
      author: check.manifest["author"] ?? "",
      license: check.manifest["license"] ?? "",
      modelSizeBytes: Int64(files["model.gguf"]?.count ?? 0),
      manifestText: text,
      files: files,
      warnings: check.warnings
    )
  }

  /// 将通过校验的 StagedImport 写入 user 目录。
  static func commitImport(_ staged: StagedImport, to user: URL,
                           novaVersion: String = NovaPluginCheck.novaVersion) throws -> (NovaPlugin, [String]) {
    let fm = FileManager.default
    // 先写到同一目录下的临时文件夹，再换上去：中途失败不会留下半个插件。
    try fm.createDirectory(at: user, withIntermediateDirectories: true)
    let staging = user.appendingPathComponent(".importing-\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(at: staging, withIntermediateDirectories: true)
    do {
      try Data(staged.manifestText.utf8).write(to: staging.appendingPathComponent("manifest.yaml"))
      for (name, data) in staged.files { try data.write(to: staging.appendingPathComponent(name)) }
      let target = user.appendingPathComponent(staged.id, isDirectory: true)
      if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
      try fm.moveItem(at: staging, to: target)
    } catch {
      try? fm.removeItem(at: staging)
      throw ImportError.failed("写入插件失败：\(error.localizedDescription)")
    }
    let installed = scan(builtin: nil, user: user, novaVersion: novaVersion).first { $0.id == staged.id }
    guard let installed else { throw ImportError.failed("装好后读不出插件 \(staged.id)") }
    return (installed, staged.warnings)
  }

  /// 校验一个插件（.novaplugin、.zip 或文件夹），通过后放进 user 目录。返回装好的插件和提示。
  /// builtins：已有的内置插件（同 id 不同类型的不收）。
  static func importPlugin(from source: URL, user: URL, builtins: [NovaPlugin], syllables: [String: String]?,
                           base: () -> NovaBaseChars?, novaVersion: String = NovaPluginCheck.novaVersion) throws -> (NovaPlugin, [String]) {
    let staged = try stageImport(from: source, builtins: builtins, syllables: syllables, base: base, novaVersion: novaVersion)
    return try commitImport(staged, to: user, novaVersion: novaVersion)
  }

  static func delete(_ plugin: NovaPlugin) throws {
    guard !plugin.builtin else { return }
    try FileManager.default.removeItem(at: plugin.url)
  }

  /// nova_quanpin.txt：音节 → 自然码编码。
  static func loadSyllables(_ url: URL) -> [String: String]? {
    guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
    var out = [String: String]()
    for line in text.split(separator: "\n") where line.hasPrefix("s\t") {
      let f = line.split(separator: "\t", omittingEmptySubsequences: false)
      if f.count >= 3 { out[String(f[1])] = String(f[2]) }
    }
    return out
  }
}

// MARK: - 开关

/// 每个插件一个开关。关了的插件不出现在「输入方式」的选项里，文件照旧留着。
/// 只记用户动过的（UserDefaults 的 NovaPluginsEnabled，id → 开/关）；没动过的：
/// 模型插件（type == "model"）默认关；其余内置插件按 defaultOn，导入的插件默认开（导入时也明确记成开）。
/// 正在用的插件关不掉（NovaPluginStore 管），列表里也总会列出它。
struct NovaPluginSwitches {
  static let key = "NovaPluginsEnabled"
  /// 默认开的内置插件：原来就有的四种双拼和三种辅助码。后加的内置方案默认关，在「插件」页打开。
  static let defaultOn: Set<String> = ["zrm", "flypy", "mspy", "sogou", "aux-zrm", "aux-flypy", "aux-moqi"]

  let defaults: UserDefaults

  var choices: [String: Bool] {
    var out = [String: Bool]()
    for (id, value) in defaults.dictionary(forKey: Self.key) ?? [:] {
      if let on = value as? Bool { out[id] = on }
    }
    return out
  }

  func isEnabled(_ id: String, builtin: Bool, type: String = "") -> Bool {
    if let choice = choices[id] { return choice }
    if type == "model" { return false }
    return builtin ? Self.defaultOn.contains(id) : true
  }

  func set(_ id: String, _ on: Bool) {
    var all = choices
    all[id] = on
    defaults.set(all, forKey: Self.key)
  }

  /// 删掉导入的插件后忘掉它的开关（有同 id 的内置插件时不动：开关归内置的）。
  func forget(_ id: String) {
    var all = choices
    all[id] = nil
    defaults.set(all, forKey: Self.key)
  }
}

// MARK: - 升级迁移

enum NovaPluginMigration {
  static let doneKey = "NovaPluginsMigrated"
  static let switchesKey = "NovaPluginsSwitchesMigrated"

  /// 内置方案改成插件之前，打法存的是 zrm、flypy、mspy、sogou、quanpin，和插件 id 同名，原样保留；
  /// 辅助码存的是 zrm、flypy、moqi，换成 aux- 开头的插件 id（双拼和辅助码的插件共用一个 id 空间，
  /// 小鹤、自然码两边都有）。词库的生成标记（NovaAuxStamp）不动：表的内容没变。
  /// 有了开关以后再做一步：正在用的打法和辅助码记成开，哪怕是默认关的新内置方案。
  /// 两步各做一次，做完各记一个标记（第一步可能已经在没有开关的版本里做过了）。
  static func run(_ defaults: UserDefaults = .standard) {
    if !defaults.bool(forKey: doneKey) {
      let auxIDs = ["zrm": "aux-zrm", "flypy": "aux-flypy", "moqi": "aux-moqi"]
      if let old = defaults.string(forKey: "NovaAux"), let id = auxIDs[old] {
        defaults.set(id, forKey: "NovaAux")
      }
      defaults.set(true, forKey: doneKey)
    }
    if !defaults.bool(forKey: switchesKey) {
      let switches = NovaPluginSwitches(defaults: defaults)
      for key in ["NovaLayout", "NovaAux"] {
        if let id = defaults.string(forKey: key), id != "quanpin" { switches.set(id, true) }
      }
      defaults.set(true, forKey: switchesKey)
    }
  }
}

// MARK: - 键位图

/// 双拼方案的键位图（设置「输入方式」页，issue #31），从 keys.tsv 推出来，内置和导入的插件一样：
/// - 音节拆成声母和韵母（zh/ch/sh、单个辅音，y、w 也算声母；a、o、e 开头的是零声母）。
/// - 声母：第一个键。只在键名不是这个声母时画出来（zh 在 v 上，智能ABC 的 zh 在 a 上）。
/// - 韵母：带声母的音节的第二个键。一个韵母落在几个键上时，只留次数不少于最多那个键一半的键：
///   小鹤 ju 也能打成 jv，u 只算在 u 键上（二十多次对 4 次）；微软 üe 在 t、v 上一样多，两个都画。ü 写成 ü。
/// - 零声母音节不拆，单独列出写法（a 是 aa、ang 是 ah），不然 ai 会把韵母 ai 画到 i 键上。
/// - manifest 里写了 keymap（initials: {zh: v}、finals: {iu: q}）时，声母、韵母照它画，零声母仍从表里推。
struct NovaKeymap {
  /// 键（a–z、;）→ 画在这个键上的声母、韵母。
  var initials = [String: [String]]()
  var finals = [String: [String]]()
  /// 零声母音节和它的写法，按音节排序。
  var zero = [(syllable: String, keys: [String])]()
  /// 用到 ; 键（第二个键是 ;）。
  var semicolon = false

  static func split(_ syllable: String) -> (initial: String, final: String) {
    for two in ["zh", "ch", "sh"] where syllable.hasPrefix(two) { return (two, String(syllable.dropFirst(2))) }
    guard let first = syllable.first else { return ("", "") }
    if "aoe".contains(first) { return ("", syllable) }
    return (String(first), String(syllable.dropFirst()))
  }

  /// pairs：keys.tsv 的每一行（两个键，音节）。
  static func derive(_ pairs: [(keys: String, syllable: String)]) -> NovaKeymap {
    var map = NovaKeymap()
    var initialCount = [String: [String: Int]](), finalCount = [String: [String: Int]]()
    var zero = [String: [String]]()
    for (keys, syllable) in pairs {
      let k = Array(keys).map(String.init)
      guard k.count == 2, !syllable.isEmpty else { continue }
      if k[1] == ";" { map.semicolon = true }
      let (initial, final) = split(syllable)
      if initial.isEmpty {
        zero[syllable, default: []].append(keys)
        continue
      }
      initialCount[initial, default: [:]][k[0], default: 0] += 1
      finalCount[final, default: [:]][k[1], default: 0] += 1
    }
    func dominant(_ counts: [String: Int]) -> [String] {
      let most = counts.values.max() ?? 0
      return counts.filter { $0.value * 2 >= most }.map(\.key)
    }
    for (initial, counts) in initialCount {
      for key in dominant(counts) where key != initial { map.initials[key, default: []].append(initial) }
    }
    for (final, counts) in finalCount {
      let shown = final.replacingOccurrences(of: "v", with: "ü")
      for key in dominant(counts) { map.finals[key, default: []].append(shown) }
    }
    map.sortLabels()
    map.zero = zero.keys.sorted().map { ($0, zero[$0]!.sorted()) }
    return map
  }

  /// 短的在前，一样长的按字母。
  private mutating func sortLabels() {
    let order: (String, String) -> Bool = { $0.count != $1.count ? $0.count < $1.count : $0 < $1 }
    for key in initials.keys { initials[key]!.sort(by: order) }
    for key in finals.keys { finals[key]!.sort(by: order) }
  }

  /// manifest 的 keymap 盖住推出来的声母、韵母。值是一个键，或几个键用空格、/ 隔开。看不懂的那一项不盖。
  mutating func apply(manifest keymap: [String: String]) {
    func parse(_ name: String) -> [String: [String]]? {
      guard let text = keymap[name], let pairs = NovaManifest.inlineMap(text) else { return nil }
      var out = [String: [String]]()
      for (label, value) in pairs {
        let keys = value.split { $0 == " " || $0 == "/" }.map(String.init)
        guard !keys.isEmpty, keys.allSatisfy({ $0.count == 1 && "abcdefghijklmnopqrstuvwxyz;".contains($0) }) else { return nil }
        for key in keys { out[key, default: []].append(label.replacingOccurrences(of: "v", with: "ü")) }
      }
      return out
    }
    if let i = parse("initials") { initials = i }
    if let f = parse("finals") { finals = f }
    if finals.keys.contains(";") { semicolon = true }
    sortLabels()
  }

  /// 读插件文件夹里的 keys.tsv（和 manifest 的 keymap）。读不到时返回 nil。
  static func load(_ dir: URL) -> NovaKeymap? {
    guard let text = try? String(contentsOf: dir.appendingPathComponent("keys.tsv"), encoding: .utf8) else { return nil }
    var pairs = [(keys: String, syllable: String)]()
    for line in text.split(whereSeparator: \.isNewline) {
      let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
      if fields.count == 2 { pairs.append((String(fields[0]), String(fields[1]))) }
    }
    guard !pairs.isEmpty else { return nil }
    var map = derive(pairs)
    if let manifest = try? String(contentsOf: dir.appendingPathComponent("manifest.yaml"), encoding: .utf8),
       let keymap = NovaManifest.parse(manifest).0.maps["keymap"] {
      map.apply(manifest: keymap)
    }
    return map
  }
}

/// 读写 `<用户目录>/plugin_settings/<plugin_id>.tsv`（每行 `key\tvalue`）。
enum NovaPluginSettingsIO {
  static func load(userRoot: URL, pluginID: String) -> [String: String] {
    guard NovaPluginCheck.matches(NovaPluginCheck.idPattern, pluginID) else { return [:] }
    let file = userRoot.appendingPathComponent("plugin_settings", isDirectory: true)
      .appendingPathComponent("\(pluginID).tsv")
    guard let text = try? String(contentsOf: file, encoding: .utf8) else { return [:] }
    var out = [String: String]()
    for raw in text.replacingOccurrences(of: "\r", with: "").components(separatedBy: "\n") {
      if raw.isEmpty || raw.hasPrefix("#") { continue }
      guard let tab = raw.firstIndex(of: "\t") else { continue }
      let key = String(raw[..<tab])
      let val = String(raw[raw.index(after: tab)...])
      if !key.isEmpty { out[key] = val }
    }
    return out
  }

  @discardableResult
  static func save(userRoot: URL, pluginID: String, values: [String: String]) -> Bool {
    guard NovaPluginCheck.matches(NovaPluginCheck.idPattern, pluginID) else { return false }
    let dir = userRoot.appendingPathComponent("plugin_settings", isDirectory: true)
    do {
      try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
      let file = dir.appendingPathComponent("\(pluginID).tsv")
      let lines = values.keys.sorted().compactMap { key -> String? in
        guard let val = values[key] else { return nil }
        let clean = val.replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: " ")
          .replacingOccurrences(of: "\t", with: " ")
        return "\(key)\t\(clean)"
      }
      let content = lines.isEmpty ? "" : (lines.joined(separator: "\n") + "\n")
      try content.write(to: file, atomically: true, encoding: .utf8)
      return true
    } catch {
      return false
    }
  }
}
