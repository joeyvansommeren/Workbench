import AgentHubCLIKit
import AgentWorkflowCore
import Foundation

public struct OrchestratorCheckoutEvidence: Sendable {
  public let repository: OrchestratorRepositoryBinding
  public let baseCommitID: String
  public let launchSubdirectory: String?
  /// Accepted integration commits for prerequisites in this repository.
  public let prerequisiteCommits: [OrchestratorIssueIdentity: String]

  public init(repository: OrchestratorRepositoryBinding, baseCommitID: String,
    launchSubdirectory: String? = nil, prerequisiteCommits: [OrchestratorIssueIdentity: String] = [:])
  {
    self.repository = repository
    self.baseCommitID = baseCommitID
    self.launchSubdirectory = launchSubdirectory
    self.prerequisiteCommits = prerequisiteCommits
  }
}

public protocol OrchestratorCheckoutEvidenceProviding: Sendable {
  /// Resolve the current approved repository mapping and verified base tip for
  /// this source snapshot. Cached tracking refs and tracker text cannot supply evidence.
  func checkoutEvidence(for selection: OrchestratorSelectedIssue, snapshot: OrchestratorSourceRevision)
    async throws -> OrchestratorCheckoutEvidence?
}

/// Read-only planning. The worker still needs launch approval, including positive
/// ownership and idleness evidence before reusing any registered checkout.
public actor WorkbenchOrchestratorCheckoutPlanner: OrchestratorDispatchPreparing {
  private let evidence: any OrchestratorCheckoutEvidenceProviding
  private let worktrees: any WorktreeManagementServiceProtocol
  private let git: any CommitGitRunning = CommitGitRunner(timeout: 5)

  public init(evidence: any OrchestratorCheckoutEvidenceProviding,
    worktrees: any WorktreeManagementServiceProtocol)
  {
    self.evidence = evidence
    self.worktrees = worktrees
  }

  public func prepare(selection: OrchestratorSelectedIssue, snapshot: OrchestratorSourceRevision,
    existingAllocation: WorkflowAllocationRequest?) async throws -> OrchestratorWorktreeCheck
  {
    do {
      return try await prepareCheckout(selection, snapshot: snapshot, allocation: existingAllocation)
    } catch {
      try Task.checkCancellation()
      if error is CancellationError { throw error }
      return .blocked(.repositoryUnverified)
    }
  }

  private func prepareCheckout(_ selection: OrchestratorSelectedIssue,
    snapshot: OrchestratorSourceRevision, allocation: WorkflowAllocationRequest?)
    async throws -> OrchestratorWorktreeCheck
  {
    guard selection.issue == snapshot.issue, let repository = selection.repository,
      let approved = try await evidence.checkoutEvidence(for: selection, snapshot: snapshot),
      approved.repository == repository
    else { return .blocked(.repositoryUnverified) }

    let root = repository.repositoryPath
    guard Self.isCanonicalDirectory(root) else { return .blocked(.repositoryUnverified) }
    let siblingDirectory = try await worktrees.worktreesDirectory(at: root)
    let inventory = try await worktrees.listWorktrees(at: root)
    let rootParent = URL(fileURLWithPath: root).deletingLastPathComponent().path
    guard Self.samePath(siblingDirectory, rootParent),
      inventory.contains(where: { !$0.isWorktree && Self.samePath($0.path, root) }),
      try matchesCheckout(at: root, root: root, repository: root),
      try isCommit(approved.baseCommitID, at: root)
    else { return .blocked(.repositoryUnverified) }

    let branch = "workbench-orchestrator-" + selection.id.uuidString.lowercased()
    let checkout = URL(fileURLWithPath: siblingDirectory).appendingPathComponent(
      WorktreeNaming.worktreeDirectoryName(for: branch)).path
    if let allocation {
      guard allocation.issue == selection.issue, allocation.itemID == selection.id,
        Self.samePath(allocation.repositoryPath, root),
        Self.samePath(allocation.worktreePath, checkout),
        allocation.baseBranch.utf8.elementsEqual(repository.baseBranch.utf8),
        allocation.branchName.utf8.elementsEqual(branch.utf8)
      else { return .blocked(.repositoryUnverified) }
    }
    let launchPath: String?
    if let subdirectory = approved.launchSubdirectory {
      guard let mapped = try await mappedLaunchPath(
        subdirectory, root: root, checkout: checkout, base: approved.baseCommitID)
      else { return .blocked(.repositoryUnverified) }
      launchPath = mapped
    } else {
      launchPath = nil
    }
    guard try checkoutIsAvailable(checkout, branch: branch, root: root, inventory: inventory,
      base: approved.baseCommitID, hasAllocation: allocation != nil)
    else { return .blocked(.repositoryUnverified) }

    for issue in selection.prerequisites {
      guard let commit = approved.prerequisiteCommits[issue], try isCommit(commit, at: root),
        try contains(commit: commit, at: approved.baseCommitID, in: root)
      else { return .blocked(.dependencyUnverified) }
    }
    let dependencies = selection.prerequisites.isEmpty ? nil : try OrchestratorDependencyVerification(
      baseCommitID: approved.baseCommitID, integratedIssues: selection.prerequisites)
    try Task.checkCancellation()
    return .ready(.init(repository: repository, worktreePath: checkout, launchPath: launchPath,
      branchName: branch, baseCommitID: approved.baseCommitID, dependencies: dependencies))
  }

  private func checkoutIsAvailable(_ checkout: String, branch: String, root: String,
    inventory: [WorktreeInfo], base: String, hasAllocation: Bool) throws -> Bool
  {
    let branchRef = "refs/heads/" + branch
    let refs = try readGit(["for-each-ref", "--format=%(refname)", branchRef], at: root)
    guard refs.status == 0, refs.stderr.isEmpty else { return false }
    let matching = inventory.filter {
      Self.samePath($0.path, checkout) || $0.branch?.utf8.elementsEqual(branch.utf8) == true
    }
    if try !entryExists(checkout), matching.isEmpty {
      return refs.stdout.isEmpty
    }
    guard hasAllocation, matching.count == 1, let registered = matching.first,
      registered.isWorktree, Self.samePath(registered.path, checkout),
      registered.branch?.utf8.elementsEqual(branch.utf8) == true,
      refs.stdout == Data((branchRef + "\n").utf8), Self.isCanonicalDirectory(checkout),
      try matchesCheckout(at: checkout, root: checkout, repository: root)
    else { return false }
    let head = try readGit(["symbolic-ref", "--quiet", "HEAD"], at: checkout)
    guard head.status == 0, head.stdout == Data((branchRef + "\n").utf8) else { return false }
    return try contains(commit: base, at: "HEAD", in: checkout)
  }

  private func mappedLaunchPath(_ relative: String, root: String, checkout: String, base: String)
    async throws -> String?
  {
    guard !relative.isEmpty, !relative.utf8.contains(0),
      relative.split(separator: "/", omittingEmptySubsequences: false)
        .allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." })
    else { return nil }
    let source = URL(fileURLWithPath: root).appendingPathComponent(relative).path
    let planned = URL(fileURLWithPath: checkout).appendingPathComponent(relative).path
    let tree = try readGit(["cat-file", "-t", "\(base):\(relative)"], at: root)
    guard tree.status == 0, tree.stdout == Data("tree\n".utf8), Self.isCanonicalDirectory(source)
    else { return nil }
    let mapped = try await worktrees.launchPath(
      forStartPath: source, repoPath: root, worktreePath: checkout)
    guard Self.samePath(mapped, planned) else { return nil }
    if try entryExists(checkout) {
      guard Self.isCanonicalDirectory(planned),
        try matchesCheckout(at: planned, root: checkout, repository: root)
      else { return nil }
    }
    return planned
  }

  private func matchesCheckout(at path: String, root: String, repository: String) throws -> Bool {
    let identity = try readGit(
      ["rev-parse", "--path-format=absolute", "--show-toplevel", "--git-common-dir"], at: path)
    return identity.status == 0 && identity.stdout == Data("\(root)\n\(repository)/.git\n".utf8)
  }

  private func isCommit(_ value: String, at root: String) throws -> Bool {
    guard [40, 64].contains(value.utf8.count),
      value.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
    else { return false }
    let commit = try readGit(["rev-parse", "--verify", "--end-of-options", "\(value)^{commit}"], at: root)
    return commit.status == 0 && commit.stdout == Data((value + "\n").utf8)
  }

  private func contains(commit: String, at base: String, in checkout: String) throws -> Bool {
    try readGit(["merge-base", "--is-ancestor", commit, base], at: checkout).status == 0
  }

  private func readGit(_ arguments: [String], at path: String) throws -> CommitGitOutput {
    try git.run(at: path, arguments: ["--no-replace-objects"] + arguments,
      environment: ["GIT_NO_LAZY_FETCH": "1", "GIT_ALLOW_PROTOCOL": "", "GIT_GRAFT_FILE": "/dev/null"],
      input: nil)
  }

  private func entryExists(_ path: String) throws -> Bool {
    do {
      _ = try FileManager.default.attributesOfItem(atPath: path)
      return true
    } catch let error as CocoaError where [.fileReadNoSuchFile, .fileNoSuchFile].contains(error.code) {
      return (try? FileManager.default.destinationOfSymbolicLink(atPath: path)) != nil
    }
  }

  private static func isCanonicalDirectory(_ path: String) -> Bool {
    guard path.hasPrefix("/"), !path.utf8.contains(0) else { return false }
    let url = URL(fileURLWithPath: path)
    var directory: ObjCBool = false
    return samePath(url.standardizedFileURL.resolvingSymlinksInPath().path, path)
      && FileManager.default.fileExists(atPath: path, isDirectory: &directory) && directory.boolValue
  }

  private static func samePath(_ lhs: String, _ rhs: String) -> Bool {
    lhs.utf8.elementsEqual(rhs.utf8)
  }
}
