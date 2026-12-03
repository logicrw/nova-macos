//
//  MarketplaceClient.swift
//  NovaPlugins
//
//  在线插件市场客户端：拉取 registry.json、多镜像回退、下载 .novaplugin 包并用 CryptoKit SHA-256 严格校验。
//  仅编译进独立伴侣应用 NovaPlugins.app；输入法宿主进程 Squirrel 不含任何网络代码。
//

import CryptoKit
import Foundation

struct MarketPlugin: Identifiable, Hashable, Decodable {
  let id: String
  let type: String
  let name: String
  let version: String
  let author: String
  let license: String
  let description: String
  let homepage: String
  let source: String
  let minNovaVersion: String
  let package: String
  let downloadURL: String
  let sha256: String
  let sizeBytes: Int64
  let readme: String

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
    default: return type
    }
  }

  private struct DynamicKey: CodingKey {
    var stringValue: String
    var intValue: Int? { nil }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
  }

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: DynamicKey.self)
    func str(_ keys: [String]) -> String {
      for k in keys {
        if let key = DynamicKey(stringValue: k), let val = try? c.decode(String.self, forKey: key), !val.isEmpty {
          return val
        }
      }
      return ""
    }
    func int64(_ keys: [String]) -> Int64 {
      for k in keys {
        if let key = DynamicKey(stringValue: k) {
          if let val = try? c.decode(Int64.self, forKey: key) { return val }
          if let val = try? c.decode(Int.self, forKey: key) { return Int64(val) }
        }
      }
      return 0
    }

    let decodedID = str(["id"])
    guard !decodedID.isEmpty else {
      throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "MarketPlugin missing id"))
    }
    self.id = decodedID
    self.type = str(["type"])
    self.name = str(["name"]).isEmpty ? decodedID : str(["name"])
    self.version = str(["version"])
    self.author = str(["author"])
    self.license = str(["license"])
    self.description = str(["description", "summary"])
    self.homepage = str(["homepage"])
    self.source = str(["source"])
    self.minNovaVersion = str(["min_nova", "min_nova_version", "minNovaVersion"])
    self.package = str(["package", "path", "file"])
    self.downloadURL = str(["download_url", "downloadURL", "url"])
    self.sha256 = str(["sha256"])
    self.sizeBytes = int64(["size", "size_bytes", "sizeBytes", "package_size"])
    self.readme = str(["readme"])
  }
}

struct MarketRegistry: Decodable {
  let schemaVersion: Int
  let updatedAt: String
  let plugins: [MarketPlugin]

  private enum CodingKeys: String, CodingKey {
    case schemaVersion = "schema_version"
    case updatedAt = "updated_at"
    case plugins
  }

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    self.schemaVersion = (try? c.decode(Int.self, forKey: .schemaVersion)) ?? 1
    self.updatedAt = (try? c.decode(String.self, forKey: .updatedAt)) ?? ""
    self.plugins = (try? c.decode([MarketPlugin].self, forKey: .plugins)) ?? []
  }
}

enum MarketplaceError: LocalizedError {
  case invalidRegistryURL(String)
  case allEndpointsFailed([String])
  case incompatibleNovaVersion(required: String, current: String)
  case missingDownloadPath(String)
  case sha256Mismatch(expected: String, actual: String)
  case downloadFailed(String)

  var errorDescription: String? {
    switch self {
    case .invalidRegistryURL(let raw):
      return "无效的市场源地址：\(raw)"
    case .allEndpointsFailed(let reasons):
      let detail = reasons.isEmpty ? "无法连接插件源" : reasons.joined(separator: "\n")
      return "获取插件市场列表失败：\n\(detail)"
    case .incompatibleNovaVersion(let required, let current):
      return "该插件需要 Nova \(required) 或更高版本（当前为 \(current)）。"
    case .missingDownloadPath(let id):
      return "插件「\(id)」缺少下载地址。"
    case .sha256Mismatch(let expected, let actual):
      return "插件包 SHA-256 校验未通过，已拒绝安装。\n期望：\(expected.prefix(16))…\n实际：\(actual.prefix(16))…"
    case .downloadFailed(let reason):
      return "下载插件包失败：\(reason)"
    }
  }
}

final class MarketplaceClient {
  static let registryURLKey = "NovaPluginRegistryURL"
  static let defaultMirrors = [
    "https://raw.githubusercontent.com/nova-ime/nova-plugins/main",
    "https://cdn.jsdelivr.net/gh/nova-ime/nova-plugins@main",
    "https://fastly.jsdelivr.net/gh/nova-ime/nova-plugins@main"
  ]

  struct Endpoint {
    let registryURL: URL
    let baseURL: String
  }

  let defaults: UserDefaults
  private(set) var succeededBase: String = ""

  init(defaults: UserDefaults) {
    self.defaults = defaults
  }

  var customRegistryURL: String {
    get { (defaults.string(forKey: Self.registryURLKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
    set {
      let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
      if trimmed.isEmpty {
        defaults.removeObject(forKey: Self.registryURLKey)
      } else {
        defaults.set(trimmed, forKey: Self.registryURLKey)
      }
      defaults.synchronize()
    }
  }

  private func makeSession() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForRequest = 8
    config.timeoutIntervalForResource = 120
    config.requestCachePolicy = .reloadIgnoringLocalCacheData
    return URLSession(configuration: config)
  }

  func endpoints() throws -> [Endpoint] {
    var list = [Endpoint]()
    let custom = customRegistryURL
    if !custom.isEmpty {
      guard let parsed = Self.parseEndpoint(custom) else {
        throw MarketplaceError.invalidRegistryURL(custom)
      }
      list.append(parsed)
    }
    for mirror in Self.defaultMirrors {
      if let ep = Self.parseEndpoint(mirror), !list.contains(where: { $0.registryURL == ep.registryURL }) {
        list.append(ep)
      }
    }
    return list
  }

  static func parseEndpoint(_ raw: String) -> Endpoint? {
    var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else { return nil }
    if text.hasPrefix("/") {
      let fileURL = URL(fileURLWithPath: text)
      text = fileURL.absoluteString
    }
    while text.count > 1 && text.hasSuffix("/") {
      text.removeLast()
    }
    if text.lowercased().hasSuffix(".json") {
      guard let regURL = URL(string: text), let scheme = regURL.scheme?.lowercased(),
            scheme == "https" || scheme == "http" || scheme == "file" else { return nil }
      var base = regURL.deletingLastPathComponent().absoluteString
      while base.count > 1 && base.hasSuffix("/") { base.removeLast() }
      return Endpoint(registryURL: regURL, baseURL: base)
    } else {
      guard let regURL = URL(string: text + "/registry.json"), let scheme = regURL.scheme?.lowercased(),
            scheme == "https" || scheme == "http" || scheme == "file" else { return nil }
      return Endpoint(registryURL: regURL, baseURL: text)
    }
  }

  func fetchRegistry() async throws -> (registry: MarketRegistry, baseURL: String) {
    let targets = try endpoints()
    let session = makeSession()
    defer { session.finishTasksAndInvalidate() }

    var failures = [String]()
    for ep in targets {
      do {
        var req = URLRequest(url: ep.registryURL)
        req.timeoutInterval = 8
        req.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, response) = try await session.data(for: req)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
          failures.append("\(ep.registryURL.host ?? ep.registryURL.absoluteString): HTTP \(http.statusCode)")
          continue
        }
        let decoded = try JSONDecoder().decode(MarketRegistry.self, from: data)
        succeededBase = ep.baseURL
        return (decoded, ep.baseURL)
      } catch {
        let host = ep.registryURL.host ?? ep.registryURL.lastPathComponent
        failures.append("\(host): \(error.localizedDescription)")
      }
    }
    throw MarketplaceError.allEndpointsFailed(failures)
  }

  func candidateDownloadURLs(for entry: MarketPlugin) -> [URL] {
    var urls = [URL]()
    var seen = Set<String>()
    func add(_ raw: String) {
      guard let u = URL(string: raw), let scheme = u.scheme?.lowercased(),
            scheme == "https" || scheme == "http" || scheme == "file" else { return }
      if seen.insert(u.absoluteString).inserted {
        urls.append(u)
      }
    }

    let dl = entry.downloadURL.trimmingCharacters(in: .whitespacesAndNewlines)
    if dl.lowercased().hasPrefix("https://") || dl.lowercased().hasPrefix("http://") || dl.lowercased().hasPrefix("file://") {
      add(dl)
    }

    var pkg = entry.package.trimmingCharacters(in: .whitespacesAndNewlines)
    if pkg.isEmpty && !dl.isEmpty && !dl.contains("://") {
      pkg = dl
    }
    while pkg.hasPrefix("/") { pkg.removeFirst() }

    if !pkg.isEmpty {
      if !succeededBase.isEmpty {
        add(succeededBase + "/" + pkg)
      }
      if let eps = try? endpoints() {
        for ep in eps {
          add(ep.baseURL + "/" + pkg)
        }
      } else {
        for mirror in Self.defaultMirrors {
          add(mirror + "/" + pkg)
        }
      }
    }
    return urls
  }

  /// 下载插件包到临时目录，并用 CryptoKit SHA-256 严格校验；不匹配立即拒绝并清理临时文件。
  /// 调用方在使用完返回的临时文件 URL 后负责删除其所在父目录或文件。
  func downloadVerifiedPackage(entry: MarketPlugin, novaVersion: String,
                               progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
    if !entry.minNovaVersion.isEmpty,
       NovaPluginCheck.versionTuple(novaVersion).lexicographicallyPrecedes(NovaPluginCheck.versionTuple(entry.minNovaVersion)) {
      throw MarketplaceError.incompatibleNovaVersion(required: entry.minNovaVersion, current: novaVersion)
    }

    let urls = candidateDownloadURLs(for: entry)
    guard !urls.isEmpty else {
      throw MarketplaceError.missingDownloadPath(entry.id)
    }
    guard !entry.sha256.isEmpty else {
      throw MarketplaceError.sha256Mismatch(expected: "<empty>", actual: "<unverified>")
    }

    let fm = FileManager.default
    let tempDir = fm.temporaryDirectory.appendingPathComponent("nova-market-\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
    let destURL = tempDir.appendingPathComponent("\(entry.id).novaplugin")

    var downloadedData: Data?
    var lastError = "未知网络错误"

    for url in urls {
      do {
        let data = try await downloadData(from: url, expectedBytes: entry.sizeBytes, progress: progress)
        downloadedData = data
        break
      } catch {
        lastError = "\(url.host ?? url.lastPathComponent): \(error.localizedDescription)"
      }
    }

    guard let data = downloadedData else {
      try? fm.removeItem(at: tempDir)
      throw MarketplaceError.downloadFailed(lastError)
    }

    let digest = SHA256.hash(data: data)
    let computedHex = digest.map { String(format: "%02x", $0) }.joined()
    guard computedHex.lowercased() == entry.sha256.lowercased() else {
      try? fm.removeItem(at: tempDir)
      throw MarketplaceError.sha256Mismatch(expected: entry.sha256, actual: computedHex)
    }

    do {
      try data.write(to: destURL, options: .atomic)
      progress(1.0)
      return destURL
    } catch {
      try? fm.removeItem(at: tempDir)
      throw MarketplaceError.downloadFailed(error.localizedDescription)
    }
  }

  private func downloadData(from url: URL, expectedBytes: Int64,
                            progress: @escaping @Sendable (Double) -> Void) async throws -> Data {
    if url.isFileURL {
      let data = try Data(contentsOf: url)
      progress(1.0)
      return data
    }
    return try await withCheckedThrowingContinuation { continuation in
      let delegate = DownloadProgressDelegate(expectedBytes: expectedBytes, progress: progress, continuation: continuation)
      let config = URLSessionConfiguration.ephemeral
      config.timeoutIntervalForRequest = 8
      config.timeoutIntervalForResource = 180
      config.requestCachePolicy = .reloadIgnoringLocalCacheData
      let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
      var req = URLRequest(url: url)
      req.timeoutInterval = 8
      req.cachePolicy = .reloadIgnoringLocalCacheData
      let task = session.downloadTask(with: req)
      task.resume()
      session.finishTasksAndInvalidate()
    }
  }
}

private final class DownloadProgressDelegate: NSObject, URLSessionDownloadDelegate {
  private let expectedBytes: Int64
  private let progress: @Sendable (Double) -> Void
  private var continuation: CheckedContinuation<Data, Error>?
  private let lock = NSLock()
  private var tempDataResult: Result<Data, Error>?

  init(expectedBytes: Int64, progress: @escaping @Sendable (Double) -> Void,
       continuation: CheckedContinuation<Data, Error>) {
    self.expectedBytes = expectedBytes
    self.progress = progress
    self.continuation = continuation
  }

  func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                  didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
    let denom = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : expectedBytes
    guard denom > 0 else { return }
    let frac = min(max(Double(totalBytesWritten) / Double(denom), 0.0), 0.98)
    progress(frac)
  }

  func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
    lock.lock()
    defer { lock.unlock() }
    if let http = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
      tempDataResult = .failure(NSError(domain: "MarketplaceClient", code: http.statusCode,
                                        userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode)"]))
      return
    }
    do {
      let data = try Data(contentsOf: location)
      tempDataResult = .success(data)
    } catch {
      tempDataResult = .failure(error)
    }
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    lock.lock()
    guard let cont = continuation else {
      lock.unlock()
      return
    }
    continuation = nil
    let captured = tempDataResult
    lock.unlock()

    if let error {
      cont.resume(throwing: error)
    } else if let captured {
      cont.resume(with: captured)
    } else {
      cont.resume(throwing: NSError(domain: "MarketplaceClient", code: -1,
                                    userInfo: [NSLocalizedDescriptionKey: "未收到插件数据"]))
    }
  }
}
