import Foundation
import GRDB
import Testing

@testable import AgentHubCore

@Suite("Sidebar repository sections")
struct RepositorySectionStoreTests {
  @Test("Canonical roots keep independent assignments and worktrees follow their root across relaunch")
  func persistsCanonicalMembership() async throws {
    let fixture = try Fixture()
    defer { fixture.teardown() }
    let store = try SessionMetadataStore(path: fixture.databasePath)
    let personal = try await store.createRepositorySection(named: " Personal ")
    let team = try await store.createRepositorySection(named: "XFA")
    let personalRoot = try fixture.directory(named: "personal/Engine")
    let teamRoot = try fixture.directory(named: "team/Engine")
    let alias = fixture.root.appendingPathComponent("Alias")
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: personalRoot)
    let worktreePath = fixture.root.appendingPathComponent("engine-edit").path
    let personalRepo = SelectedRepository(path: personalRoot.path, worktrees: [
      WorktreeBranch(name: "engine-edit", path: worktreePath, isWorktree: true),
    ])
    let teamRepo = SelectedRepository(path: teamRoot.path)
    let localRepo = SelectedRepository(path: fixture.root.appendingPathComponent("local/Engine").path)

    try await store.moveRepository(SelectedRepository(path: alias.path + "/"), toSection: personal.id)
    try await store.moveRepository(teamRepo, toSection: team.id)

    let reopened = try SessionMetadataStore(path: fixture.databasePath)
    let snapshot = try await reopened.repositorySections()
    #expect(personal.name == "Personal")
    #expect(snapshot.sections == [personal, team])
    #expect(snapshot.memberships.count == 2)
    #expect(snapshot.sectionID(forRepositoryRoot: personalRepo.path) == personal.id)
    #expect(snapshot.sectionID(forRepositoryRoot: teamRepo.path) == team.id)
    #expect(snapshot.sectionID(forRepositoryRoot: localRepo.path) == nil)
    #expect(snapshot.sectionID(forCheckout: worktreePath + "/Sources", repositories: [personalRepo, teamRepo])
      == personal.id)
    #expect(snapshot.sectionID(forRepositoryRoot: worktreePath) == nil)
  }

  @Test("Aliased checkout paths resolve to the most specific tracked owner")
  func resolvesAliasedWorktreeOwner() throws {
    let fixture = try Fixture()
    defer { fixture.teardown() }
    let ownerRoot = try fixture.directory(named: "owner")
    let surroundingRoot = try fixture.directory(named: "surrounding")
    let sources = try fixture.directory(named: "surrounding/feature/Sources")
    let checkout = sources.deletingLastPathComponent()
    let alias = fixture.root.appendingPathComponent("checkout-alias", isDirectory: true)
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: checkout)
    let owner = RepositorySection(id: UUID(), name: "Owner")
    let surrounding = RepositorySection(id: UUID(), name: "Surrounding")
    let ownerPath = try #require(RepositorySectionSnapshot.canonicalRoot(ownerRoot.path))
    let surroundingPath = try #require(RepositorySectionSnapshot.canonicalRoot(surroundingRoot.path))
    let surroundingRepository = SelectedRepository(path: surroundingRoot.path)
    let snapshot = RepositorySectionSnapshot(
      sections: [owner, surrounding], memberships: [ownerPath: owner.id, surroundingPath: surrounding.id])

    let recordedCheckout = SelectedRepository(path: ownerRoot.path, worktrees: [
      WorktreeBranch(name: "feature", path: checkout.path, isWorktree: true),
    ])
    #expect(snapshot.sectionID(forCheckout: alias.appendingPathComponent("Sources").path,
      repositories: [surroundingRepository, recordedCheckout]) == owner.id)

    let recordedAlias = SelectedRepository(path: ownerRoot.path, worktrees: [
      WorktreeBranch(name: "feature", path: alias.path, isWorktree: true),
    ])
    #expect(snapshot.sectionID(forCheckout: sources.path,
      repositories: [surroundingRepository, recordedAlias]) == owner.id)
  }

  @Test("Renaming and moving a section preserve other windows' changes and repository memberships")
  func editsWithTwoStores() async throws {
    let fixture = try Fixture()
    defer { fixture.teardown() }
    let first = try SessionMetadataStore(path: fixture.databasePath)
    let second = try SessionMetadataStore(path: fixture.databasePath)
    let repo = SelectedRepository(path: try fixture.directory(named: "repository").path)
    let personal = try await first.createRepositorySection(named: "Personal")
    let team = try await first.createRepositorySection(named: "XFA")
    try await first.moveRepository(repo, toSection: personal.id)
    let learning = try await second.createRepositorySection(named: "Learning")

    try await first.moveRepositorySection(team.id, before: personal.id)
    try await first.renameRepositorySection(personal.id, to: "Side projects")
    var snapshot = try await second.repositorySections()
    #expect(snapshot.sections.map(\.id) == [team.id, personal.id, learning.id])
    #expect(snapshot.sections.map(\.name) == ["XFA", "Side projects", "Learning"])
    #expect(snapshot.sectionID(forRepositoryRoot: repo.path) == personal.id)

    try await second.moveRepositorySection(team.id, before: nil)
    try await second.moveRepository(repo, toSection: team.id)
    snapshot = try await first.repositorySections()
    #expect(snapshot.sections.map(\.id) == [personal.id, learning.id, team.id])
    #expect(snapshot.sectionID(forRepositoryRoot: repo.path) == team.id)

    try await second.moveRepository(repo, toSection: nil)
    let unassigned = try await first.repositorySections()
    #expect(unassigned.sectionID(forRepositoryRoot: repo.path) == nil)
    #expect(unassigned.sections == snapshot.sections)
  }

  @Test("Deleting a section removes just its memberships and leaves workspace and session rows intact")
  func deletesSectionWithoutRemovingRepositories() async throws {
    let fixture = try Fixture()
    defer { fixture.teardown() }
    let store = try SessionMetadataStore(path: fixture.databasePath)
    let repo = SelectedRepository(path: try fixture.directory(named: "repository").path)
    let other = SelectedRepository(path: try fixture.directory(named: "other-repository").path)
    let section = try await store.createRepositorySection(named: "Personal")
    let keep = try await store.createRepositorySection(named: "Keep")
    let state = SessionWorkspaceState(
      selectedRepositoryPaths: [repo.path, other.path], monitoredSessionIds: ["session"],
      ownedWorktreePaths: [repo.path + "-worktree"])
    try await store.saveWorkspaceState(state, for: .claude)
    let mapping = SessionRepoMapping(sessionId: "session", parentRepoPath: repo.path,
                                     worktreePath: repo.path + "-worktree")
    try await store.setRepoMapping(mapping)
    try await store.moveRepository(repo, toSection: section.id)
    try await store.moveRepository(other, toSection: keep.id)

    try await store.deleteRepositorySection(section.id)

    let snapshot = try await store.repositorySections()
    #expect(snapshot.sections == [keep])
    #expect(snapshot.memberships.count == 1)
    #expect(snapshot.sectionID(forRepositoryRoot: repo.path) == nil)
    #expect(snapshot.sectionID(forRepositoryRoot: other.path) == keep.id)
    #expect(try store.readWorkspaceState(for: .claude) == state)
    let remaining = try await store.getRepoMapping(for: "session")
    #expect(remaining?.worktreePath == mapping.worktreePath)
    #expect(remaining?.parentRepoPath == mapping.parentRepoPath)
  }

  @Test("Invalid names and stale destinations leave the latest state intact")
  func rejectsInvalidEdits() async throws {
    let store = try SessionMetadataStore(databaseQueue: DatabaseQueue())
    let repo = SelectedRepository(path: "/repository")
    let section = try await store.createRepositorySection(named: "Personal")
    let other = try await store.createRepositorySection(named: "Team")
    try await store.moveRepository(repo, toSection: section.id)
    let original = try await store.repositorySections()
    let missing = UUID()

    await #expect(throws: RepositorySectionStoreError.emptyName) {
      try await store.createRepositorySection(named: " \n ")
    }
    await #expect(throws: RepositorySectionStoreError.reservedName) {
      try await store.createRepositorySection(named: "unassigned")
    }
    await #expect(throws: RepositorySectionStoreError.duplicateName) {
      try await store.renameRepositorySection(other.id, to: "PERSONAL")
    }
    await #expect(throws: RepositorySectionStoreError.unknownSection(missing)) {
      try await store.moveRepository(repo, toSection: missing)
    }
    await #expect(throws: RepositorySectionStoreError.unknownSection(missing)) {
      try await store.moveRepositorySection(section.id, before: missing)
    }
    await #expect(throws: RepositorySectionStoreError.invalidRepositoryRoot) {
      try await store.moveRepository(SelectedRepository(path: "relative"), toSection: section.id)
    }

    #expect(try await store.repositorySections() == original)
  }

  @Test("Migration v27 preserves workspaces, session mappings and the v26 publication journal")
  func preservesV26Rows() async throws {
    let fixture = try Fixture()
    defer { fixture.teardown() }
    let database = try DatabaseQueue(path: fixture.databasePath)
    let migrationSource = try SessionMetadataStore(databaseQueue: DatabaseQueue())
    let v26 = SessionMetadataStore.MigrationID.addPullRequestPublications
    let versions = SessionMetadataStore.migrationIdentifiers
    let previous = try #require(versions.firstIndex(of: v26))
    #expect(Array(versions[previous...].prefix(2)) == [v26, SessionMetadataStore.MigrationID.createRepositorySections])
    try migrationSource.migrator.migrate(database, upTo: v26)

    let original = try await database.write { db in
      try db.execute(sql: """
        INSERT INTO session_workspace_state
          (provider, selectedRepositoryPathsData, monitoredSessionIdsData, expansionStateData, updatedAt)
        VALUES ('claude', x'5b5d', x'5b5d', x'7b7d', CURRENT_TIMESTAMP)
        """)
      try db.execute(sql: """
        INSERT INTO session_repo_mapping (sessionId, parentRepoPath, worktreePath, assignedAt)
        VALUES ('kept-session', '/repo', '/repo-branch', CURRENT_TIMESTAMP)
        """)
      try db.execute(sql: """
        INSERT INTO pull_request_publications
          (id, host, owner, repository, branch, baseBranch, baseOID, head, sessionID, provider, phase)
        VALUES ('record', 'github.com', 'owner', 'repo', 'topic', 'main', 'base', 'head', 'kept-session', 'claude', 'pushing')
        """)
      return try Self.baselineRows(in: db)
    }
    let upgraded = try SessionMetadataStore(path: fixture.databasePath)

    #expect(try await upgraded.repositorySections() == RepositorySectionSnapshot(sections: [], memberships: [:]))
    let section = try await upgraded.createRepositorySection(named: "Personal")
    try await upgraded.moveRepository(SelectedRepository(path: "/repo"), toSection: section.id)
    #expect(try await database.read { try Self.baselineRows(in: $0) } == original)
  }

  private static func baselineRows(in db: Database) throws -> [[Row]] {
    [try Row.fetchAll(db, sql: "SELECT * FROM session_workspace_state"),
     try Row.fetchAll(db, sql: "SELECT * FROM session_repo_mapping"),
     try Row.fetchAll(db, sql: "SELECT * FROM pull_request_publications")]
  }

  private struct Fixture {
    let root: URL

    var databasePath: String { root.appendingPathComponent("session_metadata.sqlite").path }

    init() throws {
      root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    func directory(named name: String) throws -> URL {
      let url = root.appendingPathComponent(name, isDirectory: true)
      try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
      return url
    }

    func teardown() { try? FileManager.default.removeItem(at: root) }
  }
}
