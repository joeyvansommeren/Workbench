import Foundation
import GRDB

protocol RepositorySectionStoring: Sendable {
  func repositorySections() async throws -> RepositorySectionSnapshot
  func createRepositorySection(named name: String) async throws -> RepositorySection
  func renameRepositorySection(_ id: UUID, to name: String) async throws
  func moveRepositorySection(_ id: UUID, before nextID: UUID?) async throws
  func moveRepository(_ repository: SelectedRepository, toSection id: UUID?) async throws
  func deleteRepositorySection(_ id: UUID) async throws
}

enum RepositorySectionStoreError: Error, Equatable {
  case emptyName
  case reservedName
  case duplicateName
  case invalidRepositoryRoot
  case unknownSection(UUID)
  case invalidStoredSectionID
}

/// These tables travel with a consistent backup of session_metadata.sqlite.
/// Membership uses absolute local roots, so it applies after restore wherever
/// the stored roots still identify the selected repositories.
extension SessionMetadataStore: RepositorySectionStoring {
  func repositorySections() async throws -> RepositorySectionSnapshot {
    try await dbQueue.read { db in
      let sections = try Self.readRepositorySections(db)
      let rows = try Row.fetchAll(db, sql: """
        SELECT repositoryRoot, sectionID FROM sidebar_repository_section_memberships
        """)
      var memberships: [String: UUID] = [:]
      for row in rows {
        let root: String = row["repositoryRoot"]
        memberships[root] = try Self.decodeSectionID(row["sectionID"])
      }
      return RepositorySectionSnapshot(sections: sections, memberships: memberships)
    }
  }

  func createRepositorySection(named name: String) async throws -> RepositorySection {
    let id = UUID()
    return try await dbQueue.write { db in
      let sections = try Self.readRepositorySections(db)
      let name = try Self.validatedSectionName(name, in: sections)
      try db.execute(sql: """
        INSERT INTO sidebar_repository_sections (id, name, position)
        VALUES (?, ?, (SELECT COALESCE(MAX(position), -1) + 1 FROM sidebar_repository_sections))
        """, arguments: [id.uuidString, name])
      return RepositorySection(id: id, name: name)
    }
  }

  func renameRepositorySection(_ id: UUID, to name: String) async throws {
    try await dbQueue.write { db in
      let sections = try Self.readRepositorySections(db)
      guard sections.contains(where: { $0.id == id }) else { throw RepositorySectionStoreError.unknownSection(id) }
      let name = try Self.validatedSectionName(name, in: sections, excluding: id)
      try db.execute(sql: "UPDATE sidebar_repository_sections SET name = ? WHERE id = ?",
                     arguments: [name, id.uuidString])
    }
  }

  /// Uses IDs from the current transaction so moving one section preserves
  /// sections added or reordered by another window since the last read.
  func moveRepositorySection(_ id: UUID, before nextID: UUID?) async throws {
    try await dbQueue.write { db in
      var order = try Self.readRepositorySections(db).map(\.id)
      guard let index = order.firstIndex(of: id) else { throw RepositorySectionStoreError.unknownSection(id) }
      guard nextID != id else { return }
      order.remove(at: index)
      if let nextID {
        guard let destination = order.firstIndex(of: nextID) else {
          throw RepositorySectionStoreError.unknownSection(nextID)
        }
        order.insert(id, at: destination)
      } else {
        order.append(id)
      }
      for (position, sectionID) in order.enumerated() {
        try db.execute(sql: "UPDATE sidebar_repository_sections SET position = ? WHERE id = ?",
                       arguments: [position, sectionID.uuidString])
      }
    }
  }

  func moveRepository(_ repository: SelectedRepository, toSection id: UUID?) async throws {
    guard let root = RepositorySectionSnapshot.canonicalRoot(repository.path) else {
      throw RepositorySectionStoreError.invalidRepositoryRoot
    }
    try await dbQueue.write { db in
      guard let id else {
        try db.execute(sql: "DELETE FROM sidebar_repository_section_memberships WHERE repositoryRoot = ?",
                       arguments: [root])
        return
      }
      guard try String.fetchOne(db, sql: "SELECT id FROM sidebar_repository_sections WHERE id = ?",
                                arguments: [id.uuidString]) != nil else {
        throw RepositorySectionStoreError.unknownSection(id)
      }
      try db.execute(sql: """
        INSERT INTO sidebar_repository_section_memberships (repositoryRoot, sectionID) VALUES (?, ?)
        ON CONFLICT(repositoryRoot) DO UPDATE SET sectionID = excluded.sectionID
        """, arguments: [root, id.uuidString])
    }
  }

  func deleteRepositorySection(_ id: UUID) async throws {
    try await dbQueue.write { db in
      // The foreign key removes only memberships, putting the repositories back in Unassigned.
      try db.execute(sql: "DELETE FROM sidebar_repository_sections WHERE id = ?", arguments: [id.uuidString])
    }
  }

  private static func readRepositorySections(_ db: Database) throws -> [RepositorySection] {
    try Row.fetchAll(db, sql: "SELECT id, name FROM sidebar_repository_sections ORDER BY position, id").map { row in
      RepositorySection(id: try decodeSectionID(row["id"]), name: row["name"])
    }
  }

  private static func decodeSectionID(_ rawValue: String) throws -> UUID {
    guard let id = UUID(uuidString: rawValue) else { throw RepositorySectionStoreError.invalidStoredSectionID }
    return id
  }

  private static func validatedSectionName(_ name: String, in sections: [RepositorySection],
                                           excluding id: UUID? = nil) throws -> String {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { throw RepositorySectionStoreError.emptyName }
    guard trimmed.caseInsensitiveCompare(RepositorySectionSnapshot.unassignedName) != .orderedSame else {
      throw RepositorySectionStoreError.reservedName
    }
    guard !sections.contains(where: { $0.id != id && $0.name.caseInsensitiveCompare(trimmed) == .orderedSame }) else {
      throw RepositorySectionStoreError.duplicateName
    }
    return trimmed
  }
}
