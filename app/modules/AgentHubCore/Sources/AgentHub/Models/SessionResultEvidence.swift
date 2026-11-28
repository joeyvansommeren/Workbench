import AgentHubGitHub
import Foundation

struct SessionResultEvidence: Equatable, Identifiable {
  enum Kind: String, CaseIterable {
    case localChecks = "Local checks"
    case pullRequestCI = "Pull request CI"
    case agentReview = "Agent review"
    case visualAcceptance = "Visual acceptance"
  }

  enum State: String {
    case current = "Current"
    case stale = "Stale"
    case absent = "Absent"
    case failed = "Failed"
    case unknown = "Unknown"
  }

  let kind: Kind
  let state: State
  let detail: String
  var id: Kind { kind }

  static func items(
    result: SessionResult?,
    source: ResultSourceSnapshot?,
    snapshot: GitHubPRObservationSnapshot?,
    projectPath: String,
    branch: String?
  ) -> [Self] {
    // Ordinary sessions do not produce the workflow's tested-diff proof.
    // Transcript summaries and PR checks cannot substitute for either record.
    let matchingSource = source.flatMap { projectPath.utf8.elementsEqual($0.projectPath.utf8) ? $0 : nil }
    return [
      Self(kind: .localChecks, state: .absent, detail: "No local checks are linked to this result’s content."),
      pullRequestCI(source: matchingSource, snapshot: snapshot, projectPath: projectPath, branch: branch),
      Self(kind: .agentReview, state: .absent, detail: "No agent review is linked to this result’s content."),
      visualAcceptance(result: result, source: matchingSource),
    ]
  }

  private static func pullRequestCI(
    source: ResultSourceSnapshot?, snapshot: GitHubPRObservationSnapshot?, projectPath: String, branch: String?
  ) -> Self {
    func item(_ state: State, _ detail: String) -> Self {
      Self(kind: .pullRequestCI, state: state, detail: detail)
    }

    guard let branch, let snapshot, case .session(let observedPath, let observedBranch?, _) = snapshot.target,
      projectPath.utf8.elementsEqual(observedPath.utf8), branch.utf8.elementsEqual(observedBranch.utf8)
    else { return item(.unknown, "GitHub checks have not been loaded for this session.") }
    if snapshot.isStale {
      return item(.stale, "GitHub check status could not be refreshed.")
    }
    guard snapshot.state == .ready, snapshot.lastRefreshedAt != nil else {
      return item(.unknown, "GitHub check status is unverified.")
    }
    guard let pullRequest = snapshot.pullRequest else {
      return item(.absent, "No pull request was found for this branch.")
    }
    guard branch.utf8.elementsEqual(pullRequest.headRefName.utf8),
      let head = pullRequest.headRefOid, !head.isEmpty
    else { return item(.unknown, "The checked pull request commit could not be verified for this branch.") }
    // The fallback checks request can observe a different head from this PR response.
    guard let rollup = pullRequest.statusCheckRollup else {
      return item(.unknown, "GitHub checks could not be linked to this pull request commit.")
    }
    let checks = GitHubCISummary(checks: rollup)
    guard checks.total > 0 else { return item(.absent, "GitHub has no checks for this pull request.") }

    switch source?.gitContent ?? .unknown {
    case .unknown:
      return item(.unknown, "Refresh evidence to compare the local source with the checked commit.")
    case .modified:
      return item(.stale, "Pull request checks don’t cover the local changes captured at the last source check.")
    case .clean(_, nil):
      return item(.unknown, "The last source check could not confirm the local branch.")
    case .clean(_, let localBranch?) where !localBranch.utf8.elementsEqual(branch.utf8):
      return item(.stale, "The branch captured by the last source check differs from the pull request branch.")
    case .clean(let commit, _) where commit != head:
      return item(.stale, "GitHub checked a different commit from the last local source check.")
    case .clean:
      if checks.failed > 0 {
        return item(.failed, "\(checks.failed) failed at the commit captured by the last source check.")
      }
      if checks.pending > 0 {
        return item(.unknown, "\(checks.pending) pending at the commit captured by the last source check.")
      }
      if rollup.contains(where: { check in
        check.ciStatus == .none && check.bucketKind != .skipping && check.statusKind != .skipping
          && check.conclusionKind != .skipped && check.conclusionKind != .neutral
      }) {
        return item(.unknown, "GitHub returned an unverified check outcome.")
      }
      if checks.passed > 0 {
        return item(.current, "\(checks.passed) passed at the commit captured by the last source check.")
      }
      return item(.absent, "GitHub reported only skipped checks.")
    }
  }

  private static func visualAcceptance(result: SessionResult?, source: ResultSourceSnapshot?) -> Self {
    func item(_ state: State, _ detail: String) -> Self {
      Self(kind: .visualAcceptance, state: state, detail: detail)
    }

    guard let result, result.decision != .none else {
      return item(.absent, "No acceptance decision is recorded.")
    }
    switch result.freshness(comparedTo: source?.identity) {
    case .unknown:
      return item(.unknown, "The recorded decision has no verified match to local source.")
    case .stale:
      return item(.stale, "Local source changed after this result was recorded.")
    case .current:
      return result.decision == .accepted
        ? item(.current, "Acceptance matches the content captured by the last source check.")
        : item(.failed, "Changes were requested for the content captured by the last source check.")
    }
  }
}
