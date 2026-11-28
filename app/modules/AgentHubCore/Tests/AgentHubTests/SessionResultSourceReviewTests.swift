import AgentHubGitDiff
import Foundation
import Testing

@testable import AgentHubCore

@MainActor
struct SessionResultSourceReviewTests {
  @Test func comparesCapturedCommitsAndLoadsTheExactSelectedPatch() async throws {
    let source = ReviewTestSource()
    let diff = ReviewTestDiff()
    let model = SessionResultSourceReviewModel(projectPath: "/checkout", source: source, diff: diff)

    await source.setContent(.clean(commit: "before", branch: "branch"))
    let baseline = try #require(await model.markLastLook())
    await source.setContent(.clean(commit: "after", branch: "branch"))
    await model.compare(to: baseline)

    guard case .compared(let comparison) = model.state else {
      Issue.record("Expected two independently captured commits")
      return
    }
    let file = try #require(comparison.files.first)
    let commits = GitCommitDiffRange(before: "before", after: "after")
    #expect(comparison.commits == commits)
    #expect(await diff.comparisons == [commits])
    #expect(model.selectedFileID == file.id)
    await model.loadPatch(for: file, in: comparison)
    #expect(await diff.patches == [commits])
    guard case .loaded(let patch) = model.patchState(for: file) else {
      Issue.record("Expected a rendered patch")
      return
    }
    #expect(patch.hunks.flatMap(\.lines).map(\.text) == ["before", "after"])
  }

  @Test func refusesDirtyOrUnverifiedCheckoutsWithoutPresentingAComparison() async throws {
    let source = ReviewTestSource()
    let diff = ReviewTestDiff()
    let model = SessionResultSourceReviewModel(projectPath: "/checkout", source: source, diff: diff)
    #expect(await model.markLastLook() == nil)

    await source.setContent(.clean(commit: "before", branch: nil))
    let baseline = try #require(await model.markLastLook())
    await source.setContent(.modified)
    await model.compare(to: baseline)
    guard case .unavailable(let reason) = model.state else {
      Issue.record("Expected a dirty checkout to be unavailable")
      return
    }
    #expect(reason.contains("clean checkout"))
    #expect(await diff.comparisons.isEmpty)

    await source.setContent(.clean(commit: "after", branch: nil))
    await source.setWorktreePath("/replacement")
    await model.compare(to: baseline)
    guard case .unavailable = model.state else {
      Issue.record("Expected a different checkout to be unavailable")
      return
    }
    #expect(await diff.comparisons.isEmpty)
  }

  @Test func viewedStateStaysScopedToTheSessionCheckoutAndExactComparison() throws {
    let library = SessionResultLibrary(store: nil)
    let key = SessionResultSourceReviewKey(resultID: "codex:session", projectPath: "/checkout")
    let other = SessionResultSourceReviewKey(resultID: "claude:session", projectPath: "/checkout")
    let otherCheckout = SessionResultSourceReviewKey(resultID: "codex:session", projectPath: "/other")
    let baseline = SessionResultSourceBaseline(
      commit: "before", worktreePath: "/checkout", repositoryPath: "/repository", capturedAt: .distantPast)
    let nextBaseline = SessionResultSourceBaseline(
      commit: "after", worktreePath: "/checkout", repositoryPath: "/repository", capturedAt: .now)
    let file = GitDiffFileEntry(
      filePath: "/checkout/index.html", relativePath: "index.html", additions: 1, deletions: 1)
    let comparison = SessionResultSourceComparison(
      baseline: baseline, commits: GitCommitDiffRange(before: baseline.commit, after: nextBaseline.commit),
      files: [file])
    let later = SessionResultSourceComparison(
      baseline: baseline, commits: GitCommitDiffRange(before: baseline.commit, after: "later"), files: [file])

    library.markLastLook(baseline, for: key)
    library.setSourceFileViewed(true, file: file, in: comparison, for: key)
    #expect(library.sourceReview(for: key).isViewed(file, in: comparison))
    #expect(!library.sourceReview(for: key).isViewed(file, in: later))
    #expect(library.sourceReview(for: other).baseline == nil)
    #expect(library.sourceReview(for: otherCheckout).baseline == nil)

    library.markLastLook(nextBaseline, for: key)
    library.setSourceFileViewed(true, file: file, in: comparison, for: key)
    #expect(!library.sourceReview(for: key).isViewed(file, in: comparison))
  }

  @Test func viewedFlagOnlyMarksTheChosenRename() {
    let baseline = SessionResultSourceBaseline(
      commit: "old", worktreePath: "/checkout", repositoryPath: "/repository", capturedAt: .distantPast)
    let first = GitDiffFileEntry(
      filePath: "/checkout/y->z", relativePath: "y->z", oldRelativePath: "x", additions: 0, deletions: 0, status: .renamed)
    let second = GitDiffFileEntry(
      filePath: "/checkout/z", relativePath: "z", oldRelativePath: "x->y", additions: 0, deletions: 0, status: .renamed)
    let comparison = SessionResultSourceComparison(
      baseline: baseline, commits: GitCommitDiffRange(before: baseline.commit, after: "new"), files: [first, second])
    var review = SessionResultSourceReview(baseline: baseline)
    review.setViewed(true, file: first, in: comparison)

    #expect(review.isViewed(first, in: comparison))
    #expect(!review.isViewed(second, in: comparison))
  }
}

private actor ReviewTestSource: ResultSourceInspecting {
  var content: ResultSourceSnapshot.GitContent = .unknown
  var worktreePath = "/checkout"

  func setContent(_ content: ResultSourceSnapshot.GitContent) { self.content = content }
  func setWorktreePath(_ worktreePath: String) { self.worktreePath = worktreePath }

  func inspect(projectPath: String) -> ResultSourceSnapshot {
    ResultSourceSnapshot(worktreePath: worktreePath, repositoryPath: "/repository", identity: "source",
      gitContent: content, projectPath: projectPath)
  }
}

private actor ReviewTestDiff: GitCommitDiffServing {
  private(set) var comparisons: [GitCommitDiffRange] = []
  private(set) var patches: [GitCommitDiffRange] = []

  func changedFiles(at repoPath: String, commits: GitCommitDiffRange) -> GitDiffState {
    comparisons.append(commits)
    return GitDiffState(files: [
      GitDiffFileEntry(filePath: repoPath + "/index.html", relativePath: "index.html", additions: 1, deletions: 1),
    ])
  }

  func unifiedPatch(for file: GitDiffFileEntry, at repoPath: String, commits: GitCommitDiffRange) -> String {
    patches.append(commits)
    return """
      diff --git a/index.html b/index.html
      --- a/index.html
      +++ b/index.html
      @@ -1 +1 @@
      -before
      +after
      """
  }
}
