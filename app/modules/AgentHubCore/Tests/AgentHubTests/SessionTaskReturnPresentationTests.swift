import Foundation
import Testing

@testable import AgentHubCore

struct SessionTaskReturnPresentationTests {
  private let key = SessionReadCursorKey(provider: .claude, sessionID: "one")
  private let projectPath = "/tmp/workbench-task-return"
  private let firstSeen = Date(timeIntervalSince1970: 20)

  @Test func showsLinkedTaskAndEvidenceSinceTheEarlierReadMarker() {
    let latest = firstSeen.addingTimeInterval(10)
    var turn = SessionTurnProgress()
    turn.complete(at: latest, hasResponse: false)
    let state = SessionMonitorState(
      lastActivityAt: latest, sessionStartedAt: firstSeen, turnProgress: turn)
    let origin = SessionLaunchOrigin(
      source: .linear, accountID: "work", sourceID: "task", key: "TES-281", title: "Resume work")
    var result = SessionResult(provider: key.provider, sessionID: key.sessionID, projectPath: projectPath)
    result.decision = .accepted
    let summary = SessionTaskReturnPresentation(
      origin: origin, previousActivity: firstSeen, state: state,
      result: result, key: key, projectPath: projectPath)

    #expect(summary?.originLabel == "Linear · TES-281 Resume work")
    #expect(summary?.activityLabel == "The agent finished a turn since you last viewed this session.")
    #expect(summary?.resultLabel == "Recorded decision · Acceptance saved")
  }

  @Test func excludesUnrelatedResultAndUnverifiedActivity() {
    let latest = firstSeen.addingTimeInterval(10)
    let unavailable = SessionMonitorState(
      lastActivityAt: latest, sessionStartedAt: firstSeen, isSourceAvailable: false)
    let result = SessionResult(provider: .codex, sessionID: key.sessionID, projectPath: projectPath)
    #expect(SessionTaskReturnPresentation(
      origin: nil, previousActivity: firstSeen, state: unavailable,
      result: result, key: key, projectPath: projectPath) == nil)
  }

  @Test func priorActivityBelongsToTheProviderAndSessionViewed() {
    let visit = SessionReturnVisit(key: key, previousActivity: firstSeen)
    #expect(visit.previousActivity(for: key) == firstSeen)
    #expect(visit.previousActivity(for: .init(provider: .codex, sessionID: key.sessionID)) == nil)
    #expect(visit.previousActivity(for: .init(provider: key.provider, sessionID: "two")) == nil)
  }
}
