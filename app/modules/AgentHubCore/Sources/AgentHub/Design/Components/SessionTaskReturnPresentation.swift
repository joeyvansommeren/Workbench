import Foundation

struct SessionReturnVisit {
  let key: SessionReadCursorKey
  let previousActivity: Date?

  func previousActivity(for key: SessionReadCursorKey) -> Date? {
    self.key == key ? previousActivity : nil
  }
}

struct SessionTaskReturnPresentation: Equatable {
  let originLabel: String?
  let activityLabel: String?
  let resultLabel: String?

  init?(
    origin: SessionLaunchOrigin?, previousActivity: Date?, state: SessionMonitorState?,
    result: SessionResult?, key: SessionReadCursorKey, projectPath: String
  ) {
    originLabel = origin.map { origin in
      switch origin.source {
      case .linear: "Linear · \(origin.displayName)"
      case .jira: "Jira · \(origin.displayName)"
      case .pullRequest: "GitHub · \(origin.displayName)"
      }
    }
    if let previousActivity, let state, state.isSourceAvailable, state.sessionStartedAt != nil,
      state.lastActivityAt > previousActivity
    {
      if let completed = state.turnProgress.lastCompletedAt, completed > previousActivity {
        activityLabel = "The agent finished a turn since you last viewed this session."
      } else {
        activityLabel = "New agent activity since you last viewed this session."
      }
    } else {
      activityLabel = nil
    }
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
