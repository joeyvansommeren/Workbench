import AgentHubSessionGraph
import AgentWorkflowCore
import Foundation

protocol OrchestratorThreadSnapshotReading: Sendable {
  func orchestratorThreadSnapshot(for session: OrchestratorSessionIdentity) async throws
    -> OrchestratorThreadSnapshot?
}

struct OrchestratorThreadSnapshot: Equatable, Sendable {
  let run: OrchestratorRun
  let items: [OrchestratorQueueItem]
  let threads: [OrchestratorThread]
  let ticketKeys: [UUID: String]
}

enum OrchestratorThreadFilter: String, CaseIterable, Hashable {
  case all = "All"
  case open = "Open"
  case active = "Active"
  case closed = "Closed"

  func includes(_ row: OrchestratorThreadRowPresentation) -> Bool {
    switch (self, row.visibility) {
    case (.all, _), (.open, .open), (.open, .active), (.active, .active), (.closed, .closed): true
    default: false
    }
  }
}

struct OrchestratorThreadSessionTarget: Equatable {
  let provider: SessionProviderKind
  let session: CLISession

  init?(binding: OrchestratorSessionIdentity?, lookup: (SessionProviderKind, String) -> CLISession?,
    monitoredLookup: (SessionProviderKind, String) -> CLISession? = { _, _ in nil }
  ) {
    guard let binding, let provider = Self.provider(for: binding.provider) else { return nil }
    let sessionID = binding.sessionID
    if let discovered = lookup(provider, sessionID), discovered.id.utf8.elementsEqual(sessionID.utf8) {
      session = discovered
    } else if let monitored = monitoredLookup(provider, sessionID), monitored.id.utf8.elementsEqual(sessionID.utf8) {
      session = monitored
    } else {
      return nil
    }
    self.provider = provider
  }

  static func provider(for id: AgentProviderID) -> SessionProviderKind? {
    if id.rawValue.utf8.elementsEqual(AgentProviderID.claude.rawValue.utf8) { return .claude }
    if id.rawValue.utf8.elementsEqual(AgentProviderID.codex.rawValue.utf8) { return .codex }
    return nil
  }
}

struct OrchestratorThreadObservation {
  let status: SessionStatus
  let unread: Bool
}

struct OrchestratorThreadRowPresentation: Identifiable {
  let thread: OrchestratorThread
  let ticketState: OrchestratorQueueState
  let observation: OrchestratorThreadObservation?
  let hasSession: Bool

  var id: UUID { thread.id }
  var visibility: OrchestratorThreadVisibility {
    let isWorking = SessionStatusPresentation(status: observation?.status).activity == .running
    return thread.visibility(currentActivity: isWorking ? .verifiedWorking : .unknown)
  }

  var providerName: String {
    OrchestratorThreadSessionTarget.provider(for: thread.provider)?.agentDisplayName ?? thread.provider.rawValue
  }

  var roleName: String {
    switch thread.role {
    case .orchestrator: "Orchestrator"
    case .ticketCoordinator: "Coordinator"
    case .implementer: "Implementer"
    case .reviewer: "Reviewer"
    }
  }

  var stateLabel: String {
    if let close = thread.closeReason {
      switch close {
      case .finished: return "Finished"
      case .cancelled: return "Cancelled"
      case .failed: return "Closed after failure"
      }
    }
    if let observation { return observation.status.displayName }
    if thread.session == nil { return "Session not linked" }
    return hasSession ? "Activity unknown" : "Session unavailable"
  }

  var ticketStateLabel: String {
    switch ticketState {
    case .queued: "Ticket queued"
    case .blocked: "Ticket blocked"
    case .launching: "Ticket starting"
    case .reconciling: "Ticket needs reconciliation"
    case .running: "Ticket in progress"
    case .awaitingReview: "Ticket ready for review"
    case .failed: "Ticket failure unresolved"
    case .cancelling: "Ticket stopping"
    case .cancelled: "Ticket cancelled"
    case .skipped: "Ticket skipped"
    case .completed: "Ticket completed"
    }
  }

  var requiredAction: String? {
    guard thread.closeReason == nil else { return nil }
    if let observation {
      switch observation.status {
      case .awaitingApproval(let tool):
        return SessionInteractiveInputTool.matches(tool) ? "Input needed" : "Approval needed"
      case .waitingForUser: return "Waiting for your input"
      default: break
      }
    }
    switch ticketState {
    case .blocked, .reconciling, .awaitingReview, .failed: return ticketStateLabel
    default: return nil
    }
  }
}

struct OrchestratorThreadGroup: Identifiable {
  let id: UUID
  let ticketKey: String
  var rows: [OrchestratorThreadRowPresentation]
}

struct OrchestratorThreadsPresentation {
  let groups: [OrchestratorThreadGroup]

  init(snapshot: OrchestratorThreadSnapshot,
    presence: (OrchestratorThread) -> (hasSession: Bool, observation: OrchestratorThreadObservation?)
  ) {
    let items = Dictionary(snapshot.items.filter { $0.runID == snapshot.run.id }.map { ($0.id, $0) },
      uniquingKeysWith: { first, _ in first })
    var seenThreads = Set<UUID>()
    let ownedThreads = snapshot.threads.filter {
      $0.runID == snapshot.run.id && $0.role != .orchestrator && seenThreads.insert($0.id).inserted
    }
    let threadsByItem = Dictionary(grouping: ownedThreads, by: \.itemID)
    groups = snapshot.run.selection.compactMap { selection in
      guard let item = items[selection.id], item.issue == selection.issue,
        let threads = threadsByItem[selection.id], !threads.isEmpty
      else { return nil }
      let rows = threads.map { thread in
        let state = presence(thread)
        return OrchestratorThreadRowPresentation(thread: thread, ticketState: item.state,
          observation: state.observation, hasSession: state.hasSession)
      }
      return OrchestratorThreadGroup(id: selection.id,
        ticketKey: snapshot.ticketKeys[selection.id] ?? selection.issue.issueID, rows: rows)
    }
  }

  func count(_ filter: OrchestratorThreadFilter) -> Int {
    groups.reduce(0) { $0 + $1.rows.count(where: filter.includes) }
  }

  func matching(_ filter: OrchestratorThreadFilter, search: String) -> [OrchestratorThreadGroup] {
    let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
    return groups.compactMap { group in
      var result = group
      let ticketMatches = query.isEmpty || group.ticketKey.localizedStandardContains(query)
      result.rows = group.rows.filter { row in
        filter.includes(row) && (ticketMatches || row.roleName.localizedStandardContains(query)
          || row.providerName.localizedStandardContains(query))
      }
      return result.rows.isEmpty ? nil : result
    }
  }
}
