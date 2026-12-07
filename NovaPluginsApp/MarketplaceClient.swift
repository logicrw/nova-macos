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

  private struct LossyPlugin: Decodable {
    let value: MarketPlugin?
    init(from decoder: Decoder) {
      self.value = try? MarketPlugin(from: decoder)
    }
  }

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    guard c.contains(.plugins) else {
      throw DecodingError.keyNotFound(
        CodingKeys.plugins,
        .init(codingPath: decoder.codingPath, debugDescription: "MarketRegistry missing required 'plugins' key")
      )
    }
    self.schemaVersion = (try? c.decode(Int.self, forKey: .schemaVersion)) ?? 1
    self.updatedAt = (try? c.decode(String.self, forKey: .updatedAt)) ?? ""
    let rawEntries = try c.decode([LossyPlugin].self, forKey: .plugins)
    let rawPlugins = rawEntries.compactMap(\.value)
    var seen = Set<String>()
    var filtered = [MarketPlugin]()
    for p in rawPlugins {
      guard NovaPluginCheck.matches(NovaPluginCheck.idPattern, p.id), p.id != "quanpin", seen.insert(p.id).inserted else {
        continue
      }
      filtered.append(p)
    }
    if filtered.isEmpty {
      throw DecodingError.dataCorrupted(
        .init(codingPath: decoder.codingPath + [CodingKeys.plugins],
              debugDescription: "MarketRegistry 'plugins' had \(rawEntries.count) entries but none were valid")
      )
    }
    self.plugins = filtered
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

  private func makeSession(delegate: URLSessionDelegate? = nil) -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForRequest = 8
    config.timeoutIntervalForResource = 120
    config.requestCachePolicy = .reloadIgnoringLocalCacheData
    return URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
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

  private static let maxRegistryBytes: Int = 8 * 1024 * 1024            // 8 MiB

  static func hasSafeRelPath(_ rel: String) -> Bool {
    guard !rel.isEmpty, !rel.hasPrefix("/"), !rel.hasPrefix("\\"), !rel.contains("\0") else { return false }
    for seg in rel.split(whereSeparator: { $0 == "/" || $0 == "\\" }) {
      if seg == ".." { return false }
    }
    return true
  }

  static func parseEndpoint(_ raw: String) -> Endpoint? {
    var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else { return nil }
    while text.count > 1 && text.hasSuffix("/") {
      text.removeLast()
    }
    if text.lowercased().hasSuffix(".json") {
      guard let regURL = URL(string: text), let scheme = regURL.scheme?.lowercased(),
            scheme == "https" || scheme == "http" else { return nil }
      var base = regURL.deletingLastPathComponent().absoluteString
      while base.count > 1 && base.hasSuffix("/") { base.removeLast() }
      return Endpoint(registryURL: regURL, baseURL: base)
    } else {
      guard let regURL = URL(string: text + "/registry.json"), let scheme = regURL.scheme?.lowercased(),
            scheme == "https" || scheme == "http" else { return nil }
      return Endpoint(registryURL: regURL, baseURL: text)
    }
  }

  func fetchRegistry() async throws -> (registry: MarketRegistry, baseURL: String) {
    let targets = try endpoints()
    let redirectDelegate = StrictHTTPSRedirectDelegate()
    let session = makeSession(delegate: redirectDelegate)
    defer { session.finishTasksAndInvalidate() }

    var failures = [String]()
    for ep in targets {
      redirectDelegate.reset()
      do {
        var req = URLRequest(url: ep.registryURL)
        req.timeoutInterval = 8
        req.cachePolicy = .reloadIgnoringLocalCacheData
        let (asyncBytes, response) = try await session.bytes(for: req, delegate: redirectDelegate)
        if let blocked = redirectDelegate.takeBlockedReason() {
          failures.append("\(ep.registryURL.host ?? ep.registryURL.absoluteString): \(blocked)")
          continue
        }
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
          failures.append("\(ep.registryURL.host ?? ep.registryURL.absoluteString): HTTP \(http.statusCode)")
          continue
        }
        if response.expectedContentLength > Int64(Self.maxRegistryBytes) {
          failures.append("\(ep.registryURL.host ?? ep.registryURL.absoluteString): 索引文件超过 8 MB 上限")
          continue
        }
        var data = Data()
        var exceeded = false
        for try await byte in asyncBytes {
          data.append(byte)
          if data.count > Self.maxRegistryBytes {
            exceeded = true
            break
          }
        }
        if exceeded {
          failures.append("\(ep.registryURL.host ?? ep.registryURL.absoluteString): 索引文件超过 8 MB 上限")
          continue
        }
        let decoded = try JSONDecoder().decode(MarketRegistry.self, from: data)
        succeededBase = ep.baseURL
        return (decoded, ep.baseURL)
      } catch {
        let host = ep.registryURL.host ?? ep.registryURL.lastPathComponent
        let detail = redirectDelegate.takeBlockedReason() ?? error.localizedDescription
        failures.append("\(host): \(detail)")
      }
    }
    throw MarketplaceError.allEndpointsFailed(failures)
  }

  func candidateDownloadURLs(for entry: MarketPlugin) -> [URL] {
    var urls = [URL]()
    var seen = Set<String>()
    func add(_ raw: String) {
      guard let u = URL(string: raw), let scheme = u.scheme?.lowercased(),
            scheme == "https" || scheme == "http" else { return }
      if seen.insert(u.absoluteString).inserted {
        urls.append(u)
      }
    }

    let dl = entry.downloadURL.trimmingCharacters(in: .whitespacesAndNewlines)
    if dl.lowercased().hasPrefix("https://") || dl.lowercased().hasPrefix("http://") {
      add(dl)
    }

    var pkg = entry.package.trimmingCharacters(in: .whitespacesAndNewlines)
    if pkg.isEmpty && !dl.isEmpty && !dl.contains("://") {
      pkg = dl
    }
    while pkg.hasPrefix("/") { pkg.removeFirst() }

    if !pkg.isEmpty && Self.hasSafeRelPath(pkg) {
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

  private static let maxPluginBytes: Int64 = 32 * 1024 * 1024           // 32 MiB
  private static let maxModelBytes: Int64 = 4 * 1024 * 1024 * 1024      // 4 GiB

  /// 下载插件包到临时目录，并用 CryptoKit 流式 SHA-256 严格校验；不匹配立即拒绝并清理临时文件。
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

    let maxBytes = (entry.type == "model") ? Self.maxModelBytes : Self.maxPluginBytes
    if entry.sizeBytes > maxBytes {
      throw MarketplaceError.downloadFailed("插件包体积超过安全上限")
    }

    let fm = FileManager.default
    let tempDir = fm.temporaryDirectory.appendingPathComponent("nova-market-\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
    let destURL = tempDir.appendingPathComponent("\(entry.id).novaplugin")

    var downloaded = false
    var lastError = "未知网络错误"

    for url in urls {
      do {
        try? fm.removeItem(at: destURL)
        try await downloadToFile(from: url, to: destURL, expectedBytes: entry.sizeBytes, maxBytes: maxBytes, progress: progress)
        downloaded = true
        break
      } catch {
        lastError = "\(url.host ?? url.lastPathComponent): \(error.localizedDescription)"
      }
    }

    guard downloaded else {
      try? fm.removeItem(at: tempDir)
      throw MarketplaceError.downloadFailed(lastError)
    }

    let computedHex: String
    do {
      computedHex = try Self.sha256Hex(ofFile: destURL)
    } catch {
      try? fm.removeItem(at: tempDir)
      throw MarketplaceError.downloadFailed(error.localizedDescription)
    }
    guard computedHex.lowercased() == entry.sha256.lowercased() else {
      try? fm.removeItem(at: tempDir)
      throw MarketplaceError.sha256Mismatch(expected: entry.sha256, actual: computedHex)
    }

    progress(1.0)
    return destURL
  }

  private static func sha256Hex(ofFile url: URL) throws -> String {
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    var hasher = SHA256()
    while true {
      var done = false
      try autoreleasepool {
        if let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
          hasher.update(data: chunk)
        } else {
          done = true
        }
      }
      if done { break }
    }
    return hasher.finalize().map { String(format: "%02x", $0) }.joined()
  }

  private func downloadToFile(from url: URL, to destURL: URL, expectedBytes: Int64, maxBytes: Int64,
                              progress: @escaping @Sendable (Double) -> Void) async throws {
    guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" else {
      throw NSError(domain: "MarketplaceClient", code: -3,
                    userInfo: [NSLocalizedDescriptionKey: "仅允许 http/https 下载源"])
    }
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
      let delegate = DownloadProgressDelegate(destURL: destURL, expectedBytes: expectedBytes, maxBytes: maxBytes,
                                              progress: progress, continuation: continuation)
      let config = URLSessionConfiguration.ephemeral
      config.timeoutIntervalForRequest = 30
      config.timeoutIntervalForResource = 3600
      config.requestCachePolicy = .reloadIgnoringLocalCacheData
      let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
      var req = URLRequest(url: url)
      req.timeoutInterval = 30
      req.cachePolicy = .reloadIgnoringLocalCacheData
      let task = session.downloadTask(with: req)
      task.resume()
      session.finishTasksAndInvalidate()
    }
  }
}

final class StrictHTTPSRedirectDelegate: NSObject, URLSessionTaskDelegate {
  private let lock = NSLock()
  private var blockedReason: String?

  static func shouldAllowRedirect(originalURL: URL?, currentURL: URL? = nil,
                                  responseURL: URL? = nil, newURL: URL?) -> Bool {
    guard let target = newURL, let targetScheme = target.scheme?.lowercased(),
          targetScheme == "https" || targetScheme == "http" else {
      return false
    }
    let wasHTTPS = [originalURL, currentURL, responseURL].contains { $0?.scheme?.lowercased() == "https" }
    if wasHTTPS && targetScheme != "https" {
      return false
    }
    return true
  }

  func reset() {
    lock.lock()
    blockedReason = nil
    lock.unlock()
  }

  func takeBlockedReason() -> String? {
    lock.lock()
    defer { lock.unlock() }
    let r = blockedReason
    blockedReason = nil
    return r
  }

  func urlSession(_ session: URLSession, task: URLSessionTask,
                  willPerformHTTPRedirection response: HTTPURLResponse,
                  newRequest request: URLRequest,
                  completionHandler: @escaping (URLRequest?) -> Void) {
    if Self.shouldAllowRedirect(originalURL: task.originalRequest?.url,
                                currentURL: task.currentRequest?.url,
                                responseURL: response.url,
                                newURL: request.url) {
      completionHandler(request)
    } else {
      let scheme = request.url?.scheme ?? "unknown"
      lock.lock()
      if blockedReason == nil {
        blockedReason = "已拒绝不安全的跨协议重定向（目标协议：\(scheme)）"
      }
      lock.unlock()
      completionHandler(nil)
      task.cancel()
    }
  }
}

private final class DownloadProgressDelegate: NSObject, URLSessionDownloadDelegate {
  private let destURL: URL
  private let expectedBytes: Int64
  private let maxBytes: Int64
  private let progress: @Sendable (Double) -> Void
  private var continuation: CheckedContinuation<Void, Error>?
  private let lock = NSLock()
  private var moveResult: Result<Void, Error>?

  init(destURL: URL, expectedBytes: Int64, maxBytes: Int64, progress: @escaping @Sendable (Double) -> Void,
       continuation: CheckedContinuation<Void, Error>) {
    self.destURL = destURL
    self.expectedBytes = expectedBytes
    self.maxBytes = maxBytes
    self.progress = progress
    self.continuation = continuation
  }

  func urlSession(_ session: URLSession, task: URLSessionTask,
                  willPerformHTTPRedirection response: HTTPURLResponse,
                  newRequest request: URLRequest,
                  completionHandler: @escaping (URLRequest?) -> Void) {
    if StrictHTTPSRedirectDelegate.shouldAllowRedirect(originalURL: task.originalRequest?.url,
                                                       currentURL: task.currentRequest?.url,
                                                       responseURL: response.url,
                                                       newURL: request.url) {
      completionHandler(request)
    } else {
      let scheme = request.url?.scheme ?? "unknown"
      lock.lock()
      if moveResult == nil {
        moveResult = .failure(NSError(domain: "MarketplaceClient", code: -4,
                                      userInfo: [NSLocalizedDescriptionKey: "已拒绝不安全的跨协议重定向（目标协议：\(scheme)）"]))
      }
      lock.unlock()
      completionHandler(nil)
      task.cancel()
    }
  }

  func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                  didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
    if totalBytesWritten > maxBytes || (totalBytesExpectedToWrite > maxBytes) {
      lock.lock()
      if moveResult == nil {
        moveResult = .failure(NSError(domain: "MarketplaceClient", code: -2,
                                      userInfo: [NSLocalizedDescriptionKey: "下载内容超过安全大小上限"]))
      }
      lock.unlock()
      downloadTask.cancel()
      return
    }
    let denom = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : expectedBytes
    guard denom > 0 else { return }
    let frac = min(max(Double(totalBytesWritten) / Double(denom), 0.0), 0.98)
    progress(frac)
  }

  func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
    lock.lock()
    defer { lock.unlock() }
    if moveResult != nil { return }
    if let http = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
      moveResult = .failure(NSError(domain: "MarketplaceClient", code: http.statusCode,
                                    userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode)"]))
      return
    }
    do {
      let attrs = try FileManager.default.attributesOfItem(atPath: location.path)
      if let sz = attrs[.size] as? Int64, sz > maxBytes {
        moveResult = .failure(NSError(domain: "MarketplaceClient", code: -2,
                                      userInfo: [NSLocalizedDescriptionKey: "下载内容超过安全大小上限"]))
        return
      }
      try? FileManager.default.removeItem(at: destURL)
      try FileManager.default.moveItem(at: location, to: destURL)
      moveResult = .success(())
    } catch {
      moveResult = .failure(error)
    }
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    lock.lock()
    guard let cont = continuation else {
      lock.unlock()
      return
    }
    continuation = nil
    let captured = moveResult
    lock.unlock()

    if let captured, case .failure(let moveErr) = captured {
      cont.resume(throwing: moveErr)
    } else if let error {
      cont.resume(throwing: error)
    } else if captured != nil {
      cont.resume(returning: ())
    } else {
      cont.resume(throwing: NSError(domain: "MarketplaceClient", code: -1,
                                    userInfo: [NSLocalizedDescriptionKey: "未收到插件数据"]))
    }
  }
}
