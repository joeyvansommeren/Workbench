import AppKit
import Foundation

enum ResultHealthStatus: Equatable, Sendable {
  case reachable
  /// The server answered from another route, such as a sign-in page.
  case redirected(URL)
  case unreachable
}

protocol ResultHealthChecking: Sendable {
  func isReachable(_ url: URL) async -> Bool
  func status(of url: URL) async -> ResultHealthStatus
}

extension ResultHealthChecking {
  func status(of url: URL) async -> ResultHealthStatus {
    await isReachable(url) ? .reachable : .unreachable
  }
}

actor ResultHealthService: ResultHealthChecking {
  private let configuration: URLSessionConfiguration

  init(configuration: URLSessionConfiguration = .ephemeral) {
    let copy = configuration.copy() as! URLSessionConfiguration
    copy.timeoutIntervalForResource = min(copy.timeoutIntervalForResource, 4)
    self.configuration = copy
  }

  func isReachable(_ url: URL) async -> Bool {
    await status(of: url) == .reachable
  }

  func status(of url: URL) async -> ResultHealthStatus {
    guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
      return .unreachable
    }
    components.fragment = nil
    guard let networkURL = components.url else { return .unreachable }
    var request = URLRequest(
      url: networkURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 4)
    request.httpMethod = "HEAD"
    guard var response = await responseHeaders(for: request), !Task.isCancelled else {
      return .unreachable
    }
    if response.statusCode == 405 || response.statusCode == 501 {
      request.httpMethod = "GET"
      request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
      guard let fallback = await responseHeaders(for: request), !Task.isCancelled else {
        return .unreachable
      }
      response = fallback
    }
    guard (200..<400).contains(response.statusCode), let finalURL = response.url else {
      return .unreachable
    }
    return Self.isSameRoute(finalURL, as: networkURL) ? .reachable : .redirected(finalURL)
  }

  /// A trailing slash is the server's spelling of one route. Any other change is another page.
  private static func isSameRoute(_ finalURL: URL, as requestedURL: URL) -> Bool {
    guard let final = URLComponents(url: finalURL, resolvingAgainstBaseURL: false),
      let requested = URLComponents(url: requestedURL, resolvingAgainstBaseURL: false),
      let scheme = requested.scheme?.lowercased()
    else { return false }
    let defaultPort = ["http": 80, "https": 443][scheme]
    return final.scheme?.lowercased() == scheme
      && final.host?.lowercased() == requested.host?.lowercased()
      && (final.port ?? defaultPort) == (requested.port ?? defaultPort)
      && final.percentEncodedUser == requested.percentEncodedUser
      && final.percentEncodedPassword == requested.percentEncodedPassword
      && final.percentEncodedQuery == requested.percentEncodedQuery
      && pathWithoutTrailingSlash(final) == pathWithoutTrailingSlash(requested)
  }

  private static func pathWithoutTrailingSlash(_ components: URLComponents) -> String {
    let path = components.percentEncodedPath
    return path.hasSuffix("/") ? String(path.dropLast()) : path
  }

  private func responseHeaders(for request: URLRequest) async -> HTTPURLResponse? {
    let probe = ResultHealthProbe()
    return await withTaskCancellationHandler {
      await probe.response(for: request, configuration: configuration)
    } onCancel: {
      probe.cancel()
    }
  }
}

/// Stop the probe when URLSession delivers the response. CFNetwork can buffer
/// a small prefix while identifying the response's content type.
private final class ResultHealthProbe: NSObject, URLSessionDataDelegate, @unchecked Sendable {
  private let lock = NSLock()
  private var continuation: CheckedContinuation<HTTPURLResponse?, Never>?
  private var session: URLSession?
  private var cancelled = false

  func response(for request: URLRequest, configuration: URLSessionConfiguration) async
    -> HTTPURLResponse?
  {
    await withCheckedContinuation { continuation in
      lock.lock()
      guard !cancelled else {
        lock.unlock()
        continuation.resume(returning: nil)
        return
      }
      self.continuation = continuation
      let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
      self.session = session
      let task = session.dataTask(with: request)
      task.resume()
      lock.unlock()
    }
  }

  func cancel() {
    lock.lock()
    cancelled = true
    let session = self.session
    lock.unlock()
    session?.invalidateAndCancel()
  }

  func urlSession(
    _ session: URLSession, dataTask: URLSessionDataTask,
    didReceive response: URLResponse,
    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
  ) {
    lock.lock()
    let continuation = self.continuation
    self.continuation = nil
    self.session = nil
    lock.unlock()
    completionHandler(.cancel)
    session.invalidateAndCancel()
    continuation?.resume(returning: response as? HTTPURLResponse)
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    finish(nil, session: session)
  }

  private func finish(_ response: HTTPURLResponse?, session: URLSession) {
    lock.lock()
    let continuation = self.continuation
    self.continuation = nil
    self.session = nil
    lock.unlock()
    session.invalidateAndCancel()
    continuation?.resume(returning: response)
  }
}

extension URL {
  var resultPreviewPort: Int? {
    guard let scheme = scheme?.lowercased(), let defaultPort = ["http": 80, "https": 443][scheme],
      let host = host?.lowercased(), ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host)
    else { return nil }
    return port ?? defaultPort
  }
}

@MainActor
protocol ResultServerStarting {
  func start(recipe: ProjectLaunchRecipe, key: String, worktreePath: String) async throws
  func validate(recipe: ProjectLaunchRecipe, key: String, worktreePath: String) throws
  func validatePort(destination: URL, key: String, worktreePath: String) throws
  func restart(recipe: ProjectLaunchRecipe, key: String, worktreePath: String) async throws
}

extension ResultServerStarting {
  func validate(recipe: ProjectLaunchRecipe, key: String, worktreePath: String) throws {}
  func validatePort(destination: URL, key: String, worktreePath: String) throws {}
  func restart(recipe: ProjectLaunchRecipe, key: String, worktreePath: String) async throws {
    throw ResultRecipeError.notOwned
  }
}

@MainActor
struct ResultServerStarter: ResultServerStarting {
  func validate(recipe: ProjectLaunchRecipe, key: String, worktreePath: String) throws {
    let identity = try recipeIdentity(recipe, worktreePath: worktreePath)
    try DevServerManager.shared.validateRecipe(for: key, identity: identity)
  }

  func validatePort(destination: URL, key: String, worktreePath: String) throws {
    guard let port = destination.resultPreviewPort else { return }
    try DevServerManager.shared.validatePreviewPort(port, for: key, worktreePath: worktreePath)
  }

  func start(recipe: ProjectLaunchRecipe, key: String, worktreePath: String) async throws {
    try await launch(recipe: recipe, key: key, worktreePath: worktreePath, restart: false)
  }

  func restart(recipe: ProjectLaunchRecipe, key: String, worktreePath: String) async throws {
    try await launch(recipe: recipe, key: key, worktreePath: worktreePath, restart: true)
  }

  private func recipeIdentity(_ recipe: ProjectLaunchRecipe, worktreePath: String) throws -> ResultServerRecipeIdentity {
    let path = try recipe.workingPath(in: worktreePath)
    guard !recipe.executable.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ResultLaunchError.unreachable }
    let destination = try ProjectLaunchRecipe.destinationURL(recipe.destination, projectPath: path)
    guard let port = destination.resultPreviewPort else {
      throw ResultLaunchError.unsupportedDestination
    }
    return ResultServerRecipeIdentity(projectPath: path, executable: recipe.executable,
      arguments: recipe.arguments, port: port,
      worktreePath: worktreePath)
  }

  private func launch(recipe: ProjectLaunchRecipe, key: String, worktreePath: String, restart: Bool) async throws {
    let identity = try recipeIdentity(recipe, worktreePath: worktreePath)
    try await DevServerManager.shared.startRecipe(for: key, projectPath: identity.projectPath,
      executable: identity.executable, arguments: identity.arguments, port: identity.port, restart: restart,
      worktreePath: identity.worktreePath)
    let state: DevServerState = DevServerManager.shared.state(for: key)
    if case .failed(let error) = state {
      throw NSError(domain: "ResultLaunch", code: 1, userInfo: [NSLocalizedDescriptionKey: error])
    }
  }
}


@MainActor
protocol ResultDestinationOpening {
  func open(_ url: URL) -> Bool
  func reveal(_ url: URL)
}

@MainActor
struct ResultDestinationOpener: ResultDestinationOpening {
  func open(_ url: URL) -> Bool { NSWorkspace.shared.open(url) }
  func reveal(_ url: URL) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
}

/// Only inputs that change the launched process belong in this identity; a URL route does not.
struct ResultServerRecipeIdentity: Equatable, Sendable {
  let projectPath: String
  let worktreePath: String
  let executable: String
  let arguments: [String]
  let port: Int

  init(projectPath: String, executable: String, arguments: [String], port: Int, worktreePath: String? = nil) {
    self.projectPath = URL(fileURLWithPath: projectPath).resolvingSymlinksInPath().standardizedFileURL.path
    self.worktreePath = URL(fileURLWithPath: worktreePath ?? projectPath)
      .resolvingSymlinksInPath().standardizedFileURL.path
    self.executable = executable
    self.arguments = arguments
    self.port = port
  }
}

enum ResultServerRecipeAction: Equatable { case start, reuse, restart }
enum ResultRecipeError: LocalizedError {
  case changed, notOwned
  case portInUse(Int)
  var errorDescription: String? {
    switch self {
    case .changed: return "The saved launch settings changed. Restart the Workbench server to use them."
    case .notOwned: return "Workbench cannot restart this server. Stop or update it in the terminal, then try again."
    case .portInUse(let port): return "Port \(port) is already in use. Stop the other preview or choose a different port in the launch recipe."
    }
  }
}
