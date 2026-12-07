//
//  DictImporter.swift
//  NovaPlugins
//
//  将本地 .scel 细胞词库或 Rime .dict.yaml / .tsv / .txt 文本词库直接转换为
//  符合 Nova 规范的 type: dict 插件目录，供 NovaPlugins.stageImport 校验与安装。
//

import CryptoKit
import Foundation

enum NovaDictImporter {
  struct ConversionResult {
    let tempRoot: URL
    let pluginDir: URL
    let entryCount: Int
    let skippedCount: Int
  }

  enum ImportError: LocalizedError {
    case unreadable(String)
    case invalidScel
    case emptyDict

    var errorDescription: String? {
      switch self {
      case .unreadable(let msg): return msg
      case .invalidScel: return "不是有效的 .scel 细胞词库文件。"
      case .emptyDict: return "未解析出有效词条（需包含「词条<Tab>空格分隔全拼」或标准 .scel 词库）。"
      }
    }
  }

  private static let scelMagic1: [UInt8] = [0x40, 0x15, 0x00, 0x00, 0x44, 0x43, 0x53, 0x01]
  private static let scelMagic2: [UInt8] = [0x40, 0x15, 0x00, 0x00, 0x45, 0x43, 0x53, 0x01]
  private static let pyTableOffset = 0x1540
  private static let wordTableOffset = 0x2628

  private static let pinyinFix: [String: String] = [
    "lue": "lve", "nue": "nve", "lüe": "lve", "nüe": "nve",
    "lü": "lv", "nü": "nv", "qv": "qu", "xv": "xu", "jv": "ju", "yv": "yu",
  ]

  static func isRawDictFile(_ url: URL) -> Bool {
    guard !url.hasDirectoryPath else { return false }
    let name = url.lastPathComponent.lowercased()
    if name == "manifest.yaml" { return false }
    let ext = url.pathExtension.lowercased()
    return ext == "scel" || ext == "tsv" || ext == "txt" || name.hasSuffix(".dict.yaml") || ext == "yaml"
  }

  static func convertToPluginFolder(from sourceURL: URL, syllables: [String: String]?) throws -> ConversionResult {
    let data: Data
    do {
      data = try Data(contentsOf: sourceURL)
    } catch {
      throw ImportError.unreadable("无法读取文件：\(error.localizedDescription)")
    }

    let ext = sourceURL.pathExtension.lowercased()
    let hasScelMagic = data.count >= 8 && (Array(data.prefix(8)) == scelMagic1 || Array(data.prefix(8)) == scelMagic2)

    let metaName: String
    let metaDesc: String
    let rawEntries: [(word: String, pinyin: String, weight: Int)]
    if ext == "scel" || hasScelMagic {
      let parsed = try parseScel(data)
      metaName = parsed.name
      metaDesc = parsed.description
      rawEntries = parsed.entries
    } else {
      guard let text = decodeText(data) else {
        throw ImportError.unreadable("文件编码不是有效的 UTF-8 文本。")
      }
      metaName = ""
      metaDesc = ""
      rawEntries = parseTextDict(text)
    }

    // 去重并按 nova_quanpin.txt 过滤合法音节，同词同音保留最大权重。
    struct WordKey: Hashable {
      let word: String
      let pinyin: String
    }
    var dedup: [WordKey: Int] = [:]
    dedup.reserveCapacity(rawEntries.count)
    var skipped = 0
    for entry in rawEntries {
      if let syllables {
        let parts = entry.pinyin.split(separator: " ")
        if parts.contains(where: { syllables[String($0)] == nil }) {
          skipped += 1
          continue
        }
      }
      let key = WordKey(word: entry.word, pinyin: entry.pinyin)
      if let old = dedup[key] {
        if entry.weight > old { dedup[key] = entry.weight }
      } else {
        dedup[key] = entry.weight
      }
    }

    guard !dedup.isEmpty else {
      throw ImportError.emptyDict
    }

    let sorted = dedup.sorted { a, b in
      if a.value != b.value { return a.value > b.value }
      if a.key.pinyin != b.key.pinyin { return a.key.pinyin < b.key.pinyin }
      return a.key.word < b.key.word
    }

    var wordsText = ""
    wordsText.reserveCapacity(sorted.count * 24)
    for (key, weight) in sorted {
      wordsText += "\(key.word)\t\(key.pinyin)\t\(weight)\n"
    }
    let wordsData = Data(wordsText.utf8)
    let digest = sha256Hex(wordsData)

    let stem = cleanStem(sourceURL)
    let pluginID = makePluginID(stem: stem)
    let displayName = metaName.isEmpty ? stem : metaName
    var desc = metaDesc.isEmpty ? "本地导入词库，共 \(sorted.count) 条词条" : metaDesc
    if desc.count > 80 {
      desc = String(desc.prefix(77)) + "..."
    }

    let manifest = """
    id: \(pluginID)
    type: dict
    name: \(yamlQuote(displayName))
    description: \(yamlQuote(desc))
    version: 1.0.0
    author: "用户导入"
    license: "Custom"
    source: \(yamlQuote(sourceURL.lastPathComponent))
    files:
      words.tsv: \(digest)
    """

    let tempRoot = FileManager.default.temporaryDirectory
      .appendingPathComponent("nova-dict-\(UUID().uuidString)", isDirectory: true)
    let pluginDir = tempRoot.appendingPathComponent(pluginID, isDirectory: true)
    try FileManager.default.createDirectory(at: pluginDir, withIntermediateDirectories: true)
    try Data(manifest.utf8).write(to: pluginDir.appendingPathComponent("manifest.yaml"), options: .atomic)
    try wordsData.write(to: pluginDir.appendingPathComponent("words.tsv"), options: .atomic)

    return ConversionResult(
      tempRoot: tempRoot,
      pluginDir: pluginDir,
      entryCount: sorted.count,
      skippedCount: skipped
    )
  }

  // MARK: - Parsers

  private static func readUInt16LE(_ data: Data, at offset: Int) -> UInt16 {
    UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
  }

  private static func decodeUTF16LE(_ data: Data, start: Int, end: Int) -> String {
    guard start >= 0, end <= data.count, end > start else { return "" }
    let sub = data.subdata(in: start..<end)
    let raw = String(data: sub, encoding: .utf16LittleEndian) ?? ""
    if let zero = raw.firstIndex(of: "\0") {
      return String(raw[..<zero]).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    return raw.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private static func normalizeSyllable(_ raw: Substring) -> String {
    var s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    s = s.replacingOccurrences(of: "ü", with: "v").replacingOccurrences(of: "u:", with: "v")
    if let fixed = pinyinFix[s] { s = fixed }
    guard !s.isEmpty, s.unicodeScalars.allSatisfy({ $0.value >= 97 && $0.value <= 122 }) else {
      return ""
    }
    return s
  }

  private static func parseScel(_ data: Data) throws -> (name: String, description: String, entries: [(String, String, Int)]) {
    guard data.count >= wordTableOffset else { throw ImportError.invalidScel }
    let magic = Array(data.prefix(8))
    guard magic == scelMagic1 || magic == scelMagic2 else { throw ImportError.invalidScel }

    let name = decodeUTF16LE(data, start: 0x130, end: 0x338)
    let desc = decodeUTF16LE(data, start: 0x540, end: 0xD40)

    var pyMap: [UInt16: String] = [:]
    var pos = pyTableOffset + 4
    while pos + 4 <= wordTableOffset {
      let idx = readUInt16LE(data, at: pos)
      let len = Int(readUInt16LE(data, at: pos + 2))
      pos += 4
      if len < 0 || pos + len > wordTableOffset { break }
      let py = decodeUTF16LE(data, start: pos, end: pos + len)
      pos += len
      let norm = normalizeSyllable(Substring(py))
      if !norm.isEmpty { pyMap[idx] = norm }
    }

    var entries: [(String, String, Int)] = []
    pos = wordTableOffset
    let total = data.count
    while pos + 4 <= total {
      let same = Int(readUInt16LE(data, at: pos))
      let pyLen = Int(readUInt16LE(data, at: pos + 2))
      pos += 4
      if pyLen == 0 || pyLen % 2 != 0 || pos + pyLen > total { break }
      let sylCount = pyLen / 2
      var syls: [String] = []
      syls.reserveCapacity(sylCount)
      var validPy = sylCount > 0
      for i in 0..<sylCount {
        let idx = readUInt16LE(data, at: pos + i * 2)
        if let s = pyMap[idx], !s.isEmpty {
          syls.append(s)
        } else {
          validPy = false
        }
      }
      pos += pyLen
      let pyJoined = validPy ? syls.joined(separator: " ") : ""

      for _ in 0..<same {
        if pos + 2 > total { break }
        let wordLen = Int(readUInt16LE(data, at: pos))
        pos += 2
        if pos + wordLen > total { break }
        let word = decodeUTF16LE(data, start: pos, end: pos + wordLen)
        pos += wordLen
        if pos + 2 > total { break }
        let extLen = Int(readUInt16LE(data, at: pos))
        pos += 2
        if pos + extLen > total { break }
        let freq = extLen >= 2 ? Int(readUInt16LE(data, at: pos)) : 100
        pos += extLen
        if validPy && !word.isEmpty && word.count == sylCount {
          entries.append((word, pyJoined, max(1, freq)))
        }
      }
    }
    return (name, desc, entries)
  }

  private static func decodeText(_ data: Data) -> String? {
    var payload = data
    if payload.count >= 3 && payload[0] == 0xEF && payload[1] == 0xBB && payload[2] == 0xBF {
      payload = payload.dropFirst(3)
    }
    return String(data: payload, encoding: .utf8)
  }

  private static func parseTextDict(_ text: String) -> [(String, String, Int)] {
    let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
    let hasYamlSep = lines.prefix(50).contains { $0.trimmingCharacters(in: .whitespaces) == "..." }
    var body = !hasYamlSep
    var out: [(String, String, Int)] = []

    for raw in lines {
      let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      if !body {
        if line == "..." { body = true }
        continue
      }
      if line.isEmpty || line.hasPrefix("#") { continue }
      let parts = line.split(separator: "\t", omittingEmptySubsequences: false)
      guard parts.count >= 2 else { continue }
      let word = parts[0].trimmingCharacters(in: .whitespaces)
      let rawSyls = parts[1].split(whereSeparator: { $0 == " " || $0 == "'" })
      guard !word.isEmpty, rawSyls.count == word.count else { continue }
      var syls: [String] = []
      syls.reserveCapacity(rawSyls.count)
      var ok = true
      for s in rawSyls {
        let norm = normalizeSyllable(s)
        if norm.isEmpty { ok = false; break }
        syls.append(norm)
      }
      if !ok { continue }
      var weight = 100
      if parts.count >= 3, let w = Int(parts[2].trimmingCharacters(in: .whitespaces)), w > 0 {
        weight = w
      }
      out.append((word, syls.joined(separator: " "), weight))
    }
    return out
  }

  private static func cleanStem(_ url: URL) -> String {
    let name = url.lastPathComponent
    if name.lowercased().hasSuffix(".dict.yaml") {
      return String(name.dropLast(".dict.yaml".count))
    }
    return url.deletingPathExtension().lastPathComponent
  }

  private static func makePluginID(stem: String) -> String {
    var ascii = ""
    var prevDash = false
    for scalar in stem.lowercased().unicodeScalars {
      if (scalar.value >= 97 && scalar.value <= 122) || (scalar.value >= 48 && scalar.value <= 57)
        || scalar == "_" || scalar == "-" {
        ascii.unicodeScalars.append(scalar)
        prevDash = false
      } else if !prevDash && !ascii.isEmpty {
        ascii.append("-")
        prevDash = true
      }
    }
    ascii = ascii.trimmingCharacters(in: CharacterSet(charactersIn: "-_"))
    if ascii.isEmpty {
      let hash = sha256Hex(Data(stem.utf8)).prefix(8)
      return "dict-\(hash)"
    }
    let prefix = ascii.hasPrefix("dict-") ? ascii : "dict-\(ascii)"
    return String(prefix.prefix(64))
  }

  private static func yamlQuote(_ s: String) -> String {
    let cleaned = s
      .replacingOccurrences(of: "\r", with: " ")
      .replacingOccurrences(of: "\n", with: " ")
      .replacingOccurrences(of: "\"", with: "'")
      .trimmingCharacters(in: .whitespaces)
    return "\"\(cleaned)\""
  }

  private static func sha256Hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }
}
