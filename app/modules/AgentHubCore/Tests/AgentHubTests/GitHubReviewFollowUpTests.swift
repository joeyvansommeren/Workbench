import AgentHubGitHub
import Foundation
import Testing

@testable import AgentHubCore

struct GitHubReviewFollowUpTests {
  private let url = "https://github.com/example/workbench/pull/42"
  private let head = String(repeating: "a", count: 40)

  @Test func failureContextOnlyIncludesFailedChecksAndMatchesTheFetchRemote() throws {
    let context = try #require(GitHubReviewFollowUpContext(
      followUp: .fixCI, request: request, detail: detail(), host: "github.com"))
    #expect(context.head == head)
    #expect(context.evidence.count == 1)
    #expect(context.evidence[0].contains("Unit tests"))
    #expect(!context.evidence[0].contains("Lint"))
    #expect(context.matchesFetchRemote("git@github.com:example/workbench.git"))
    #expect(context.matchesFetchRemote("ssh://git@github.com/example/workbench.git"))
    #expect(!context.matchesFetchRemote("https://github.com/another/workbench.git"))
    #expect(!context.matchesFetchRemote("https://github.com/example/workbench.git/other"))
    #expect(!context.matchesFetchRemote("https://github.com.attacker.invalid/example/workbench.git"))
  }

  @Test func commentsAreQuotedAndBoundToAnOpenMatchingPullRequest() throws {
    let context = try #require(GitHubReviewFollowUpContext(
      followUp: .addressComments, request: request, detail: detail(), host: "github.com"))
    let prompt = context.promptContext(localBranch: "workbench/pr-42-address-comments")
    #expect(prompt.contains(head))
    #expect(prompt.contains("> reviewer · src/App.swift:12\n> Please update the fallback.\n> Second line."))
    #expect(GitHubReviewFollowUpContext(
      followUp: .addressComments, request: request,
      detail: try detail(state: "CLOSED"), host: "github.com") == nil)
    #expect(GitHubReviewFollowUpContext(
      followUp: .fixCI, request: request,
      detail: try detail(requestURL: "https://github.com/another/workbench/pull/42"), host: "github.com") == nil)
  }

  @MainActor
  @Test func directActionUsesTheMatchingTemplateAndSelectedAgent() {
    let templates = GitHubPromptLibrary.defaultTemplates
    var launches: [(SessionProviderKind, GitHubPromptTemplate.BuiltInKind?)] = []
    var review = PullRequestReviewControl(
      agent: .codex, templates: templates, isStarting: false,
      isAgentAvailable: { $0 == .codex }, onSelectAgent: { _ in },
      onReview: { launches.append(($0, $1.builtInKind)) }, onWriteOwnMessage: { _ in }
    )
    review.startFollowUp(.fixCI)
    review.startFollowUp(.addressComments)
    review.agent = .claude
    review.startFollowUp(.fixCI)
    #expect(launches.map { $0.0 } == [.codex, .codex])
    #expect(launches.map { $0.1 } == [.fixCI, .resolveComments])
  }

  private var request: GitHubProjectPullRequest {
    GitHubProjectPullRequest(
      id: "pr42", number: 42, title: "Improve result handling", url: url,
      repositoryName: "workbench", repositoryNameWithOwner: "example/workbench",
      authorLogin: "author", updatedAt: nil, isDraft: false, state: "open", projectStatus: nil)
  }

  private func detail(state: String = "OPEN", requestURL: String? = nil) throws -> GitHubReviewDetail {
    let pr = try JSONDecoder().decode(GitHubPullRequest.self, from: Data("""
      {"number":42,"title":"PR","state":"\(state)","url":"\(requestURL ?? url)",
       "headRefName":"feature","headRefOid":"\(head)","baseRefName":"main",
       "isDraft":false,"additions":1,"deletions":0,"changedFiles":1,
       "statusCheckRollup":[
         {"name":"Unit tests","status":"COMPLETED","conclusion":"FAILURE"},
         {"name":"Lint","status":"COMPLETED","conclusion":"SUCCESS"}]}
      """.utf8))
    let comments = try JSONDecoder().decode([GitHubComment].self, from: Data(#"""
      [{"id":"1","author":{"login":"reviewer"},"path":"src/App.swift","line":12,
        "body":"Please update the fallback.\nSecond line."}]
      """#.utf8))
    return GitHubReviewDetail(pullRequest: pr, reviews: [], inlineComments: comments)
  }
}
