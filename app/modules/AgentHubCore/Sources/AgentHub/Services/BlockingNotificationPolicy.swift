import Foundation
import os

/// A blocker may appear in multiple observations before, during, and after delivery.
/// Claiming it here only controls alerts. The session and PR retain their attention state.
final class BlockingNotificationPolicy: Sendable {
  enum Event: Hashable, Sendable {
    case claudeToolRequest(sessionID: String, toolUseID: String, legacyTimestamp: Date?)
    case failedCI(repository: String, number: Int, headCommit: String?)

    static func claudeToolRequest(sessionID: String, request: PendingToolUse) -> Self {
      // Older hook payloads omit the tool ID and reuse the session ID as a fallback.
      let legacyTimestamp = request.toolUseId == "hook-\(sessionID)" ? request.timestamp : nil
      return .claudeToolRequest(sessionID: sessionID, toolUseID: request.toolUseId, legacyTimestamp: legacyTimestamp)
    }
  }

  static let shared = BlockingNotificationPolicy()

  private let delivered = OSAllocatedUnfairLock(initialState: Set<Event>())

  func claim(_ event: Event) -> Bool {
    delivered.withLock { $0.insert(event).inserted }
  }
}
