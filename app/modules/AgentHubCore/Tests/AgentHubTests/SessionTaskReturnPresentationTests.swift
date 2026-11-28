import Foundation
import Testing

@testable import AgentHubCore

struct SessionTaskReturnPresentationTests {
  private let key = SessionReadCursorKey(provider: .claude, sessionID: "one")
  private let projectPath = "/tmp/workbench-task-return"
  private let firstSeen = Date(timeIntervalSince1970: 20)

  @Test func showsLinkedTaskAndEvidenceSinceTheEarlierReadMarker() {
    let latest = firstSeen.addingTimeInterval(10)
    let entry = SessionReadCursor(provider: key.provider, sessionID: key.sessionID, activity: latest)
    var visit = SessionReturnVisit(entry: entry, completedAtEntry: latest)
    visit.observePreviousActivity(firstSeen)
    let origin = SessionLaunchOrigin(
      source: .linear, accountID: "work", sourceID: "task", key: "TES-281", title: "Resume work")
    var result = SessionResult(provider: key.provider, sessionID: key.sessionID, projectPath: projectPath)
    result.decision = .accepted
    let summary = SessionTaskReturnPresentation(
      origin: origin, visit: visit, result: result, key: key, projectPath: projectPath)

    #expect(summary?.originLabel == "Linear · TES-281 Resume work")
    #expect(summary?.activityLabel == "The agent finished a turn since you last viewed this session.")
    #expect(summary?.resultLabel == "Recorded decision · Acceptance saved")
  }

  @Test func excludesResultFromAnotherProvider() {
    let result = SessionResult(provider: .codex, sessionID: key.sessionID, projectPath: projectPath)
    #expect(SessionTaskReturnPresentation(
      origin: nil, visit: nil, result: result, key: key, projectPath: projectPath) == nil)
  }

  @Test func priorActivityBelongsToTheProviderAndSessionViewed() {
    let entry = SessionReadCursor(
      provider: key.provider, sessionID: key.sessionID, activity: firstSeen.addingTimeInterval(10))
    var visit = SessionReturnVisit(entry: entry, completedAtEntry: nil)
    visit.observePreviousActivity(firstSeen)
    #expect(visit.activityLabel(for: key) == "New agent activity since you last viewed this session.")
    #expect(visit.activityLabel(for: .init(provider: .codex, sessionID: key.sessionID)) == nil)
    #expect(visit.activityLabel(for: .init(provider: key.provider, sessionID: "two")) == nil)
  }

  @Test func laterActivityDoesNotExtendTheCapturedVisit() {
    let initial = SessionReadCursor(provider: key.provider, sessionID: key.sessionID, activity: firstSeen)
    var visit = SessionReturnVisit(entry: initial, completedAtEntry: nil)
    let later = SessionReadCursor(
      provider: key.provider, sessionID: key.sessionID, activity: firstSeen.addingTimeInterval(10))
    // The stored baseline can finish loading after later activity arrives.
    visit.observePreviousActivity(firstSeen)
    visit.observePreviousActivity(later.activity)
    #expect(visit.activityLabel(for: key) == nil)
    #expect(visit.entry == initial)
    // A return after leaving before a later update is acknowledged can report that update.
    var reopened = SessionReturnVisit(entry: later, completedAtEntry: later.activity)
    reopened.observePreviousActivity(firstSeen)
    #expect(reopened.activityLabel(for: key) == "The agent finished a turn since you last viewed this session.")
  }
}
