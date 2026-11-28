import Foundation
import GRDB
import Testing

@testable import AgentHubCore

@Suite("Session read cursors")
@MainActor
struct SessionReadCursorTests {
  @Test("Unknown load state does not invent unread updates")
  func loadAndAcknowledge() async {
    let store = CursorFake()
    let model = SessionReadCursorModel(store: store)
    let first = Date(timeIntervalSince1970: 100)
    #expect(!model.isUnread(provider: .claude, sessionID: "same", discoveredActivity: first))
    await model.load()
    #expect(model.isUnread(provider: .claude, sessionID: "same", discoveredActivity: first))
    await model.acknowledge(provider: .claude, sessionID: "same", activity: first)
    #expect(!model.isUnread(provider: .claude, sessionID: "same", discoveredActivity: first))
    #expect(model.isUnread(provider: .codex, sessionID: "same", discoveredActivity: first))
    #expect(
      model.isUnread(provider: .claude, sessionID: "same", discoveredActivity: first.addingTimeInterval(1)))
    #expect(!model.isUnread(provider: .claude, sessionID: "same", discoveredActivity: nil))
  }

  @Test("Sidebar unread activity ignores unobserved snapshots and keeps discovery without a monitor")
  func sidebarUnreadUsesObservedActivity() async {
    let model = SessionReadCursorModel(store: CursorFake())
    let seen = Date(timeIntervalSince1970: 10)
    let recent = Date(timeIntervalSince1970: 20)
    let placeholder = SessionMonitorState(lastActivityAt: recent)
    let disconnected = SessionMonitorState(
      lastActivityAt: recent, sessionStartedAt: seen, isSourceAvailable: false)
    let observed = SessionMonitorState(lastActivityAt: recent, sessionStartedAt: seen)

    await model.load()
    await model.acknowledge(provider: .claude, sessionID: "same", activity: seen)
    #expect(!model.isUnread(
      provider: .claude, sessionID: "same", discoveredActivity: recent, monitorState: placeholder))
    #expect(!model.isUnread(
      provider: .claude, sessionID: "same", discoveredActivity: recent, monitorState: disconnected))
    #expect(model.isUnread(provider: .claude, sessionID: "same", discoveredActivity: recent))
    #expect(model.isUnread(
      provider: .claude, sessionID: "same", discoveredActivity: seen, monitorState: observed))

    await model.acknowledge(provider: .claude, sessionID: "same", activity: recent)
    #expect(!model.isUnread(
      provider: .claude, sessionID: "same", discoveredActivity: recent, monitorState: observed))
    #expect(model.isUnread(
      provider: .codex, sessionID: "same", discoveredActivity: recent, monitorState: observed))
  }

  @Test("A delayed load cannot acknowledge a session after visibility changes")
  func delayedLoad() async {
    let store = SuspendedCursorStore()
    let model = SessionReadCursorModel(store: store)
    let cursor = SessionReadCursor(
      provider: .claude, sessionID: "one", activity: Date(timeIntervalSince1970: 10))
    var visible: SessionReadCursor? = cursor
    let task = Task {
      await SessionReadVisibility.acknowledge(cursor, model: model, current: { visible })
    }
    await store.waitForLoad()
    visible = nil
    await store.releaseLoad()
    await task.value
    #expect(await store.writes == [])
    #expect(model.isUnread(provider: .claude, sessionID: "one", discoveredActivity: cursor.activity))
  }

  @Test("Opening a session preserves its earlier read marker for the return summary")
  func previousActivityBeforeAcknowledgement() async {
    let prior = SessionReadCursor(
      provider: .claude, sessionID: "one", activity: Date(timeIntervalSince1970: 10))
    let current = SessionReadCursor(
      provider: .claude, sessionID: "one", activity: Date(timeIntervalSince1970: 20))
    let store = SuspendedCursorStore(initial: [prior])
    let model = SessionReadCursorModel(store: store)
    let sidebarLoad = Task { await model.load() }
    await store.waitForLoad()
    var capturedActivity: Date?
    let opening = Task {
      await SessionReadVisibility.acknowledge(
        current, model: model,
        beforeAcknowledging: { capturedActivity = $0 }, current: { current })
    }
    await store.releaseLoad()
    await sidebarLoad.value
    await opening.value
    #expect(capturedActivity == prior.activity)
    #expect(model.lastSeenActivity(for: prior.key) == current.activity)
    #expect(await store.writes == [current])
  }

  @Test("Placeholder activity and unavailable sources cannot advance the read cursor")
  func observesOnlyRealSourceActivity() {
    let activity = Date(timeIntervalSince1970: 30)
    let placeholder = SessionMonitorState(lastActivityAt: activity)
    let disconnected = SessionMonitorState(
      lastActivityAt: activity, sessionStartedAt: activity, isSourceAvailable: false)
    let observed = SessionMonitorState(lastActivityAt: activity, sessionStartedAt: activity)

    #expect(SessionReadCursor.observed(provider: .claude, sessionID: "one", state: placeholder) == nil)
    #expect(SessionReadCursor.observed(provider: .claude, sessionID: "one", state: disconnected) == nil)
    #expect(SessionReadCursor.observed(provider: .claude, sessionID: "one", state: observed)
      == SessionReadCursor(provider: .claude, sessionID: "one", activity: activity))
  }

  @Test("The same session and activity produce a new read identity on a workspace transition")
  func workspaceHasASeparateVisibleReadTarget() {
    let cursor = SessionReadCursor(
      provider: .claude, sessionID: "one", activity: Date(timeIntervalSince1970: 20))
    let session = SessionVisibleReadTarget(cursor: cursor, workspaceID: nil)
    let firstWorkspace = SessionVisibleReadTarget(cursor: cursor, workspaceID: "first")
    let secondWorkspace = SessionVisibleReadTarget(cursor: cursor, workspaceID: "second")
    #expect(session != firstWorkspace)
    #expect(firstWorkspace != secondWorkspace)
  }

  @Test("A newer acknowledgement survives an in-flight older write")
  func overlappingWrites() async {
    let store = SuspendedWriteStore()
    let model = SessionReadCursorModel(store: store)
    await model.load()
    let date = Date(timeIntervalSince1970: 100)
    let first = Task {
      await model.acknowledge(provider: .claude, sessionID: "one", activity: date)
    }
    await store.waitForWrite()
    await model.acknowledge(
      provider: .claude, sessionID: "one", activity: date.addingTimeInterval(1))
    await store.releaseWrite()
    await first.value
    #expect(await store.writes.map(\.activity) == [date, date.addingTimeInterval(1)])
  }

  @Test("A failed load does not invent unread updates")
  func failedLoad() async {
    let model = SessionReadCursorModel(store: FailedLoadStore())
    await model.load()
    #expect(!model.isUnread(provider: .claude, sessionID: "one", discoveredActivity: .now))
  }

  @Test("A visible session retries a transient write without more activity")
  func automaticRetry() async {
    let store = FailingCursorStore()
    let model = SessionReadCursorModel(store: store)
    let cursor = SessionReadCursor(
      provider: .claude, sessionID: "one", activity: Date(timeIntervalSince1970: 100))
    await SessionReadVisibility.acknowledge(
      cursor, model: model, current: { cursor }, sleep: { _ in })
    #expect(await store.saved == cursor)
  }

  @Test("A newer visible cursor retries after an older in-flight write fails")
  func newerDuringFailure() async {
    let store = GatedFailureStore()
    let model = SessionReadCursorModel(store: store)
    await model.load()
    let old = Date(timeIntervalSince1970: 100)
    let first = Task { await model.acknowledge(provider: .claude, sessionID: "one", activity: old) }
    await store.waitForFirstWrite()
    let newer = SessionReadCursor(
      provider: .claude, sessionID: "one", activity: old.addingTimeInterval(1))
    await SessionReadVisibility.acknowledge(
      newer, model: model, current: { newer },
      sleep: { _ in
        await store.releaseFirstWrite()
        _ = await first.value
      })
    #expect(await store.saved == newer)
  }

  @Test("A session hidden during retry never writes a new acknowledgement")
  func retryStopsWhenHidden() async {
    let store = FailingCursorStore()
    let model = SessionReadCursorModel(store: store)
    let cursor = SessionReadCursor(
      provider: .claude, sessionID: "one", activity: Date(timeIntervalSince1970: 100))
    var visible: SessionReadCursor? = cursor
    await SessionReadVisibility.acknowledge(
      cursor, model: model, current: { visible }, sleep: { _ in visible = nil })
    #expect(await store.saved == nil)
  }

  @Test("A failed write can be retried without losing newer activity")
  func retry() async {
    let store = FailingCursorStore()
    let model = SessionReadCursorModel(store: store)
    await model.load()
    let date = Date(timeIntervalSince1970: 100)
    await model.acknowledge(provider: .claude, sessionID: "one", activity: date)
    await model.acknowledge(
      provider: .claude, sessionID: "one", activity: date.addingTimeInterval(1))
    #expect(await store.saved?.activity == date.addingTimeInterval(1))
  }

  @Test("SQLite migration preserves the real prior schema and cursor writes are monotonic")
  func migrationAndPersistence() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let donor = try SessionMetadataStore(path: folder.appendingPathComponent("donor.sqlite").path)
    let path = folder.appendingPathComponent("baseline.sqlite").path
    let db = try DatabaseQueue(path: path)
    try donor.migrator.migrate(db, upTo: SessionMetadataStore.MigrationID.createResultReview)
    let result = SessionResult(provider: .claude, sessionID: "saved", projectPath: "/tmp/work")
    let payload = try JSONEncoder().encode(result)
    let repositories = try JSONEncoder().encode(["/tmp/work"])
    let sessions = try JSONEncoder().encode(["saved"])
    let expansion = try JSONEncoder().encode(["repo:/tmp/work": true])
    try await db.write { database in
      try database.execute(
        sql:
          "INSERT INTO session_metadata (sessionId, customName, createdAt, updatedAt) VALUES (?, ?, ?, ?)",
        arguments: [
          "saved", "Keep this", Date(timeIntervalSince1970: 10), Date(timeIntervalSince1970: 10),
        ])
      try database.execute(
        sql: """
          INSERT INTO session_workspace_state
          (provider, selectedRepositoryPathsData, monitoredSessionIdsData, expansionStateData, updatedAt)
          VALUES (?, ?, ?, ?, ?)
          """,
        arguments: [
          SessionProviderKind.claude.rawValue, repositories, sessions, expansion,
          Date(timeIntervalSince1970: 10),
        ])
      try database.execute(
        sql: "INSERT INTO session_results (recordKey, payload) VALUES (?, ?)",
        arguments: [result.id, payload])
    }
    try db.close()
    let store = try SessionMetadataStore(path: path)
    #expect(try await store.getCustomName(for: "saved") == "Keep this")
    #expect(try await store.loadSessionResults() == [result])
    let workspace = try store.readWorkspaceState(for: .claude)
    #expect(workspace.selectedRepositoryPaths == ["/tmp/work"])
    #expect(workspace.monitoredSessionIds == ["saved"])
    #expect(workspace.expansionState == ["repo:/tmp/work": true])
    let newer = Date(timeIntervalSinceReferenceDate: 817_000_000.1234561)
    try await store.acknowledgeReadCursor(
      .init(provider: .claude, sessionID: "same", activity: newer))
    try await store.acknowledgeReadCursor(
      .init(provider: .claude, sessionID: "same", activity: newer.addingTimeInterval(-10)))
    try await store.acknowledgeReadCursor(
      .init(provider: .codex, sessionID: "same", activity: newer.addingTimeInterval(-20)))
    let reopened = try SessionMetadataStore(path: path)
    let cursors = try await reopened.loadReadCursors()
    #expect(cursors.contains(.init(provider: .claude, sessionID: "same", activity: newer)))
    #expect(
      cursors.contains(
        .init(provider: .codex, sessionID: "same", activity: newer.addingTimeInterval(-20))))
  }
}

private actor CursorFake: SessionReadCursorStoreProtocol {
  var cursors: [SessionReadCursor] = []
  func loadReadCursors() -> [SessionReadCursor] { cursors }
  func acknowledgeReadCursor(_ cursor: SessionReadCursor) { cursors.append(cursor) }
}

private actor SuspendedCursorStore: SessionReadCursorStoreProtocol {
  private let initial: [SessionReadCursor]
  private var continuation: CheckedContinuation<Void, Never>?
  private var started: CheckedContinuation<Void, Never>?
  private var hasStarted = false
  private(set) var writes: [SessionReadCursor] = []
  init(initial: [SessionReadCursor] = []) { self.initial = initial }

  func loadReadCursors() async -> [SessionReadCursor] {
    hasStarted = true
    started?.resume()
    await withCheckedContinuation { continuation = $0 }
    return initial
  }
  func waitForLoad() async {
    if hasStarted { return }
    await withCheckedContinuation { started = $0 }
  }
  func releaseLoad() {
    continuation?.resume()
    continuation = nil
  }
  func acknowledgeReadCursor(_ cursor: SessionReadCursor) { writes.append(cursor) }
}

private actor FailingCursorStore: SessionReadCursorStoreProtocol {
  private var fail = true
  private(set) var saved: SessionReadCursor?
  func loadReadCursors() -> [SessionReadCursor] { [] }
  func acknowledgeReadCursor(_ cursor: SessionReadCursor) throws {
    if fail {
      fail = false
      throw TestError.failed
    }
    saved = cursor
  }
  enum TestError: Error { case failed }
}

private actor SuspendedWriteStore: SessionReadCursorStoreProtocol {
  private(set) var writes: [SessionReadCursor] = []
  private var continuation: CheckedContinuation<Void, Never>?
  private var started: CheckedContinuation<Void, Never>?
  func loadReadCursors() -> [SessionReadCursor] { [] }
  func acknowledgeReadCursor(_ cursor: SessionReadCursor) async {
    writes.append(cursor)
    guard writes.count == 1 else { return }
    started?.resume()
    await withCheckedContinuation { continuation = $0 }
  }
  func waitForWrite() async {
    if !writes.isEmpty { return }
    await withCheckedContinuation { started = $0 }
  }
  func releaseWrite() {
    continuation?.resume()
    continuation = nil
  }
}

private actor FailedLoadStore: SessionReadCursorStoreProtocol {
  enum Failure: Error { case unavailable }
  func loadReadCursors() throws -> [SessionReadCursor] { throw Failure.unavailable }
  func acknowledgeReadCursor(_ cursor: SessionReadCursor) {}
}

private actor GatedFailureStore: SessionReadCursorStoreProtocol {
  private var started: CheckedContinuation<Void, Never>?
  private var waiting: CheckedContinuation<Void, Never>?
  private var attempts = 0
  private(set) var saved: SessionReadCursor?
  func loadReadCursors() -> [SessionReadCursor] { [] }
  func acknowledgeReadCursor(_ cursor: SessionReadCursor) async throws {
    attempts += 1
    if attempts == 1 {
      started?.resume()
      await withCheckedContinuation { waiting = $0 }
      throw Failure.transient
    }
    saved = cursor
  }
  func waitForFirstWrite() async {
    if attempts > 0 { return }
    await withCheckedContinuation { started = $0 }
  }
  func releaseFirstWrite() {
    waiting?.resume()
    waiting = nil
  }
  enum Failure: Error { case transient }
}
