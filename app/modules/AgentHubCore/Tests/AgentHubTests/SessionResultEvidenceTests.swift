import AgentHubGitHub
import Foundation
import Testing
@testable import AgentHubCore

struct SessionResultEvidenceTests {
  private static let path = "/worktree"
  private static let branch = "feature"
  private static let head = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

  @Test func onlyTheObservedCleanBranchAndExactCommitCanUsePassingChecks() {
    let same = source(.clean(commit: Self.head, branch: Self.branch))
    #expect(ci(same, snapshot()).state == .current)
    #expect(ci(source(.modified), snapshot()).state == .stale)
    #expect(ci(source(.clean(commit: "other", branch: Self.branch)), snapshot()).state == .stale)
    #expect(ci(source(.clean(commit: Self.head, branch: "other")), snapshot()).state == .stale)
    #expect(ci(source(.clean(commit: Self.head, branch: nil)), snapshot()).state == .unknown)
    #expect(ci(source(.unknown), snapshot()).state == .unknown)
    #expect(ci(source(.clean(commit: Self.head, branch: Self.branch), path: "/other"), snapshot()).state == .unknown)
    #expect(ci(same, snapshot(head: nil)).state == .unknown)
    #expect(ci(same, snapshot(targetBranch: "different")).state == .unknown)
    #expect(ci(same, snapshot(pullRequestBranch: "different")).state == .unknown)
  }

  @Test func retainedChecksAreStaleAndFailedChecksRequireTheSameContent() {
    let same = source(.clean(commit: Self.head, branch: Self.branch))
    let failed = GitHubCheckRun(name: "Test", status: "COMPLETED", conclusion: "FAILURE")
    let pending = GitHubCheckRun(name: "Test", status: "IN_PROGRESS")
    let skipped = GitHubCheckRun(name: "Test", status: "COMPLETED", conclusion: "SKIPPED")
    let unverified = GitHubCheckRun(name: "Test", status: "COMPLETED")
    #expect(ci(same, snapshot(state: .error("Offline"))).state == .stale)
    #expect(ci(same, snapshot(state: .refreshing)).state == .unknown)
    #expect(ci(same, snapshot(checks: [failed])).state == .failed)
    #expect(ci(source(.modified), snapshot(checks: [failed])).state == .stale)
    #expect(ci(same, snapshot(checks: [pending])).state == .unknown)
    #expect(ci(same, snapshot(checks: [skipped])).state == .absent)
    #expect(ci(same, snapshot(checks: [unverified])).state == .unknown)
    #expect(ci(same, snapshot(checks: [failed], embedsChecks: false)).state == .unknown)
    #expect(ci(same, snapshot(checks: [])).state == .absent)
    #expect(ci(same, snapshot(hasPullRequest: false)).state == .absent)
    #expect(ci(same, nil).state == .unknown)
  }

  @Test func acceptanceTracksTheRecordedSourceEvenWithUncommittedChanges() throws {
    var result = SessionResult(provider: .codex, sessionID: "session", projectPath: Self.path)
    result.sourceIdentity = "recorded"
    result.decision = .accepted
    let same = source(.modified, identity: "recorded")
    let changed = source(.modified, identity: "changed")
    #expect(try acceptance(result, same).state == .current)
    #expect(try acceptance(result, changed).state == .stale)
    #expect(try acceptance(result, source(.unknown, identity: nil)).state == .unknown)
    result.decision = .changesRequested
    #expect(try acceptance(result, same).state == .failed)
    #expect(try acceptance(result, changed).state == .stale)
    result.revise(sourceIdentity: "changed")
    #expect(try acceptance(result, changed).state == .absent)
  }

  @Test func otherTechnicalEvidenceIsAbsentEvenWithAReportedPassAndCurrentCI() throws {
    var result = SessionResult(provider: .codex, sessionID: "session", projectPath: Self.path)
    result.summary = "Tests passed and the review was approved."
    let items = SessionResultEvidence.items(
      result: result, source: source(.clean(commit: Self.head, branch: Self.branch)),
      snapshot: snapshot(), projectPath: Self.path, branch: Self.branch)
    #expect(items.map(\.kind) == SessionResultEvidence.Kind.allCases)
    #expect(items.map(\.state) == [.absent, .current, .absent, .absent])
  }

  private func acceptance(_ result: SessionResult, _ source: ResultSourceSnapshot) throws -> SessionResultEvidence {
    try #require(SessionResultEvidence.items(
      result: result, source: source, snapshot: nil, projectPath: Self.path, branch: Self.branch
    ).first { $0.kind == .visualAcceptance })
  }

  private func ci(_ source: ResultSourceSnapshot, _ snapshot: GitHubPRObservationSnapshot?) -> SessionResultEvidence {
    SessionResultEvidence.items(
      result: nil, source: source, snapshot: snapshot, projectPath: Self.path, branch: Self.branch
    )[1]
  }

  private func source(
    _ gitContent: ResultSourceSnapshot.GitContent, identity: String? = "signature",
    path: String = SessionResultEvidenceTests.path
  ) -> ResultSourceSnapshot {
    ResultSourceSnapshot(worktreePath: path, repositoryPath: "/repo", identity: identity, gitContent: gitContent)
  }

  private func snapshot(
    head: String? = SessionResultEvidenceTests.head,
    targetBranch: String = SessionResultEvidenceTests.branch,
    pullRequestBranch: String = SessionResultEvidenceTests.branch,
    hasPullRequest: Bool = true,
    state: GitHubPRObservationState = .ready,
    checks: [GitHubCheckRun] = [GitHubCheckRun(name: "Test", status: "COMPLETED", conclusion: "SUCCESS")],
    embedsChecks: Bool = true
  ) -> GitHubPRObservationSnapshot {
    let pullRequest = GitHubPullRequest(
      number: 12, title: "Change", body: nil, state: "OPEN", url: "https://github.com/test/repo/pull/12",
      headRefName: pullRequestBranch, headRefOid: head, baseRefName: "main", author: nil, createdAt: nil, updatedAt: nil,
      isDraft: false, mergeable: nil, additions: 0, deletions: 0, changedFiles: 0, reviewDecision: nil,
      statusCheckRollup: embedsChecks ? checks : nil, labels: nil, reviewRequests: nil, comments: nil)
    return GitHubPRObservationSnapshot(
      target: .currentBranch(projectPath: Self.path, branchName: targetBranch),
      pullRequest: hasPullRequest ? pullRequest : nil, checks: hasPullRequest ? checks : [],
      state: state, lastRefreshedAt: Date(timeIntervalSince1970: 1))
  }
}
