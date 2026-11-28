import Foundation

struct SessionReturnVisit {
  let entry: SessionReadCursor
  let completedAtEntry: Date?
  private var baseline: Baseline = .pending

  private enum Baseline {
    case pending
    case observed(Date?)
  }

  init(entry: SessionReadCursor, completedAtEntry: Date?) {
    self.entry = entry
    self.completedAtEntry = completedAtEntry
  }

  mutating func observePreviousActivity(_ activity: Date?) {
    guard case .pending = baseline else { return }
    baseline = .observed(activity)
  }

  func activityLabel(for key: SessionReadCursorKey) -> String? {
    guard entry.key == key, case .observed(let previousActivity?) = baseline,
      entry.activity > previousActivity else { return nil }
    if let completedAtEntry, completedAtEntry > previousActivity, completedAtEntry <= entry.activity {
      return "The agent finished a turn since you last viewed this session."
    }
    return "New agent activity since you last viewed this session."
  }
}

struct SessionTaskReturnPresentation: Equatable {
  let originLabel: String?
  let activityLabel: String?
  let resultLabel: String?

  init?(
    origin: SessionLaunchOrigin?, visit: SessionReturnVisit?, result: SessionResult?,
    key: SessionReadCursorKey, projectPath: String
  ) {
    originLabel = origin.map { origin in
      switch origin.source {
      case .linear: "Linear · \(origin.displayName)"
      case .jira: "Jira · \(origin.displayName)"
      case .pullRequest: "GitHub · \(origin.displayName)"
      }
    }
    activityLabel = visit?.activityLabel(for: key)
    if let result, result.provider == key.provider, result.sessionID == key.sessionID,
      result.matches(projectPath: projectPath)
    {
      switch result.decision {
      case .none: resultLabel = "Result recorded"
      case .changesRequested: resultLabel = "Recorded decision · Changes requested"
      case .accepted: resultLabel = "Recorded decision · Acceptance saved"
      }
    } else {
      resultLabel = nil
    }
    if originLabel == nil && activityLabel == nil && resultLabel == nil { return nil }
  }
}
