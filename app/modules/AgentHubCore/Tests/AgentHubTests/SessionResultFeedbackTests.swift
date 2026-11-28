import Foundation
import Testing
@testable import AgentHubCore

struct SessionResultFeedbackTests {
  @Test func batchesReferencedFeedbackWithTheSelectedAlternativeAndSavedVersion() throws {
    var result = SessionResult(provider: .codex, sessionID: "session", projectPath: "/checkout")
    result.kind = .prototype
    result.destination = "http://localhost:3000/main"
    result.versionLabel = "Build 42"
    result.sourceIdentity = "content-id"
    let first = SessionResultAlternative(name: "First", destination: "http://localhost:3000/first")
    let second = SessionResultAlternative(name: "Second", destination: "http://localhost:3000/second?mode=review")
    result.alternatives = [first, second]
    let context = try #require(SessionResultFeedbackContext(result: result, alternativeID: second.id, recipe: nil))

    #expect(SessionResultFeedbackContext(result: result, alternativeID: nil, recipe: nil) == nil)
    #expect(SessionResultFeedbackContext(result: result, alternativeID: UUID(), recipe: nil) == nil)
    #expect(context.message(for: []) == nil)
    #expect(SessionResultFeedbackItem(text: "  \n ") == nil)
    let firstItem = try #require(SessionResultFeedbackItem(reference: " CTA ", text: " Use a shorter label. "))
    let secondItem = try #require(SessionResultFeedbackItem(reference: "src/header.swift:42", text: "Keep this focus order."))
    let message = try #require(context.message(for: [firstItem, secondItem]))

    #expect(message.contains("Session: \(result.provider.agentDisplayName) session"))
    #expect(message.contains("Worktree: /checkout"))
    #expect(message.contains("Saved result revision: \(result.revision.uuidString)"))
    #expect(message.contains("Recorded source: content-id"))
    #expect(message.contains("Version: Build 42"))
    #expect(message.contains("Alternative: Second"))
    #expect(message.contains("Saved destination: http://localhost:3000/second"))
    #expect(!message.contains("mode=review"))
    #expect(!message.contains(first.destination))
    #expect(!message.contains(result.destination))
    #expect(message.hasSuffix("1. CTA\nUse a shorter label.\n\n2. src/header.swift:42\nKeep this focus order."))
  }

  @Test func clipboardDestinationOmitsCredentialsAndSignedParameters() throws {
    var result = SessionResult(provider: .codex, sessionID: "session", projectPath: "/checkout")
    result.destination = "https://user:password@preview.example:9443/build/42?signature=secret#private"
    result.versionLabel = "Build 42"
    let context = try #require(SessionResultFeedbackContext(result: result, alternativeID: nil, recipe: nil))
    let item = try #require(SessionResultFeedbackItem(text: "Check the header."))
    let message = try #require(context.message(for: [item]))

    #expect(message.contains("Saved destination: https://preview.example:9443/build/42"))
    #expect(message.contains("Version: Build 42"))
    #expect(message.contains("URL credentials, query, and fragment are omitted."))
    #expect(!message.contains("user:password"))
    #expect(!message.contains("signature=secret"))
    #expect(!message.contains("#private"))
    result.destination = "https://user:password@preview.example:9443/build/42?signature=new#private"
    #expect(context != SessionResultFeedbackContext(result: result, alternativeID: nil, recipe: nil))
  }

  @Test func correctionDraftOnlyAppearsAndSeedsFeedbackInItsOwnContext() throws {
    var result = SessionResult(provider: .codex, sessionID: "session", projectPath: "/checkout")
    result.kind = .prototype
    let first = SessionResultAlternative(name: "First", destination: "first.html")
    let second = SessionResultAlternative(name: "Second", destination: "second.html")
    result.alternatives = [first, second]
    let firstContext = try #require(SessionResultFeedbackContext(result: result, alternativeID: first.id, recipe: nil))
    let secondContext = try #require(SessionResultFeedbackContext(result: result, alternativeID: second.id, recipe: nil))
    let wholeResult = try #require(SessionResultFeedbackContext(
      result: result, alternativeID: nil, recipe: nil, allowsWholeResult: true))
    var draft = SessionResultCorrectionDraft()

    draft.edit("General correction", in: wholeResult)
    #expect(draft.item(in: wholeResult)?.text == "General correction")
    #expect(draft.item(in: firstContext) == nil)
    draft.edit("Change the header", in: firstContext)
    #expect(draft.item(in: firstContext)?.text == "Change the header")
    #expect(draft.text(in: secondContext).isEmpty)
    #expect(draft.item(in: secondContext) == nil)
    result.revise(sourceIdentity: "new build")
    let updated = try #require(SessionResultFeedbackContext(result: result, alternativeID: first.id, recipe: nil))
    #expect(draft.text(in: updated).isEmpty)
    #expect(draft.item(in: updated) == nil)
    draft.edit("B", in: updated)
    #expect(draft.item(in: updated)?.text == "B")
    #expect(draft.item(in: firstContext) == nil)
  }

  @Test func changingResultOrRecipeInvalidatesTheReviewedContext() throws {
    var result = SessionResult(provider: .claude, sessionID: "session", projectPath: "/checkout")
    var recipe = ProjectLaunchRecipe(repositoryPath: "/checkout", workingSubdirectory: "web", destination: "index.html")
    let context = try #require(SessionResultFeedbackContext(result: result, alternativeID: nil, recipe: recipe))
    let item = try #require(SessionResultFeedbackItem(text: "Check the header."))
    let message = try #require(context.message(for: [item]))
    #expect(message.contains("Saved destination: index.html"))
    #expect(message.contains("Path base: web"))
    recipe.destination = "next.html"
    #expect(context != SessionResultFeedbackContext(result: result, alternativeID: nil, recipe: recipe))
    recipe.destination = "index.html"
    result.provider = .codex
    #expect(context != SessionResultFeedbackContext(result: result, alternativeID: nil, recipe: recipe))
    result.provider = .claude
    result.projectPath = "/other-checkout"
    #expect(context != SessionResultFeedbackContext(result: result, alternativeID: nil, recipe: recipe))
    result.projectPath = "/checkout"
    result.revise(sourceIdentity: "changed")
    #expect(context != SessionResultFeedbackContext(result: result, alternativeID: nil, recipe: recipe))
  }

  @Test func nativeFallbackUsesTheRecipeWorkingDirectory() throws {
    var result = SessionResult(provider: .claude, sessionID: "session", projectPath: "/checkout")
    result.kind = .native
    let recipe = ProjectLaunchRecipe(
      repositoryPath: "/checkout", workingSubdirectory: "app", destination: "http://localhost:4000",
      nativeTarget: "build/Workbench.app", filePathBase: .worktreeRoot)
    let context = try #require(SessionResultFeedbackContext(result: result, alternativeID: nil, recipe: recipe))
    #expect(context.destination == "build/Workbench.app")
    #expect(context.filePathBase == .recipeDirectory)
  }
}
