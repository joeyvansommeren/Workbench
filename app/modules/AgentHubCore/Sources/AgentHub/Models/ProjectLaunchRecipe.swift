import Foundation

enum ResultFilePathBase: String, Codable, Hashable, Sendable {
  case recipeDirectory
  case worktreeRoot

  static func applies(to destination: String) -> Bool {
    let value = destination.trimmingCharacters(in: .whitespacesAndNewlines)
    return !value.isEmpty && !value.hasPrefix("/") && URL(string: value)?.scheme == nil
  }
}

struct ProjectLaunchRecipe: Codable, Equatable, Sendable {
  var repositoryPath: String
  var workingSubdirectory = ""
  var executable = ""
  var arguments: [String] = []
  var destination = ""
  var expectedState = ""
  /// Optional for compatibility with recipes saved before native targets were supported.
  var nativeTarget: String?
  /// Older records leave the base unspecified.
  var filePathBase: ResultFilePathBase? = .recipeDirectory

  func workingPath(in worktreePath: String) throws -> String {
    let root = URL(fileURLWithPath: worktreePath).standardizedFileURL.resolvingSymlinksInPath()
    guard !workingSubdirectory.hasPrefix("/") else { throw ResultLaunchError.outsideWorkspace }
    let candidate = root.appendingPathComponent(workingSubdirectory).standardizedFileURL.resolvingSymlinksInPath()
    guard candidate.path == root.path || candidate.path.hasPrefix(root.path + "/") else {
      throw ResultLaunchError.outsideWorkspace
    }
    return candidate.path
  }

  func nativeBuildURL(
    in worktreePath: String, destination: String, filePathBase: ResultFilePathBase? = .recipeDirectory
  ) throws -> URL {
    let path = try workingPath(in: worktreePath)
    let url = try Self.savedDestinationURL(
      destination, projectPath: worktreePath, workingPath: path, filePathBase: filePathBase)
    guard url.isFileURL, url.pathExtension.lowercased() == "app" else {
      throw ResultLaunchError.unsupportedNativeTarget
    }
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
      isDirectory.boolValue,
      FileManager.default.fileExists(atPath: url.appendingPathComponent("Contents/Info.plist").path)
        || FileManager.default.fileExists(atPath: url.appendingPathComponent("Info.plist").path)
    else { throw ResultLaunchError.missingFile }
    return url
  }

  static func savedDestinationURL(
    _ value: String, projectPath: String, workingPath: String, filePathBase: ResultFilePathBase?
  ) throws -> URL {
    // Legacy records may predate or postdate the change to recipe-relative paths.
    guard filePathBase == nil, ResultFilePathBase.applies(to: value),
      let rootRelative = try? destinationURL(value, projectPath: projectPath),
      FileManager.default.fileExists(atPath: rootRelative.path)
    else {
      return try destinationURL(
        value, projectPath: projectPath, relativeTo: filePathBase == .worktreeRoot ? nil : workingPath)
    }
    if let recipeRelative = try? destinationURL(value, projectPath: projectPath, relativeTo: workingPath),
      recipeRelative.path != rootRelative.path, FileManager.default.fileExists(atPath: recipeRelative.path)
    {
      throw ResultLaunchError.ambiguousFilePath
    }
    return rootRelative
  }

  static func destinationURL(_ value: String, projectPath: String, relativeTo workingPath: String? = nil) throws -> URL {
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { throw ResultLaunchError.noDestination }
    if let url = URL(string: trimmed), let scheme = url.scheme {
      guard ["http", "https"].contains(scheme.lowercased()), url.host != nil,
        url.user == nil, url.password == nil else { throw ResultLaunchError.unsupportedDestination }
      return url
    }
    let root = URL(fileURLWithPath: projectPath).standardizedFileURL.resolvingSymlinksInPath()
    let base = workingPath.map { URL(fileURLWithPath: $0) } ?? root
    let url = trimmed.hasPrefix("/") ? URL(fileURLWithPath: trimmed) : base.appendingPathComponent(trimmed)
    let resolved = url.standardizedFileURL.resolvingSymlinksInPath()
    guard resolved.path == root.path || resolved.path.hasPrefix(root.path + "/") else {
      throw ResultLaunchError.outsideWorkspace
    }
    return resolved
  }
}

enum ResultLaunchError: LocalizedError, Equatable {
  case outsideWorkspace, noDestination, unsupportedDestination, missingFile, unreachable, stale, unavailableStore, unsupportedNativeTarget
  case ambiguousFilePath
  case redirected(String)
  var errorDescription: String? {
    switch self {
    case .redirected(let route): "This route redirects to \(route). Complete the required state, or edit the recipe."
    case .unsupportedNativeTarget: "Choose a built .app inside the working directory. Simulator launch is not supported here; use the Simulator action."
    case .outsideWorkspace: "Choose a path inside this session’s worktree."
    case .noDestination: "Add the exact result URL or a file path."
    case .unsupportedDestination: "Use an HTTP URL or a file inside this worktree."
    case .missingFile: "The result file is missing. Build it or edit its path."
    case .ambiguousFilePath: "This saved path matches two files. Edit the result or recipe and choose where its relative paths start."
    case .unreachable: "The result is not reachable. Start its server, retry, or edit the recipe."
    case .stale: "The source changed. Review and save the result again before accepting it."
    case .unavailableStore: "Result storage is unavailable. Restart Workbench and try again."
    }
  }
}
