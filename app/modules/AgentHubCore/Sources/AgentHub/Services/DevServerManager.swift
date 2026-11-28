//
//  DevServerManager.swift
//  AgentHub
//
//  Manages dev server lifecycle: project detection, process spawning,
//  readiness monitoring, and cleanup.
//

import Foundation
import Storybook

// MARK: - DevServerManager

/// Manages dev server processes for web preview.
///
/// Automatically detects project type from `package.json`, starts the appropriate
/// dev server command, monitors output for readiness signals, and provides the
/// localhost URL to the UI. One server per project path, with full lifecycle cleanup.
@MainActor
@Observable
public final class DevServerManager {

  // MARK: - Singleton

  public static let shared = DevServerManager()
  private let portIsAvailable: (Int) -> Bool
  private let listenerInspector: any PreviewListenerInspecting

  init(
    portIsAvailable: @escaping (Int) -> Bool = DevServerManager.isPortAvailable,
    listenerInspector: any PreviewListenerInspecting = DarwinPreviewListenerInspector()
  ) {
    self.portIsAvailable = portIsAvailable
    self.listenerInspector = listenerInspector
  }

  // MARK: - Observable State

  /// Server state per project path (observed by WebPreviewView)
  private(set) var servers: [String: DevServerState] = [:]
  private(set) var serverProjectPaths: [String: String] = [:]

  // MARK: - Internal Tracking

  private var processes: [String: Process] = [:]
  private var outputPipes: [String: (stdout: Pipe, stderr: Pipe)] = [:]
  private var readinessTasks: [String: Task<Void, Never>] = [:]
  private var assignedPorts: [String: Int] = [:]
  private var serverWorktreePaths: [String: String] = [:]
  private var retiringProcesses: [Int: Process] = [:]
  private var launchAttempts: [String: UUID] = [:]
  private var attachmentAttempts: [String: UUID] = [:]
  private var externalServers: Set<String> = []
  private var externalListeners: [String: PreviewListenerIdentity] = [:]
  private var resultRecipes: [String: ResultServerRecipeIdentity] = [:]

  // MARK: - Public API

  /// Returns the current state for a key (session ID or project path), or `.idle` if none
  public func state(for key: String) -> DevServerState {
    servers[key] ?? .idle
  }

  /// Connects the preview to an existing dev server (e.g. one started by the agent).
  /// Does not spawn a process — just points the preview at the given URL.
  public func connectToExistingServer(for key: String, url: URL, projectPath: String? = nil) async {
    guard let normalizedURL = LocalhostURLNormalizer.sanitize(url), let port = normalizedURL.port,
      (1...65535).contains(port) else {
      AppLogger.devServer.warning("[DevServerManager] Ignoring invalid agent server URL for key=\(key): \(url.absoluteString)")
      return
    }
    let path = projectPath.map(Self.previewPath)
    let checkout = path.map(Self.previewWorktreePath)
    let attempt = UUID()
    attachmentAttempts[key] = attempt
    defer {
      if attachmentAttempts[key] == attempt { attachmentAttempts.removeValue(forKey: key) }
    }
    let listener = checkout == nil ? nil : await listenerInspector.listener(on: port)
    guard !Task.isCancelled, attachmentAttempts[key] == attempt else { return }
    let compatibleListener = normalizedURL.host == "127.0.0.1" && listener?.acceptsIPv4 == false ? nil : listener
    if let compatibleListener, !listenerInspector.isCurrent(compatibleListener) {
      failServer(for: key, error: Self.externalListenerStoppedMessage(port: port))
      return
    }
    let replacement: PreviewListenerIdentity? = compatibleListener.flatMap { listener in
      guard let checkout, let directory = listener.workingDirectory,
        Self.previewWorktreePath(directory) == checkout else { return nil }
      return listener
    }
    if let checkout, portBelongsToOtherCheckout(port, from: key, worktreePath: checkout, replacement: replacement) {
      failServer(for: key, error: ResultRecipeError.portInUse(port).localizedDescription)
      return
    }

    // Don't reconnect if already connected to the same URL
    if case .ready(let existingURL) = servers[key], existingURL == normalizedURL {
      return
    }
    AppLogger.devServer.info("[DevServerManager] Connecting key=\(key) to agent's server at \(normalizedURL.absoluteString)")
    externalServers.insert(key)
    externalListeners[key] = compatibleListener
    serverProjectPaths[key] = path
    serverWorktreePaths[key] = checkout
    assignedPorts[key] = port
    servers[key] = .ready(url: normalizedURL)
  }

  /// Whether the server for this key is an external one (started by the agent, not us)
  public func isExternalServer(for key: String) -> Bool {
    externalServers.contains(key)
  }

  /// Starts a dev server for the given key (typically session ID) at the specified project path.
  /// Idempotent: if already running or ready, returns immediately.
  public func startServer(for key: String, projectPath: String) async {
    await startServer(for: key, projectPath: projectPath, forceFramework: nil)
  }

  /// Internal overload that allows bypassing framework auto-detection (used for Storybook).
  func startServer(for key: String, projectPath: String, forceFramework: ProjectFramework?,
    recipe: DetectedProject? = nil, worktreePath: String? = nil, releasedPort: Int? = nil) async {
    // Guard: already in an active state
    switch servers[key] {
    case .ready, .starting, .waitingForReady, .detecting, .stopping:
      return
    default:
      break
    }

    let attempt = UUID()
    attachmentAttempts.removeValue(forKey: key)
    launchAttempts[key] = attempt
    defer {
      if launchAttempts[key] == attempt { launchAttempts.removeValue(forKey: key) }
    }
    serverProjectPaths[key] = Self.previewPath(projectPath)
    servers[key] = .detecting

    // 1. Detect project type (off main thread for file I/O)
    let (detected, checkout) = await Task.detached { [projectPath, forceFramework, recipe, worktreePath] in
      let checkout = worktreePath.map(Self.previewPath) ?? Self.previewWorktreePath(projectPath)
      if let recipe { return (recipe, checkout) }
      if let framework = forceFramework {
        return (DevServerManager.detectProject(at: projectPath, framework: framework), checkout)
      }
      return (DevServerManager.detectProject(at: projectPath), checkout)
    }.value

    // 2. Find executable
    let command = detected.command
    let executablePath = await Task.detached {
      TerminalLauncher.findExecutable(command: command, additionalPaths: nil)
    }.value

    guard launchAttempts[key] == attempt, servers[key] == .detecting else { return }
    guard !Task.isCancelled else {
      disposeManagedServer(for: key, finalState: .idle, logAction: "Cancelling")
      return
    }
    guard let executablePath else {
      servers[key] = .failed(
        error: "Could not find '\(detected.command)'. Make sure it's installed and in your PATH."
      )
      return
    }

    // Select and claim under the same actor turn. A different launch can reach
    // preflight before this process has bound the port.
    let canOverridePort = detected.allowsPortInjection
      && (detected.arguments.last == "-p" || detected.arguments.last == "--port" || detected.framework == .staticHTML)
    // A restart may reuse the port its own stopped server just released: the
    // probe can still see that socket in TIME_WAIT.
    let selectedPort = Self.selectPreviewPort(
      startingAt: detected.defaultPort,
      allowsAlternates: canOverridePort,
      claimed: occupiedPorts(excluding: key),
      isAvailable: { $0 == releasedPort || portIsAvailable($0) }
    )
    guard let port = selectedPort ?? Self.fallbackPreviewPort(
      defaultPort: detected.defaultPort, isRecipe: recipe != nil, canOverridePort: canOverridePort
    ) else {
      let reason = canOverridePort
        ? "No preview port is available near \(detected.defaultPort). Stop another preview and try again."
        : ResultRecipeError.portInUse(detected.defaultPort).localizedDescription
      disposeManagedServer(for: key, finalState: .failed(error: reason), logAction: "Failing")
      return
    }

    assignedPorts[key] = port
    serverWorktreePaths[key] = checkout

    AppLogger.devServer.info(
      "[DevServerManager] Starting \(detected.framework.rawValue) server for key=\(key) at \(projectPath) on port \(port)"
    )

    servers[key] = .starting(
      message: "Starting \(detected.framework.rawValue) dev server..."
    )

    // 4. Spawn process
    do {
      let process = try spawnServerProcess(
        key: key,
        executablePath: executablePath,
        detected: detected,
        projectPath: projectPath,
        port: port
      )

      processes[key] = process
      Task {
        await TerminalProcessRegistry.shared.register(
          pid: process.processIdentifier,
          kind: .devServer,
          terminalKey: key,
          projectPath: projectPath,
          expectedExecutable: URL(fileURLWithPath: executablePath).lastPathComponent
        )
      }

      servers[key] = .waitingForReady

      // 5. Monitor for readiness
      readinessTasks[key] = Task { [weak self] in
        await self?.monitorForReadiness(
          key: key,
          process: process,
          port: port,
          patterns: detected.readinessPatterns
        )
      }
    } catch {
      disposeManagedServer(for: key, finalState: .failed(error: error.localizedDescription), logAction: "Failing")
    }
  }

  /// A changed recipe needs an explicit restart. Unknown/external servers are never stopped here.
  func validateRecipe(for key: String, identity: ResultServerRecipeIdentity) throws {
    _ = try recipeAction(for: key, identity: identity, restart: false)
    try validatePreviewPort(identity.port, for: key, worktreePath: identity.worktreePath)
  }

  func validatePreviewPort(_ port: Int, for key: String, worktreePath: String) throws {
    if portBelongsToOtherCheckout(port, from: key, worktreePath: Self.previewWorktreePath(worktreePath)) {
      throw ResultRecipeError.portInUse(port)
    }
  }

  private func recipeAction(for key: String, identity: ResultServerRecipeIdentity,
    restart: Bool) throws -> ResultServerRecipeAction {
    try Self.resultRecipeAction(state: servers[key] ?? .idle, active: resultRecipes[key],
      requested: identity, ownsProcess: processes[key] != nil && !externalServers.contains(key), restart: restart)
  }

  /// The same gate drives validation and start/restart, including after an async health check.
  static func resultRecipeAction(state: DevServerState, active: ResultServerRecipeIdentity?,
    requested: ResultServerRecipeIdentity, ownsProcess: Bool, restart: Bool) throws -> ResultServerRecipeAction {
    switch state {
    case .idle, .failed:
      if ownsProcess {
        guard active != nil else { throw ResultRecipeError.notOwned }
        guard restart else { throw ResultRecipeError.changed }
        return .restart
      }
      guard !restart else { throw ResultRecipeError.notOwned }
      return .start
    case .detecting where active == requested && !restart:
      return .reuse
    case .ready, .starting, .waitingForReady, .detecting:
      guard ownsProcess, let active else { throw ResultRecipeError.notOwned }
      if restart { return .restart }
      guard active == requested else { throw ResultRecipeError.changed }
      return .reuse
    default:
      throw ResultRecipeError.notOwned
    }
  }

  /// Explicit saved recipes share the same lifecycle and managed-process registry.
  func startRecipe(for key: String, projectPath: String, executable: String, arguments: [String],
    port: Int, restart: Bool = false, worktreePath: String? = nil) async throws {
    let identity = ResultServerRecipeIdentity(projectPath: projectPath, executable: executable,
      arguments: arguments, port: port, worktreePath: worktreePath)
    let action = try recipeAction(for: key, identity: identity, restart: restart)
    if action == .reuse { return }
    guard !occupiedPorts(excluding: key).contains(port),
      (action == .restart && assignedPorts[key] == port) || portIsAvailable(port)
    else { throw ResultRecipeError.portInUse(port) }
    if action == .restart {
      let previous = processes[key]
      stopServer(for: key)
      // Let the old listener release its port before the replacement starts.
      let attempt = UUID()
      launchAttempts[key] = attempt
      servers[key] = .stopping
      defer {
        if launchAttempts[key] == attempt {
          launchAttempts.removeValue(forKey: key)
          if servers[key] == .stopping { servers[key] = .idle }
        }
      }
      for _ in 0..<30 {
        guard previous?.isRunning == true else { break }
        try await Task.sleep(for: .milliseconds(100))
      }
      guard launchAttempts[key] == attempt, previous?.isRunning != true, servers[key] == .stopping,
        !externalServers.contains(key) else { throw ResultRecipeError.notOwned }
      servers[key] = .idle
    }
    resultRecipes[key] = identity
    let recipe = DetectedProject(framework: .unknown, command: executable, arguments: arguments,
      defaultPort: port, readinessPatterns: [], allowsPortInjection: false)
    await startServer(for: key, projectPath: projectPath, forceFramework: nil, recipe: recipe,
      worktreePath: identity.worktreePath, releasedPort: action == .restart ? port : nil)
  }

  /// Stops the server for a given key (session ID or project path).
  public func stopServer(for key: String) {
    attachmentAttempts.removeValue(forKey: key)
    // External servers (started by agent) — just reset state, no process to kill
    if externalServers.contains(key) {
      AppLogger.devServer.info("[DevServerManager] Disconnecting from external server for key=\(key)")
      disconnectExternalServer(for: key, finalState: .idle)
      return
    }

    disposeManagedServer(for: key, finalState: .idle, logAction: "Stopping")
  }

  private func disconnectExternalServer(for key: String, finalState: DevServerState) {
    externalServers.remove(key)
    externalListeners.removeValue(forKey: key)
    assignedPorts.removeValue(forKey: key)
    serverProjectPaths.removeValue(forKey: key)
    serverWorktreePaths.removeValue(forKey: key)
    servers[key] = finalState
  }

  /// Marks a managed server as failed and keeps the error visible to the UI.
  public func failServer(for key: String, error: String) {
    externalServers.remove(key)
    externalListeners.removeValue(forKey: key)
    disposeManagedServer(for: key, finalState: .failed(error: error), logAction: "Failing")
  }

  // MARK: - Storybook

  /// Starts a Storybook server alongside the main dev server.
  /// Uses a compound key `"{sessionId}:storybook"` to coexist with the primary server.
  public func startStorybookServer(for sessionId: String, projectPath: String) async {
    let key = "\(sessionId):storybook"
    await startServer(for: key, projectPath: projectPath, forceFramework: .storybook)
  }

  /// Stops the Storybook server for a given session.
  public func stopStorybookServer(for sessionId: String) {
    stopServer(for: "\(sessionId):storybook")
  }

  /// Current state of the Storybook server for a given session.
  public func storybookState(for sessionId: String) -> DevServerState {
    state(for: "\(sessionId):storybook")
  }

  /// Stops all running servers. Called on app quit.
  public func stopAllServers() {
    attachmentAttempts.removeAll()
    for key in Array(servers.keys) {
      stopServer(for: key)
    }
  }

  private func disposeManagedServer(
    for key: String,
    finalState: DevServerState,
    logAction: String
  ) {
    attachmentAttempts.removeValue(forKey: key)
    launchAttempts.removeValue(forKey: key)
    serverWorktreePaths.removeValue(forKey: key)
    resultRecipes.removeValue(forKey: key)
    readinessTasks[key]?.cancel()
    readinessTasks.removeValue(forKey: key)

    // Clean up pipe handlers
    if let pipes = outputPipes[key] {
      pipes.stdout.fileHandleForReading.readabilityHandler = nil
      pipes.stderr.fileHandleForReading.readabilityHandler = nil
    }
    outputPipes.removeValue(forKey: key)

    let port = assignedPorts.removeValue(forKey: key)
    guard let process = processes[key] else {
      servers[key] = finalState
      return
    }

    servers[key] = .stopping
    let pid = process.processIdentifier

    AppLogger.devServer.info("[DevServerManager] \(logAction) server for key=\(key) (PID: \(pid))")

    // SIGTERM to process group, then escalate
    if let port, process.isRunning { retiringProcesses[port] = process }
    if process.isRunning, killpg(pid, SIGTERM) != 0 {
      kill(pid, SIGTERM)
    }

    Task.detached {
      try? await Task.sleep(for: .milliseconds(500))
      if process.isRunning {
        if killpg(pid, SIGKILL) != 0 {
          kill(pid, SIGKILL)
        }
      }
    }

    Task {
      await TerminalProcessRegistry.shared.unregister(pid: pid)
    }
    processes.removeValue(forKey: key)
    servers[key] = finalState
  }

  // MARK: - Project Detection

  /// Returns a `DetectedProject` for a specific framework, bypassing auto-detection.
  /// Used when the caller already knows the framework (e.g. Storybook launched explicitly).
  nonisolated static func detectProject(at projectPath: String, framework: ProjectFramework) -> DetectedProject {
    mapFrameworkToProject(framework, projectPath: projectPath)
  }

  /// Detects the project framework from package.json and returns the appropriate server config.
  /// Uses shared `ProjectFramework.detect(at:)` for framework identification, then maps to
  /// the full `DetectedProject` with command, args, port, and readiness patterns.
  nonisolated static func detectProject(at projectPath: String) -> DetectedProject {
    let framework = ProjectFramework.detect(at: projectPath)
    return mapFrameworkToProject(framework, projectPath: projectPath)
  }

  private nonisolated static func mapFrameworkToProject(_ framework: ProjectFramework, projectPath: String) -> DetectedProject {
    switch framework {
    case .vite:
      return DetectedProject(
        framework: .vite,
        command: "npm",
        arguments: ["run", "dev", "--", "--port"],
        defaultPort: 5173,
        // Avoid matching npm's echoed command line (`vite --port ...`) before
        // the dev server has actually bound the socket.
        readinessPatterns: ["Local:", "localhost:", "ready in"]
      )
    case .nextjs:
      return DetectedProject(
        framework: .nextjs,
        command: "npm",
        arguments: ["run", "dev", "--", "-p"],
        defaultPort: 3000,
        readinessPatterns: ["Ready in", "started server", "localhost:"]
      )
    case .createReactApp:
      return DetectedProject(
        framework: .createReactApp,
        command: "npm",
        arguments: ["start"],
        defaultPort: 3000,
        readinessPatterns: ["Compiled successfully", "localhost:"]
      )
    case .angular:
      return DetectedProject(
        framework: .angular,
        command: "npm",
        arguments: ["start", "--", "--port"],
        defaultPort: 4200,
        readinessPatterns: ["Angular Live Development Server", "localhost:"]
      )
    case .vueCLI:
      return DetectedProject(
        framework: .vueCLI,
        command: "npm",
        arguments: ["run", "serve", "--", "--port"],
        defaultPort: 8080,
        readinessPatterns: ["App running at", "localhost:"]
      )
    case .astro:
      return DetectedProject(
        framework: .astro,
        command: "npm",
        arguments: ["run", "dev", "--", "--port"],
        defaultPort: 4321,
        // Avoid matching npm's echoed command line (`astro dev --port ...`)
        // before Astro prints its real ready banner or localhost URL.
        readinessPatterns: ["ready in", "localhost:"]
      )
    case .storybook:
      let scriptName = StorybookDetector.storybookScript(at: projectPath) ?? "storybook"
      // If the npm script already pins a port (e.g. `storybook dev -p 6006`),
      // honor it — npm appends our extra args AFTER the script's, and storybook
      // only respects the first `-p`, so adding our own would leave the actual
      // bind port out of sync with our tracked port.
      if let scriptPort = StorybookDetector.storybookScriptPort(at: projectPath) {
        return DetectedProject(
          framework: .storybook,
          command: "npm",
          arguments: ["run", scriptName],
          defaultPort: scriptPort,
          readinessPatterns: StorybookDetector.readinessPatterns,
          stdinPrefill: "y\n"
        )
      }
      return DetectedProject(
        framework: .storybook,
        command: "npm",
        arguments: ["run", scriptName, "--", "-p"],
        defaultPort: StorybookDetector.defaultPort,
        readinessPatterns: StorybookDetector.readinessPatterns,
        stdinPrefill: "y\n"
      )
    case .unknown:
      // Has package.json with scripts but no recognized framework
      let fm = FileManager.default
      let packageJsonPath = "\(projectPath)/package.json"
      var scripts: [String: String] = [:]
      if let data = fm.contents(atPath: packageJsonPath),
         let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
        scripts = json["scripts"] as? [String: String] ?? [:]
      }
      if scripts["dev"] != nil {
        return DetectedProject(
          framework: .unknown,
          command: "npm",
          arguments: ["run", "dev"],
          defaultPort: 3000,
          readinessPatterns: ["localhost:", "ready", "compiled", "started", "listening"]
        )
      }
      if scripts["start"] != nil {
        return DetectedProject(
          framework: .unknown,
          command: "npm",
          arguments: ["start"],
          defaultPort: 3000,
          readinessPatterns: ["localhost:", "ready", "compiled", "started", "listening"]
        )
      }
      if scripts["serve"] != nil {
        return DetectedProject(
          framework: .unknown,
          command: "npm",
          arguments: ["run", "serve"],
          defaultPort: 3000,
          readinessPatterns: ["localhost:", "ready", "compiled", "started", "listening"]
        )
      }
      if scripts["preview"] != nil {
        return DetectedProject(
          framework: .unknown,
          command: "npm",
          arguments: ["run", "preview"],
          defaultPort: 4173,
          readinessPatterns: ["localhost:", "ready", "compiled", "started", "listening"]
        )
      }
      return staticHTMLProject()
    case .staticHTML:
      return staticHTMLProject()
    }
  }

  private nonisolated static func staticHTMLProject() -> DetectedProject {
    DetectedProject(
      framework: .staticHTML,
      command: "python3",
      arguments: ["-m", "http.server", "--bind", "127.0.0.1"],
      defaultPort: 8000,
      readinessPatterns: ["Serving HTTP on"]
    )
  }

  // MARK: - Port Management

  nonisolated static func selectPreviewPort(
    startingAt preferred: Int,
    allowsAlternates: Bool,
    claimed: Set<Int>,
    isAvailable: (Int) -> Bool
  ) -> Int? {
    guard (1...65535).contains(preferred) else { return nil }
    let last = allowsAlternates ? min(preferred + 100, 65535) : preferred
    return (preferred...last).first { !claimed.contains($0) && isAvailable($0) }
  }

  /// When no free port is found. A saved recipe pins its port, so it fails.
  /// An auto-detected server whose port Workbench cannot inject keeps its own
  /// default: a restart can race the old process, and servers such as Storybook
  /// move to another port themselves and advertise it.
  static func fallbackPreviewPort(defaultPort: Int, isRecipe: Bool, canOverridePort: Bool) -> Int? {
    guard !isRecipe, !canOverridePort, (1...65535).contains(defaultPort) else { return nil }
    return defaultPort
  }

  private func occupiedPorts(excluding key: String) -> Set<Int> {
    retiringProcesses = retiringProcesses.filter { $0.value.isRunning }
    releaseExpiredExternalPorts()
    var occupied = Set(retiringProcesses.keys)
    for (otherKey, port) in assignedPorts where otherKey != key && holdsPort(otherKey) {
      occupied.insert(port)
    }
    return occupied
  }

  private func portBelongsToOtherCheckout(_ port: Int, from key: String, worktreePath: String,
    replacement: PreviewListenerIdentity? = nil) -> Bool {
    if retiringProcesses[port]?.isRunning == true { return true }
    releaseExpiredExternalPorts(matching: port, replacement: replacement)
    return assignedPorts.contains { otherKey, assignedPort in
      otherKey != key && assignedPort == port && holdsPort(otherKey)
        && serverWorktreePaths[otherKey] != worktreePath
    }
  }

  /// A new listener can take the port before a bind probe ever sees it free.
  /// Require an exited owner and different sockets before transferring a busy port.
  private func releaseExpiredExternalPorts(matching port: Int? = nil, replacement: PreviewListenerIdentity? = nil) {
    let claims = assignedPorts.filter { key, assignedPort in
      (port == nil || assignedPort == port) && externalServers.contains(key)
        && processes[key] == nil
    }
    let available = Set(claims.values).filter(portIsAvailable)
    for (key, claimedPort) in claims {
      let replaced: Bool
      if let replacement, let previous = externalListeners[key] {
        replaced = replacement.owner != previous.owner
          && replacement.sockets.isDisjoint(with: previous.sockets)
          && listenerInspector.hasExited(previous.owner)
      } else {
        replaced = false
      }
      if replaced || available.contains(claimedPort) {
        disconnectExternalServer(for: key, finalState: .failed(error: Self.externalListenerStoppedMessage(port: claimedPort)))
      }
    }
  }

  private static func externalListenerStoppedMessage(port: Int) -> String {
    "The agent’s preview server is no longer listening on port \(port)."
  }

  private func holdsPort(_ key: String) -> Bool {
    externalServers.contains(key) || processes[key]?.isRunning == true
  }

  private nonisolated static func previewPath(_ path: String) -> String {
    URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
  }

  private nonisolated static func previewWorktreePath(_ path: String) -> String {
    let canonical = previewPath(path)
    return TerminalFileOpenProjectResolver.gitRoot(containing: canonical) ?? canonical
  }

  private nonisolated static func isPortAvailable(_ port: Int) -> Bool {
    guard (1...65535).contains(port) else { return false }
    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = UInt16(port).bigEndian
    addr.sin_addr.s_addr = inet_addr("127.0.0.1")
    guard canBind(&addr, family: AF_INET) else { return false }

    // A localhost URL can resolve to either loopback address.
    var ipv6 = sockaddr_in6()
    ipv6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
    ipv6.sin6_family = sa_family_t(AF_INET6)
    ipv6.sin6_port = UInt16(port).bigEndian
    ipv6.sin6_addr = in6addr_loopback
    return canBind(&ipv6, family: AF_INET6)
  }

  private nonisolated static func canBind<Address>(_ address: inout Address, family: Int32) -> Bool {
    let socketFD = socket(family, SOCK_STREAM, 0)
    guard socketFD >= 0 else { return family == AF_INET6 && errno == EAFNOSUPPORT }
    defer { close(socketFD) }
    let result = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        bind(socketFD, $0, socklen_t(MemoryLayout<Address>.size))
      }
    }
    return result == 0 || (family == AF_INET6 && errno == EADDRNOTAVAIL)
  }

  // MARK: - Process Spawning

  private func spawnServerProcess(
    key: String,
    executablePath: String,
    detected: DetectedProject,
    projectPath: String,
    port: Int
  ) throws -> Process {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executablePath)

    // Build arguments: inject port based on framework conventions
    var args = detected.arguments
    if detected.allowsPortInjection && (args.last == "--port" || args.last == "-p") {
      args.append(String(port))
    } else if detected.allowsPortInjection && detected.framework == .staticHTML {
      // python3 -m http.server requires port as positional arg before --bind
      if let bindIndex = args.firstIndex(of: "--bind") {
        args.insert(String(port), at: bindIndex)
      } else {
        args.append(String(port))
      }
    }
    process.arguments = args
    AppLogger.devServer.info("[DevServerManager] Spawning: \(executablePath) \(args.joined(separator: " ")) in \(projectPath)")
    process.currentDirectoryURL = URL(fileURLWithPath: projectPath)

    // Environment: PATH with NVM/homebrew paths + framework-specific vars
    let homeDir = NSHomeDirectory()
    var environment = ProcessInfo.processInfo.environment
    let extraPaths = [
      "/usr/local/bin",
      "/opt/homebrew/bin",
      "\(homeDir)/.nvm/current/bin",
      "\(homeDir)/.nvm/versions/node/v22.16.0/bin",
      "\(homeDir)/.nvm/versions/node/v20.11.1/bin",
      "\(homeDir)/.nvm/versions/node/v18.19.0/bin",
      "\(homeDir)/.bun/bin",
      "/usr/bin"
    ]
    if let existingPath = environment["PATH"] {
      environment["PATH"] = extraPaths.joined(separator: ":") + ":" + existingPath
    } else {
      environment["PATH"] = extraPaths.joined(separator: ":")
    }

    // CRA reads PORT env var; BROWSER=none prevents auto-opening
    environment["PORT"] = String(port)
    environment["BROWSER"] = "none"
    process.environment = environment

    // Set up new process group for clean tree termination
    process.qualityOfService = .userInitiated

    let stdoutPipe = Pipe()
    let stderrPipe = Pipe()
    process.standardOutput = stdoutPipe
    process.standardError = stderrPipe

    // Pre-feed stdin for tools that gate on interactive prompts (e.g. Storybook
    // asking to use an alternate port). The bytes sit in the pipe; tools that
    // never call `read()` simply ignore them.
    if let prefill = detected.stdinPrefill, let prefillData = prefill.data(using: .utf8) {
      let stdinPipe = Pipe()
      process.standardInput = stdinPipe
      try? stdinPipe.fileHandleForWriting.write(contentsOf: prefillData)
      try? stdinPipe.fileHandleForWriting.close()
    }

    outputPipes[key] = (stdoutPipe, stderrPipe)

    // Set up readiness handlers BEFORE starting the process
    // to avoid race conditions with fast-starting servers (e.g. python http.server)
    setupReadinessHandlers(
      key: key,
      process: process,
      port: port,
      patterns: detected.readinessPatterns
    )

    try process.run()
    return process
  }

  // MARK: - Readiness Monitoring

  private func setupReadinessHandlers(
    key: String,
    process: Process,
    port: Int,
    patterns: [String]
  ) {
    guard let pipes = outputPipes[key] else { return }

    let handler: @Sendable (FileHandle) -> Void = { [weak self, weak process] handle in
      let data = handle.availableData
      guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }
      Task { @MainActor [weak self, weak process] in
        guard let self, let process, self.processes[key] === process else { return }
        self.handleServerOutput(text, key: key, port: port, patterns: patterns)
      }
    }

    pipes.stdout.fileHandleForReading.readabilityHandler = handler
    pipes.stderr.fileHandleForReading.readabilityHandler = handler
  }

  private func monitorForReadiness(
    key: String,
    process: Process,
    port: Int,
    patterns: [String]
  ) async {
    // Process termination handler
    process.terminationHandler = { [weak self] proc in
      Task { @MainActor [weak self] in
        guard let self, self.processes[key] === proc else { return }
        // Only handle if we're still waiting
        switch self.servers[key] {
        case .waitingForReady, .starting:
          self.servers[key] = .failed(
            error: "Server process exited with code \(proc.terminationStatus) before becoming ready."
          )
        default:
          break
        }
      }
    }

    // Timeout: if not ready after 30 seconds, assume ready on expected port
    try? await Task.sleep(for: .seconds(30))

    guard !Task.isCancelled, processes[key] === process else { return }
    if case .waitingForReady = servers[key] {
      if process.isRunning {
        AppLogger.devServer.info("[DevServerManager] Timeout reached for key=\(key), assuming server is ready on port \(port)")
        let url = URL(string: "http://localhost:\(port)")!
        servers[key] = .ready(url: url)
        cleanupPipeHandlers(for: key)
      }
    }
  }

  private func handleServerOutput(
    _ text: String,
    key: String,
    port: Int,
    patterns: [String]
  ) {
    // Only process if still waiting
    guard case .waitingForReady = servers[key] else { return }

    AppLogger.devServer.debug("[DevServerManager] [\(key)] \(text)")

    let lowered = text.lowercased()
    for pattern in patterns {
      if lowered.contains(pattern.lowercased()) {
        let url = extractURL(from: text) ?? URL(string: "http://localhost:\(port)")!
        if let advertisedPort = url.port, advertisedPort != port {
          guard !occupiedPorts(excluding: key).contains(advertisedPort) else {
            failServer(for: key, error: ResultRecipeError.portInUse(advertisedPort).localizedDescription)
            return
          }
          assignedPorts[key] = advertisedPort
        }
        AppLogger.devServer.info("[DevServerManager] Server ready for key=\(key) at \(url.absoluteString)")
        servers[key] = .ready(url: url)
        cleanupPipeHandlers(for: key)
        return
      }
    }
  }

  /// Extracts a localhost URL from server output text
  private func extractURL(from text: String) -> URL? {
    LocalhostURLNormalizer.extractFirstURL(from: text)
  }

  private func cleanupPipeHandlers(for key: String) {
    // Keep draining after readiness: with no reader the child fills the 64KB
    // pipe buffer and blocks on write, freezing the dev server. Handlers are
    // only truly nil-ed in disposeManagedServer when the server stops.
    if let pipes = outputPipes[key] {
      let drain: @Sendable (FileHandle) -> Void = { handle in
        _ = handle.availableData
      }
      pipes.stdout.fileHandleForReading.readabilityHandler = drain
      pipes.stderr.fileHandleForReading.readabilityHandler = drain
    }
  }
}

// MARK: - StorybookService Conformance

extension DevServerManager: StorybookService {
  public func start(for sessionId: String, projectPath: String) async {
    await startStorybookServer(for: sessionId, projectPath: projectPath)
  }

  public func stop(for sessionId: String) {
    stopStorybookServer(for: sessionId)
  }

  public func state(for sessionId: String) -> StorybookServerState {
    let key = "\(sessionId):storybook"
    switch servers[key] {
    case .idle, .detecting, .stopping, nil:
      return .idle
    case .starting, .waitingForReady:
      return .starting
    case .ready(let url):
      return .ready(url: url)
    case .failed(let error):
      return .failed(error: error)
    }
  }
}
