import Foundation
import Testing

@testable import AgentHubCore

@MainActor
@Suite("DevServerManager")
struct DevServerManagerTests {

  @Test("Vite readiness patterns avoid matching the echoed framework command")
  func viteReadinessPatternsAvoidCommandEcho() throws {
    let projectURL = try makeProjectFixture(
      packageJSON: """
      {
        "name": "vite-fixture",
        "scripts": {
          "dev": "vite"
        },
        "devDependencies": {
          "vite": "^5.0.0"
        }
      }
      """
    )
    defer { try? FileManager.default.removeItem(at: projectURL) }

    let detected = DevServerManager.detectProject(at: projectURL.path)

    #expect(detected.framework == .vite)
    #expect(detected.readinessPatterns.contains(where: { $0.lowercased() == "vite" }) == false)
    #expect(detected.readinessPatterns.contains("ready in"))
    #expect(detected.readinessPatterns.contains("localhost:"))
  }

  @Test("Astro readiness patterns avoid matching the echoed framework command")
  func astroReadinessPatternsAvoidCommandEcho() throws {
    let projectURL = try makeProjectFixture(
      packageJSON: """
      {
        "name": "astro-fixture",
        "scripts": {
          "dev": "astro dev"
        },
        "dependencies": {
          "astro": "^5.0.0"
        }
      }
      """
    )
    defer { try? FileManager.default.removeItem(at: projectURL) }

    let detected = DevServerManager.detectProject(at: projectURL.path)

    #expect(detected.framework == .astro)
    #expect(detected.readinessPatterns.contains(where: { $0.lowercased() == "astro" }) == false)
    #expect(detected.readinessPatterns.contains("ready in"))
    #expect(detected.readinessPatterns.contains("localhost:"))
  }

  @Test("Sanitizes malformed agent localhost URL before connecting")
  func sanitizesMalformedAgentLocalhostURLBeforeConnecting() {
    let key = "test-\(UUID().uuidString)"
    let malformedURL = URL(string: "http://localhost:3000/**.")!

    DevServerManager.shared.connectToExistingServer(for: key, url: malformedURL)
    defer { DevServerManager.shared.stopServer(for: key) }

    let state: DevServerState = DevServerManager.shared.state(for: key)
    guard case .ready(let url) = state else {
      Issue.record("Expected ready server state")
      return
    }

    #expect(url.absoluteString == "http://localhost:3000")
  }

  @Test("Failing a server leaves the failed state visible and clears external tracking")
  func failingServerLeavesFailedStateVisible() {
    let key = "test-\(UUID().uuidString)"
    DevServerManager.shared.connectToExistingServer(for: key, url: URL(string: "http://localhost:3000")!)

    DevServerManager.shared.failServer(for: key, error: "Connection refused")
    defer { DevServerManager.shared.stopServer(for: key) }

    let state: DevServerState = DevServerManager.shared.state(for: key)
    guard case .failed(let error) = state else {
      Issue.record("Expected failed server state")
      return
    }

    #expect(error == "Connection refused")
    #expect(DevServerManager.shared.isExternalServer(for: key) == false)
  }

  @Test("Storybook server uses compound key with :storybook suffix")
  func storybookServerUsesCompoundKey() {
    let sessionId = "test-\(UUID().uuidString)"
    let storybookKey = "\(sessionId):storybook"

    let initialStorybookState: DevServerState = DevServerManager.shared.state(for: storybookKey)
    #expect(initialStorybookState == .idle)

    let url = URL(string: "http://localhost:6006")!
    DevServerManager.shared.connectToExistingServer(for: storybookKey, url: url)
    defer { DevServerManager.shared.stopServer(for: storybookKey) }

    guard case .ready(let readyURL) = DevServerManager.shared.storybookState(for: sessionId) else {
      Issue.record("Expected ready storybook server state")
      return
    }
    #expect(readyURL.absoluteString == "http://localhost:6006")

    let appState: DevServerState = DevServerManager.shared.state(for: sessionId)
    #expect(appState == .idle)
  }

  @Test("Production recipe gate preserves idempotence and requires an explicit owned restart")
  func recipeChangesRequireOwnedRestart() throws {
    let original = ResultServerRecipeIdentity(projectPath: "/tmp/recipe", executable: "bun", arguments: ["dev"], port: 3000)
    let changed = ResultServerRecipeIdentity(projectPath: "/tmp/recipe", executable: "bun", arguments: ["dev", "--new"], port: 3001)
    #expect(try DevServerManager.resultRecipeAction(state: .waitingForReady, active: original,
      requested: original, ownsProcess: true, restart: false) == .reuse)
    #expect(try DevServerManager.resultRecipeAction(state: .detecting, active: original,
      requested: original, ownsProcess: false, restart: false) == .reuse)
    #expect(throws: ResultRecipeError.self) {
      try DevServerManager.resultRecipeAction(state: .waitingForReady, active: original,
        requested: changed, ownsProcess: true, restart: false)
    }
    #expect(try DevServerManager.resultRecipeAction(state: .waitingForReady, active: original,
      requested: changed, ownsProcess: true, restart: true) == .restart)
    #expect(throws: ResultRecipeError.self) {
      try DevServerManager.resultRecipeAction(state: .waitingForReady, active: nil,
        requested: changed, ownsProcess: true, restart: true)
    }
    #expect(throws: ResultRecipeError.self) {
      try DevServerManager.resultRecipeAction(state: .waitingForReady, active: original,
        requested: changed, ownsProcess: false, restart: true)
    }
  }

  @Test("Production start and restart leave an external result server untouched")
  func recipeCannotReplaceExternalServer() async throws {
    let key = "test-\(UUID()):result"
    let url = URL(string: "http://localhost:3000")!
    let manager = DevServerManager.shared
    manager.connectToExistingServer(for: key, url: url)
    defer { manager.stopServer(for: key) }
    for restart in [false, true] {
      do {
        try await manager.startRecipe(for: key, projectPath: "/tmp/recipe", executable: "must-not-run",
          arguments: [], port: 3001, restart: restart)
        Issue.record("External server should refuse recipe process operations")
      } catch { #expect(error is ResultRecipeError) }
      let state: DevServerState = manager.state(for: key)
      #expect(state == .ready(url: url))
      #expect(manager.isExternalServer(for: key))
    }
  }

  @Test("Port selection respects pending Workbench claims and occupied sockets")
  func portSelectionSkipsBusyPorts() {
    let claimed = Set([5173, 5175])
    let available: (Int) -> Bool = { $0 != 5174 }
    #expect(DevServerManager.selectPreviewPort(startingAt: 5173, allowsAlternates: true,
      claimed: claimed, isAvailable: available) == 5176)
    #expect(DevServerManager.selectPreviewPort(startingAt: 5173, allowsAlternates: false,
      claimed: claimed, isAvailable: available) == nil)
    #expect(DevServerManager.selectPreviewPort(startingAt: 65535, allowsAlternates: true,
      claimed: [65535], isAvailable: available) == nil)
    #expect(DevServerManager.selectPreviewPort(startingAt: 0, allowsAlternates: true,
      claimed: [], isAvailable: available) == nil)
  }

  @Test("Fixed-port auto-detected servers keep their default port; recipes and injectable servers fail")
  func fixedPortFallback() {
    #expect(DevServerManager.fallbackPreviewPort(defaultPort: 3000, isRecipe: false,
      canOverridePort: false) == 3000)
    #expect(DevServerManager.fallbackPreviewPort(defaultPort: 6006, isRecipe: false,
      canOverridePort: false) == 6006)
    #expect(DevServerManager.fallbackPreviewPort(defaultPort: 3000, isRecipe: true,
      canOverridePort: false) == nil)
    #expect(DevServerManager.fallbackPreviewPort(defaultPort: 5173, isRecipe: false,
      canOverridePort: true) == nil)
    #expect(DevServerManager.fallbackPreviewPort(defaultPort: 0, isRecipe: false,
      canOverridePort: false) == nil)
  }

  @Test("A saved preview cannot open or launch on a second checkout's claimed port")
  func recipeRefusesOtherCheckoutPort() async throws {
    let manager = DevServerManager(portIsAvailable: { _ in false })
    let url = try #require(URL(string: "http://localhost:3000"))
    manager.connectToExistingServer(for: "worktree-a", url: url, projectPath: "/tmp/preview-a")
    let other = ResultServerRecipeIdentity(projectPath: "/tmp/preview-b", executable: "npm",
      arguments: ["run", "dev"], port: 3000)
    #expect(throws: ResultRecipeError.self) {
      try manager.validateRecipe(for: "worktree-b:result", identity: other)
    }
    do {
      try await manager.startRecipe(for: "worktree-b:result", projectPath: other.projectPath,
        executable: other.executable, arguments: other.arguments, port: other.port)
      Issue.record("Expected the occupied port to block launch")
    } catch ResultRecipeError.portInUse(let port) {
      #expect(port == 3000)
    }
    #expect(manager.state(for: "worktree-b:result") == .idle)
    #expect(manager.state(for: "worktree-a") == .ready(url: url))

    let same = ResultServerRecipeIdentity(projectPath: "/tmp/preview-a/web", executable: "npm",
      arguments: ["run", "dev"], port: 3000, worktreePath: "/tmp/preview-a/")
    try manager.validateRecipe(for: "same-checkout:result", identity: same)
    manager.stopServer(for: "worktree-a")
    try manager.validateRecipe(for: "worktree-b:result", identity: other)
  }

  @Test("Connecting the same port from another checkout shows a collision")
  func attachingPortKeepsOriginalCheckout() throws {
    let manager = DevServerManager(portIsAvailable: { _ in false })
    let url = try #require(URL(string: "http://localhost:3000"))
    manager.connectToExistingServer(for: "first", url: url, projectPath: "/tmp/preview-a")
    manager.connectToExistingServer(for: "other", url: url, projectPath: "/tmp/preview-b")
    #expect(manager.state(for: "other") == .failed(error: ResultRecipeError.portInUse(3000).localizedDescription))
    #expect(manager.state(for: "first") == .ready(url: url))
    manager.connectToExistingServer(for: "shared", url: url, projectPath: "/tmp/preview-a")
    #expect(manager.state(for: "shared") == .ready(url: url))
  }

  @Test("A released external claim cannot return without an explicit attachment")
  func releasedExternalPortIsReusable() throws {
    let port = 3000
    var portIsAvailable = false
    let manager = DevServerManager(portIsAvailable: { _ in portIsAvailable })
    let url = try #require(URL(string: "http://localhost:\(port)"))
    let firstPath = "/tmp/preview-a"
    let secondPath = "/tmp/preview-b"
    manager.connectToExistingServer(for: "first", url: url, projectPath: firstPath)

    #expect(throws: ResultRecipeError.self) {
      try manager.validatePreviewPort(port, for: "second", worktreePath: secondPath)
    }
    portIsAvailable = true
    try manager.validatePreviewPort(port, for: "second", worktreePath: secondPath)
    #expect(!manager.isExternalServer(for: "first"))
    #expect(manager.state(for: "first") == .failed(
      error: "The agent’s preview server is no longer listening on port \(port)."))

    // A new listener must not restore the old checkout's claim.
    portIsAvailable = false
    manager.connectToExistingServer(for: "second", url: url, projectPath: secondPath)
    #expect(manager.state(for: "second") == .ready(url: url))
    #expect(throws: ResultRecipeError.self) {
      try manager.validatePreviewPort(port, for: "first", worktreePath: firstPath)
    }

    manager.stopServer(for: "second")
    manager.connectToExistingServer(for: "first", url: url, projectPath: firstPath)
    #expect(throws: ResultRecipeError.self) {
      try manager.validatePreviewPort(port, for: "second", worktreePath: secondPath)
    }
  }

  @Test("Preview sessions at a worktree root and its launch subdirectory share a port claim")
  func checkoutClaimUsesGitRoot() throws {
    let manager = DevServerManager(portIsAvailable: { _ in false })
    let url = try #require(URL(string: "http://localhost:3000"))
    let root = try makeProjectFixture(packageJSON: "{}")
    defer { try? FileManager.default.removeItem(at: root) }
    let web = root.appendingPathComponent("web", isDirectory: true)
    try FileManager.default.createDirectory(at: web, withIntermediateDirectories: true)
    try "gitdir: /tmp/fixture-worktree".write(to: root.appendingPathComponent(".git"),
      atomically: true, encoding: .utf8)
    manager.connectToExistingServer(for: "web", url: url, projectPath: web.path)
    manager.connectToExistingServer(for: "root", url: url, projectPath: root.path)
    #expect(manager.state(for: "root") == .ready(url: url))
  }

  private func makeProjectFixture(packageJSON: String) throws -> URL {
    let rootURL = FileManager.default.temporaryDirectory
      .appendingPathComponent("DevServerManagerTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
    try packageJSON.write(
      to: rootURL.appendingPathComponent("package.json"),
      atomically: true,
      encoding: .utf8
    )
    return rootURL
  }
}
