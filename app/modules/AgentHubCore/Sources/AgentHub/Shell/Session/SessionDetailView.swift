//
//  SessionDetailView.swift
//  AgentHub
//
//  The Sessions detail of the new shell: the shown session's header, its
//  content (terminal, chat, files or diffs) and the side panel.
//
//  Layout-loop safety (implementation plan, section 4): no split views and no
//  geometry-driven widths. The side panel is the custom
//  `ResizablePanelContainer` with fixed bounds; the legacy
//  `MultiProviderMonitoringPanelView` (and its workflow-comparison
//  `HSplitView`) is not used here.
//

import AgentHubGitDiff
import AgentHubGitHub
import AgentWorkflowCore
import SwiftUI

struct SessionDetailView: View {
  @Bindable var claudeViewModel: CLISessionsViewModel
  @Bindable var codexViewModel: CLISessionsViewModel
  @Bindable var workspaceViewModel: AgentWorkspacesViewModel

  @Environment(\.agentHub) private var agentHub
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.controlActiveState) private var controlActiveState
  @Environment(\.sessionNavigationModel) private var navigationModel
  @Environment(\.sessionsActionCoordinator) private var actionCoordinator
  @Environment(SessionDetailStateModel.self) private var stateModel
  @Environment(WorkbenchShellModel.self) private var shellModel

  @State private var returnVisit: SessionReturnVisit?

  @AppStorage(AgentHubDefaults.selectedSidePanelProvider)
  private var selectedProviderRaw: String = "Claude"

  var body: some View {
    if let navigationModel {
      content(navigationModel: navigationModel)
    }
  }

  private func content(navigationModel: SessionNavigationModel) -> some View {
    VStack(spacing: 0) {
      WorktreeGenerationProgressBar()
      if let workspaceID = navigationModel.selectedWorkspaceID,
        let workspace = workspaceViewModel.workspace(id: workspaceID)
      {
        AgentWorkspaceDetailView(
          workspace: workspace,
          viewModel: workspaceViewModel,
          onRename: { name in
            Task { await workspaceViewModel.renameWorkspace(id: workspace.id, name: name) }
          },
          onClose: {
            actionCoordinator?.requestCloseWorkspace(
              workspace.id,
              workspaceViewModel: workspaceViewModel,
              navigationModel: navigationModel
            )
          }
        )
      } else if let item = selectedItem(navigationModel: navigationModel) {
        SessionDetailContent(
          item: item,
          viewModel: viewModel(for: item.providerKind),
          presentation: SessionPresentation.make(
            item: item,
            title: viewModel(for: item.providerKind).displayName(for: item.session),
            repositories: ShellSessionItems.repositories(claude: claudeViewModel, codex: codexViewModel)
          ),
          returnVisit: returnVisit,
          onFork: { sessionActions?.forkSession($0, targetProvider: $1) }
        )
        .id(item.id)
      } else {
        emptyState
      }
    }
    .onAppear {
      consumeRouterRequests()
      runSelectionUpkeep()
      stateModel.autoOpen.start(items: items.compactMap(autoOpenItem))
    }
    .task { await workspaceViewModel.load() }
    .onChange(of: visibleReturnVisitKey(navigationModel: navigationModel)) { _, key in
      if returnVisit?.entry.key != key { returnVisit = nil }
    }
    .task(id: visibleReadTarget(navigationModel: navigationModel)) {
      guard let target = visibleReadTarget(navigationModel: navigationModel), let agentHub else { return }
      if target.workspaceID == nil, returnVisit?.entry.key != target.cursor.key {
        let state = viewModel(for: target.cursor.provider).monitorStates[target.cursor.sessionID]
        returnVisit = SessionReturnVisit(
          entry: target.cursor, completedAtEntry: state?.turnProgress.lastCompletedAt)
      }
      await SessionReadVisibility.acknowledge(
        target.cursor, model: agentHub.sessionReadCursors,
        beforeAcknowledging: { previousActivity in
          guard target.workspaceID == nil, returnVisit?.entry.key == target.cursor.key else { return }
          returnVisit?.observePreviousActivity(previousActivity)
        },
        current: {
          visibleReadTarget(navigationModel: navigationModel) == target ? target.cursor : nil
        })
    }
    .task(id: pendingCIFailureRequestID) { await consumeCIFailureActionRequest() }
    .onChange(of: agentHub?.globalSessionSelectionRouter.selectionRequest?.id) { _, _ in
      consumeRouterRequests()
    }
    .onChange(of: agentHub?.globalSessionSelectionRouter.comparisonRequest?.id) { _, _ in
      consumeRouterRequests()
    }
    .onChange(of: navigationModel.workflowComparisonState.presentedComparison?.id) { _, _ in
      showPresentedComparison()
    }
    .onChange(of: itemIDs) { _, _ in
      consumeRouterRequests()
      // Sessions load after the view appears; pick what to show once they do.
      runSelectionUpkeep()
      stateModel.autoOpen.prune(activeSessionIDs: Set(items.map(\.session.id)))
      stateModel.prune(availableIDs: Set(itemIDs))
    }
    .onChange(of: claudeViewModel.pendingFileOpen?.filePath) { _, _ in
      consumePendingFileOpen(from: claudeViewModel, providerKind: .claude)
    }
    .onChange(of: codexViewModel.pendingFileOpen?.filePath) { _, _ in
      consumePendingFileOpen(from: codexViewModel, providerKind: .codex)
    }
  }

  private func presentsSession(navigationModel: SessionNavigationModel) -> Bool {
    shellModel.destination == .sessions
      && navigationModel.selectedModuleLandingPath == nil
      && navigationModel.workflowComparisonState.presentedComparison == nil
  }

  private func visibleReturnVisitKey(navigationModel: SessionNavigationModel) -> SessionReadCursorKey? {
    guard presentsSession(navigationModel: navigationModel), navigationModel.selectedWorkspaceID == nil,
      let item = selectedItem(navigationModel: navigationModel), !item.isPending else { return nil }
    return SessionReadCursorKey(provider: item.providerKind, sessionID: item.session.id)
  }

  private func visibleReadTarget(navigationModel: SessionNavigationModel) -> SessionVisibleReadTarget? {
    guard SessionReadVisibility.isActive(scenePhase: scenePhase, controlActiveState: controlActiveState),
      presentsSession(navigationModel: navigationModel) else { return nil }
    let item: ProjectableSessionItem?
    let workspaceID = navigationModel.selectedWorkspaceID
    if let workspaceID {
      guard let workspace = workspaceViewModel.workspace(id: workspaceID),
        let snapshot = try? workspace.decodedSnapshot(),
        let linked = SessionReadVisibility.activeLinkedSession(snapshot) else { return nil }
      item = items.first { $0.providerKind == linked.provider && $0.session.id == linked.sessionId }
    } else {
      item = selectedItem(navigationModel: navigationModel)
    }
    guard let item, !item.isPending, let cursor = SessionReadCursor.observed(
      provider: item.providerKind, sessionID: item.session.id,
      state: viewModel(for: item.providerKind).monitorStates[item.session.id])
    else { return nil }
    return SessionVisibleReadTarget(cursor: cursor, workspaceID: workspaceID)
  }

  private var emptyState: some View {
    WBEmptyState(
      systemImage: "rectangle.stack",
      title: "No open sessions",
      description: "Pick a session in the sidebar, or start a new one."
    ) {
      Button("New Session") { sessionActions?.startFocusedSession() }
        .buttonStyle(WBPrimaryButtonStyle())
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }

  // MARK: - Items

  private var items: [ProjectableSessionItem] {
    ShellSessionItems.items(claude: claudeViewModel, codex: codexViewModel)
  }

  private var itemIDs: [String] { items.map(\.id) }

  private func selectedItem(navigationModel: SessionNavigationModel) -> ProjectableSessionItem? {
    guard let id = navigationModel.primarySessionId else { return nil }
    return items.first { $0.id == id }
  }

  private func viewModel(for provider: SessionProviderKind) -> CLISessionsViewModel {
    provider == .claude ? claudeViewModel : codexViewModel
  }

  private var sessionActions: ShellSessionActions? {
    guard let agentHub, let actionCoordinator, let navigationModel else { return nil }
    return ShellSessionActions(
      agentHub: agentHub, coordinator: actionCoordinator, navigationModel: navigationModel)
  }

  // MARK: - Selection upkeep

  /// While nothing is shown (launch, sessions still loading): show the session
  /// shown at the last run, else the newest one. When the shown session goes
  /// away: the newest one; when it was a launch that resolved: its real
  /// session. Decision: `SessionDetailStateModel`.
  private func runSelectionUpkeep() {
    guard let navigationModel,
      navigationModel.selectedWorkspaceID == nil,
      navigationModel.selectedModuleLandingPath == nil,
      agentHub?.globalSessionSelectionRouter.selectionRequest == nil
    else { return }
    let decision = stateModel.selectionUpkeep(
      primarySessionId: navigationModel.primarySessionId,
      availableIDs: itemIDs,
      resolvedHistories: [
        (.claude, claudeViewModel.resolvedPendingSessionHistory),
        (.codex, codexViewModel.resolvedPendingSessionHistory),
      ]
    )
    switch decision {
    case .none:
      break
    case .select(let id):
      navigationModel.selectSession(id)
    case .selectFirstAvailable:
      // Workspace-owned sessions show inside their workspace, never on their own.
      let standalone = items.filter { item in
        item.isPending
          || workspaceViewModel.workspaceID(owningSession: item.session.id, provider: item.providerKind) == nil
      }
      navigationModel.ensurePrimarySelection(
        items: ShellSessionItems.snapshots(standalone),
        hasRouterRequest: false
      )
    }
  }

  private func autoOpenItem(_ item: ProjectableSessionItem) -> MonitoringAutoOpenSidePanelItem? {
    guard !item.isPending else { return nil }
    return MonitoringAutoOpenSidePanelItem(
      itemID: item.id,
      providerKind: item.providerKind,
      session: item.session,
      state: viewModel(for: item.providerKind).monitorStates[item.session.id]
    )
  }

  // MARK: - CI-failure notification actions (same flow as the legacy panel)

  private var pendingCIFailureRequestID: UUID? {
    agentHub?.gitHubCIFailureActionRouter.pendingRequest?.id
  }

  /// The notification can arrive with the session not loaded yet, so wait
  /// briefly for it before acting.
  private func consumeCIFailureActionRequest() async {
    guard let router = agentHub?.gitHubCIFailureActionRouter, let request = router.pendingRequest else { return }
    guard let providerKind = request.payload.providerKind else {
      router.markConsumed(request)
      return
    }
    let itemID = GlobalSessionSelectionRequest.itemId(
      providerKind: providerKind,
      sessionId: request.payload.sessionId
    )
    for _ in 0..<CIFailureFixAction.waitAttempts {
      guard router.pendingRequest?.id == request.id else { return }
      if let item = items.first(where: { $0.id == itemID }), !item.isPending {
        router.markConsumed(request)
        handleCIFailureAction(request, item: item)
        return
      }
      do {
        try await Task.sleep(for: CIFailureFixAction.waitInterval)
      } catch {
        return
      }
    }
    router.markConsumed(request)
  }

  private func handleCIFailureAction(_ request: GitHubCIFailureActionRequest, item: ProjectableSessionItem) {
    let viewModel = viewModel(for: item.providerKind)
    navigationModel?.selectSession(item.id)
    switch request.action {
    case .openGitHubPanel:
      stateModel.openEvidence(.gitHub, for: item.id)
      if !shellModel.sidePanelVisible { shellModel.toggleSidePanel() }
    case .fixCI:
      guard CIFailureFixAction.canFix(viewModel: viewModel) else { return }
      stateModel.setContentMode(.terminal, for: item.id, defaultProjectPath: item.session.projectPath)
      viewModel.focusTerminal(forKey: item.session.id)
      CIFailureFixAction.send(request.payload, session: item.session, viewModel: viewModel)
    }
  }

  private func consumeRouterRequests() {
    guard let navigationModel else { return }
    navigationModel.consumeGlobalSessionSelectionIfNeeded(
      router: agentHub?.globalSessionSelectionRouter,
      claudeViewModel: claudeViewModel,
      codexViewModel: codexViewModel,
      workspaceViewModel: workspaceViewModel,
      selectedSessionItems: { ShellSessionItems.snapshots(items) },
      colorScheme: colorScheme,
      // The new shell has no auxiliary shell dock.
      setAuxiliaryShellVisible: { _ in },
      selectedProviderRawSetter: { selectedProviderRaw = $0 },
      revealTerminal: { stateModel.revealTerminal(for: $0) }
    )
    navigationModel.consumeGlobalWorkflowComparisonIfNeeded(
      router: agentHub?.globalSessionSelectionRouter,
      claudeViewModel: claudeViewModel,
      codexViewModel: codexViewModel,
      availableItemIDs: { Set(itemIDs) }
    )
  }

  /// The new shell has no side-by-side comparison yet: the implementation is
  /// shown; the review session stays one click away in the sidebar.
  private func showPresentedComparison() {
    guard let comparison = navigationModel?.workflowComparisonState.presentedComparison else { return }
    navigationModel?.selectSession(comparison.implementation.itemID)
  }

  /// Cmd+click on a file path in a terminal: show the file in that session's
  /// Files view (same routing as the legacy panel).
  private func consumePendingFileOpen(
    from viewModel: CLISessionsViewModel,
    providerKind: SessionProviderKind
  ) {
    guard let pending = viewModel.pendingFileOpen else { return }
    defer { viewModel.pendingFileOpen = nil }
    guard
      let session = viewModel.allSessions.first(where: { $0.id == pending.sessionId })
        ?? viewModel.monitoredSessions.first(where: { $0.session.id == pending.sessionId })?.session,
      let item = items.first(where: {
        $0.providerKind == providerKind && $0.session.id == pending.sessionId
      })
    else { return }
    let projectPath = TerminalFileOpenProjectResolver.projectPath(
      forFile: pending.filePath,
      sessionProjectPath: session.projectPath,
      repositories: ShellSessionItems.repositories(claude: claudeViewModel, codex: codexViewModel)
    )
    stateModel.openFile(pending.filePath, lineNumber: pending.lineNumber, projectPath: projectPath, for: item.id)
    navigationModel?.selectSession(item.id)
  }
}

// MARK: - One session

/// Header, content and side panel of one session. Keyed by item id, so its
/// per-session state (GitHub quick access, sheets) starts fresh per session while
/// the terminal itself lives on in the view model.
private struct SessionDetailContent: View {
  let item: ProjectableSessionItem
  let viewModel: CLISessionsViewModel
  let presentation: SessionPresentation
  let returnVisit: SessionReturnVisit?
  let onFork: (CLISession, SessionProviderKind) -> Void

  @Environment(\.agentHub) private var agentHub
  @Environment(\.colorScheme) private var colorScheme
  @Environment(WorkbenchShellModel.self) private var shellModel
  @Environment(\.sessionsActionCoordinator) private var actionCoordinator
  @Environment(\.openURL) private var openURL
  @Environment(SessionDetailStateModel.self) private var stateModel

  @State private var quickAccessViewModel = SessionGitHubQuickAccessViewModel()
  @State private var liveTerminalStatus: String?
  @State private var isDragging = false
  @State private var isSidePanelExpanded = false
  @State private var threadSnapshot: OrchestratorThreadSnapshot?
  @State private var threadRefresh = UUID()
  @State private var threadRefreshFailed = false
  @State private var sidePanelDiffModels = SidePanelDiffModelCache()
  @State private var showingNameSheet = false
  @State private var showingFilePicker = false
  @State private var gitHubPopOut: SessionGitHubPopOut?
  @State private var commitReview: CommitChangesReviewModel?
  @State private var pullRequestReview: CreatePullRequestAction?
  @State private var reviewCommitOnDismiss = false
  @State private var claudeTheme: String?
  @AppStorage(AgentHubDefaults.chatEnabled) private var chatEnabled = false
  @AppStorage(AgentHubDefaults.diffDisplayMode)
  private var diffDisplayModeRawValue: String = DiffDisplayMode.inline.rawValue

  private var session: CLISession { item.session }
  private var providerKind: SessionProviderKind { item.providerKind }
  private var hubProvider: AgentHubProvider? { viewModel.agentHubProvider ?? agentHub }

  private var pending: PendingHubSession? {
    guard let pendingID = item.pendingID else { return nil }
    return viewModel.pendingHubSessions.first { $0.id == pendingID }
  }

  private var state: SessionMonitorState? {
    item.isPending ? nil : viewModel.monitorStates[session.id]
  }

  private var terminalKey: String {
    if let pendingID = item.pendingID { return "pending-\(pendingID.uuidString)" }
    return session.id
  }

  private var diffDisplayMode: DiffDisplayMode {
    DiffDisplayMode(rawValue: diffDisplayModeRawValue) ?? .inline
  }

  private var availableContentModes: [MonitoringCardContentMode] {
    MonitoringEditorStateStore.availableContentModes(
      diffDisplayMode: diffDisplayMode,
      diffAvailabilityStatus: viewModel.diffAvailabilityStatus(for: session.projectPath),
      chatEnabled: chatEnabled
    )
  }

  private var editorState: MonitoringEditorState {
    stateModel.editorState(for: item.id, defaultProjectPath: session.projectPath)
  }

  private var effectiveContentMode: MonitoringCardContentMode {
    MonitoringEditorStateStore.coercedContentMode(
      editorState.contentMode, availableModes: availableContentModes)
  }

  private var contentModeBinding: Binding<MonitoringCardContentMode> {
    Binding(
      get: { effectiveContentMode },
      set: { mode in
        stateModel.setShowsResult(false, for: item.id)
        stateModel.setContentMode(mode, for: item.id, defaultProjectPath: session.projectPath)
        if mode == .terminal { viewModel.focusTerminal(forKey: terminalKey) }
      }
    )
  }

  private var selectedEditorFilePath: Binding<String?> {
    Binding(
      get: { editorState.selectedFilePath },
      set: { stateModel.setSelectedFilePath($0, for: item.id, defaultProjectPath: session.projectPath) }
    )
  }

  private var linkedPullRequests: [GitHubPullRequestURLReference] {
    SessionCardEffects.linkedPullRequests(
      session: session, state: state, providerKind: providerKind, hubProvider: hubProvider)
  }

  private var isDark: Bool { colorScheme == .dark }

  private var progress: SessionProgressPresentation {
    SessionProgressPresentation(
      state: state,
      pendingSince: pending?.startedAt,
      terminalExitedAt: viewModel.activeTerminals[terminalKey]?.confirmedProcessExitAt,
      result: hubProvider?.sessionResultLibrary.records[item.id],
      projectPath: session.projectPath,
      branch: session.branchName,
      snapshot: hubProvider?.sessionAttentionModel.snapshots[item.id]
    )
  }

  private var taskSummary: SessionTaskReturnPresentation? {
    guard !item.isPending else { return nil }
    let key = SessionReadCursorKey(provider: providerKind, sessionID: session.id)
    return SessionTaskReturnPresentation(
      origin: viewModel.sessionOrigins[session.id],
      visit: returnVisit,
      result: hubProvider?.sessionResultLibrary.records[item.id],
      key: key, projectPath: session.projectPath)
  }

  private var publicationSuggestion: SessionPublicationSuggestion? {
    guard !item.isPending, hubProvider?.pullRequestPublication != nil,
      effectiveContentMode == .terminal else { return nil }
    let repository = viewModel.sessionOrigins[session.id]?.publicationRepository
    return SessionPublicationSuggestion.make(
      progress: progress, diff: viewModel.localDiffSummary(for: session.projectPath),
      snapshot: hubProvider?.sessionAttentionModel.snapshots[item.id],
      projectPath: session.projectPath, branch: session.branchName,
      hasPublicationRepository: repository != nil,
      awaitsGitHub: hubProvider?.pullRequestPublicationStatus.awaitsGitHub(
        repository: repository, branch: session.branchName, sessionID: session.id,
        provider: providerKind) == true)
  }

  private func performPublicationAction() {
    switch publicationSuggestion {
    case .reviewChanges: setResultVisibility(true)
    case .reviewCommit: commitChanges()
    case .create, .checkPublication: createPullRequest()
    case .open, .checks, .feedback:
      let request = hubProvider?.sessionAttentionModel.snapshots[item.id]?.pullRequest
      if let url = publicationSuggestion?.browserURL(for: request) { openURL(url) }
      else { openGitHubPanel() }
    case nil: break
    }
  }

  private func openGitHubPanel() {
    stateModel.openEvidence(.gitHub, for: item.id)
    if !shellModel.sidePanelVisible { shellModel.toggleSidePanel() }
  }

  private func setResultVisibility(_ showsResult: Bool) {
    if showsResult { isSidePanelExpanded = false }
    stateModel.setShowsResult(showsResult, for: item.id)
  }

  private func performProgressAction() {
    switch progress.action {
    case .answer, .permission, .notRunning:
      isSidePanelExpanded = false
      contentModeBinding.wrappedValue = .terminal
    case .readResponse:
      openTranscript()
    case .reviewChanges:
      setResultVisibility(true)
    case .checkFailure: openGitHubPanel()
    case .unavailable:
      viewModel.refreshProgressMonitoring(session)
    case .working, .starting:
      break
    }
  }

  var body: some View {
    VStack(spacing: 0) {
      SessionHeaderView(
        presentation: presentation,
        progress: progress,
        onProgressAction: performProgressAction,
        taskSummary: taskSummary,
        publicationSuggestion: publicationSuggestion,
        onPublicationAction: performPublicationAction,
        contextFraction: state?.contextWindowUsagePercentage,
        availableContentModes: availableContentModes,
        contentMode: contentModeBinding,
        showsResult: item.isPending ? nil : stateModel.showsResult(for: item.id),
        onToggleResult: {
          setResultVisibility(!stateModel.showsResult(for: item.id))
        },
        isSidePanelVisible: shellModel.sidePanelVisible,
        onToggleSidePanel: shellModel.toggleSidePanel,
        actionsMenu: { dismiss in
          SessionActionsMenu(
            session: session,
            providerKind: providerKind,
            isPending: item.isPending,
            viewModel: viewModel,
            quickAccessViewModel: quickAccessViewModel,
            onDismiss: dismiss,
            onViewTranscript: openTranscript,
            onRename: { showingNameSheet = true },
            onAddFiles: { showingFilePicker = true },
            onFork: { onFork(session, providerKind) },
            onCreatePullRequest: hubProvider?.pullRequestPublication == nil ? nil : createPullRequest
          )
        })
      if showsClaudeThemeHint {
        ClaudeThemeHintBanner()
      }
      SessionSubagentsSection(
        session: session,
        providerKind: providerKind,
        refreshTrigger: state?.lastActivityAt,
        service: hubProvider?.subagentDiscoveryService,
        reader: hubProvider?.chatTranscriptReader ?? ChatTranscriptReader()
      )
      HStack(spacing: 0) {
        // Stays mounted while the side panel is expanded (hidden, zero width),
        // so the terminal view is not torn down.
        let hidesContent = shellModel.sidePanelVisible && isSidePanelExpanded
        // Only conceal the content when the Result view will actually render.
        // If hubProvider is nil the overlay cannot appear, so the terminal stays visible.
        let showingResult = stateModel.showsResult(for: item.id) && hubProvider != nil
        ZStack {
          contentArea
            .environment(\.isTerminalConcealed, showingResult || hidesContent)
            .opacity(showingResult ? 0 : 1)
            .allowsHitTesting(!showingResult)
            .accessibilityHidden(showingResult)
          if showingResult, let hubProvider {
            SessionResultView(session: session, provider: providerKind, agentHub: hubProvider,
              onTerminal: { contentModeBinding.wrappedValue = .terminal },
              onFiles: { contentModeBinding.wrappedValue = .editor },
              onChecks: openGitHubPanel)
          }
        }
          .frame(width: hidesContent ? 0 : nil)
          .frame(maxWidth: hidesContent ? 0 : .infinity)
          .opacity(hidesContent ? 0 : 1)
          .allowsHitTesting(!hidesContent)
          .accessibilityHidden(hidesContent)
          .clipped()
        if shellModel.sidePanelVisible {
          sidePanel
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    .modifier(
      SessionCardEffects(
        session: session,
        state: state,
        providerKind: providerKind,
        viewModel: viewModel,
        terminalKey: terminalKey,
        quickAccessViewModel: quickAccessViewModel,
        linkedPullRequests: linkedPullRequests,
        isPrimarySession: true,
        isChatVisible: effectiveContentMode == .chat,
        liveTerminalStatus: $liveTerminalStatus,
        contentMode: contentModeBinding,
        isDragging: $isDragging
      )
    )
    .overlay {
      if isDragging {
        RoundedRectangle(cornerRadius: DesignTokens.Radius.container)
          .strokeBorder(Color.wbAccent, lineWidth: 2)
          .allowsHitTesting(false)
      }
    }
    .onChange(of: autoOpenCandidate?.key) { _, _ in
      openAutoSidePanelIfNeeded()
    }
    .task(id: session.id) {
      // Codex sessions only stream while live monitoring runs for them.
      if providerKind == .codex, !item.isPending {
        viewModel.ensureLiveMonitoring(sessionId: session.id)
      }
      guard providerKind == .claude, AppleShellLaunchFlag.isEnabled else { return }
      claudeTheme = await ClaudeTUIThemeReader().currentTheme()
    }
    .task(id: threadRefresh) { [threadRefresh] in
      guard !item.isPending, let store = hubProvider?.metadataStore else { return }
      await loadOrchestratorThreads(from: store, requestID: threadRefresh)
    }
    .sheet(isPresented: $showingNameSheet) {
      NameSessionSheet(
        session: session,
        currentName: viewModel.sessionCustomNames[session.id],
        onSave: { name in viewModel.setCustomName(name, for: session) },
        onDismiss: { showingNameSheet = false }
      )
    }
    .sheet(item: $commitReview) { review in
      CommitChangesSheet(model: review) {
        Task {
          await viewModel.ensureLocalDiffSummary(for: review.projectPath, forceRefresh: true)
          await viewModel.ensureDiffAvailability(for: review.projectPath, forceRefresh: true)
        }
      }
    }
    .sheet(item: $pullRequestReview, onDismiss: {
      guard reviewCommitOnDismiss else { return }
      reviewCommitOnDismiss = false
      commitChanges()
    }) { review in
      PullRequestReviewSheet(model: review, observationSnapshot: hubProvider?.sessionAttentionModel.snapshots[item.id]) {
        reviewCommitOnDismiss = true
      }
    }
    .onDisappear {
      commitReview?.invalidate()
      pullRequestReview?.invalidate()
    }
    .onChange(of: session.projectPath) { _, _ in
      commitReview?.invalidate()
      pullRequestReview?.invalidate()
    }
    .onChange(of: session.branchName) { _, _ in pullRequestReview?.invalidate() }
    .modalPanel(
      item: $gitHubPopOut,
      title: "GitHub",
      autosaveName: "com.agenthub.panel.github"
    ) { popOut in
      GitHubPanelView(
        projectPath: popOut.projectPath,
        branchName: popOut.session.branchName,
        linkedPullRequests: popOut.linkedPullRequests,
        onDismiss: { gitHubPopOut = nil },
        isEmbedded: false,
        session: popOut.session,
        viewModel: popOut.viewModel,
        onSendToSession: { prompt, sess in viewModel.showTerminalWithPrompt(for: sess, prompt: prompt) }
      )
      .onDisappear { popOut.viewModel.stopObserving() }
    }
    .fileImporter(
      isPresented: $showingFilePicker,
      allowedContentTypes: [.image, .pdf, .plainText, .data],
      allowsMultipleSelection: true
    ) { result in
      guard case .success(let urls) = result else { return }
      for url in urls {
        let path = url.path
        viewModel.typeToTerminal(forKey: terminalKey, text: (path.contains(" ") ? "\"\(path)\"" : path) + " ")
      }
    }
  }

  private var showsClaudeThemeHint: Bool {
    ClaudeTUIThemeHint.shouldShow(
      claudeTheme: claudeTheme,
      providerKind: providerKind,
      isDarkTerminal: isDark,
      followsWorkbenchPalette: AppleShellLaunchFlag.isEnabled
    ) && effectiveContentMode == .terminal
  }

  // MARK: - Content

  private var contentArea: some View {
    MonitoringCardContentArea(
      session: session,
      state: state,
      providerKind: providerKind,
      viewModel: viewModel,
      hubProvider: hubProvider,
      terminalKey: terminalKey,
      cliConfiguration: viewModel.cliConfiguration(for: providerKind),
      initialPrompt: pending?.initialPrompt ?? viewModel.pendingPrompt(for: session.id),
      initialInputText: pending?.initialInputText,
      launchContext: pending?.launchContext,
      dangerouslySkipPermissions: pending?.dangerouslySkipPermissions ?? false,
      permissionModePlan: pending?.permissionModePlan ?? false,
      worktreeName: pending?.worktreeName,
      mode: effectiveContentMode,
      contentMode: contentModeBinding,
      selectedEditorFilePath: selectedEditorFilePath,
      editorProjectPath: editorState.projectPath,
      editorNavigationRequest: editorState.navigationRequest,
      isPrimarySession: true,
      liveTerminalStatus: liveTerminalStatus,
      onTerminalInteraction: nil,
      onRequestShowEditor: {
        stateModel.setContentMode(.editor, for: item.id, defaultProjectPath: session.projectPath)
      },
      onInlineRequestSubmit: { prompt, sess in viewModel.showTerminalWithPrompt(for: sess, prompt: prompt) },
      chatBackground: Color.wbSurfaceContent
    )
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(Color.wbSurfaceTerminal)
    .overlay {
      // Over the terminal, never beside it: the PTY keeps its size (P7).
      if effectiveContentMode == .terminal, !item.isPending {
        SessionApprovalBannerOverlay(sessionId: session.id, terminalKey: terminalKey, viewModel: viewModel)
      }
    }
  }

  // MARK: - Side panel

  private var autoOpenCandidate: MonitoringAutoOpenSidePanelCandidate? {
    guard !item.isPending else { return nil }
    return stateModel.autoOpen.candidate(
      for: MonitoringAutoOpenSidePanelItem(
        itemID: item.id, providerKind: providerKind, session: session, state: state))
  }

  /// Edits and Plan open by themselves when the agent produces them (legacy
  /// rules, `SidePanelAutoOpenTracker`), showing the side panel if hidden.
  private func openAutoSidePanelIfNeeded() {
    guard threadSnapshot == nil || stateModel.showsOrchestratorEvidence(for: item.id),
      let candidate = autoOpenCandidate else { return }
    let shown = shellModel.sidePanelVisible ? segmentBinding.wrappedValue : nil
    guard let segment = stateModel.autoOpen.decide(candidate, shownSegment: shown) else { return }
    stateModel.setSidePanelSegment(segment, for: item.id)
    if !shellModel.sidePanelVisible { shellModel.toggleSidePanel() }
  }

  private func loadOrchestratorThreads(from store: any OrchestratorThreadSnapshotReading, requestID: UUID) async {
    guard !Task.isCancelled, threadRefresh == requestID else { return }
    do {
      let provider: AgentProviderID = providerKind == .claude ? .claude : .codex
      let identity = try OrchestratorSessionIdentity(provider: provider, sessionID: session.id)
      let snapshot = try await store.orchestratorThreadSnapshot(for: identity)
      guard !Task.isCancelled, threadRefresh == requestID else { return }
      threadSnapshot = snapshot
      threadRefreshFailed = false
    } catch {
      guard !Task.isCancelled, threadRefresh == requestID else { return }
      threadRefreshFailed = true
    }
  }

  private var orchestratorEvidenceBinding: Binding<Bool> {
    Binding(
      get: { stateModel.showsOrchestratorEvidence(for: item.id) },
      set: { stateModel.setShowsOrchestratorEvidence($0, for: item.id) })
  }

  private var sidePanelAvailability: SidePanelAvailability {
    let capabilities = viewModel.projectCapabilities(for: session.projectPath)
    return SidePanelAvailability(
      diffDisplayMode: diffDisplayMode,
      hasStorybook: capabilities?.hasStorybook == true,
      showsWebPreview: WebPreviewCandidateVisibility.shouldShow(
        candidateStatus: viewModel.webPreviewCandidateStatus(for: session.projectPath),
        detectedLocalhostURL: state?.detectedLocalhostURL
      ),
      queuedPreviewContextCount: viewModel.queuedWebPreviewContextStore.count(for: session.id),
      mcpAppCount: viewModel.mcpAppDisplayItems(for: session, state: state).count,
      measurementCount: viewModel.measurements(for: session).count,
      studioArtifactCount: viewModel.studioArtifacts(for: session).count,
      artifactCount: providerKind == .claude ? (state?.detectedArtifacts.count ?? 0) : 0,
      hasMermaidContent: state?.hasMermaidContent == true,
      isXcodeProject: capabilities?.isXcodeProject == true,
      hasPendingCodeChange: state?.pendingToolUse?.isCodeChangeTool == true
    )
  }

  private var segmentBinding: Binding<SidePanelSegment> {
    Binding(
      get: {
        SidePanelSegments.coerced(stateModel.sidePanelSegment(for: item.id), availability: sidePanelAvailability)
      },
      set: { segment in
        if segment == .storybook {
          Task {
            await DevServerManager.shared.startStorybookServer(for: session.id, projectPath: session.projectPath)
          }
        }
        stateModel.setSidePanelSegment(segment, for: item.id)
      }
    )
  }

  @ViewBuilder
  private var sidePanel: some View {
    let panel = SessionSidePanel(
      segment: segmentBinding,
      availability: sidePanelAvailability,
      diffSummary: viewModel.localDiffSummary(for: session.projectPath),
      onCommit: item.isPending ? nil : commitChanges
    ) {
      sidePanelBody
    }
    if isSidePanelExpanded {
      panel.frame(maxWidth: .infinity)
    } else {
      // Fixed bounds, no geometry (`SessionDetailLayout`).
      ResizablePanelContainer(
        side: .trailing,
        minWidth: SessionDetailLayout.sidePanelMinWidth,
        maxWidth: SessionDetailLayout.sidePanelMaxWidth,
        defaultWidth: DesignTokens.Width.sidePanel,
        userDefaultsKey: AgentHubDefaults.sidePanelWidth
      ) {
        // Contents only: the container takes its width at once.
        Group {
          if let threadSnapshot, let hubProvider {
            VStack(spacing: 0) {
              Picker("Orchestrator side panel", selection: orchestratorEvidenceBinding) {
                Text("Threads").tag(false)
                Text("Evidence").tag(true)
              }
              .pickerStyle(.segmented)
              .labelsHidden()
              .padding(DesignTokens.Spacing.sm)
              Divider()
              if orchestratorEvidenceBinding.wrappedValue {
                panel
              } else {
                OrchestratorThreadsPane(snapshot: threadSnapshot, agentHub: hubProvider,
                  refreshFailed: threadRefreshFailed, refresh: { threadRefresh = UUID() })
              }
            }
            .background(Color.wbSurfaceContent)
          } else {
            panel
          }
        }
        .wbPanelEntrance(
          animates: shellModel.sidePanelEntrance.isPending,
          onAppearConsume: { shellModel.sidePanelEntrance.consume() }
        )
      }
      .overlay(alignment: .leading) {
        Rectangle().fill(Color.wbBorderHairline).frame(width: 1).allowsHitTesting(false)
      }
    }
  }

  @ViewBuilder
  private var sidePanelBody: some View {
    let segment = segmentBinding.wrappedValue
    let diffModel = sidePanelDiffModels.model(projectPath: session.projectPath)
    if segment == .diff, !isSidePanelExpanded {
      // Compact diff at panel width; "Show full diff" expands to `GitDiffView`.
      SidePanelDiffView(
        model: diffModel,
        refreshKey: SidePanelDiffRefreshKey(
          summary: viewModel.localDiffSummary(for: session.projectPath),
          lastActivity: state?.lastActivityAt
        ),
        onShowFullDiff: { isSidePanelExpanded = true }
      )
      .id("\(item.id)|\(segment.rawValue)")
    } else if let content = sidePanelContent(for: segment) {
      SidePanelContentView(
        content: content,
        providerKind: providerKind,
        viewModel: viewModel,
        onDismiss: {
          // The expanded full diff closes back to the compact diff.
          if segment == .diff, isSidePanelExpanded {
            isSidePanelExpanded = false
            return
          }
          isSidePanelExpanded = false
          if shellModel.sidePanelVisible { shellModel.toggleSidePanel() }
        },
        onShowTerminalWithPrompt: { prompt, sess in
          contentModeBinding.wrappedValue = .terminal
          viewModel.showTerminalWithPrompt(for: sess, prompt: prompt)
        },
        onGitHubPopOut: { panelViewModel, popSession, projectPath, links in
          gitHubPopOut = SessionGitHubPopOut(
            session: popSession, projectPath: projectPath, linkedPullRequests: links, viewModel: panelViewModel)
        },
        isExpanded: isSidePanelExpanded,
        onToggleExpanded: { isSidePanelExpanded.toggle() },
        onCollapseExpandedAfterSend: { isSidePanelExpanded = false },
        openEditorFilePath: editorState.selectedFilePath,
        // The full diff opens on the compact diff's mode and file.
        diffInitialMode: segment == .diff ? diffModel.loadedMode : nil,
        diffInitialSelectedPath: segment == .diff ? diffModel.selectedPath : nil
      )
      .id("\(item.id)|\(segment.rawValue)")
    } else {
      WBEmptyState(
        systemImage: "checklist",
        title: "No plan yet",
        description: "The plan shows here when the agent writes one."
      )
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
  }

  /// Maps a segment to the legacy panel content. Nil only for Plan without a plan.
  private func sidePanelContent(for segment: SidePanelSegment) -> SidePanelContent? {
    switch segment {
    case .diff:
      return .diff(sessionId: session.id, session: session, projectPath: session.projectPath)
    case .plan:
      guard let planState = state.flatMap({ PlanState.from(activities: $0.recentActivities) }) else {
        return nil
      }
      return .plan(sessionId: session.id, session: session, planState: planState)
    case .edits:
      return .edits(sessionId: session.id, session: session)
    case .storybook:
      return .webPreview(sessionId: session.id, session: session, projectPath: session.projectPath, mode: .storybook)
    case .preview:
      return .webPreview(sessionId: session.id, session: session, projectPath: session.projectPath, mode: .app)
    case .mcpApps:
      return .mcpApp(sessionId: session.id, session: session, projectPath: session.projectPath)
    case .measurements:
      return .measurements(sessionId: session.id, session: session)
    case .studio:
      return .studio(sessionId: session.id, session: session)
    case .artifact:
      return .claudeArtifact(sessionId: session.id, session: session)
    case .diagram:
      return .mermaid(sessionId: session.id, session: session)
    case .simulator:
      return .simulator(sessionId: session.id, session: session, projectPath: session.projectPath)
    case .gitHub:
      return .gitHub(
        sessionId: session.id, session: session, projectPath: session.projectPath,
        linkedPullRequests: linkedPullRequests)
    }
  }

  // MARK: - Actions

  private func openTranscript() {
    actionCoordinator?.openSessionFile(for: session, viewModel: viewModel)
  }

  private func commitChanges() {
    guard commitReview == nil, let service = hubProvider?.commitChangesService else { return }
    commitReview = CommitChangesReviewModel(
      sessionID: session.id, providerID: providerKind.rawValue,
      projectPath: session.projectPath, service: service)
  }

  private func createPullRequest() {
    guard pullRequestReview == nil, let service = hubProvider?.pullRequestPublication else { return }
    pullRequestReview = CreatePullRequestAction(
      session: session, provider: providerKind, title: viewModel.displayName(for: session),
      origin: viewModel.sessionOrigins[session.id], service: service,
      observation: hubProvider?.gitHubPRObservationService,
      target: .session(projectPath: session.projectPath, branchName: session.branchName,
                       linkedPullRequests: linkedPullRequests))
  }
}

/// Width budget of the session detail. Must fit the shell's minimum window
/// with the sidebar: 288 + 8 + content minimum + side panel minimum ≤ 900
/// (checked by `SessionDetailStateModelTests`). The panel's drag maximum is a user
/// choice and may squeeze the content at the smallest window.
enum SessionDetailLayout {
  static let contentMinWidth: CGFloat = 260
  static let sidePanelMinWidth: CGFloat = 320
  static let sidePanelMaxWidth: CGFloat = 520

  static var minimumWidth: CGFloat { contentMinWidth + sidePanelMinWidth }
}

private struct SessionGitHubPopOut: Identifiable {
  let id = UUID()
  let session: CLISession
  let projectPath: String
  let linkedPullRequests: [GitHubPullRequestURLReference]
  let viewModel: GitHubViewModel
}

/// One quiet line under the header when Claude's TUI theme is dark on a light terminal.
private struct ClaudeThemeHintBanner: View {
  var body: some View {
    HStack(spacing: DesignTokens.Spacing.sm) {
      Image(systemName: "circle.lefthalf.filled")
        .font(.system(size: 11))
        .foregroundStyle(Color.wbTextSecondary)
      Text(ClaudeTUIThemeHint.message)
        .wbText(.callout)
        .foregroundStyle(Color.wbTextSecondary)
        .lineLimit(1)
        .truncationMode(.tail)
      Spacer(minLength: 0)
    }
    .padding(.horizontal, DesignTokens.Spacing.xl)
    .frame(height: 28)
    .background(Color.wbSurfaceField)
    .accessibilityElement(children: .combine)
  }
}


struct SessionVisibleReadTarget: Equatable {
  let cursor: SessionReadCursor
  let workspaceID: String?
}

enum SessionReadVisibility {
  static func isActive(scenePhase: ScenePhase, controlActiveState: ControlActiveState) -> Bool {
    scenePhase == .active && controlActiveState == .key
  }

  @MainActor
  static func acknowledge(
    _ cursor: SessionReadCursor, model: SessionReadCursorModel,
    beforeAcknowledging: @MainActor (Date?) -> Void = { _ in },
    current: @MainActor () -> SessionReadCursor?,
    sleep: @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
  ) async {
    await model.load()
    guard !Task.isCancelled, current() == cursor else { return }
    beforeAcknowledging(model.lastSeenActivity(for: cursor.key))
    for attempt in 0..<5 {
      guard !Task.isCancelled, current() == cursor else { return }
      if await model.acknowledge(
        provider: cursor.provider, sessionID: cursor.sessionID, activity: cursor.activity)
      {
        return
      }
      guard attempt < 4 else { return }
      do { try await sleep(.seconds(1 << attempt)) } catch { return }
    }
  }

  static func activeLinkedSession(_ snapshot: TerminalWorkspaceSnapshot) -> TerminalWorkspaceLinkedSessionSnapshot? {
    guard snapshot.panels.indices.contains(snapshot.activePanelIndex) else { return nil }
    let panel = snapshot.panels[snapshot.activePanelIndex]
    guard panel.tabs.indices.contains(panel.activeTabIndex) else { return nil }
    return panel.tabs[panel.activeTabIndex].linkedSession
  }
}
