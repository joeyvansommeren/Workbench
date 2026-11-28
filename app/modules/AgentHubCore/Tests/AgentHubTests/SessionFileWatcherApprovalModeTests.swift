import Combine
import Foundation
import os
import Testing

@testable import AgentHubCore

@Suite("SessionFileWatcher approval modes")
struct SessionFileWatcherApprovalModeTests {

  @Test("Auto mode suppresses timeout-inferred approval state")
  func autoModeSuppressesTimeoutInferredApprovalState() async throws {
    let fixture = try Fixture()
    defer { fixture.teardown() }

    try fixture.writeSessionFile(lines: [
      try Self.toolUseLine(
        id: "tu-auto",
        toolName: "Edit",
        timestamp: Date().addingTimeInterval(-10)
      )
    ])
    try fixture.writeSidecarLines([
      [
        "event": "observed",
        "toolName": "Edit",
        "toolUseId": "tu-auto",
        "timestamp": Self.timestamp(Date()),
        "permissionMode": "auto",
        "input": ["file_path": "/tmp/x.swift", "old_string": "a", "new_string": "b"],
      ]
    ])

    let watcher = fixture.makeWatcher()
    await watcher.setApprovalTimeout(1)
    await watcher.startMonitoring(
      sessionId: fixture.sessionId,
      projectPath: fixture.projectPath,
      sessionFilePath: fixture.sessionFileURL.path
    )

    let state = await watcher.getState(sessionId: fixture.sessionId)
    #expect(state?.status == .executingTool(name: "Edit"))
    #expect(state?.pendingToolUse == nil)
    await watcher.stopMonitoring(sessionId: fixture.sessionId)
  }

  @Test("An ordinary tool call does not imply permission is needed")
  func ordinaryToolCallDoesNotImplyPermission() async throws {
    let fixture = try Fixture()
    defer { fixture.teardown() }

    try fixture.writeSessionFile(lines: [
      try Self.toolUseLine(
        id: "tu-default",
        toolName: "Edit",
        timestamp: Date().addingTimeInterval(-10)
      )
    ])

    let watcher = fixture.makeWatcher()
    await watcher.setApprovalTimeout(1)
    await watcher.startMonitoring(
      sessionId: fixture.sessionId,
      projectPath: fixture.projectPath,
      sessionFilePath: fixture.sessionFileURL.path
    )

    let state = await watcher.getState(sessionId: fixture.sessionId)
    #expect(state?.status == .executingTool(name: "Edit"))
    #expect(state?.pendingToolUse == nil)
    await watcher.stopMonitoring(sessionId: fixture.sessionId)
  }

  @Test("PermissionRequest sidecar event surfaces real approval")
  func permissionRequestSidecarEventSurfacesRealApproval() async throws {
    let fixture = try Fixture()
    defer { fixture.teardown() }

    try fixture.writeSessionFile(lines: [])
    try fixture.writeSidecarLines([
      [
        "event": "pending",
        "toolName": "Bash",
        "toolUseId": "tu-request",
        "timestamp": Self.timestamp(Date()),
        "permissionMode": "default",
        "input": ["command": "npm test"],
      ]
    ])

    let watcher = fixture.makeWatcher()
    await watcher.startMonitoring(
      sessionId: fixture.sessionId,
      projectPath: fixture.projectPath,
      sessionFilePath: fixture.sessionFileURL.path
    )

    let state = await watcher.getState(sessionId: fixture.sessionId)
    #expect(state?.status == .awaitingApproval(tool: "Bash"))
    #expect(state?.pendingToolUse?.toolUseId == "tu-request")
    await watcher.stopMonitoring(sessionId: fixture.sessionId)
  }

  @Test("Auto mode suppresses stale pending sidecar approval")
  func autoModeSuppressesStalePendingSidecarApproval() async throws {
    let fixture = try Fixture()
    defer { fixture.teardown() }

    try fixture.writeSessionFile(lines: [])
    try fixture.writeSidecarLines([
      [
        "event": "pending",
        "toolName": "Bash",
        "toolUseId": "tu-auto-request",
        "timestamp": Self.timestamp(Date()),
        "permissionMode": "auto",
        "input": ["command": "npm test"],
      ]
    ])

    let watcher = fixture.makeWatcher()
    await watcher.startMonitoring(
      sessionId: fixture.sessionId,
      projectPath: fixture.projectPath,
      sessionFilePath: fixture.sessionFileURL.path
    )

    let state = await watcher.getState(sessionId: fixture.sessionId)
    #expect(state?.status == .idle)
    #expect(state?.pendingToolUse == nil)
    await watcher.stopMonitoring(sessionId: fixture.sessionId)
  }

  @Test("Approval alerts deduplicate replays while distinct requests still alert")
  func deduplicatesApprovalAlerts() async throws {
    let fixture = try Fixture()
    defer { fixture.teardown() }
    try fixture.writeSessionFile(lines: [])
    let now = Date()
    let initialRequest = SessionJSONLParser.PendingToolInfo(
      toolName: "Write", toolUseId: "existing", timestamp: now, input: nil, codeChangeInput: nil)
    let sidecar = ApprovalNotificationTestSidecar(initialRequest: initialRequest)
    let notifications = ApprovalNotificationTestRecorder()
    let watcher = SessionFileWatcher(
      claudePath: fixture.baseURL.path, approvalNotificationService: notifications, hookSidecarWatcher: sidecar)
    let states = TestCallbackReceipt()
    let observation = watcher.statePublisher.sink { _ in states.record() }
    defer { observation.cancel() }
    await watcher.startMonitoring(
      sessionId: fixture.sessionId, projectPath: fixture.projectPath, sessionFilePath: fixture.sessionFileURL.path)
    let initialState = await watcher.getState(sessionId: fixture.sessionId)
    #expect(initialState?.pendingToolUse?.toolUseId == "existing")
    #expect(notifications.tools.isEmpty)

    let first = SessionJSONLParser.PendingToolInfo(
      toolName: "Bash", toolUseId: "first", timestamp: now, input: nil, codeChangeInput: nil)
    let second = SessionJSONLParser.PendingToolInfo(
      toolName: "Bash", toolUseId: "second", timestamp: now, input: nil, codeChangeInput: nil)
    let legacyID = "hook-\(fixture.sessionId)"
    let legacy = SessionJSONLParser.PendingToolInfo(
      toolName: "Read", toolUseId: legacyID, timestamp: now, input: nil, codeChangeInput: nil)
    let laterLegacy = SessionJSONLParser.PendingToolInfo(
      toolName: "Edit", toolUseId: legacyID, timestamp: now.addingTimeInterval(1), input: nil, codeChangeInput: nil)
    let missingID = SessionJSONLParser.PendingToolInfo(
      toolName: "Grep", toolUseId: "", timestamp: now, input: nil, codeChangeInput: nil)
    let laterMissingID = SessionJSONLParser.PendingToolInfo(
      toolName: "Glob", toolUseId: "", timestamp: now.addingTimeInterval(1), input: nil, codeChangeInput: nil)
    let observed: [SessionJSONLParser.PendingToolInfo?] = [
      nil, initialRequest, first, first, nil, first, second, legacy, laterLegacy, missingID, missingID, laterMissingID,
    ]
    for request in observed {
      sidecar.subject.send(SidecarUpdate(sessionId: fixture.sessionId, info: request))
    }
    let suppressed = SessionJSONLParser.PendingToolInfo(
      toolName: "Bash", toolUseId: "bypassed", timestamp: now, input: nil, codeChangeInput: nil)
    let question = SessionJSONLParser.PendingToolInfo(
      toolName: "AskUserQuestion", toolUseId: "question", timestamp: now, input: nil, codeChangeInput: nil)
    for request in [suppressed, question, question] {
      sidecar.subject.send(SidecarUpdate(sessionId: fixture.sessionId, info: request,
        permissionMode: "bypassPermissions"))
    }
    try await states.wait(for: observed.count + 4)

    #expect(notifications.tools == ["Bash", "Bash", "Read", "Edit", "Grep", "Glob", "AskUserQuestion"])
    await watcher.stopMonitoring(sessionId: fixture.sessionId)
  }

  @Test("Both providers report a replaced transcript as disconnected", arguments: [SessionProviderKind.claude, .codex])
  func reportsDisconnection(for provider: SessionProviderKind) async throws {
    let fixture = try Fixture()
    defer { fixture.teardown() }
    try fixture.writeSessionFile(lines: [])
    let watcher: any SessionFileWatcherProtocol
    switch provider {
    case .claude: watcher = fixture.makeWatcher()
    case .codex: watcher = CodexSessionFileWatcher(codexPath: fixture.baseURL.path)
    }

    let disconnected = TestCallbackReceipt()
    let observation = watcher.statePublisher
      .filter { !$0.state.isSourceAvailable }
      .sink { _ in disconnected.record() }
    defer { observation.cancel() }

    await watcher.startMonitoring(
      sessionId: fixture.sessionId, projectPath: fixture.projectPath,
      sessionFilePath: fixture.sessionFileURL.path)
    let state = await watcher.getState(sessionId: fixture.sessionId)
    #expect(state?.isSourceAvailable == true)
    try FileManager.default.moveItem(at: fixture.sessionFileURL,
      to: fixture.baseURL.appendingPathComponent("old.jsonl"))
    try await disconnected.wait()

    await watcher.stopMonitoring(sessionId: fixture.sessionId)
    try fixture.writeSessionFile(lines: [])
    await watcher.startMonitoring(
      sessionId: fixture.sessionId, projectPath: fixture.projectPath,
      sessionFilePath: fixture.sessionFileURL.path)
    let reattached = await watcher.getState(sessionId: fixture.sessionId)
    #expect(reattached?.isSourceAvailable == true)
    await watcher.stopMonitoring(sessionId: fixture.sessionId)
  }

  private final class Fixture {
    let baseURL: URL
    let projectURL: URL
    let sessionFileURL: URL
    let approvalsDirectory: URL
    let sessionId = UUID().uuidString

    var projectPath: String { projectURL.path }

    init() throws {
      baseURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("agenthub-approval-mode-\(UUID().uuidString)", isDirectory: true)
      projectURL = baseURL.appendingPathComponent("project", isDirectory: true)
      approvalsDirectory = baseURL.appendingPathComponent("approvals", isDirectory: true)
      sessionFileURL = baseURL.appendingPathComponent("\(sessionId).jsonl", isDirectory: false)
      try FileManager.default.createDirectory(at: projectURL, withIntermediateDirectories: true)
      try FileManager.default.createDirectory(at: approvalsDirectory, withIntermediateDirectories: true)
    }

    func teardown() {
      try? FileManager.default.removeItem(at: baseURL)
    }

    func makeWatcher() -> SessionFileWatcher {
      SessionFileWatcher(
        claudePath: baseURL.path,
        approvalNotificationService: NoOpApprovalNotificationService(),
        hookSidecarWatcher: ClaudeHookSidecarWatcher(approvalsDirectory: approvalsDirectory)
      )
    }

    func writeSessionFile(lines: [String]) throws {
      try lines.joined(separator: "\n").write(to: sessionFileURL, atomically: true, encoding: .utf8)
    }

    func writeSidecarLines(_ objects: [[String: Any]]) throws {
      let file = approvalsDirectory.appendingPathComponent("\(sessionId).jsonl")
      var data = Data()
      for object in objects {
        data.append(try JSONSerialization.data(withJSONObject: object))
        data.append(0x0A)
      }
      try data.write(to: file)
    }
  }

  private static func toolUseLine(id: String, toolName: String, timestamp: Date) throws -> String {
    let object: [String: Any] = [
      "type": "assistant",
      "timestamp": Self.timestamp(timestamp),
      "message": [
        "role": "assistant",
        "model": "claude-sonnet-4-5",
        "content": [
          [
            "type": "tool_use",
            "id": id,
            "name": toolName,
            "input": ["file_path": "/tmp/x.swift", "old_string": "a", "new_string": "b"],
          ]
        ],
      ],
    ]
    let data = try JSONSerialization.data(withJSONObject: object)
    return String(decoding: data, as: UTF8.self)
  }

  private static func timestamp(_ date: Date) -> String {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter.string(from: date)
  }
}

private final class ApprovalNotificationTestSidecar: ClaudeHookSidecarWatcherProtocol, @unchecked Sendable {
  let subject = PassthroughSubject<SidecarUpdate, Never>()
  let initialRequest: SessionJSONLParser.PendingToolInfo
  var updates: AnyPublisher<SidecarUpdate, Never> { subject.eraseToAnyPublisher() }

  init(initialRequest: SessionJSONLParser.PendingToolInfo) {
    self.initialRequest = initialRequest
  }

  func startWatching(sessionId: String) async {}
  func stopWatching(sessionId: String) async {}
  func pendingInfo(for sessionId: String) async -> SessionJSONLParser.PendingToolInfo? { initialRequest }
  func permissionMode(for sessionId: String) async -> String? { nil }
  func wipeAll() async {}
}

private final class ApprovalNotificationTestRecorder: ApprovalNotificationServiceProtocol, Sendable {
  private let recorded = OSAllocatedUnfairLock(initialState: [String]())
  var tools: [String] { recorded.withLock { $0 } }

  func requestPermission() async -> Bool { false }

  func sendApprovalNotification(
    sessionId: String, toolName: String, projectPath: String?, model: String?, lastMessage: String?
  ) {
    recorded.withLock { $0.append(toolName) }
  }
}
