import Foundation

/// The saved output a feedback batch refers to. Session IDs alone can collide
/// across providers, and a prototype can have several different destinations.
struct SessionResultFeedbackContext: Hashable {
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

  init?(result: SessionResult, alternativeID: UUID?, recipe: ProjectLaunchRecipe?, allowsWholeResult: Bool = false) {
    let selectedAlternative: SessionResultAlternative?
    if result.kind == .prototype, !result.alternatives.isEmpty {
      selectedAlternative = result.alternatives.first { $0.id == alternativeID }
      guard selectedAlternative != nil || allowsWholeResult else { return nil }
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
    if !destination.isEmpty {
      let route = Self.destinationForExport(destination)
      lines.append("Saved destination: \(route ?? "URL withheld")")
      if route != destination {
        lines.append("URL credentials, query, and fragment are omitted.")
      }
    }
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

  private static func destinationForExport(_ destination: String) -> String? {
    let value = destination.trimmingCharacters(in: .whitespacesAndNewlines)
    if let scheme = value.range(of: #"^[A-Za-z][A-Za-z0-9+.-]*:"#, options: .regularExpression) {
      guard ["http:", "https:"].contains(value[scheme].lowercased()) else { return nil }
    } else if !value.hasPrefix("//") {
      return destination
    }
    guard var components = URLComponents(string: value), let host = components.host, !host.isEmpty else { return nil }
    guard components.user != nil || components.password != nil || components.query != nil || components.fragment != nil
    else { return destination }
    components.user = nil
    components.password = nil
    components.query = nil
    components.fragment = nil
    return components.string
  }
}

struct SessionResultCorrectionDraft {
  private var context: SessionResultFeedbackContext?
  private var text = ""

  mutating func edit(_ text: String, in context: SessionResultFeedbackContext) {
    self.context = context
    self.text = text
  }

  func text(in context: SessionResultFeedbackContext) -> String {
    self.context == context ? text : ""
  }

  func item(in context: SessionResultFeedbackContext) -> SessionResultFeedbackItem? {
    SessionResultFeedbackItem(text: text(in: context))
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
