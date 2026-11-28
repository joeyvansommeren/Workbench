import Foundation

struct RepositorySection: Identifiable, Equatable, Sendable {
  let id: UUID
  let name: String
}

/// A consistent view of the section order and repository memberships. A root
/// without a membership is Unassigned. Worktrees share their tracked root's
/// membership, including when the session launched in a worktree subfolder.
struct RepositorySectionSnapshot: Equatable, Sendable {
  static let unassignedName = "Unassigned"

  let sections: [RepositorySection]
  let memberships: [String: UUID]

  func sectionID(forRepositoryRoot path: String) -> UUID? {
    guard let root = Self.canonicalRoot(path) else { return nil }
    return memberships[root]
  }

  func sectionID(forCheckout path: String, repositories: [SelectedRepository]) -> UUID? {
    let root = WorktreeModuleResolver.modulePath(for: path, repositories: repositories, mode: .parent)
    return sectionID(forRepositoryRoot: root)
  }

  static func canonicalRoot(_ path: String) -> String? {
    guard path.hasPrefix("/"), !path.utf8.contains(0) else { return nil }
    let url = URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath().standardizedFileURL
    return WorktreeModuleResolver.normalizedDirectoryPath(url.path)
  }
}
