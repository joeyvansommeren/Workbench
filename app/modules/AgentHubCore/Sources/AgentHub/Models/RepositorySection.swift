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
    guard let checkout = Self.canonicalRoot(path) else { return nil }
    var owner = checkout
    var matchedPathLength = 0
    for repository in repositories {
      guard let root = Self.canonicalRoot(repository.path) else { continue }
      let worktrees = repository.worktrees.compactMap { Self.canonicalRoot($0.path) }
      for candidate in [root] + worktrees {
        guard candidate.count > matchedPathLength,
          candidate == "/" || checkout == candidate || checkout.hasPrefix(candidate + "/")
        else { continue }
        owner = root
        matchedPathLength = candidate.count
      }
    }
    return memberships[owner]
  }

  static func canonicalRoot(_ path: String) -> String? {
    guard path.hasPrefix("/"), !path.utf8.contains(0) else { return nil }
    let url = URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath().standardizedFileURL
    return WorktreeModuleResolver.normalizedDirectoryPath(url.path)
  }
}
