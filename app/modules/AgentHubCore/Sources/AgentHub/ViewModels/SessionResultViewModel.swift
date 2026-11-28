import AppKit
import Foundation

@MainActor
@Observable
final class SessionResultViewModel {
  private enum RecipeLookup: Equatable {
    case loading(projectPath: String, request: UUID)
    case loaded(projectPath: String)

    var projectPath: String {
      switch self {
      case .loading(let projectPath, _), .loaded(let projectPath): projectPath
      }
    }
  }

  private(set) var source: ResultSourceSnapshot?
  private(set) var recipe: ProjectLaunchRecipe?
  private(set) var suggestedRecipe: ProjectLaunchRecipe?
  private(set) var error: String?
  private(set) var isOpening = false
  private(set) var launchMessage: String?
  private(set) var restartDestination: String?
  private var observationGeneration = 0
  private var recipeLookup: RecipeLookup?
  private let sourceService: any ResultSourceInspecting
  private let health: any ResultHealthChecking
  private let server: any ResultServerStarting
  private let opener: any ResultDestinationOpening
  private let recipeStore: (any ProjectLaunchRecipeStoreProtocol)?

  var editorSaveError: String {
    let ambiguity = ResultLaunchError.ambiguousFilePath.localizedDescription
    return error == ambiguity ? ambiguity : "Could not save. Check the paths and try again."
  }

  init(recipeStore: (any ProjectLaunchRecipeStoreProtocol)?,
    sourceService: any ResultSourceInspecting = ResultSourceService(),
    health: any ResultHealthChecking = ResultHealthService(),
    server: (any ResultServerStarting)? = nil, opener: (any ResultDestinationOpening)? = nil) {
    self.recipeStore = recipeStore
    self.sourceService = sourceService
    self.health = health
    self.server = server ?? ResultServerStarter()
    self.opener = opener ?? ResultDestinationOpener()
  }

  func invalidateSource() {
    observationGeneration += 1
    if let source {
      self.source = ResultSourceSnapshot(worktreePath: source.worktreePath,
        repositoryPath: source.repositoryPath, identity: nil, projectPath: source.projectPath)
    }
  }

  func hasResolvedRecipe(for projectPath: String) -> Bool {
    recipeLookup == .loaded(projectPath: projectPath)
  }

  @discardableResult
  func load(projectPath: String) async -> Bool {
    invalidateSource()
    recipe = nil
    suggestedRecipe = nil
    let generation = observationGeneration
    let lookup = RecipeLookup.loading(projectPath: projectPath, request: UUID())
    recipeLookup = lookup
    let inspected = await sourceService.inspect(projectPath: projectPath)
    guard recipeLookup == lookup, !Task.isCancelled else { return false }
    source = generation == observationGeneration ? inspected : ResultSourceSnapshot(
      worktreePath: inspected.worktreePath, repositoryPath: inspected.repositoryPath, identity: nil, projectPath: projectPath)
    do {
      let savedRecipe = try await recipeStore?.loadProjectLaunchRecipe(repositoryPath: inspected.repositoryPath)
      guard recipeLookup == lookup, !Task.isCancelled else { return false }
      if savedRecipe == nil {
        let detected = await Task.detached { DevServerManager.detectProject(at: projectPath) }.value
        guard recipeLookup == lookup, !Task.isCancelled else { return false }
        let prefix = inspected.worktreePath + "/"
        let subdirectory = projectPath.hasPrefix(prefix) ? String(projectPath.dropFirst(prefix.count)) : ""
        var suggestion = ProjectLaunchRecipe(repositoryPath: inspected.repositoryPath, workingSubdirectory: subdirectory)
        if detected.framework.requiresDevServer || detected.framework == .unknown {
          suggestion.executable = detected.command
          suggestion.arguments = detected.arguments
          if suggestion.arguments.last == "--port" || suggestion.arguments.last == "-p" {
            suggestion.arguments.append(String(detected.defaultPort))
          }
        }
        suggestedRecipe = suggestion
      }
      recipe = savedRecipe
      recipeLookup = .loaded(projectPath: projectPath)
      error = nil
      return true
    } catch {
      guard recipeLookup == lookup, !Task.isCancelled else { return false }
      recipeLookup = nil
      self.error = error.localizedDescription
      return false
    }
  }

  func save(_ definition: SessionResult, recipe: ProjectLaunchRecipe?, library: SessionResultLibrary) async -> Bool {
    invalidateSource()
    let generation = observationGeneration
    let inspected = await sourceService.inspect(projectPath: definition.projectPath)
    do {
      var validatedRecipe = recipe
      if validatedRecipe != nil {
        guard recipeStore != nil else { throw ResultLaunchError.unavailableStore }
        validatedRecipe?.repositoryPath = inspected.repositoryPath
      }

      let alternatives = definition.kind == .prototype ? definition.alternatives.map(\.destination) : []
      let relativePaths = ([definition.destination] + alternatives).filter(ResultFilePathBase.applies)
      var activeRecipe = validatedRecipe
      if activeRecipe == nil, !relativePaths.isEmpty {
        activeRecipe = try await recipeStore?.loadProjectLaunchRecipe(repositoryPath: inspected.repositoryPath)
      }
      guard generation == observationGeneration else {
        error = "The source changed while saving. Refresh the evidence and try again."
        return false
      }
      source = inspected
      let root = inspected.worktreePath
      let workingPath = try activeRecipe?.workingPath(in: root) ?? root
      if let validatedRecipe, !validatedRecipe.destination.isEmpty {
        _ = try ProjectLaunchRecipe.savedDestinationURL(
          validatedRecipe.destination, projectPath: root, workingPath: workingPath,
          filePathBase: validatedRecipe.filePathBase)
      }
      for path in relativePaths {
        _ = try ProjectLaunchRecipe.savedDestinationURL(
          path, projectPath: root, workingPath: workingPath, filePathBase: definition.filePathBase)
      }

      var result = definition
      result.revise(sourceIdentity: inspected.identity)
      let lookup = recipeLookup
      let lookupPath = lookup?.projectPath ?? definition.projectPath
      try await library.save(result, recipe: validatedRecipe)
      if let validatedRecipe, recipeLookup == lookup, definition.matches(projectPath: lookupPath) {
        self.recipe = validatedRecipe
        suggestedRecipe = nil
        recipeLookup = .loaded(projectPath: lookupPath)
      }
      error = nil
      return true
    } catch { self.error = error.localizedDescription; return false }
  }

  func decide(_ decision: SessionProductDecision, result: SessionResult,
    correction: String = "", library: SessionResultLibrary, isReviewCurrent: () -> Bool = { true }) async {
    let generation = observationGeneration
    let inspected = await sourceService.inspect(projectPath: result.projectPath)
    guard generation == observationGeneration,
      library.records[result.id]?.revision == result.revision, isReviewCurrent() else {
      invalidateSource()
      error = "The result changed during review. Refresh the evidence and try again."
      return
    }
    source = inspected
    guard decision != .accepted || result.freshness(comparedTo: source?.identity) != .stale else {
      error = ResultLaunchError.stale.localizedDescription; return
    }
    var updated = result
    updated.decision = decision
    updated.decidedAt = Date()
    updated.correction = correction
    do { try await library.save(updated); error = nil }
    catch { self.error = error.localizedDescription }
  }

  func open(result: SessionResult, destination override: String? = nil, restart: Bool = false) async {
    guard !isOpening else { return }
    isOpening = true
    restartDestination = nil
    launchMessage = nil
    var requestedDestination: String?
    defer { isOpening = false }
    do {
      let recipeLoaded = await load(projectPath: result.projectPath)
      try Task.checkCancellation()
      // A failed recipe load must not launch with stale settings from another repository.
      guard recipeLoaded else { throw ResultLaunchError.unavailableStore }
      let fallback = result.kind == .native ? recipe?.nativeTarget ?? "" : recipe?.destination ?? ""
      let destination = override ?? (result.destination.isEmpty ? fallback : result.destination)
      var filePathBase = result.filePathBase
      if override == nil, result.destination.isEmpty {
        filePathBase = result.kind == .native ? .recipeDirectory : recipe?.filePathBase
      }
      requestedDestination = destination
      let root = source?.worktreePath ?? result.projectPath
      if result.kind == .native {
        let nativeRecipe = recipe ?? ProjectLaunchRecipe(repositoryPath: source?.repositoryPath ?? root)
        let target = try nativeRecipe.nativeBuildURL(in: root, destination: destination, filePathBase: filePathBase)
        try Task.checkCancellation()
        opener.reveal(target)
        launchMessage = "Revealed the requested build. Its version and starting state are not verified."
        error = nil
        return
      }
      let workingPath = try recipe?.workingPath(in: root) ?? root
      let url = try ProjectLaunchRecipe.savedDestinationURL(
        destination, projectPath: root, workingPath: workingPath, filePathBase: filePathBase)
      var launchRecipe = recipe
      launchRecipe?.destination = url.absoluteString
      let localRecipe: ProjectLaunchRecipe? = launchRecipe.flatMap { recipe in
        guard !recipe.executable.isEmpty, url.resultPreviewPort != nil else { return nil }
        return recipe
      }
      let serverKey = result.id + ":result"
      try server.validatePort(destination: url, key: serverKey, worktreePath: root)
      if let localRecipe {
        if restart {
          try await server.restart(recipe: localRecipe, key: serverKey, worktreePath: root)
        } else {
          try server.validate(recipe: localRecipe, key: serverKey, worktreePath: root)
        }
      }
      if url.isFileURL {
        guard FileManager.default.fileExists(atPath: url.path) else { throw ResultLaunchError.missingFile }
      } else {
        var status = await health.status(of: url)
        try Task.checkCancellation()
        if status == .unreachable {
          guard var recipe, !recipe.executable.isEmpty else { throw ResultLaunchError.unreachable }
          // The exact selected route is also the launch health target; never silently use a homepage.
          recipe.destination = url.absoluteString
          if !restart { try await server.start(recipe: recipe, key: serverKey, worktreePath: root) }
          for _ in 0..<10 {
            try Task.checkCancellation()
            status = await health.status(of: url)
            try Task.checkCancellation()
            if status != .unreachable { break }
            try await Task.sleep(for: .milliseconds(400))
          }
        }
        switch status {
        case .reachable: break
        // Only the path is shown: a sign-in query can carry tokens.
        case .redirected(let finalURL): throw ResultLaunchError.redirected(finalURL.path)
        case .unreachable: throw ResultLaunchError.unreachable
        }
      }
      try Task.checkCancellation()
      // Another preview may have claimed the port during the health probe.
      try server.validatePort(destination: url, key: serverKey, worktreePath: root)
      guard opener.open(url) else { throw ResultLaunchError.unsupportedDestination }
      launchMessage = "Opened the requested destination. Check the version and starting state."
      error = nil
    } catch is CancellationError { launchMessage = "Opening cancelled." }
    catch ResultRecipeError.changed {
      restartDestination = requestedDestination
      error = ResultRecipeError.changed.localizedDescription
    }
    catch { self.error = error.localizedDescription }
  }
}
