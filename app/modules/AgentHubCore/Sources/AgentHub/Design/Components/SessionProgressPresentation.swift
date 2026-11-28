import AgentHubGitHub
import Foundation

/// The next action is a projection of independent provider, result and GitHub
/// facts. A complete provider turn can be ready to read without any work to review.
struct SessionProgressPresentation: Equatable {
  enum Action: Equatable {
    case starting
    case working
    case answer
    case permission
    case readResponse
    case reviewChanges
    case checkFailure
    case notRunning
    case unavailable
  }

  let action: Action
  let status: SessionStatusPresentation
  let reason: String
  let pullRequest: SessionPullRequestPresentation?
  let startedAt: Date?
  let updatedAt: Date?
  let lastCompletedAt: Date?

  init(
    state: SessionMonitorState?,
    pendingSince: Date? = nil,
    terminalExitedAt: Date? = nil,
    result: SessionResult? = nil,
    projectPath: String,
    branch: String? = nil,
    snapshot: GitHubPRObservationSnapshot? = nil
  ) {
    let turn = state?.turnProgress
    let observedPR = Self.matchingPullRequest(snapshot, projectPath: projectPath, branch: branch)
    let currentPR = snapshot?.state == .ready ? observedPR : nil
    let terminalStopped = terminalExitedAt.map { exit in
      state.map { $0.lastActivityAt <= exit } ?? true
    } ?? false
    let currentResult: SessionResult? = result.flatMap { result in
      guard result.matches(projectPath: projectPath),
        turn?.startedAt.map({ $0 <= result.updatedAt }) ?? true else { return nil }
      return result
    }

    startedAt = turn?.startedAt ?? state?.sessionStartedAt ?? pendingSince
    updatedAt = state?.sessionStartedAt == nil ? nil : state?.lastActivityAt
    lastCompletedAt = turn?.lastCompletedAt
    pullRequest = observedPR.flatMap { request in
      snapshot.map { SessionPullRequestPresentation(request: request, snapshot: $0) }
    }

    switch (state?.status, turn?.phase) {
    case _ where pendingSince != nil:
      action = .starting
      reason = "Opening the provider."
    case _ where state?.isSourceAvailable == false && !terminalStopped:
      action = .unavailable
      reason = "Workbench lost access to this session’s transcript."
    case (.awaitingApproval(let tool), _) where !terminalStopped:
      if SessionInteractiveInputTool.matches(tool) {
        action = .answer
        reason = "Open the terminal to answer the agent’s question."
      } else {
        action = .permission
        reason = "Open the terminal to review the permission request."
      }
    case (.thinking, _) where !terminalStopped, (.executingTool, _) where !terminalStopped:
      action = .working
      reason = "The agent is working on this turn."
    case _ where currentPR?.stateKind == .open && snapshot?.ciSummary.overallStatus == .failure:
      action = .checkFailure
      reason = "A check failed on the current pull request."
    case _ where currentResult?.decision == SessionProductDecision.none:
      action = .reviewChanges
      reason = "A result is ready for review."
    case (_, .responded):
      action = .readResponse
      reason = "The agent finished its response."
    case (_, .finishedWithoutResponse):
      action = .notRunning
      reason = "The turn ended without a response."
    case _ where terminalStopped:
      action = .notRunning
      reason = "The terminal process has stopped."
    case (_, .interrupted):
      action = .notRunning
      reason = "The turn was interrupted."
    default:
      action = .unavailable
      reason = "Refresh sessions or open the terminal to check what is happening."
    }

    status = SessionStatusPresentation(progressAction: action)
  }

  private static func matchingPullRequest(
    _ snapshot: GitHubPRObservationSnapshot?, projectPath: String, branch: String?
  ) -> GitHubPullRequest? {
    guard let snapshot,
      case .session(let path, let observedBranch, _) = snapshot.target,
      let branch, !branch.isEmpty, observedBranch?.utf8.elementsEqual(branch.utf8) == true,
      WorktreeModuleResolver.normalizedDirectoryPath(path) == WorktreeModuleResolver.normalizedDirectoryPath(projectPath),
      let request = snapshot.pullRequest, request.headRefName.utf8.elementsEqual(branch.utf8)
    else { return nil }
    return request
  }
}

/// PR information from the shared observation of this session's branch.
struct SessionPullRequestPresentation: Equatable {
  let title: String
  let checksLabel: String
  let destination: URL?
  let offersMergeReview: Bool

  var linkTitle: String {
    offersMergeReview ? "Review merge on GitHub" : "Open PR"
  }

  init(request: GitHubPullRequest, snapshot: GitHubPRObservationSnapshot) {
    let isCurrent = snapshot.state == .ready && snapshot.lastRefreshedAt != nil
    title = isCurrent ? Self.publicationLabel(request) : "PR #\(request.number)"
    destination = Self.browserURL(for: request)
    if snapshot.state.isRefreshing {
      checksLabel = "Refreshing CI…"
      offersMergeReview = false
      return
    }
    // The embedded rollup and head arrive together. Separate fallback check
    // results may have been fetched after GitHub advanced the branch.
    guard isCurrent, let head = request.headRefOid, !head.isEmpty,
      let checks = request.statusCheckRollup
    else {
      checksLabel = "CI unavailable"
      offersMergeReview = false
      return
    }
    let summary = GitHubCISummary(checks: checks)
    let hasUnknownOutcome = checks.contains(where: \.hasUnknownOutcome)
    switch summary.overallStatus {
    case .failure: checksLabel = "CI failing"
    case .pending: checksLabel = "CI running"
    case .success, .none:
      if hasUnknownOutcome {
        checksLabel = "CI unavailable"
      } else if summary.passed > 0 {
        checksLabel = "CI passed"
      } else {
        checksLabel = summary.total == 0 ? "No CI checks" : "CI skipped"
      }
    }
    offersMergeReview = destination != nil
      && request.stateKind == .open && !request.isDraft
      && request.mergeStateStatus?.uppercased() == "CLEAN"
      && request.mergeabilityKind == .mergeable
      && request.reviewDecisionKind != .changesRequested
      && request.reviewDecisionKind != .reviewRequired
      && summary.failed == 0 && summary.pending == 0 && !hasUnknownOutcome
  }

  private static func browserURL(for request: GitHubPullRequest) -> URL? {
    guard GitHubPullRequestURLReference(urlString: request.url)?.number == request.number,
      let url = URL(string: request.url), url.scheme == "https"
    else { return nil }
    return url
  }

  private static func publicationLabel(_ pr: GitHubPullRequest) -> String {
    switch pr.stateKind {
    case .open: pr.isDraft ? "Draft PR #\(pr.number)" : "Open PR #\(pr.number)"
    case .merged: "Merged PR #\(pr.number)"
    case .closed: "Closed PR #\(pr.number)"
    case .unknown: "PR #\(pr.number)"
    }
  }
}
