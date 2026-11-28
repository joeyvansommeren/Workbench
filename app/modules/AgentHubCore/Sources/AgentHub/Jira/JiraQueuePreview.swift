import AgentWorkflowJiraCLI
import Foundation

struct JiraQueuePreviewScope: Equatable, Identifiable, Sendable {
  let account: JiraAccount
  let board: JiraBoard
  let sprint: JiraSprint
  let column: String
  let statusIDs: Set<String>

  var id: String { column }

  init?(account: JiraAccount, board: JiraBoard, sprint: JiraSprint, column: String, statusIDs: Set<String>) {
    guard !account.site.isEmpty, !account.email.isEmpty, board.id > 0, sprint.id > 0, sprint.isActive,
      !statusIDs.isEmpty, statusIDs.allSatisfy(Self.isStatusID)
    else { return nil }
    self.account = account
    self.board = board
    self.sprint = sprint
    self.column = column
    self.statusIDs = statusIDs
  }

  private static func isStatusID(_ id: String) -> Bool {
    guard let value = Int(id), value > 0 else { return false }
    return id == String(value)
  }
}

struct JiraQueuePreview: Equatable, Sendable {
  static let ticketLimit = 50
  let tickets: [JiraTicketSnapshot]
  let isLimited: Bool

  static func load(
    scope: JiraQueuePreviewScope, using source: any JiraBoardBrowsing & JiraSprintTicketReading
  ) async throws -> JiraQueuePreview {
    guard try await source.currentAccount() == scope.account else { throw JiraQueuePreviewError.accountChanged }
    try await verifySprint(scope, using: source)

    let statuses = scope.statusIDs.sorted().joined(separator: ", ")
    let jql = "assignee = currentUser() AND status in (\(statuses)) ORDER BY rank"
    let matches = try await source.sprintTickets(boardID: scope.board.id, sprintID: scope.sprint.id,
      jql: jql, limit: ticketLimit + 1)

    try await verifySprint(scope, using: source)
    guard try await source.currentAccount() == scope.account else { throw JiraQueuePreviewError.accountChanged }
    try Task.checkCancellation()

    var keys = Set<String>()
    let tickets = matches.prefix(ticketLimit).filter { ticket in
      guard ticket.statusCategory == "new", let statusID = ticket.statusID, scope.statusIDs.contains(statusID),
        ticket.assigneeAccountId != nil || ticket.assigneeEmail != nil
      else { return false }
      if let email = ticket.assigneeEmail, email.caseInsensitiveCompare(scope.account.email) != .orderedSame {
        return false
      }
      return keys.insert(ticket.key).inserted
    }
    return JiraQueuePreview(tickets: tickets, isLimited: matches.count > ticketLimit)
  }

  private static func verifySprint(_ scope: JiraQueuePreviewScope, using source: any JiraBoardBrowsing) async throws {
    let sprints = try await source.openSprints(boardID: scope.board.id)
    guard sprints.contains(where: { $0.id == scope.sprint.id && $0.isActive }) else {
      throw JiraQueuePreviewError.sprintUnavailable
    }
    try Task.checkCancellation()
  }
}

enum JiraQueuePreviewError: LocalizedError, Equatable {
  case accountChanged
  case sprintUnavailable
  case scopeChanged

  var errorDescription: String? {
    switch self {
    case .accountChanged: "The Jira account changed. Refresh the board and try again."
    case .sprintUnavailable: "This sprint is no longer active on the selected board. Refresh the board and try again."
    case .scopeChanged: "The selected board, sprint, or column changed. Close the preview and open it again."
    }
  }
}
