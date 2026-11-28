import AgentWorkflowJiraCLI
import Testing

@testable import AgentHubCore

@Suite("Jira queue preview")
struct JiraQueuePreviewTests {
  @Test("Reads only the exact sprint and status IDs for the connected Jira user in source rank order")
  func exactScope() async throws {
    let scope = try makeScope()
    let source = QueuePreviewJiraSource(accounts: [scope.account], sprints: [[scope.sprint]], tickets: [
      ticket(3, status: "8"), ticket(1, status: "7"), ticket(3, status: "8"),
      ticket(4, status: "12"), ticket(5, status: "7", category: "done"),
      ticket(6, status: "7", assignee: "somebody@example.test"), ticket(7, status: nil),
    ])

    let preview = try await JiraQueuePreview.load(scope: scope, using: source)

    #expect(preview.tickets.map(\.key) == ["TEST-3", "TEST-1"])
    #expect(!preview.isLimited)
    #expect(await source.checkedBoards == [11, 11])
    #expect(await source.searchedBoards == [11])
    #expect(await source.searchedSprints == [22])
    #expect(await source.queries == ["assignee = currentUser() AND status in (7, 8) ORDER BY rank"])
    #expect(await source.limits == [51])
  }

  @Test("Switching accounts or ending the sprint discards search results")
  func staleScope() async throws {
    let scope = try makeScope()
    let otherAccount = JiraAccount(site: "other.example.test", email: scope.account.email)
    let switched = QueuePreviewJiraSource(accounts: [scope.account, otherAccount], sprints: [[scope.sprint]])
    let expired = QueuePreviewJiraSource(accounts: [scope.account], sprints: [[scope.sprint], []])

    await #expect(throws: JiraQueuePreviewError.accountChanged) {
      _ = try await JiraQueuePreview.load(scope: scope, using: switched)
    }
    await #expect(throws: JiraQueuePreviewError.sprintUnavailable) {
      _ = try await JiraQueuePreview.load(scope: scope, using: expired)
    }
    #expect(await switched.queries.count == 1)
    #expect(await expired.queries.count == 1)
  }

  @Test("Unknown accounts and inactive sprints do not start a ticket search")
  func invalidScopeDoesNotSearch() async throws {
    let scope = try makeScope()
    let otherAccount = JiraAccount(site: scope.account.site, email: "somebody@example.test")
    let switched = QueuePreviewJiraSource(accounts: [otherAccount], sprints: [[scope.sprint]])
    let unavailable = QueuePreviewJiraSource(accounts: [scope.account], sprints: [[]])

    await #expect(throws: JiraQueuePreviewError.accountChanged) {
      _ = try await JiraQueuePreview.load(scope: scope, using: switched)
    }
    await #expect(throws: JiraQueuePreviewError.sprintUnavailable) {
      _ = try await JiraQueuePreview.load(scope: scope, using: unavailable)
    }
    #expect(await switched.queries.isEmpty)
    #expect(await unavailable.queries.isEmpty)
    #expect(JiraQueuePreviewScope(account: scope.account, board: scope.board, sprint: scope.sprint,
      column: scope.column, statusIDs: ["7) ORDER BY created"]) == nil)
  }

  @Test("A bounded preview reports that Jira had more matches")
  func limitsPreview() async throws {
    let scope = try makeScope()
    let source = QueuePreviewJiraSource(accounts: [scope.account], sprints: [[scope.sprint]],
      tickets: (1...51).map { ticket($0, status: "7") })

    let preview = try await JiraQueuePreview.load(scope: scope, using: source)

    #expect(preview.tickets.count == 50)
    #expect(preview.tickets.last?.key == "TEST-50")
    #expect(preview.isLimited)
  }

  private func makeScope() throws -> JiraQueuePreviewScope {
    try #require(JiraQueuePreviewScope(
      account: JiraAccount(site: "jira.example.test", email: "mine@example.test"),
      board: JiraBoard(id: 11, name: "Board"), sprint: JiraSprint(id: 22, name: "Sprint", state: "active"),
      column: "To do", statusIDs: ["7", "8"]))
  }

  private func ticket(_ number: Int, status: String?, category: String = "new",
    assignee: String = "mine@example.test") -> JiraTicketSnapshot
  {
    JiraTicketSnapshot(key: "TEST-\(number)", summary: "Ticket \(number)", status: "To do", statusID: status,
      assigneeEmail: assignee, statusCategory: category)
  }
}

private actor QueuePreviewJiraSource: JiraBoardBrowsing, JiraSprintTicketReading {
  private var accounts: [JiraAccount]
  private var sprints: [[JiraSprint]]
  private let tickets: [JiraTicketSnapshot]
  private(set) var checkedBoards: [Int] = []
  private(set) var searchedBoards: [Int] = []
  private(set) var searchedSprints: [Int] = []
  private(set) var queries: [String] = []
  private(set) var limits: [Int] = []

  init(accounts: [JiraAccount], sprints: [[JiraSprint]], tickets: [JiraTicketSnapshot] = []) {
    self.accounts = accounts
    self.sprints = sprints
    self.tickets = tickets
  }

  func currentAccount() async throws -> JiraAccount {
    if accounts.count > 1 { return accounts.removeFirst() }
    return try #require(accounts.first)
  }

  func boards() async throws -> [JiraBoard] { [] }

  func openSprints(boardID: Int) async throws -> [JiraSprint] {
    checkedBoards.append(boardID)
    if sprints.count > 1 { return sprints.removeFirst() }
    return try #require(sprints.first)
  }

  func sprintTickets(boardID: Int, sprintID: Int, jql: String, limit: Int) async throws -> [JiraTicketSnapshot] {
    searchedBoards.append(boardID)
    searchedSprints.append(sprintID)
    queries.append(jql)
    limits.append(limit)
    return tickets
  }
}
