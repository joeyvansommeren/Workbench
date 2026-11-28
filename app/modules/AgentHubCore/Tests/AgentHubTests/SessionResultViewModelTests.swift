import Foundation
import Testing
@testable import AgentHubCore

private actor ResultTestStore: SessionResultRecipeStoreProtocol, ProjectLaunchRecipeStoreProtocol {
  var results: [SessionResult] = []
  var recipe: ProjectLaunchRecipe?
  var failAtomicSave = false
  var failRecipeLoad = false
  var failResultLoad = false
  func setFailRecipeLoad() { failRecipeLoad = true }
  func setFailResultLoad(_ value: Bool) { failResultLoad = value }
  func loadSessionResults() throws -> [SessionResult] {
    if failResultLoad { throw CocoaError(.fileReadUnknown) }
    return results
  }
  func saveSessionResult(_ result: SessionResult) { results = [result] }
  func loadProjectLaunchRecipe(repositoryPath: String) throws -> ProjectLaunchRecipe? {
    if failRecipeLoad { throw CocoaError(.fileReadUnknown) }
    return recipe
  }
  func saveProjectLaunchRecipe(_ recipe: ProjectLaunchRecipe) { self.recipe = recipe }
  func setFailAtomicSave(_ value: Bool) { failAtomicSave = value }
  func saveSessionResult(_ result: SessionResult, recipe: ProjectLaunchRecipe) throws {
    if failAtomicSave { throw CocoaError(.fileWriteUnknown) }
    results = [result]
    self.recipe = recipe
  }
}

private struct ResultTestSource: ResultSourceInspecting {
  let identity: String?
  func inspect(projectPath: String) async -> ResultSourceSnapshot {
    ResultSourceSnapshot(worktreePath: projectPath, repositoryPath: "/tmp/main", identity: identity)
  }
}

private actor SuspendedResultSource: ResultSourceInspecting {
  private var started: CheckedContinuation<Void, Never>?
  private var response: CheckedContinuation<ResultSourceSnapshot, Never>?

  func inspect(projectPath: String) async -> ResultSourceSnapshot {
    guard projectPath == "/tmp/work" else {
      return ResultSourceSnapshot(worktreePath: projectPath, repositoryPath: "/tmp/main", identity: "new")
    }
    return await withCheckedContinuation { continuation in
      response = continuation
      started?.resume()
      started = nil
    }
  }

  func waitForInspection() async {
    guard response == nil else { return }
    await withCheckedContinuation { started = $0 }
  }

  func finish(with snapshot: ResultSourceSnapshot) {
    response?.resume(returning: snapshot)
    response = nil
  }
}

@MainActor
struct SessionResultViewModelTests {
  @Test func savedResultIsAvailableAfterRetryingAFailedRead() async {
    let store = ResultTestStore()
    let library = SessionResultLibrary(store: store)
    var result = SessionResult(provider: .claude, sessionID: "saved", projectPath: "/tmp/work")
    result.destination = "http://localhost:3000/saved"
    await store.saveSessionResult(result)
    await store.setFailResultLoad(true)

    await library.load()
    #expect(!library.isLoaded)
    #expect(library.loadError != nil)
    #expect(library.records[result.id] == nil)

    await store.setFailResultLoad(false)
    await library.load()
    #expect(library.isLoaded)
    #expect(library.loadError == nil)
    #expect(library.records[result.id]?.destination == result.destination)
  }

  @Test func recipeAndResultUpdateOnlyAfterAtomicSaveSucceeds() async throws {
    let store = ResultTestStore()
    let library = SessionResultLibrary(store: store)
    let model = SessionResultViewModel(
      recipeStore: store, sourceService: ResultTestSource(identity: "source"))
    let oldRecipe = ProjectLaunchRecipe(
      repositoryPath: "/tmp/main", destination: "http://localhost:3000/old")
    await store.saveProjectLaunchRecipe(oldRecipe)
    await model.load(projectPath: "/tmp/work")
    var original = SessionResult(provider: .claude, sessionID: "s", projectPath: "/tmp/work")
    original.summary = "Previous"
    try await library.save(original)
    var edited = original
    edited.summary = "Updated"
    let newRecipe = ProjectLaunchRecipe(
      repositoryPath: "/tmp/main", destination: "http://localhost:3000/new")
    await store.setFailAtomicSave(true)
    #expect(!(await model.save(edited, recipe: newRecipe, library: library)))
    #expect(model.editorSaveError == "Could not save. Check the paths and try again.")
    #expect(model.recipe == oldRecipe)
    #expect(library.records[original.id]?.summary == "Previous")
    #expect(await store.recipe == oldRecipe)
    #expect(await store.results.first?.summary == "Previous")
    await store.setFailAtomicSave(false)
    #expect(await model.save(edited, recipe: newRecipe, library: library))
    #expect(model.recipe == newRecipe)
    #expect(library.records[original.id]?.summary == "Updated")
    #expect(await store.recipe == newRecipe)
    #expect(await store.results.first?.summary == "Updated")
  }
  @Test func sourceChangeRejectsAcceptanceWithoutSavingIt() async throws {
    let store = ResultTestStore()
    let library = SessionResultLibrary(store: store)
    let model = SessionResultViewModel(recipeStore: store, sourceService: ResultTestSource(identity: "new"))
    var result = SessionResult(provider: .claude, sessionID: "s", projectPath: "/tmp/work")
    result.sourceIdentity = "old"
    try await library.save(result)
    await model.decide(.accepted, result: result, library: library)
    #expect(library.records[result.id]?.decision == SessionProductDecision.none)
    #expect(model.error != nil)
  }

  @Test func unknownSourceAcceptanceIsExplicitAndRemainsUnverified() async throws {
    let store = ResultTestStore()
    let library = SessionResultLibrary(store: store)
    let model = SessionResultViewModel(recipeStore: store, sourceService: ResultTestSource(identity: nil))
    let result = SessionResult(provider: .codex, sessionID: "s", projectPath: "/tmp/work")
    try await library.save(result)
    await model.decide(.accepted, result: result, library: library)
    let saved = try #require(library.records[result.id])
    #expect(saved.decision == .accepted)
    #expect(saved.freshness(comparedTo: model.source?.identity) == .unknown)
  }

  @Test func correctionScopeIsRecheckedAfterSourceInspection() async throws {
    let store = ResultTestStore()
    let library = SessionResultLibrary(store: store)
    let source = SuspendedResultSource()
    let model = SessionResultViewModel(recipeStore: store, sourceService: source)
    let result = SessionResult(provider: .codex, sessionID: "s", projectPath: "/tmp/work")
    try await library.save(result)
    var current = true
    let saving = Task {
      await model.decide(.changesRequested, result: result, correction: "Change the heading", library: library) {
        current
      }
    }
    await source.waitForInspection()
    current = false
    await source.finish(with: ResultSourceSnapshot(
      worktreePath: "/tmp/work", repositoryPath: "/tmp/main", identity: "content"))
    await saving.value
    #expect(library.records[result.id]?.decision == SessionProductDecision.none)
    #expect(library.records[result.id]?.correction.isEmpty == true)
  }

  @Test func activityInvalidatesPreviouslyCheckedSource() async {
    let model = SessionResultViewModel(recipeStore: nil, sourceService: ResultTestSource(identity: "content"))
    await model.load(projectPath: "/tmp/work")
    #expect(model.source?.identity == "content")
    model.invalidateSource()
    #expect(model.source?.identity == nil)
    #expect(model.source?.worktreePath == "/tmp/work")
  }

  @Test func activityDuringInspectionCannotRestoreEarlierEvidence() async {
    let source = SuspendedResultSource()
    let model = SessionResultViewModel(recipeStore: nil, sourceService: source)
    let task = Task { await model.load(projectPath: "/tmp/work") }
    await source.waitForInspection()
    #expect(!model.hasResolvedRecipe(for: "/tmp/work"))
    model.invalidateSource()
    await source.finish(with: ResultSourceSnapshot(
      worktreePath: "/tmp/work", repositoryPath: "/tmp/main", identity: "earlier content",
      gitContent: .clean(commit: "earlier-head", branch: "feature")))
    await task.value
    #expect(model.source?.identity == nil)
    #expect(model.source?.gitContent == ResultSourceSnapshot.GitContent.unknown)
    #expect(model.hasResolvedRecipe(for: "/tmp/work"))
    #expect(!model.hasResolvedRecipe(for: "/tmp/other"))
    #expect(model.recipe == nil)
  }

  @Test func supersededProjectLookupCannotRestoreThePriorRecipeContext() async {
    let store = ResultTestStore()
    let recipe = ProjectLaunchRecipe(
      repositoryPath: "/tmp/main", workingSubdirectory: "web", destination: "index.html")
    await store.saveProjectLaunchRecipe(recipe)
    let source = SuspendedResultSource()
    let model = SessionResultViewModel(recipeStore: store, sourceService: source)
    let earlier = Task { await model.load(projectPath: "/tmp/work") }
    await source.waitForInspection()
    #expect(await model.load(projectPath: "/tmp/other"))
    await source.finish(with: ResultSourceSnapshot(
      worktreePath: "/tmp/work", repositoryPath: "/tmp/main", identity: "old"))
    #expect(!(await earlier.value))
    #expect(!model.hasResolvedRecipe(for: "/tmp/work"))
    #expect(model.hasResolvedRecipe(for: "/tmp/other"))
    #expect(model.source?.projectPath == "/tmp/other")
    #expect(model.recipe == recipe)
  }

  @Test func editingAnAcceptedResultInvalidatesItsDecision() async throws {
    let store = ResultTestStore()
    let library = SessionResultLibrary(store: store)
    let model = SessionResultViewModel(recipeStore: store, sourceService: ResultTestSource(identity: "new"))
    var result = SessionResult(provider: .claude, sessionID: "s", projectPath: "/tmp/work")
    result.decision = .accepted
    let revision = result.revision
    #expect(await model.save(result, recipe: nil, library: library))
    #expect(library.records[result.id]?.decision == SessionProductDecision.none)
    #expect(library.records[result.id]?.revision != revision)
  }
}


private struct CancellingResultHealth: ResultHealthChecking {
  func isReachable(_ url: URL) async -> Bool {
    withUnsafeCurrentTask { $0?.cancel() }
    return false
  }
}

private actor ResultTestHealth: ResultHealthChecking {
  private var responses: [Bool]
  private(set) var requested: [URL] = []
  init(_ responses: [Bool]) { self.responses = responses }
  func isReachable(_ url: URL) -> Bool {
    requested.append(url)
    return responses.isEmpty ? false : responses.removeFirst()
  }
}

@MainActor
private final class ResultTestServer: ResultServerStarting {
  var launches: [(ProjectLaunchRecipe, String, String)] = []
  var restarts: [(ProjectLaunchRecipe, String, String)] = []
  var active: ResultServerRecipeIdentity?
  var ownsProcess = true
  var portClaims: [Int?] = []
  func validate(recipe: ProjectLaunchRecipe, key: String, worktreePath: String) throws {
    guard let active else { return }
    let target = try ProjectLaunchRecipe.destinationURL(recipe.destination, projectPath: worktreePath)
    let requested = ResultServerRecipeIdentity(projectPath: try recipe.workingPath(in: worktreePath),
      executable: recipe.executable, arguments: recipe.arguments, port: target.port ?? 80)
    _ = try DevServerManager.resultRecipeAction(state: .waitingForReady, active: active,
      requested: requested, ownsProcess: ownsProcess, restart: false)
  }
  func validatePort(destination: URL, key: String, worktreePath: String) throws {
    if !portClaims.isEmpty, let port = portClaims.removeFirst() { throw ResultRecipeError.portInUse(port) }
  }
  func restart(recipe: ProjectLaunchRecipe, key: String, worktreePath: String) async throws {
    guard ownsProcess else { throw ResultRecipeError.notOwned }
    restarts.append((recipe, key, worktreePath))
  }
  func start(recipe: ProjectLaunchRecipe, key: String, worktreePath: String) async throws {
    launches.append((recipe, key, worktreePath))
  }
}

@MainActor
private final class ResultTestOpener: ResultDestinationOpening {
  var urls: [URL] = []
  var revealed: [URL] = []
  func reveal(_ url: URL) { revealed.append(url) }
  func open(_ url: URL) -> Bool { urls.append(url); return true }
}

@MainActor
struct ResultLaunchViewModelTests {
  @Test func rechecksPortOwnershipAfterHealthyResponse() async throws {
    let store = ResultTestStore()
    await store.saveProjectLaunchRecipe(ProjectLaunchRecipe(repositoryPath: "/tmp/main", executable: "bun",
      arguments: ["dev"], destination: "http://localhost:3000/"))
    let health = ResultTestHealth([true])
    let server = ResultTestServer()
    server.portClaims = [nil, 3000]
    let opener = ResultTestOpener()
    let model = SessionResultViewModel(recipeStore: store, sourceService: ResultTestSource(identity: "source"),
      health: health, server: server, opener: opener)
    let result = SessionResult(provider: .codex, sessionID: "s", projectPath: "/tmp/work")

    await model.open(result: result)

    #expect(await health.requested.count == 1)
    #expect(model.error == ResultRecipeError.portInUse(3000).localizedDescription)
    #expect(opener.urls.isEmpty)
    #expect(server.launches.isEmpty)
  }

  @Test(arguments: [false, true])
  func refusesAClaimedLoopbackResultWithoutRecipe(claimedDuringProbe: Bool) async {
    let health = ResultTestHealth([true])
    let server = ResultTestServer()
    server.portClaims = claimedDuringProbe ? [nil, 3000] : [3000]
    let opener = ResultTestOpener()
    let model = SessionResultViewModel(recipeStore: nil, sourceService: ResultTestSource(identity: "source"),
      health: health, server: server, opener: opener)
    var result = SessionResult(provider: .codex, sessionID: "s", projectPath: "/tmp/work")
    result.destination = "http://localhost:3000/profile"

    await model.open(result: result)

    #expect(await health.requested.count == (claimedDuringProbe ? 1 : 0))
    #expect(model.error == ResultRecipeError.portInUse(3000).localizedDescription)
    #expect(opener.urls.isEmpty)
    #expect(server.launches.isEmpty)
  }

  @Test func changedRecipeOffersExplicitRestartEvenWhenOldDestinationIsReachable() async throws {
    let store = ResultTestStore()
    let recipe = ProjectLaunchRecipe(repositoryPath: "/tmp/main", executable: "bun", arguments: ["new-dev"],
      destination: "http://localhost:3001/")
    await store.saveProjectLaunchRecipe(recipe)
    let server = ResultTestServer()
    server.active = ResultServerRecipeIdentity(projectPath: "/tmp/work", executable: "bun", arguments: ["old-dev"], port: 3000)
    let health = ResultTestHealth([true])
    let opener = ResultTestOpener()
    let model = SessionResultViewModel(recipeStore: store, sourceService: ResultTestSource(identity: "source"),
      health: health, server: server, opener: opener)
    let result = SessionResult(provider: .codex, sessionID: "s", projectPath: "/tmp/work")
    let destination = "http://localhost:3001/alternative?mode=edit#dialog"
    await model.open(result: result, destination: destination)
    #expect(model.restartDestination == destination)
    #expect(opener.urls.isEmpty && server.restarts.isEmpty && server.launches.isEmpty)
    await model.open(result: result, destination: destination, restart: true)
    #expect(server.restarts.count == 1)
    #expect(server.restarts.first?.0.arguments == ["new-dev"])
    #expect(server.restarts.first?.0.destination == destination)
    #expect(server.restarts.first?.1 == result.id + ":result")
    #expect(opener.urls.map(\.absoluteString) == [destination])
    #expect(model.error == nil && model.restartDestination == nil)
  }

  @Test func lostOwnershipRefusesRecoveryWithoutOpeningOrRestarting() async throws {
    let store = ResultTestStore()
    await store.saveProjectLaunchRecipe(ProjectLaunchRecipe(repositoryPath: "/tmp/main", executable: "bun",
      arguments: ["dev"], destination: "http://localhost:3000/"))
    let server = ResultTestServer()
    server.ownsProcess = false
    let opener = ResultTestOpener()
    let model = SessionResultViewModel(recipeStore: store, sourceService: ResultTestSource(identity: "source"),
      health: ResultTestHealth([true]), server: server, opener: opener)
    let result = SessionResult(provider: .codex, sessionID: "s", projectPath: "/tmp/work")
    await model.open(result: result, restart: true)
    #expect(server.restarts.isEmpty && opener.urls.isEmpty)
    #expect(model.restartDestination == nil && model.error != nil)
  }

  @Test func reachableExactResultDoesNotStartACommand() async throws {
    let health = ResultTestHealth([true])
    let server = ResultTestServer()
    let opener = ResultTestOpener()
    let model = SessionResultViewModel(recipeStore: nil, sourceService: ResultTestSource(identity: "source"),
      health: health, server: server, opener: opener)
    var result = SessionResult(provider: .codex, sessionID: "s", projectPath: "/tmp/work")
    result.destination = "http://localhost:3000/profile?mode=edit#dialog"
    await model.open(result: result)
    #expect(opener.urls.map(\.absoluteString) == [result.destination])
    #expect(server.launches.isEmpty)
    #expect(model.error == nil)
  }

  @Test func unreachableResultUsesSavedRecipeInCurrentWorktree() async throws {
    let store = ResultTestStore()
    let recipe = ProjectLaunchRecipe(repositoryPath: "/tmp/main", workingSubdirectory: "app",
      executable: "bun", arguments: ["run", "dev"], destination: "http://localhost:3000/")
    await store.saveProjectLaunchRecipe(recipe)
    let health = ResultTestHealth([false, true])
    let server = ResultTestServer()
    let opener = ResultTestOpener()
    let model = SessionResultViewModel(recipeStore: store, sourceService: ResultTestSource(identity: "source"),
      health: health, server: server, opener: opener)
    var result = SessionResult(provider: .codex, sessionID: "s", projectPath: "/tmp/work")
    result.destination = "http://localhost:3000/specific?state=open"
    await model.open(result: result)
    let launch = try #require(server.launches.first)
    #expect(launch.0.destination == result.destination)
    #expect(launch.0.arguments == ["run", "dev"])
    #expect(launch.1 == result.id + ":result")
    #expect(launch.2 == "/tmp/work")
    #expect(opener.urls.map(\.absoluteString) == [result.destination])
    #expect(await health.requested.allSatisfy { $0.absoluteString == result.destination })
  }

  @Test func missingRecipeDoesNotInventOrLaunchACommand() async {
    let server = ResultTestServer()
    let opener = ResultTestOpener()
    let model = SessionResultViewModel(recipeStore: nil, sourceService: ResultTestSource(identity: nil),
      health: ResultTestHealth([false]), server: server, opener: opener)
    var result = SessionResult(provider: .claude, sessionID: "s", projectPath: "/tmp/work")
    result.destination = "http://localhost:3000/result"
    await model.open(result: result)
    #expect(server.launches.isEmpty)
    #expect(opener.urls.isEmpty)
    #expect(model.error != nil)
  }

  @Test func cancelledHealthProbeDoesNotStartSavedRecipe() async {
    let store = ResultTestStore()
    await store.saveProjectLaunchRecipe(ProjectLaunchRecipe(repositoryPath: "/tmp/main", executable: "bun",
      arguments: ["dev"], destination: "http://localhost:3000/"))
    let server = ResultTestServer()
    let opener = ResultTestOpener()
    let model = SessionResultViewModel(recipeStore: store, sourceService: ResultTestSource(identity: "source"),
      health: CancellingResultHealth(), server: server, opener: opener)
    var result = SessionResult(provider: .codex, sessionID: "s", projectPath: "/tmp/work")
    result.destination = "http://localhost:3000/dashboard"
    let open = Task { await model.open(result: result) }
    await open.value
    #expect(model.launchMessage == "Opening cancelled.")
    #expect(server.launches.isEmpty && opener.urls.isEmpty)
  }

  @Test func redirectToAnotherRouteNamesItWithoutStartingTheServer() async throws {
    let store = ResultTestStore()
    await store.saveProjectLaunchRecipe(ProjectLaunchRecipe(repositoryPath: "/tmp/main", executable: "bun",
      arguments: ["dev"], destination: "http://localhost:3000/"))
    let server = ResultTestServer()
    let opener = ResultTestOpener()
    let model = SessionResultViewModel(recipeStore: store, sourceService: ResultTestSource(identity: "source"),
      health: Self.redirectingHealth(), server: server, opener: opener)
    var result = SessionResult(provider: .codex, sessionID: "s", projectPath: "/tmp/work")
    result.destination = "http://localhost:3000/dashboard"
    await model.open(result: result)
    #expect(model.error == "This route redirects to /login. Complete the required state, or edit the recipe.")
    #expect(server.launches.isEmpty && opener.urls.isEmpty)
  }

  @Test func trailingSlashRedirectOpensTheRequestedRoute() async throws {
    let server = ResultTestServer()
    let opener = ResultTestOpener()
    let model = SessionResultViewModel(recipeStore: nil, sourceService: ResultTestSource(identity: "source"),
      health: Self.redirectingHealth(), server: server, opener: opener)
    var result = SessionResult(provider: .codex, sessionID: "s", projectPath: "/tmp/work")
    result.destination = "http://localhost:3000/docs"
    await model.open(result: result)
    #expect(opener.urls.map(\.absoluteString) == [result.destination])
    #expect(server.launches.isEmpty && model.error == nil)
  }

  private static func redirectingHealth() -> ResultHealthService {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [ResultRedirectURLProtocol.self]
    return ResultHealthService(configuration: configuration)
  }
}

/// Reports the final URL a real redirect leaves on the response.
private final class ResultRedirectURLProtocol: URLProtocol, @unchecked Sendable {
  override static func canInit(with request: URLRequest) -> Bool { true }
  override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func startLoading() {
    guard let url = request.url else { return }
    let finalPath = url.path == "/dashboard" ? "/login" : url.path + "/"
    let finalURL = URL(string: "http://localhost:3000\(finalPath)")!
    let response = HTTPURLResponse(url: finalURL, statusCode: 200, httpVersion: nil, headerFields: nil)!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocolDidFinishLoading(self)
  }
  override func stopLoading() {}
}

@MainActor
struct LaunchRecipeRecoveryTests {
  @Test func revealsSavedNativeBuildWithoutStartingWebServer() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let app = root.appendingPathComponent("app/build/Example.app")
    try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents"), withIntermediateDirectories: true)
    try Data().write(to: app.appendingPathComponent("Contents/Info.plist"))
    defer { try? FileManager.default.removeItem(at: root) }
    let store = ResultTestStore()
    await store.saveProjectLaunchRecipe(ProjectLaunchRecipe(repositoryPath: "/tmp/main",
      workingSubdirectory: "app", executable: "bun", nativeTarget: "build/Example.app"))
    let server = ResultTestServer()
    let health = ResultTestHealth([false])
    let opener = ResultTestOpener()
    let model = SessionResultViewModel(recipeStore: store, sourceService: ResultTestSource(identity: "source"),
      health: health, server: server, opener: opener)
    var result = SessionResult(provider: .codex, sessionID: "s", projectPath: root.path)
    result.kind = .native
    await model.open(result: result)
    #expect(opener.revealed.map(\.path) == [app.resolvingSymlinksInPath().path])
    #expect(opener.urls.isEmpty && server.launches.isEmpty)
    #expect(await health.requested.isEmpty)
    #expect(model.error == nil)
  }

  @Test func unsupportedNativeTargetsNeverOpenAWebPageOrRunACommand() async {
    for target in ["http://localhost:3000/", "simulator:Example", "build/not-an-app", "../Other.app"] {
      let server = ResultTestServer()
      let opener = ResultTestOpener()
      let model = SessionResultViewModel(recipeStore: nil, sourceService: ResultTestSource(identity: "source"),
        health: ResultTestHealth([true]), server: server, opener: opener)
      var result = SessionResult(provider: .codex, sessionID: "s", projectPath: "/tmp/work")
      result.kind = .native
      result.destination = target
      await model.open(result: result)
      #expect(model.error != nil)
      #expect(opener.urls.isEmpty && opener.revealed.isEmpty && server.launches.isEmpty)
    }
  }

  @Test func relativeWebFileUsesSavedWorkingDirectory() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let file = root.appendingPathComponent("web/result.html")
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data().write(to: file)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = ResultTestStore()
    await store.saveProjectLaunchRecipe(ProjectLaunchRecipe(repositoryPath: "/tmp/main",
      workingSubdirectory: "web", destination: "result.html"))
    let opener = ResultTestOpener()
    let model = SessionResultViewModel(recipeStore: store, sourceService: ResultTestSource(identity: "source"),
      opener: opener)
    await model.open(result: SessionResult(provider: .codex, sessionID: "s", projectPath: root.path))
    #expect(opener.urls.map(\.path) == [file.resolvingSymlinksInPath().path])
    #expect(model.error == nil)
  }

  @Test(arguments: [false, true])
  func unmarkedSavedResultOpensTheOnlyExistingFile(useWorkingDirectory: Bool) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let working = root.appendingPathComponent("web")
    try FileManager.default.createDirectory(at: working, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = (useWorkingDirectory ? working : root).appendingPathComponent("result.html")
    try Data().write(to: file)
    let store = ResultTestStore()
    await store.saveProjectLaunchRecipe(ProjectLaunchRecipe(repositoryPath: "/tmp/main", workingSubdirectory: "web"))
    let opener = ResultTestOpener()
    let model = SessionResultViewModel(recipeStore: store, sourceService: ResultTestSource(identity: "source"),
      opener: opener)
    var result = SessionResult(provider: .codex, sessionID: "s", projectPath: root.path)
    result.destination = "result.html"
    result.filePathBase = nil
    await model.open(result: result)
    #expect(opener.urls.map(\.path) == [file.resolvingSymlinksInPath().path])
    #expect(model.error == nil)
  }

  @Test func unmarkedRecipeCanRecoverARootFileWhenTheOtherCandidateEscapes() async throws {
    let fixture = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let root = fixture.appendingPathComponent("worktree")
    let working = root.appendingPathComponent("web")
    try FileManager.default.createDirectory(at: working, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: fixture) }
    let rootFile = root.appendingPathComponent("result.html")
    let outsideFile = fixture.appendingPathComponent("outside.html")
    try Data().write(to: rootFile)
    try Data().write(to: outsideFile)
    try FileManager.default.createSymbolicLink(
      at: working.appendingPathComponent("result.html"), withDestinationURL: outsideFile)

    let store = ResultTestStore()
    let library = SessionResultLibrary(store: store)
    let opener = ResultTestOpener()
    let model = SessionResultViewModel(recipeStore: store, sourceService: ResultTestSource(identity: "source"),
      opener: opener)
    let result = SessionResult(provider: .codex, sessionID: "s", projectPath: root.path)
    var recipe = ProjectLaunchRecipe(repositoryPath: "/tmp/main", workingSubdirectory: "web", destination: "result.html")
    recipe.filePathBase = nil
    #expect(await model.save(result, recipe: recipe, library: library))

    await model.open(result: result)
    #expect(opener.urls.map(\.path) == [rootFile.resolvingSymlinksInPath().path])
    #expect(model.error == nil)

    recipe.filePathBase = .recipeDirectory
    #expect(!(await model.save(result, recipe: recipe, library: library)))
    try FileManager.default.removeItem(at: rootFile)
    await model.open(result: result)
    #expect(model.error == ResultLaunchError.outsideWorkspace.localizedDescription)
    #expect(opener.urls.count == 1)
  }

  @Test func ambiguousRecipeAndAlternativeWaitForAnExplicitSavedChoice() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let working = root.appendingPathComponent("web")
    try FileManager.default.createDirectory(at: working, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let rootFile = root.appendingPathComponent("result.html")
    let workingFile = working.appendingPathComponent("result.html")
    try Data("root".utf8).write(to: rootFile)
    try Data("web".utf8).write(to: workingFile)
    let store = ResultTestStore()
    var recipe = ProjectLaunchRecipe(repositoryPath: "/tmp/main", workingSubdirectory: "web", destination: "result.html")
    recipe.filePathBase = nil
    await store.saveProjectLaunchRecipe(recipe)
    let library = SessionResultLibrary(store: store)
    let opener = ResultTestOpener()
    let model = SessionResultViewModel(recipeStore: store, sourceService: ResultTestSource(identity: "source"),
      opener: opener)
    var result = SessionResult(provider: .codex, sessionID: "s", projectPath: root.path)
    result.kind = .prototype
    result.filePathBase = nil
    result.alternatives = [SessionResultAlternative(name: "Version A", destination: "result.html")]
    let alternative = try #require(result.alternatives.first?.destination)

    await model.open(result: result)
    #expect(model.error == ResultLaunchError.ambiguousFilePath.localizedDescription)
    await model.open(result: result, destination: alternative)
    #expect(model.error == ResultLaunchError.ambiguousFilePath.localizedDescription)
    #expect(opener.urls.isEmpty)
    #expect(!(await model.save(result, recipe: recipe, library: library)))
    #expect(model.error == ResultLaunchError.ambiguousFilePath.localizedDescription)
    #expect(model.editorSaveError == ResultLaunchError.ambiguousFilePath.localizedDescription)

    recipe.filePathBase = .worktreeRoot
    result.filePathBase = .recipeDirectory
    #expect(await model.save(result, recipe: recipe, library: library))
    let saved = try #require(library.records[result.id])
    await model.open(result: saved)
    await model.open(result: saved, destination: alternative)
    #expect(opener.urls.map(\.path) == [rootFile, workingFile].map { $0.resolvingSymlinksInPath().path })
    #expect(model.error == nil)
  }

  @Test(arguments: [false, true], [false, true])
  func ambiguousResultPathCannotBeSaved(
    isAlternative: Bool, hasSavedRecipe: Bool
  ) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let working = root.appendingPathComponent("web")
    try FileManager.default.createDirectory(at: working, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let rootFile = root.appendingPathComponent("result.html")
    try Data().write(to: rootFile)
    try Data().write(to: working.appendingPathComponent("result.html"))

    let store = ResultTestStore()
    let library = SessionResultLibrary(store: store)
    let recipe = ProjectLaunchRecipe(repositoryPath: "/tmp/main", workingSubdirectory: "web")
    if hasSavedRecipe { await store.saveProjectLaunchRecipe(recipe) }
    let newRecipe = hasSavedRecipe ? nil : recipe
    let opener = ResultTestOpener()
    let model = SessionResultViewModel(recipeStore: store, sourceService: ResultTestSource(identity: "source"),
      opener: opener)
    var result = SessionResult(provider: .codex, sessionID: "s", projectPath: root.path)
    result.filePathBase = nil
    result.destination = "result.html"
    if isAlternative {
      result.kind = .prototype
      result.destination = "https://example.com/result"
      result.alternatives = [SessionResultAlternative(name: "Version A", destination: "result.html")]
    }

    #expect(!(await model.save(result, recipe: newRecipe, library: library)))
    #expect(model.editorSaveError == ResultLaunchError.ambiguousFilePath.localizedDescription)
    #expect(library.records[result.id] == nil)
    #expect(await store.results.isEmpty)

    result.filePathBase = .worktreeRoot
    #expect(await model.save(result, recipe: newRecipe, library: library))
    let saved = try #require(library.records[result.id])
    await model.open(result: saved, destination: saved.alternatives.first?.destination)
    #expect(opener.urls.map(\.path) == [rootFile.resolvingSymlinksInPath().path])
    #expect(model.error == nil)
  }

  @Test func relativeNativeResultCanBeSavedBeforeTheBuildExists() async {
    let store = ResultTestStore()
    let library = SessionResultLibrary(store: store)
    let model = SessionResultViewModel(recipeStore: store, sourceService: ResultTestSource(identity: "source"))
    let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
    var result = SessionResult(provider: .codex, sessionID: "s", projectPath: path)
    result.kind = .native
    result.destination = "build/Example.app"
    result.filePathBase = nil

    #expect(await model.save(result, recipe: nil, library: library))
    #expect(library.records[result.id]?.destination == "build/Example.app")
  }

  @Test func failedRecipeLoadClearsCachedRecipeAndDoesNotLaunch() async {
    let store = ResultTestStore()
    await store.saveProjectLaunchRecipe(ProjectLaunchRecipe(repositoryPath: "/tmp/main", executable: "bun",
      destination: "http://localhost:3000/old"))
    let opener = ResultTestOpener()
    let server = ResultTestServer()
    let model = SessionResultViewModel(recipeStore: store, sourceService: ResultTestSource(identity: "source"),
      health: ResultTestHealth([true]), server: server, opener: opener)
    await model.load(projectPath: "/tmp/work")
    #expect(model.recipe != nil)
    await store.setFailRecipeLoad()
    var result = SessionResult(provider: .codex, sessionID: "s", projectPath: "/tmp/other")
    result.destination = "http://localhost:3000/new"
    await model.open(result: result)
    #expect(model.recipe == nil && model.suggestedRecipe == nil)
    #expect(!model.hasResolvedRecipe(for: "/tmp/work"))
    #expect(!model.hasResolvedRecipe(for: "/tmp/other"))
    #expect(model.error != nil)
    #expect(opener.urls.isEmpty && server.launches.isEmpty)
  }
}
