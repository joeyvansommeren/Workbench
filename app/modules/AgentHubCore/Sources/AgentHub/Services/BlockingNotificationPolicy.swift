import os

/// A blocker may appear in multiple observations before, during, and after delivery.
/// Claiming it here only controls alerts. The session and PR retain their attention state.
final class BlockingNotificationPolicy: Sendable {
  enum Event: Hashable, Sendable {
    case claudeToolRequest(sessionID: String, request: ApprovalRequestKey)
    case failedCI(repository: String, number: Int, headCommit: String?)
  }

  static let shared = BlockingNotificationPolicy()

  private let delivered = OSAllocatedUnfairLock(initialState: Set<Event>())

  func claim(_ event: Event) -> Bool {
    delivered.withLock { $0.insert(event).inserted }
  }
}
