import CryptoKit
import Foundation

struct ResultSourceSnapshot: Equatable, Sendable {
  enum GitContent: Equatable, Sendable {
    case unknown
    case modified
    case clean(commit: String, branch: String?)
  }

  let worktreePath: String
  let repositoryPath: String
  let identity: String?
  let gitContent: GitContent
  let projectPath: String

  init(
    worktreePath: String, repositoryPath: String, identity: String?,
    gitContent: GitContent = .unknown, projectPath: String? = nil
  ) {
    self.worktreePath = worktreePath
    self.repositoryPath = repositoryPath
    self.identity = identity
    self.gitContent = gitContent
    self.projectPath = projectPath ?? worktreePath
  }
}

protocol ResultSourceInspecting: Sendable {
  func inspect(projectPath: String) async -> ResultSourceSnapshot
}

/// A content signature covers tracked changes and bounded untracked files, never just HEAD.
/// Ignored build output and a running server remain unverified even when source is unchanged.
actor ResultSourceService: ResultSourceInspecting {
  func inspect(projectPath: String) async -> ResultSourceSnapshot {
    let fallback = ResultSourceSnapshot(worktreePath: projectPath, repositoryPath: projectPath, identity: nil)
    guard let rootData = git(["rev-parse", "--show-toplevel"], at: projectPath),
      let root = String(data: rootData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
      !root.isEmpty else { return fallback }
    var repository = root
    if let common = git(["rev-parse", "--path-format=absolute", "--git-common-dir"], at: root),
      let path = String(data: common, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
      path.hasSuffix("/.git") {
      repository = URL(fileURLWithPath: path).deletingLastPathComponent().path
    }
    let unavailable = ResultSourceSnapshot(
      worktreePath: root, repositoryPath: repository, identity: nil, projectPath: projectPath)
    let headArguments = ["rev-parse", "--verify", "HEAD^{commit}"]
    let diffOptions = ["--no-ext-diff", "--no-textconv", "--binary", "--ignore-submodules=none", "--submodule=short", "HEAD", "--"]
    let statusArguments = ["status", "--porcelain=v1", "-z", "--untracked-files=all", "--ignore-submodules=none"]
    let untrackedArguments = ["ls-files", "--others", "--exclude-standard", "-z"]
    let indexFlagsArguments = ["ls-files", "--sparse", "-v", "-z"]
    let branchArguments = ["symbolic-ref", "--quiet", "HEAD"]
    let branchRef = git(branchArguments, at: root)
    guard let indexFlags = git(indexFlagsArguments, at: root), canInspectIndex(indexFlags, root: root),
      let head = git(headArguments, at: root),
      let changes = git(["diff"] + diffOptions, at: root),
      let staged = git(["diff", "--cached"] + diffOptions, at: root),
      let status = git(statusArguments, at: root),
      let untracked = git(untrackedArguments, at: root)
    else { return unavailable }
    // Git represents arbitrary edits inside a submodule with the same -dirty marker.
    let gitlinkLine = Data("+Subproject commit ".utf8)
    let dirtySuffix = Data("-dirty".utf8)
    guard !changes.split(separator: 10).contains(where: { line in
      line.starts(with: gitlinkLine) && line.suffix(dirtySuffix.count).elementsEqual(dirtySuffix)
    }) else { return unavailable }
    var digest = SHA256()
    for value in [Data(root.utf8), head, changes, staged, status] {
      digest.update(data: value)
      digest.update(data: Data([0]))
    }
    var capturedFiles: [URL: Data] = [:]
    var budget = 16 * 1024 * 1024
    for bytes in untracked.split(separator: 0).sorted(by: { $0.lexicographicallyPrecedes($1) }) {
      guard let name = String(data: Data(bytes), encoding: .utf8) else { return unavailable }
      let url = URL(fileURLWithPath: root).appendingPathComponent(name)
      guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]),
        values.isRegularFile == true, values.isSymbolicLink != true,
        let size = values.fileSize, size <= budget,
        let contents = try? Data(contentsOf: url), contents.count <= budget else { return unavailable }
      capturedFiles[url] = contents
      budget -= contents.count
      digest.update(data: Data(bytes)); digest.update(data: Data([0]))
      // Fixed-size payload hashes keep binary bytes from becoming the next entry's path.
      digest.update(data: Data(SHA256.hash(data: contents)))
    }
    // Recheck every input; this is a captured observation, not an atomic lock on the user's work.
    for (url, contents) in capturedFiles {
      guard (try? Data(contentsOf: url)) == contents else { return unavailable }
    }
    guard git(headArguments, at: root) == head,
      git(branchArguments, at: root) == branchRef,
      git(["diff", "--cached"] + diffOptions, at: root) == staged,
      git(untrackedArguments, at: root) == untracked,
      git(statusArguments, at: root) == status,
      git(["diff"] + diffOptions, at: root) == changes,
      git(indexFlagsArguments, at: root) == indexFlags, canInspectIndex(indexFlags, root: root)
    else { return unavailable }
    let gitContent: ResultSourceSnapshot.GitContent
    if status.isEmpty, changes.isEmpty, staged.isEmpty, untracked.isEmpty,
      let commit = String(data: head, encoding: .utf8)?.trimmingCharacters(in: .newlines),
      !commit.isEmpty
    {
      let prefix = "refs/heads/"
      let ref = branchRef.flatMap { String(data: $0, encoding: .utf8) }?.trimmingCharacters(in: .newlines)
      let branch = ref.flatMap { $0.hasPrefix(prefix) ? String($0.dropFirst(prefix.count)) : nil }
      gitContent = .clean(commit: commit, branch: branch)
    } else {
      gitContent = .modified
    }
    return ResultSourceSnapshot(
      worktreePath: root, repositoryPath: repository,
      identity: digest.finalize().map { String(format: "%02x", $0) }.joined(),
      gitContent: gitContent, projectPath: projectPath)
  }

  private func canInspectIndex(_ flags: Data, root: String) -> Bool {
    for entry in flags.split(separator: 0) {
      guard let flag = entry.first else { continue }
      // Lowercase flags indicate assume-unchanged paths. Git can omit edits there.
      if (97...122).contains(flag) { return false }
      guard flag == 83 else { continue }  // S: skip-worktree.
      guard let skipped = String(data: Data(entry.dropFirst(2)), encoding: .utf8) else { return false }
      let path = URL(fileURLWithPath: root).appendingPathComponent(skipped).path
      // Unmaterialized sparse paths are expected. A materialized skip-worktree path
      // may change without Git including it in the signature.
      if FileManager.default.fileExists(atPath: path)
        || (try? FileManager.default.destinationOfSymbolicLink(atPath: path)) != nil
      {
        return false
      }
    }
    return true
  }

  private func git(_ arguments: [String], at path: String) -> Data? {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
    process.arguments = ["-C", path] + arguments
    var environment = ProcessInfo.processInfo.environment
    environment["GIT_OPTIONAL_LOCKS"] = "0"
    process.environment = environment
    let output = Pipe()
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    do {
      try process.run()
      let timeout = DispatchWorkItem { if process.isRunning { process.terminate() } }
      DispatchQueue.global().asyncAfter(deadline: .now() + 8, execute: timeout)
      defer { timeout.cancel() }
      let data = output.fileHandleForReading.readDataToEndOfFile()
      process.waitUntilExit()
      guard process.terminationStatus == 0, data.count <= 16 * 1024 * 1024 else { return nil }
      return data
    } catch { return nil }
  }
}
