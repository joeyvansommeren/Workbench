import AgentHubGitDiff
import Foundation
import Observation

/// A source review covers the checkout, including all of its saved result revisions and routes.
struct SessionResultSourceReviewKey: Hashable {
  let resultID: String
  let checkout: String

  init(resultID: String, projectPath: String) {
    self.resultID = resultID
    checkout = URL(fileURLWithPath: projectPath).standardizedFileURL.path
  }
}

struct SessionResultSourceBaseline: Equatable {
  let commit: String
  let worktreePath: String
  let repositoryPath: String
  let capturedAt: Date
}

struct SessionResultSourceComparison: Equatable {
  let baseline: SessionResultSourceBaseline
  let commits: GitCommitDiffRange
  let files: [GitDiffFileEntry]
}

struct SessionResultSourceReview {
  let baseline: SessionResultSourceBaseline?
  private var viewed: [GitCommitDiffRange: Set<String>] = [:]

  init(baseline: SessionResultSourceBaseline? = nil) {
    self.baseline = baseline
  }

  func isViewed(_ file: GitDiffFileEntry, in comparison: SessionResultSourceComparison) -> Bool {
    baseline == comparison.baseline && viewed[comparison.commits]?.contains(file.id) == true
  }

  mutating func setViewed(_ isViewed: Bool, file: GitDiffFileEntry, in comparison: SessionResultSourceComparison) {
    guard baseline == comparison.baseline, comparison.files.contains(file) else { return }
    if isViewed {
      viewed[comparison.commits, default: []].insert(file.id)
    } else {
      viewed[comparison.commits]?.remove(file.id)
    }
  }
}

@MainActor
@Observable
final class SessionResultSourceReviewModel {
  enum State: Equatable {
    case idle
    case loading
    case unavailable(String)
    case compared(SessionResultSourceComparison)
  }

  private(set) var state: State = .idle
  private var fileDiff: SidePanelFileDiffState = .idle
  private var patchFileID: String?
  var selectedFileID: String?
  private let projectPath: String
  private let source: any ResultSourceInspecting
  private let diff: any GitCommitDiffServing

  init(
    projectPath: String, source: any ResultSourceInspecting = ResultSourceService(),
    diff: any GitCommitDiffServing = GitDiffService()
  ) {
    self.projectPath = projectPath
    self.source = source
    self.diff = diff
  }

  func markLastLook() async -> SessionResultSourceBaseline? {
    guard state != .loading else { return nil }
    selectedFileID = nil
    state = .loading
    do {
      let baseline = try await captureCommit()
      state = .idle
      return baseline
    } catch {
      state = error is CancellationError ? .idle : .unavailable(error.localizedDescription)
      return nil
    }
  }

  func compare(to baseline: SessionResultSourceBaseline) async {
    guard state != .loading else { return }
    selectedFileID = nil
    patchFileID = nil
    state = .loading
    do {
      let after = try await captureCommit()
      guard after.worktreePath == baseline.worktreePath, after.repositoryPath == baseline.repositoryPath else {
        throw SourceError.checkoutChanged
      }
      let commits = GitCommitDiffRange(before: baseline.commit, after: after.commit)
      let files = try await diff.changedFiles(at: after.worktreePath, commits: commits).files
      try Task.checkCancellation()
      state = .compared(SessionResultSourceComparison(baseline: baseline, commits: commits, files: files))
      selectedFileID = files.first?.id
    } catch {
      state = error is CancellationError ? .idle : .unavailable(error.localizedDescription)
    }
  }

  func patchState(for file: GitDiffFileEntry) -> SidePanelFileDiffState {
    patchFileID == file.id ? fileDiff : .loading
  }

  func loadPatch(for file: GitDiffFileEntry, in comparison: SessionResultSourceComparison) async {
    guard state == .compared(comparison), selectedFileID == file.id else { return }
    patchFileID = file.id
    fileDiff = file.isBinary ? .binary : .loading
    guard !file.isBinary else { return }
    do {
      let patch = try await diff.unifiedPatch(
        for: file, at: comparison.baseline.worktreePath, commits: comparison.commits)
      let parsed = await Task.detached {
        let parsed = SidePanelDiffParser.parse(patch).first
        return (
          binary: parsed?.isBinary == true,
          rendered: SidePanelDiffModel.rendered(path: file.relativePath, hunks: parsed?.hunks ?? [])
        )
      }.value
      guard !Task.isCancelled, state == .compared(comparison), selectedFileID == file.id else { return }
      fileDiff = parsed.binary ? .binary : .loaded(parsed.rendered)
    } catch {
      guard !Task.isCancelled, state == .compared(comparison), selectedFileID == file.id else { return }
      switch error {
      case GitDiffError.binaryFile: fileDiff = .binary
      case GitDiffError.patchTooLarge: fileDiff = .tooLarge
      default: fileDiff = .failed("Could not load the patch for these commits.")
      }
    }
  }

  private func captureCommit() async throws -> SessionResultSourceBaseline {
    let inspected = await source.inspect(projectPath: projectPath)
    try Task.checkCancellation()
    guard inspected.projectPath == projectPath, inspected.identity != nil else { throw SourceError.unverified }
    switch inspected.gitContent {
    case .clean(let commit, _):
      return SessionResultSourceBaseline(
        commit: commit, worktreePath: inspected.worktreePath, repositoryPath: inspected.repositoryPath, capturedAt: .now)
    case .modified:
      throw SourceError.modified
    case .unknown:
      throw SourceError.unverified
    }
  }

  private enum SourceError: LocalizedError {
    case modified
    case unverified
    case checkoutChanged

    var errorDescription: String? {
      switch self {
      case .modified:
        "A clean checkout is required for this commit comparison. Open the full diff to review local changes."
      case .unverified:
        "Workbench could not verify a commit for this checkout."
      case .checkoutChanged:
        "This checkout no longer matches the one recorded at your last look."
      }
    }
  }
}
