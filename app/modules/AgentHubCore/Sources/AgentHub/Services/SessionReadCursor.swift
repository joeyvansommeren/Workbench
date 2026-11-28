import Foundation

struct SessionReadCursor: Equatable, Sendable {
  let provider: SessionProviderKind
  let sessionID: String
  let activity: Date
  var key: SessionReadCursorKey { .init(provider: provider, sessionID: sessionID) }

  static func observed(
    provider: SessionProviderKind, sessionID: String, state: SessionMonitorState?
  ) -> SessionReadCursor? {
    guard let state, state.isSourceAvailable, state.sessionStartedAt != nil else { return nil }
    return SessionReadCursor(provider: provider, sessionID: sessionID, activity: state.lastActivityAt)
  }
}

struct SessionReadCursorKey: Hashable, Sendable {
  let provider: SessionProviderKind
  let sessionID: String
}

protocol SessionReadCursorStoreProtocol: Sendable {
  func loadReadCursors() async throws -> [SessionReadCursor]
  func acknowledgeReadCursor(_ cursor: SessionReadCursor) async throws
}

@MainActor
@Observable
final class SessionReadCursorModel {
  enum LoadState { case pending, loaded, failed }
  private let store: (any SessionReadCursorStoreProtocol)?
  private(set) var state: LoadState = .pending
  private var cursors: [SessionReadCursorKey: Date] = [:]
  private var durable: [SessionReadCursorKey: Date] = [:]
  private var inFlight: Set<SessionReadCursorKey> = []
  private var loadTask: Task<Void, Never>?

  init(store: (any SessionReadCursorStoreProtocol)?) { self.store = store }

  func load() async {
    guard state != .loaded else { return }
    guard let store else {
      state = .failed
      return
    }
    if let loadTask {
      await loadTask.value
      return
    }
    let task = Task {
      defer { loadTask = nil }
      do {
        for cursor in try await store.loadReadCursors() {
          durable[cursor.key] = max(durable[cursor.key] ?? .distantPast, cursor.activity)
          cursors[cursor.key] = max(cursors[cursor.key] ?? .distantPast, cursor.activity)
        }
        state = .loaded
      } catch { state = .failed }
    }
    loadTask = task
    await task.value
  }

  func lastSeenActivity(for key: SessionReadCursorKey) -> Date? {
    state == .loaded ? cursors[key] : nil
  }

  func isUnread(
    provider: SessionProviderKind, sessionID: String, discoveredActivity: Date?,
    monitorState: SessionMonitorState? = nil
  ) -> Bool {
    // Discovery timestamps still support sessions that have no monitor snapshot.
    // A present snapshot must meet the same evidence gate as acknowledgement.
    let activity = if let monitorState {
      SessionReadCursor.observed(provider: provider, sessionID: sessionID, state: monitorState)?.activity
    } else {
      discoveredActivity
    }
    guard state == .loaded, let activity else { return false }
    return activity > (cursors[.init(provider: provider, sessionID: sessionID)] ?? .distantPast)
  }

  @discardableResult
  func acknowledge(provider: SessionProviderKind, sessionID: String, activity: Date) async -> Bool {
    let key = SessionReadCursorKey(provider: provider, sessionID: sessionID)
    cursors[key] = max(cursors[key] ?? .distantPast, activity)
    guard let store, !inFlight.contains(key) else { return false }
    inFlight.insert(key)
    defer { inFlight.remove(key) }
    while !Task.isCancelled, let latest = cursors[key], latest > (durable[key] ?? .distantPast) {
      do {
        try await store.acknowledgeReadCursor(
          .init(provider: provider, sessionID: sessionID, activity: latest))
        durable[key] = max(durable[key] ?? .distantPast, latest)
      } catch { return false }
    }
    return (durable[key] ?? .distantPast) >= activity
  }
}
