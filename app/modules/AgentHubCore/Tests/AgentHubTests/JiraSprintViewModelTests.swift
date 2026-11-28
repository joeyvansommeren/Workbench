import AgentHubGitHub
import AgentWorkflowJiraCLI
import Foundation
import Testing

@testable import AgentHubCore

@MainActor
@Suite("Jira sprint view model")
struct JiraSprintViewModelTests {
  @Test("Loads the active sprint of the first board and queries it by id")
  func loadsActiveSprint() async {
    let service = MockJiraSprintService(tickets: Self.sprintTickets)
    let viewModel = JiraSprintViewModel(service: service, userDefaults: Self.makeDefaults())

    await viewModel.load()

    #expect(viewModel.state == .loaded)
    #expect(viewModel.selectedBoard?.name == "XFA board")
    #expect(viewModel.selectedSprint?.name == "Sprint 10")
    #expect(await service.searchedJQL == ["sprint = 266 ORDER BY rank"])
  }

  @Test("Columns follow Jira category order and keep rank order within a category")
  func columnOrder() async {
    let viewModel = JiraSprintViewModel(
      service: MockJiraSprintService(tickets: Self.sprintTickets), userDefaults: Self.makeDefaults())
    viewModel.assigneeFilter = .everyone

    await viewModel.load()

    #expect(viewModel.columns.map(\.status) == ["To Do", "In Progress", "In Review", "Done"])
    #expect(viewModel.columns[0].tickets.map(\.key) == ["XFA-1", "XFA-4"])
  }

  @Test("Queue preview uses all known To do status IDs even when a board filter hides the tickets")
  func createsQueuePreviewScope() async throws {
    let service = MockJiraSprintService(tickets: [
      JiraTicketSnapshot(key: "TEST-1", summary: "First", status: "To Do", statusID: "9", statusCategory: "new"),
      JiraTicketSnapshot(key: "TEST-2", summary: "Second", status: "To Do", statusID: "10", statusCategory: "new"),
      JiraTicketSnapshot(key: "TEST-3", summary: "Third", status: "Done", statusID: "11", statusCategory: "done"),
      JiraTicketSnapshot(key: "TEST-4", summary: "Fourth", status: "Open", statusCategory: "new"),
    ])
    let viewModel = JiraSprintViewModel(service: service, userDefaults: Self.makeDefaults())
    await viewModel.load()
    viewModel.searchText = "no matches"

    let scope = try #require(viewModel.queuePreviewScope(for: "To Do"))
    #expect(scope.statusIDs == ["9", "10"])
    #expect(scope.board.id == viewModel.selectedBoard?.id)
    #expect(scope.sprint.id == viewModel.selectedSprint?.id)
    #expect(viewModel.queuePreviewScope(for: "Done") == nil)
    #expect(viewModel.queuePreviewScope(for: "Open") == nil)
  }

  @Test("A failed optimistic status move keeps the verified To do column scope")
  func queueScopeSurvivesFailedTransition() async throws {
    let service = MockJiraSprintService(tickets: [
      JiraTicketSnapshot(key: "TEST-1", summary: "First", status: "To Do", statusID: "9", statusCategory: "new"),
    ])
    let viewModel = JiraSprintViewModel(service: service, userDefaults: Self.makeDefaults())
    await viewModel.load()
    let scope = try #require(viewModel.queuePreviewScope(for: "To Do"))

    await service.failTransitions(JiraTicketReaderError.invalidResponse)
    await viewModel.moveTicket("TEST-1", toStatus: "In Progress", category: "indeterminate")

    #expect(viewModel.queuePreviewScope(for: "To Do") == scope)
  }

  @Test("Refreshing after a CLI account switch resets the selected board and open ticket")
  func refreshesForNewAccount() async throws {
    let service = MockJiraSprintService(tickets: [
      JiraTicketSnapshot(key: "TEST-1", summary: "First", status: "To Do", statusID: "9", statusCategory: "new"),
    ])
    let viewModel = JiraSprintViewModel(service: service, userDefaults: Self.makeDefaults())
    await viewModel.load()
    await viewModel.selectBoard(2)
    viewModel.openTicket("TEST-1")
    let previous = try #require(viewModel.queuePreviewScope(for: "To Do"))
    let newAccount = JiraAccount(site: "another.example.test", email: "me@example.test")
    await service.setAccount(newAccount)

    await viewModel.load(keepsBoardOnFailure: true)

    #expect(previous.board.id == 2)
    #expect(viewModel.account == newAccount)
    #expect(viewModel.selectedBoardID == 1)
    #expect(viewModel.selectedTicketKey == nil)
    #expect(viewModel.queuePreviewScope(for: "To Do")?.account == newAccount)
    await #expect(throws: JiraQueuePreviewError.scopeChanged) {
      _ = try await viewModel.loadQueuePreview(previous)
    }
  }

  @Test("Assignee filters: me by email, a person, unassigned; columns stay put")
  func assigneeFilters() async {
    let viewModel = JiraSprintViewModel(
      service: MockJiraSprintService(tickets: Self.sprintTickets), userDefaults: Self.makeDefaults())
    await viewModel.load()

    #expect(viewModel.assigneeFilter == .me)
    #expect(viewModel.filteredTickets.map(\.key) == ["XFA-1", "XFA-3"])
    #expect(viewModel.columns.count == 4)
    #expect(viewModel.assignees.map(\.name) == ["Philippe", "Gijs"])

    viewModel.assigneeFilter = .person(accountId: "gijs")
    #expect(viewModel.filteredTickets.map(\.key) == ["XFA-2"])

    viewModel.assigneeFilter = .unassigned
    #expect(viewModel.filteredTickets.map(\.key) == ["XFA-4", "XFA-5"])

    viewModel.searchText = "login"
    #expect(viewModel.filteredTickets.map(\.key) == ["XFA-5"])
  }

  @Test("Board, sprint, and assignee choices persist")
  func persistsChoices() async {
    let defaults = Self.makeDefaults()
    let service = MockJiraSprintService(tickets: Self.sprintTickets)
    let viewModel = JiraSprintViewModel(service: service, userDefaults: defaults)
    await viewModel.load()

    await viewModel.selectSprint(267)
    viewModel.assigneeFilter = .person(accountId: "gijs")
    viewModel.repositoryPath = "/tmp/repo"

    #expect(await service.searchedJQL.last == "sprint = 267 ORDER BY rank")
    let restored = JiraSprintViewModel(service: service, userDefaults: defaults)
    await restored.load()
    #expect(restored.selectedSprintID == 267)
    #expect(restored.assigneeFilter == .person(accountId: "gijs"))
    #expect(restored.repositoryPath == "/tmp/repo")
  }

  @Test("Opening a ticket loads its full detail")
  func opensTicketDetail() async {
    let detailed = JiraTicketSnapshot(key: "XFA-2", summary: "Busy", description: "Full text")
    let viewModel = JiraSprintViewModel(
      service: MockJiraSprintService(tickets: Self.sprintTickets, detailed: detailed),
      userDefaults: Self.makeDefaults())
    await viewModel.load()

    viewModel.openTicket("XFA-2")
    #expect(viewModel.selectedTicket?.key == "XFA-2")
    for _ in 0..<50 where viewModel.isLoadingDetail {
      try? await Task.sleep(for: .milliseconds(10))
    }
    #expect(viewModel.selectedTicket?.description == "Full text")
    #expect(
      viewModel.browseURL(for: detailed)?.absoluteString == "https://xfatech.atlassian.net/browse/XFA-2")

    viewModel.closeTicket()
    #expect(viewModel.selectedTicket == nil)
  }

  @Test("Arrow keys walk the visible board")
  func keyboardNavigation() async {
    let viewModel = JiraSprintViewModel(
      service: MockJiraSprintService(tickets: Self.sprintTickets), userDefaults: Self.makeDefaults())
    viewModel.assigneeFilter = .everyone
    await viewModel.load()

    viewModel.moveSelection(.down)
    #expect(viewModel.selectedTicketKey == "XFA-1")
    viewModel.moveSelection(.down)
    #expect(viewModel.selectedTicketKey == "XFA-4")
    viewModel.moveSelection(.right)
    #expect(viewModel.selectedTicketKey == "XFA-2")
    viewModel.moveSelection(.right)
    #expect(viewModel.selectedTicketKey == "XFA-5")
    viewModel.moveSelection(.right)
    viewModel.moveSelection(.right)
    #expect(viewModel.selectedTicketKey == "XFA-3")
    viewModel.moveSelection(.up)
    #expect(viewModel.selectedTicketKey == "XFA-3")
  }

  @Test("Picking up a To do ticket moves it to the board's in-progress status")
  func pickUpMovesToInProgress() async {
    let service = MockJiraSprintService(tickets: Self.sprintTickets)
    let viewModel = JiraSprintViewModel(service: service, userDefaults: Self.makeDefaults())
    viewModel.assigneeFilter = .everyone
    await viewModel.load()

    await viewModel.markInProgressIfNeeded("XFA-1")
    await viewModel.markInProgressIfNeeded("XFA-2")  // already in progress: untouched

    #expect(await service.transitions == ["XFA-1->In Progress"])
    #expect(viewModel.sprintTickets.first { $0.key == "XFA-1" }?.status == "In Progress")
    #expect(viewModel.statusNotice?.isError == false)
  }

  @Test("Dragging moves a ticket; a refused transition moves it back and keeps the column")
  func dragMovesAndRollsBack() async {
    let service = MockJiraSprintService(tickets: Self.sprintTickets)
    let viewModel = JiraSprintViewModel(service: service, userDefaults: Self.makeDefaults())
    viewModel.assigneeFilter = .everyone
    await viewModel.load()

    await viewModel.moveTicket("XFA-5", toStatus: "Done", category: "done")
    #expect(viewModel.columns.first { $0.status == "Done" }?.tickets.map(\.key) == ["XFA-3", "XFA-5"])
    // The emptied "In Review" column stays as a drop target.
    #expect(viewModel.columns.map(\.status).contains("In Review"))

    await service.failTransitions(JiraTicketReaderError.commandFailed(exitCode: 1, message: "not allowed"))
    await viewModel.moveTicket("XFA-1", toStatus: "Done", category: "done")
    #expect(viewModel.sprintTickets.first { $0.key == "XFA-1" }?.status == "To Do")
    #expect(viewModel.statusNotice?.isError == true)
    #expect(viewModel.statusNotice?.text.contains("not allowed") == true)
  }

  @Test("Opening a ticket searches its pull requests once, scoped to the owner")
  func ticketPullRequests() async {
    let search = PullRequestSearchStub()
    let viewModel = JiraSprintViewModel(
      service: MockJiraSprintService(tickets: Self.sprintTickets),
      pullRequestSearch: search,
      gitHubOwner: { _ in "gl-ventures" },
      userDefaults: Self.makeDefaults())
    await viewModel.load()

    viewModel.openTicket("XFA-1")
    for _ in 0..<50 where viewModel.pullRequestsByTicket["XFA-1"] == nil {
      try? await Task.sleep(for: .milliseconds(10))
    }
    viewModel.openTicket("XFA-1")

    #expect(viewModel.pullRequestsByTicket["XFA-1"]?.map(\.number) == [42])
    #expect(await search.queries == ["XFA-1@gl-ventures"])
  }

  @Test("Sync plans moves from PRs and open sessions, then applies them")
  func syncPlansAndApplies() async {
    let service = MockJiraSprintService(tickets: Self.sprintTickets)
    let search = PullRequestSearchStub()
    await search.setTicketPullRequests([
      "XFA-1": [.init(pullRequest: PullRequestSearchStub.pullRequest("XFA-1", state: "merged"), isApproved: true)],
      "XFA-2": [.init(pullRequest: PullRequestSearchStub.pullRequest("XFA-2", state: "open"), isApproved: true)],
    ])
    let viewModel = JiraSprintViewModel(
      service: service, pullRequestSearch: search, userDefaults: Self.makeDefaults())
    viewModel.assigneeFilter = .everyone
    await viewModel.load()

    await viewModel.planSync(openSessionKeys: ["XFA-4"])

    let plan = viewModel.syncPlan ?? []
    #expect(plan.map { "\($0.key)->\($0.toStatus)" } == ["XFA-1->Done", "XFA-4->In Progress"])
    // XFA-2 would go to UX review, but this workflow has no such status: reported, not moved.
    #expect(viewModel.syncSkipped.contains { $0.hasPrefix("XFA-2") })
    #expect(await service.transitions.isEmpty)

    await viewModel.applySync()
    #expect(await service.transitions == ["XFA-1->Done", "XFA-4->In Progress"])
    #expect(viewModel.syncPlan == nil)
    #expect(viewModel.sprintTickets.first { $0.key == "XFA-1" }?.status == "Done")
  }

  @Test("A sync in progress can be cancelled and started again")
  func syncCancelAndRestart() async {
    let search = PullRequestSearchStub()
    await search.setDelay(.seconds(30))
    let viewModel = JiraSprintViewModel(
      service: MockJiraSprintService(tickets: Self.sprintTickets), pullRequestSearch: search,
      userDefaults: Self.makeDefaults())
    viewModel.assigneeFilter = .everyone
    await viewModel.load()

    viewModel.startSync(openSessionKeys: [])
    for _ in 0..<50 where !viewModel.isPlanningSync { try? await Task.sleep(for: .milliseconds(10)) }
    #expect(viewModel.isPlanningSync)

    viewModel.cancelSyncPlanning()
    #expect(!viewModel.isPlanningSync)
    #expect(viewModel.syncPlan == nil)

    await search.setDelay(nil)
    viewModel.startSync(openSessionKeys: ["XFA-4"])
    for _ in 0..<100 where viewModel.syncPlan == nil { try? await Task.sleep(for: .milliseconds(10)) }
    #expect(viewModel.syncPlan?.map(\.key) == ["XFA-4"])
    #expect(!viewModel.isPlanningSync)
  }

  @Test("Sessions started from the board get the ticket as their name")
  func sessionNames() {
    let viewModel = JiraSprintViewModel(service: MockJiraSprintService(), userDefaults: Self.makeDefaults())
    let pendingID = UUID()
    viewModel.registerPendingSession(
      pendingID, for: JiraTicketSnapshot(key: "XFA-7", summary: "Fix the login screen"))

    #expect(viewModel.takeSessionNames(resolved: [UUID(): "other"]).isEmpty)
    let names = viewModel.takeSessionNames(resolved: [pendingID: "session-1"])
    #expect(names.map(\.sessionID) == ["session-1"])
    #expect(names.map(\.name) == ["XFA-7: Fix the login screen"])
    #expect(viewModel.takeSessionNames(resolved: [pendingID: "session-1"]).isEmpty)
  }

  @Test("Surfaces the acli error message")
  func failure() async {
    let service = MockJiraSprintService(
      error: JiraTicketReaderError.commandFailed(exitCode: 1, message: "not logged in"))
    let viewModel = JiraSprintViewModel(service: service, userDefaults: Self.makeDefaults())

    await viewModel.load()

    #expect(viewModel.state == .failed("not logged in"))
    #expect(viewModel.isCLIMissing == false)
  }

  @Test("Only a missing executable counts as the CLI missing, not errors that mention acli")
  func cliMissingOnlyForMissingExecutable() async {
    let unauthorized = JiraSprintViewModel(
      service: MockJiraSprintService(error: JiraTicketReaderError.commandFailed(
        exitCode: 1, message: "Error: unauthorized: use 'acli jira auth login' to authenticate")),
      userDefaults: Self.makeDefaults())
    await unauthorized.load()
    #expect(unauthorized.isCLIMissing == false)

    let missing = JiraSprintViewModel(
      service: MockJiraSprintService(error: JiraTicketReaderError.commandFailed(
        exitCode: 127, message: "The Atlassian CLI (acli) was not found.")),
      userDefaults: Self.makeDefaults())
    await missing.load()
    #expect(missing.isCLIMissing == true)
  }

  @Test("Failures are classified: missing acli, auth, network, other")
  func failureKinds() {
    func kind(_ exitCode: Int32, _ message: String) -> JiraSprintViewModel.FailureKind {
      JiraSprintViewModel.failureKind(
        for: JiraTicketReaderError.commandFailed(exitCode: exitCode, message: message))
    }
    #expect(kind(127, "The Atlassian CLI (acli) was not found.") == .cliMissing)
    #expect(kind(1, "Error: unauthorized: use 'acli jira auth login' to authenticate") == .auth)
    #expect(kind(1, "not logged in") == .auth)
    #expect(kind(-1, "acli did not respond within 60 seconds") == .network)
    #expect(kind(1, "dial tcp: lookup xfatech.atlassian.net: no such host") == .network)
    #expect(kind(1, "Internal server error") == .other)
    #expect(kind(1, "") == .other)
    #expect(JiraSprintViewModel.failureKind(for: URLError(.notConnectedToInternet)) == .network)
    #expect(JiraSprintViewModel.failureKind(for: JiraTicketReaderError.invalidResponse) == .other)
  }

  @Test("A failed refresh keeps the loaded board and offers Retry; a later success clears it")
  func failedRefreshKeepsBoard() async {
    let service = MockJiraSprintService(tickets: Self.sprintTickets)
    let viewModel = JiraSprintViewModel(service: service, userDefaults: Self.makeDefaults())
    await viewModel.load(keepsBoardOnFailure: true)

    await service.setError(
      JiraTicketReaderError.commandFailed(exitCode: 1, message: "dial tcp: no such host\nmore"))
    await viewModel.load(keepsBoardOnFailure: true)

    #expect(viewModel.state == .loaded)
    #expect(viewModel.sprintTickets.count == Self.sprintTickets.count)
    #expect(viewModel.refreshError == "Could not refresh Jira: dial tcp: no such host")
    #expect(viewModel.statusNotice == nil)

    await service.setError(nil)
    await viewModel.load(keepsBoardOnFailure: true)
    #expect(viewModel.refreshError == nil)
  }

  @Test("The legacy board (keep-board off) shows its failure screen on a failed refresh")
  func legacyRefreshFailureReplacesBoard() async {
    let service = MockJiraSprintService(tickets: Self.sprintTickets)
    let viewModel = JiraSprintViewModel(service: service, userDefaults: Self.makeDefaults())
    await viewModel.load()

    await service.setError(JiraTicketReaderError.commandFailed(exitCode: 1, message: "dial tcp: no such host"))
    await viewModel.load()

    #expect(viewModel.state == .failed("dial tcp: no such host"))
    #expect(viewModel.refreshError == nil)
  }

  @Test("Offline refresh: an openSprints error keeps the sprints and tickets and shows Retry")
  func offlineOpenSprintsKeepsBoard() async {
    let service = MockJiraSprintService(tickets: Self.sprintTickets)
    let viewModel = JiraSprintViewModel(service: service, userDefaults: Self.makeDefaults())
    await viewModel.load(keepsBoardOnFailure: true)

    await service.setOpenSprintsError(URLError(.notConnectedToInternet))
    await viewModel.load(keepsBoardOnFailure: true)

    #expect(viewModel.state == .loaded)
    #expect(viewModel.sprints.map(\.id) == [266, 267])
    #expect(viewModel.selectedSprintID == 266)
    #expect(viewModel.sprintTickets.count == Self.sprintTickets.count)
    #expect(viewModel.refreshError != nil)
  }

  @Test("First load of a board without sprint support shows no sprint, not an error")
  func kanbanBoardHasNoSprints() async {
    let service = MockJiraSprintService(tickets: Self.sprintTickets)
    await service.setOpenSprintsError(
      JiraTicketReaderError.commandFailed(exitCode: 1, message: "board does not support sprints"))
    let viewModel = JiraSprintViewModel(service: service, userDefaults: Self.makeDefaults())
    await viewModel.load(keepsBoardOnFailure: true)

    #expect(viewModel.state == .loaded)
    #expect(viewModel.sprints.isEmpty)
    #expect(viewModel.selectedSprint == nil)
  }

  @Test("A failure screen or a sprint switch clears a stale refresh notice")
  func refreshErrorClears() async {
    let service = MockJiraSprintService(tickets: Self.sprintTickets)
    let viewModel = JiraSprintViewModel(service: service, userDefaults: Self.makeDefaults())
    await viewModel.load(keepsBoardOnFailure: true)
    await service.setError(JiraTicketReaderError.commandFailed(exitCode: 1, message: "timed out"))
    await viewModel.load(keepsBoardOnFailure: true)
    #expect(viewModel.refreshError != nil)

    await service.setError(nil)
    await viewModel.selectSprint(267)
    #expect(viewModel.refreshError == nil)

    await service.setError(JiraTicketReaderError.commandFailed(exitCode: 1, message: "timed out"))
    await viewModel.load(keepsBoardOnFailure: true)
    #expect(viewModel.refreshError != nil)
    await service.setError(JiraTicketReaderError.commandFailed(exitCode: 1, message: "unauthorized"))
    await viewModel.load(keepsBoardOnFailure: true)
    #expect(viewModel.state == .failed("unauthorized"))
    #expect(viewModel.refreshError == nil)
  }

  @Test("Two loads at once call Jira once; a later load runs again")
  func loadIsNotReentrant() async {
    let service = MockJiraSprintService(tickets: Self.sprintTickets)
    let viewModel = JiraSprintViewModel(service: service, userDefaults: Self.makeDefaults())
    await service.holdSearches()

    let first = Task { await viewModel.load() }
    while await service.searchedJQL.isEmpty { await Task.yield() }
    await viewModel.load()
    #expect(await service.searchedJQL.count == 1)

    await service.releaseSearch()
    await first.value
    #expect(viewModel.state == .loaded)

    await viewModel.load()
    #expect(await service.searchedJQL.count == 2)
  }

  @Test("Two Connect clicks at once log in once")
  func connectIsNotReentrant() async {
    let service = MockJiraSprintService(tickets: Self.sprintTickets)
    let viewModel = JiraSprintViewModel(service: service, userDefaults: Self.makeDefaults())
    await service.holdAuthentication()

    let first = Task { await viewModel.connect() }
    while await service.authenticateCalls == 0 { await Task.yield() }
    await viewModel.connect()
    #expect(await service.authenticateCalls == 1)

    await service.releaseAuthentication()
    await first.value
    await viewModel.connect()
    #expect(await service.authenticateCalls == 2)
  }

  @Test("An auth error on refresh replaces the board, so Connect is offered")
  func authFailureOnRefresh() async {
    let service = MockJiraSprintService(tickets: Self.sprintTickets)
    let viewModel = JiraSprintViewModel(service: service, userDefaults: Self.makeDefaults())
    await viewModel.load()

    await service.setError(JiraTicketReaderError.commandFailed(exitCode: 1, message: "unauthorized"))
    await viewModel.load()

    #expect(viewModel.state == .failed("unauthorized"))
    #expect(viewModel.failureKind == .auth)
  }

  @Test("Launch prompt uses the full ticket description, falling back to the snapshot")
  func launchPrompt() async {
    let detailed = JiraTicketSnapshot(
      key: "XFA-9", summary: "Fix login", issueType: "Bug", description: "Users get logged out.")
    let viewModel = JiraSprintViewModel(
      service: MockJiraSprintService(detailed: detailed), userDefaults: Self.makeDefaults())

    let prompt = await viewModel.launchPrompt(for: JiraTicketSnapshot(key: "XFA-9", summary: "Fix login"))
    #expect(prompt.hasPrefix("Pick up Jira ticket XFA-9: Fix login"))
    #expect(prompt.contains("Type: Bug"))
    #expect(prompt.contains("Users get logged out."))
    #expect(prompt.contains("xfa-9-short-description"))
    #expect(prompt.contains("GitHub API budget"))

    let fallback = await JiraSprintViewModel(
      service: MockJiraSprintService(), userDefaults: Self.makeDefaults()
    ).launchPrompt(for: JiraTicketSnapshot(key: "XFA-7", summary: "Offline"))
    #expect(fallback.hasPrefix("Pick up Jira ticket XFA-7: Offline"))
    #expect(!fallback.contains("Description:"))
  }

  @Test("Second start for the same ticket key is rejected while the first is in flight")
  func doubleStartGuard() async {
    let viewModel = JiraSprintViewModel(
      service: MockJiraSprintService(tickets: Self.sprintTickets), userDefaults: Self.makeDefaults())

    #expect(viewModel.beginStartingSession(for: "XFA-1") == true)
    #expect(viewModel.startingSessionKeys.contains("XFA-1"))

    // A second attempt for the same key must be rejected.
    #expect(viewModel.beginStartingSession(for: "XFA-1") == false)

    // A different key must still be allowed.
    #expect(viewModel.beginStartingSession(for: "XFA-2") == true)

    // Clearing the key allows starting again.
    viewModel.endStartingSession(for: "XFA-1")
    #expect(!viewModel.startingSessionKeys.contains("XFA-1"))
    #expect(viewModel.beginStartingSession(for: "XFA-1") == true)
  }

  private static let sprintTickets = [
    ticket("XFA-1", "Todo mine", status: "To Do", category: "new", assignee: me),
    ticket("XFA-2", "Busy", status: "In Progress", category: "indeterminate", assignee: gijs),
    ticket("XFA-3", "Done mine", status: "Done", category: "done", assignee: me),
    ticket("XFA-4", "Todo free", status: "To Do", category: "new", assignee: nil),
    ticket("XFA-5", "Review login", status: "In Review", category: "indeterminate", assignee: nil),
  ]

  private static let me = (id: "me", name: "Philippe", email: "philippe@xfa.tech")
  private static let gijs = (id: "gijs", name: "Gijs", email: "gijs@xfa.tech")

  private static func ticket(
    _ key: String,
    _ summary: String,
    status: String,
    category: String,
    assignee: (id: String, name: String, email: String)?
  ) -> JiraTicketSnapshot {
    JiraTicketSnapshot(
      key: key,
      summary: summary,
      status: status,
      assignee: assignee?.name,
      assigneeAccountId: assignee?.id,
      assigneeEmail: assignee?.email,
      statusCategory: category
    )
  }

  private static func makeDefaults() -> UserDefaults {
    let name = "JiraSprintViewModelTests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: name)!
    defaults.removePersistentDomain(forName: name)
    return defaults
  }
}

private actor MockJiraSprintService: JiraTicketReading, JiraTicketSearching, JiraSprintTicketReading, JiraAuthenticating,
  JiraBoardBrowsing, JiraTicketTransitioning
{
  private(set) var transitions: [String] = []
  var transitionError: Error?

  func failTransitions(_ error: Error) { transitionError = error }

  func transition(key: String, toStatus status: String) async throws {
    transitions.append("\(key)->\(status)")
    if let transitionError { throw transitionError }
  }

  private let tickets: [JiraTicketSnapshot]
  private var error: Error?
  private let detailed: JiraTicketSnapshot?
  private var account = JiraAccount(site: "xfatech.atlassian.net", email: "Philippe@xfa.tech")

  func setError(_ value: Error?) { error = value }
  func setAccount(_ value: JiraAccount) { account = value }
  private(set) var searchedJQL: [String] = []

  init(tickets: [JiraTicketSnapshot] = [], error: Error? = nil, detailed: JiraTicketSnapshot? = nil) {
    self.tickets = tickets
    self.error = error
    self.detailed = detailed
  }

  private var holdsSearch = false
  private var searchHold: CheckedContinuation<Void, Never>?
  private var holdsAuthentication = false
  private var authenticationHold: CheckedContinuation<Void, Never>?
  private(set) var authenticateCalls = 0
  private var openSprintsError: Error?

  func setOpenSprintsError(_ value: Error?) { openSprintsError = value }
  func holdSearches() { holdsSearch = true }
  func holdAuthentication() { holdsAuthentication = true }

  func releaseSearch() {
    holdsSearch = false
    searchHold?.resume()
    searchHold = nil
  }

  func releaseAuthentication() {
    holdsAuthentication = false
    authenticationHold?.resume()
    authenticationHold = nil
  }

  func searchTickets(jql: String, limit: Int) async throws -> [JiraTicketSnapshot] {
    searchedJQL.append(jql)
    if holdsSearch { await withCheckedContinuation { searchHold = $0 } }
    if let error { throw error }
    return tickets
  }

  func sprintTickets(boardID: Int, sprintID: Int, jql: String, limit: Int) async throws -> [JiraTicketSnapshot] {
    try await searchTickets(jql: jql, limit: limit)
  }

  func ticket(key: String) async throws -> JiraTicketSnapshot {
    guard let detailed else { throw JiraTicketReaderError.invalidResponse }
    return detailed
  }

  func authenticate() async throws {
    authenticateCalls += 1
    if holdsAuthentication { await withCheckedContinuation { authenticationHold = $0 } }
  }

  func currentAccount() async throws -> JiraAccount {
    if let error { throw error }
    return account
  }

  func boards() async throws -> [JiraBoard] {
    [JiraBoard(id: 1, name: "XFA board"), JiraBoard(id: 2, name: "MKT board")]
  }

  func openSprints(boardID: Int) async throws -> [JiraSprint] {
    if let openSprintsError { throw openSprintsError }
    return [
      JiraSprint(id: 266, name: "Sprint 10", state: "active"),
      JiraSprint(id: 267, name: "Sprint 11", state: "future"),
    ]
  }
}

private actor PullRequestSearchStub: GitHubProjectReviewServiceProtocol {
  private(set) var queries: [String] = []
  private var ticketPullRequests: [String: [GitHubTicketPullRequest]] = [:]

  private var delay: Duration?

  func setTicketPullRequests(_ value: [String: [GitHubTicketPullRequest]]) { ticketPullRequests = value }
  func setDelay(_ value: Duration?) { delay = value }

  func ticketPullRequests(forKeys keys: [String], owner: String?) async throws
    -> [String: [GitHubTicketPullRequest]]
  {
    if let delay { try await Task.sleep(for: delay) }
    return ticketPullRequests.filter { keys.contains($0.key) }
  }

  static func pullRequest(_ key: String, state: String) -> GitHubProjectPullRequest {
    GitHubProjectPullRequest(
      id: key, number: 1, title: "\(key): x", url: "https://github.com/o/r/pull/\(key)",
      repositoryName: "r", repositoryNameWithOwner: "o/r", authorLogin: nil, updatedAt: nil,
      isDraft: false, state: state, projectStatus: nil, projectPriority: nil)
  }

  func listProjects() async throws -> [GitHubReviewProject] { [] }

  func listPullRequests(project: GitHubReviewProject, view: GitHubProjectView, limit: Int)
    async throws -> [GitHubProjectPullRequest]
  { [] }

  func searchPullRequests(mentioning text: String, owner: String?) async throws
    -> [GitHubProjectPullRequest]
  {
    queries.append("\(text)@\(owner ?? "-")")
    return [
      GitHubProjectPullRequest(
        id: "pr", number: 42, title: "\(text): fix", url: "https://github.com/o/r/pull/42",
        repositoryName: "r", repositoryNameWithOwner: "o/r", authorLogin: nil, updatedAt: nil,
        isDraft: false, state: "open", projectStatus: nil, projectPriority: nil)
    ]
  }
}
