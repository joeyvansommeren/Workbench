import AgentHubCLIKit
import AgentWorkflowCore
import Darwin
import Foundation
import Testing

@testable import AgentHubCore

@Suite("Workbench orchestrator checkout planner")
struct WorkbenchOrchestratorCheckoutPlannerTests {
  @Test("Plans a sibling and tracked launch path from the verified tip without creating either")
  func pinnedBaseAndLaunchSubdirectory() async throws {
    let fixture = try CheckoutPlannerFixture()
    defer { fixture.cleanUp() }
    try fixture.command(["checkout", "-b", "fresh-tip"])
    let freshTip = try fixture.commit("fresh tip")
    try fixture.command(["checkout", "main"])
    #expect(try fixture.command(["rev-parse", "HEAD"]) == fixture.base)
    #expect(try fixture.command(["rev-parse", "--show-toplevel"]) == fixture.root.path)
    let planner = fixture.planner(base: freshTip, subdirectory: "apps/web")
    let result = try await planner.prepare(
      selection: fixture.selection(), snapshot: fixture.snapshot, existingAllocation: nil)
    guard case .ready(let plan) = result else { Issue.record("Expected a verified plan"); return }

    #expect(plan.baseCommitID == freshTip)
    #expect(plan.repository == fixture.repository)
    #expect(URL(fileURLWithPath: plan.worktreePath).deletingLastPathComponent().path == fixture.directory.path)
    #expect(plan.launchPath == plan.worktreePath + "/apps/web")
    #expect(plan.dependencies == nil)
    #expect(!FileManager.default.fileExists(atPath: plan.worktreePath))
    #expect(try fixture.command(["branch", "--list", plan.branchName]).isEmpty)
  }

  @Test("Blocks an unapproved repository, a missing pinned commit and a symlink to the repository")
  func deniesUnverifiedRepository() async throws {
    let fixture = try CheckoutPlannerFixture()
    defer { fixture.cleanUp() }
    let selection = fixture.selection()
    let missingCommit = fixture.planner(base: String(repeating: "0", count: 40))
    let noApproval = WorkbenchOrchestratorCheckoutPlanner(
      evidence: CheckoutPlannerEvidence(value: nil), worktrees: WorktreeManagementService())
    #expect(try await missingCommit.prepare(selection: selection, snapshot: fixture.snapshot,
      existingAllocation: nil) == .blocked(.repositoryUnverified))
    #expect(try await noApproval.prepare(selection: selection, snapshot: fixture.snapshot,
      existingAllocation: nil) == .blocked(.repositoryUnverified))

    let alias = fixture.directory.appendingPathComponent("alias")
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: fixture.root)
    let redirected = try OrchestratorRepositoryBinding(repositoryPath: alias.path, baseBranch: "main")
    let aliasPlan = fixture.planner(repository: redirected)
    #expect(try await aliasPlan.prepare(selection: fixture.selection(repository: redirected),
      snapshot: fixture.snapshot, existingAllocation: nil) == .blocked(.repositoryUnverified))
  }

  @Test("Blocks launch paths that escape the checkout or lack a directory on the pinned commit",
    arguments: ["", "../checkout", "/apps/web", "apps/../apps/web", "apps/web/readme", "untracked", "link"])
  func blocksUnverifiedLaunchDirectory(subdirectory: String) async throws {
    let fixture = try CheckoutPlannerFixture()
    defer { fixture.cleanUp() }
    try FileManager.default.createDirectory(at: fixture.root.appendingPathComponent("untracked"),
      withIntermediateDirectories: false)
    try FileManager.default.createSymbolicLink(at: fixture.root.appendingPathComponent("link"),
      withDestinationURL: fixture.directory)
    try fixture.command(["add", "--", "link"])
    let tip = try fixture.commit("track symlink")
    let planner = fixture.planner(base: tip, subdirectory: subdirectory)
    #expect(try await planner.prepare(selection: fixture.selection(), snapshot: fixture.snapshot,
      existingAllocation: nil) == .blocked(.repositoryUnverified))
  }

  @Test("An untouched target is planned, but registered or occupied targets require matching allocation")
  func checksWorktreeAndAllocationIdentity() async throws {
    let fixture = try CheckoutPlannerFixture()
    defer { fixture.cleanUp() }
    let selection = fixture.selection()
    let planner = fixture.planner(subdirectory: "apps/web")
    let first = try await planner.prepare(
      selection: selection, snapshot: fixture.snapshot, existingAllocation: nil)
    guard case .ready(let plan) = first else { Issue.record("Expected a verified plan"); return }
    let target = URL(fileURLWithPath: plan.worktreePath)
    let allocation = try fixture.allocation(for: plan)

    try FileManager.default.createSymbolicLink(at: target,
      withDestinationURL: fixture.directory.appendingPathComponent("missing"))
    #expect(try await planner.prepare(selection: selection, snapshot: fixture.snapshot,
      existingAllocation: allocation) == .blocked(.repositoryUnverified))
    try FileManager.default.removeItem(at: target)

    try fixture.command(["worktree", "add", "-b", plan.branchName, plan.worktreePath, fixture.base])
    #expect(try await planner.prepare(selection: selection, snapshot: fixture.snapshot,
      existingAllocation: nil) == .blocked(.repositoryUnverified))
    let mismatched = try fixture.allocation(for: plan, itemID: UUID())
    #expect(try await planner.prepare(selection: selection, snapshot: fixture.snapshot,
      existingAllocation: mismatched) == .blocked(.repositoryUnverified))
    #expect(try await planner.prepare(selection: selection, snapshot: fixture.snapshot,
      existingAllocation: allocation) == .ready(plan))

    let tracked = target.appendingPathComponent("apps/web")
    try FileManager.default.removeItem(at: tracked)
    try FileManager.default.createSymbolicLink(at: tracked, withDestinationURL: fixture.directory)
    #expect(try await planner.prepare(selection: selection, snapshot: fixture.snapshot,
      existingAllocation: allocation) == .blocked(.repositoryUnverified))
  }

  @Test("Prerequisites require accepted commits reachable from the exact approved base")
  func verifiesPrerequisitesOnPinnedBase() async throws {
    let fixture = try CheckoutPlannerFixture()
    defer { fixture.cleanUp() }
    let prerequisite = try OrchestratorIssueIdentity(source: fixture.snapshot.issue.source, issueID: "prior")
    let selection = fixture.selection(prerequisites: [prerequisite])
    let next = try fixture.commit("integrated prerequisite")
    let stale = fixture.planner(prerequisiteCommits: [prerequisite: next])
    #expect(try await stale.prepare(selection: selection, snapshot: fixture.snapshot,
      existingAllocation: nil) == .blocked(.dependencyUnverified))
    #expect(try await fixture.planner(base: next).prepare(selection: selection,
      snapshot: fixture.snapshot, existingAllocation: nil) == .blocked(.dependencyUnverified))

    let planner = fixture.planner(base: next, prerequisiteCommits: [prerequisite: next])
    let result = try await planner.prepare(
      selection: selection, snapshot: fixture.snapshot, existingAllocation: nil)
    guard case .ready(let plan) = result else { Issue.record("Expected a verified dependency"); return }
    #expect(plan.dependencies?.baseCommitID == next)
    #expect(plan.dependencies?.integratedIssues == [prerequisite])
  }
}

private struct CheckoutPlannerEvidence: OrchestratorCheckoutEvidenceProviding {
  let value: OrchestratorCheckoutEvidence?

  func checkoutEvidence(for selection: OrchestratorSelectedIssue, snapshot: OrchestratorSourceRevision)
    async throws -> OrchestratorCheckoutEvidence?
  {
    value
  }
}

private struct CheckoutPlannerFixture {
  let directory: URL
  let root: URL
  let base: String
  let snapshot: OrchestratorSourceRevision
  let repository: OrchestratorRepositoryBinding
  let itemID = UUID()

  init() throws {
    // Foundation can spell a Darwin temporary path without the /private prefix Git retains.
    guard let temporary = realpath(NSTemporaryDirectory(), nil) else { throw CocoaError(.fileReadUnknown) }
    defer { free(temporary) }
    directory = URL(fileURLWithPath: String(cString: temporary))
      .appendingPathComponent(UUID().uuidString)
    root = directory.appendingPathComponent("checkout")
    let web = root.appendingPathComponent("apps/web")
    try FileManager.default.createDirectory(at: web, withIntermediateDirectories: true)
    do {
      try Data("tracked".utf8).write(to: web.appendingPathComponent("readme"))
      try Self.command(["init", "-b", "main"], at: root)
      try Self.command(["add", "--", "apps/web/readme"], at: root)
      try Self.command(["commit", "-m", "base"], at: root)
      base = try Self.command(["rev-parse", "HEAD"], at: root)
      repository = try .init(repositoryPath: root.path, baseBranch: "main")
      let source = try OrchestratorSourceIdentity(trackerID: "linear", accountID: "account", scopeID: "workspace")
      snapshot = .init(issue: try .init(source: source, issueID: "issue"),
        queueScope: .project(id: "project"), revision: "fresh", ticketKey: "TES-309")
    } catch {
      try? FileManager.default.removeItem(at: directory)
      throw error
    }
  }

  func cleanUp() { try? FileManager.default.removeItem(at: directory) }

  func selection(repository: OrchestratorRepositoryBinding? = nil,
    prerequisites: [OrchestratorIssueIdentity] = []) -> OrchestratorSelectedIssue
  {
    .init(id: itemID, issue: snapshot.issue, prerequisites: prerequisites,
      repository: repository ?? self.repository)
  }

  func planner(repository: OrchestratorRepositoryBinding? = nil, base: String? = nil,
    subdirectory: String? = nil, prerequisiteCommits: [OrchestratorIssueIdentity: String] = [:])
    -> WorkbenchOrchestratorCheckoutPlanner
  {
    let evidence = OrchestratorCheckoutEvidence(repository: repository ?? self.repository,
      baseCommitID: base ?? self.base, launchSubdirectory: subdirectory, prerequisiteCommits: prerequisiteCommits)
    return WorkbenchOrchestratorCheckoutPlanner(evidence: CheckoutPlannerEvidence(value: evidence),
      worktrees: WorktreeManagementService())
  }

  func allocation(for plan: OrchestratorWorktreePlan, itemID: UUID? = nil) throws -> WorkflowAllocationRequest {
    try .init(operationID: UUID(), runID: UUID(), itemID: itemID ?? self.itemID, issue: snapshot.issue,
      ticketRunID: UUID(), branchRunID: UUID(), ticketCreatedEventID: UUID(), branchCreatedEventID: UUID(),
      ticketKey: snapshot.ticketKey, repositoryPath: repository.repositoryPath, worktreePath: plan.worktreePath,
      branchName: plan.branchName, baseBranch: repository.baseBranch, baseCommitID: plan.baseCommitID,
      coordinatorProvider: .codex, implementerProvider: .codex, reviewerProvider: .claude, createdAt: Date())
  }

  func commit(_ message: String) throws -> String {
    try command(["commit", "--allow-empty", "-m", message])
    return try command(["rev-parse", "HEAD"])
  }

  @discardableResult
  func command(_ arguments: [String]) throws -> String {
    try Self.command(arguments, at: root)
  }

  @discardableResult
  private static func command(_ arguments: [String], at root: URL) throws -> String {
    let output = try CommitGitRunner(timeout: 5).run(at: root.path,
      arguments: ["-c", "user.name=Checkout Planner", "-c", "user.email=planner@example.invalid"] + arguments,
      environment: ["GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null"], input: nil)
    guard output.status == 0 else {
      throw FixtureGitFailure(message: String(decoding: output.stderr, as: UTF8.self))
    }
    return String(decoding: output.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
  }
}

private struct FixtureGitFailure: Error {
  let message: String
}
