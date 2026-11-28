import Foundation

/// The saved output a feedback batch refers to. Session IDs alone can collide
/// across providers, and a prototype can have several different destinations.
struct SessionResultFeedbackContext: Equatable {
  let provider: SessionProviderKind
  let sessionID: String
  let projectPath: String
  let revision: UUID
  let sourceIdentity: String?
  let versionLabel: String
  let alternative: SessionResultAlternative?
  let destination: String
  let expectedState: String
  let filePathBase: ResultFilePathBase?
  let workingSubdirectory: String

  init?(result: SessionResult, alternativeID: UUID?, recipe: ProjectLaunchRecipe?) {
    let selectedAlternative: SessionResultAlternative?
    if result.kind == .prototype, !result.alternatives.isEmpty {
      guard let selected = result.alternatives.first(where: { $0.id == alternativeID }) else { return nil }
      selectedAlternative = selected
    } else {
      selectedAlternative = nil
    }
    alternative = selectedAlternative
    provider = result.provider
    sessionID = result.sessionID
    projectPath = result.projectPath
    revision = result.revision
    sourceIdentity = result.sourceIdentity
    versionLabel = result.versionLabel
    expectedState = result.expectedState.isEmpty ? recipe?.expectedState ?? "" : result.expectedState
    workingSubdirectory = recipe?.workingSubdirectory ?? ""
    if let selectedAlternative {
      destination = selectedAlternative.destination
      filePathBase = result.filePathBase
    } else if !result.destination.isEmpty {
      destination = result.destination
      filePathBase = result.filePathBase
    } else if result.kind == .native {
      destination = recipe?.nativeTarget ?? ""
      filePathBase = .recipeDirectory
    } else {
      destination = recipe?.destination ?? ""
      filePathBase = recipe?.filePathBase
    }
  }

  func message(for items: [SessionResultFeedbackItem]) -> String? {
    guard !items.isEmpty else { return nil }
    var lines = [
      "Feedback on a saved Workbench result",
      "Session: \(provider.agentDisplayName) \(sessionID)",
      "Worktree: \(projectPath)",
      "Saved result revision: \(revision.uuidString)",
    ]
    if let sourceIdentity { lines.append("Recorded source: \(sourceIdentity)") }
    if !versionLabel.isEmpty { lines.append("Version: \(versionLabel)") }
    if let alternative { lines.append("Alternative: \(alternative.name)") }
    if !destination.isEmpty { lines.append("Saved destination: \(destination)") }
    if ResultFilePathBase.applies(to: destination) {
      switch filePathBase {
      case .worktreeRoot: lines.append("Path base: worktree root")
      case .recipeDirectory:
        lines.append("Path base: \(workingSubdirectory.isEmpty ? "worktree root" : workingSubdirectory)")
      case nil: lines.append("Path base: verify the legacy relative path")
      }
    }
    if !expectedState.isEmpty { lines.append("Starting state: \(expectedState)") }
    lines.append("\nVerify the saved result and destination before applying this feedback.")
    for (index, item) in items.enumerated() {
      lines.append("\n\(index + 1). \(item.reference.isEmpty ? "Result" : item.reference)")
      lines.append(item.text)
    }
    return lines.joined(separator: "\n")
  }
}

struct SessionResultFeedbackItem: Identifiable, Equatable {
  let id = UUID()
  let reference: String
  let text: String

  init?(reference: String = "", text: String) {
    let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else { return nil }
    self.reference = reference.trimmingCharacters(in: .whitespacesAndNewlines)
    self.text = text
  }
}

struct SessionResultFeedbackReview: Identifiable {
  let id = UUID()
  let context: SessionResultFeedbackContext
  let initialItem: SessionResultFeedbackItem?
}
