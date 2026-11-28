//
//  WorkbenchShellView.swift
//  AgentHub
//
//  Root of the new (Apple prototype) window, shown when
//  `AgentHubDefaults.appleShellEnabled` is on at launch.
//
//  Three slots, each its own view so later phases replace only their slot:
//  - sidebar: `ShellSidebarContainer` (P5)
//  - toolbar: `ShellToolbar` (P12: destination tabs, search)
//  - detail:  `ShellDetailSlot` (P6 Sessions, P8 Reviews, P9 Jira and Linear)
//
//  Layout-loop rules (implementation plan, section 4): no split views, no
//  geometry-driven widths, and the sidebar collapses as a plain `HStack`
//  child. The frame ignores the top safe area so its layout never depends on
//  the title bar's inset (see `ShellFrame`).
//

import SwiftUI

public struct WorkbenchShellView: View {
  @Environment(\.agentHub) private var agentHub

  public init() {}

  public var body: some View {
    if let agentHub {
      ShellRoot(agentHub: agentHub)
    } else {
      ContentUnavailableView("Workbench provider not found", systemImage: "exclamationmark.triangle")
    }
  }
}

/// Owns the per-window state: the shell model, plus the Sessions navigation
/// model and action coordinator (never provider singletons).
private struct ShellRoot: View {
  let agentHub: AgentHubProvider

  @State private var shellModel = WorkbenchShellModel()
  @State private var sessionNavigationModel = SessionNavigationModel()
  @State private var sessionsActionCoordinator = SessionsActionCoordinator()
  @State private var sessionDetailState = SessionDetailStateModel()
  @State private var isResumingByID = false
  @State private var overlays = ShellOverlayModel()

  private var launchActions: WorkspaceLaunchActions {
    WorkspaceLaunchActions(agentHub: agentHub, showSessions: { shellModel.select(.sessions) })
  }

  private var sessionActions: ShellSessionActions {
    ShellSessionActions(
      agentHub: agentHub,
      coordinator: sessionsActionCoordinator,
      navigationModel: sessionNavigationModel
    )
  }

  var body: some View {
    @Bindable var overlays = overlays
    ShellFrame()
      // Keyed on the palette revision; the per-window models above live
      // outside the keyed subtree, so a palette switch keeps them.
      .wbRedrawsOnPaletteChange()
      // Outside the keyed subtree, so a palette switch keeps the window
      // listener and its observers.
      .shellWindowChrome(shellModel)
      .frame(minWidth: ShellLayout.windowMinWidth, minHeight: ShellLayout.windowMinHeight)
      .environment(shellModel)
      .environment(overlays)
      .environment(\.sessionNavigationModel, sessionNavigationModel)
      .environment(\.sessionsActionCoordinator, sessionsActionCoordinator)
      .environment(sessionDetailState)
      .modifier(
        SessionsPresentationModifier(
          coordinator: sessionsActionCoordinator,
          claudeViewModel: agentHub.claudeSessionsViewModel,
          codexViewModel: agentHub.codexSessionsViewModel,
          workspaceViewModel: agentHub.agentWorkspacesViewModel,
          navigationModel: sessionNavigationModel,
          intelligenceViewModel: agentHub.intelligenceViewModel,
          contextProfileService: agentHub.contextProfileService
        )
      )
      .modifier(SidebarCIFailureNotifications(agentHub: agentHub))
      .modifier(
        ShownSessionSync(
          stateModel: sessionDetailState,
          navigationModel: sessionNavigationModel,
          claude: agentHub.claudeSessionsViewModel,
          codex: agentHub.codexSessionsViewModel
        )
      )
      .modifier(
        ShellOverlayHost(
          agentHub: agentHub,
          overlays: overlays,
          shellModel: shellModel,
          coordinator: sessionsActionCoordinator,
          navigationModel: sessionNavigationModel,
          onNewSession: startNewSession,
          onResumeSessionByID: { isResumingByID = true },
          onNavigateAttention: navigateAttention
        )
      )
      .modifier(
        ShellRootEffects(
          agentHub: agentHub,
          launchActions: launchActions,
          navigationModel: sessionNavigationModel
        )
      )
      .onChange(of: shellModel.destination) { oldDestination, _ in
        // Sessions left the tree: drop its sheets, alerts and scroll targets.
        guard oldDestination == .sessions else { return }
        sessionsActionCoordinator.clearTransientPresentation()
        sessionNavigationModel.clearTransientNavigation()
      }
      .onReceive(
        NotificationCenter.default.publisher(for: AgentHubAppCommand.selectWorkspaceNotification)
      ) { notification in
        guard let section = AgentHubAppCommand.workspaceSection(from: notification) else { return }
        shellModel.select(legacySection: section)
      }
      .sheet(isPresented: $isResumingByID) {
        ResumeSessionByIDSheet(
          onResume: { id in await launchActions.resumeSession(id: id) },
          onDismiss: { isResumingByID = false }
        )
      }
      .sheet(isPresented: $overlays.isShortcutSheetOpen) {
        ShellKeyboardShortcuts()
          .wbRedrawsOnPaletteChange()
      }
      .focusedSceneValue(
        \.workbenchShell,
        ShellCommandTarget(
          model: shellModel,
          startNewSession: startNewSession,
          resumeSessionByID: { isResumingByID = true },
          togglePalette: { overlays.togglePalette() },
          archiveCurrentSession: { sessionActions.archiveCurrentSession() },
          navigateAttention: navigateAttention,
          showKeyboardShortcuts: { overlays.showKeyboardShortcuts() }
        )
      )
  }

  private func startNewSession() {
    sessionActions.startFocusedSession()
  }

  private func navigateAttention(forward: Bool) {
    overlays.closePalette()
    agentHub.sessionAttentionModel.openAdjacent(
      forward: forward, agentHub: agentHub, navigationModel: sessionNavigationModel,
      shellModel: shellModel, coordinator: sessionsActionCoordinator, detailState: sessionDetailState)
  }
}

/// Window-level work copied from `AgentHubOperationsView` (the legacy root
/// keeps its own copy): link resolved pending sessions to reviews and Jira,
/// load review associations, and watch for worktree launch requests.
///
/// Pending-session selection also lives here, not in the Sessions detail:
/// a launch from Sprint or Reviews sets `lastCreatedPendingId` before Sessions
/// mounts, so a detail-level `onChange` would never see it.
private struct ShellRootEffects: ViewModifier {
  let agentHub: AgentHubProvider
  let launchActions: WorkspaceLaunchActions
  let navigationModel: SessionNavigationModel

  private var claude: CLISessionsViewModel { agentHub.claudeSessionsViewModel }
  private var codex: CLISessionsViewModel { agentHub.codexSessionsViewModel }

  func body(content: Content) -> some View {
    content
      .onAppear {
        navigationModel.consumeCreatedPendingSession(provider: .claude, viewModel: claude)
        navigationModel.consumeCreatedPendingSession(provider: .codex, viewModel: codex)
      }
      .onChange(of: claude.lastCreatedPendingId) { _, _ in
        navigationModel.consumeCreatedPendingSession(provider: .claude, viewModel: claude)
      }
      .onChange(of: codex.lastCreatedPendingId) { _, _ in
        navigationModel.consumeCreatedPendingSession(provider: .codex, viewModel: codex)
      }
      .onChange(of: claude.resolvedPendingSessions) { _, resolutions in
        navigationModel.handleResolvedSessions(resolutions, provider: .claude, viewModel: claude)
      }
      .onChange(of: codex.resolvedPendingSessions) { _, resolutions in
        navigationModel.handleResolvedSessions(resolutions, provider: .codex, viewModel: codex)
      }
      .onChange(of: agentHub.claudeSessionsViewModel.resolvedPendingSessionHistory) { _, resolutions in
        launchActions.handleResolvedPendingSessions(resolutions, provider: .claude)
      }
      .onChange(of: agentHub.codexSessionsViewModel.resolvedPendingSessionHistory) { _, resolutions in
        launchActions.handleResolvedPendingSessions(resolutions, provider: .codex)
      }
      .task { await agentHub.gitHubReviewsViewModel.loadSessionAssociations() }
      .task {
        await agentHub.workflowDashboardViewModel.configureFinishArchiving(
          store: agentHub.metadataStore, observationService: agentHub.gitHubPRObservationService)
      }
      .task { agentHub.startWorktreeLaunchRequestMonitoring() }
      // Appearance (System / Light / Dark) is a new-shell setting; the legacy
      // root keeps following the system.
      .task { WorkbenchAppearanceController.applyStoredAppearance() }
  }
}

extension ShellFrame
where Sidebar == ShellSidebarContainer, Toolbar == ShellToolbar, Detail == ShellDetailSlot {
  /// The production frame with the three real slots.
  init() {
    self.init(
      sidebar: { ShellSidebarContainer() },
      toolbar: { ShellToolbar() },
      detail: { ShellDetailSlot() }
    )
  }
}

/// The window frame: `surfaceWindow` behind everything, the sidebar column,
/// and the main column (title row over the content panel). Generic over its
/// three slots so each phase swaps one slot and previews/tests can stub them.
///
/// The frame ignores the top safe area: it draws its own title band from
/// the window's top edge and never reads the inset, so a change of inset
/// (full screen) cannot feed back into the layout. The window has no
/// `NSToolbar` (Shell/README.md, "Title row clicks"); the sidebar toggle is
/// the `ShellWindowControls` overlay. Full screen and the title-bar metrics
/// come from `.shellWindowChrome(_:)`, applied by the window root.
struct ShellFrame<Sidebar: View, Toolbar: View, Detail: View>: View {
  @Environment(WorkbenchShellModel.self) private var shellModel
  @ViewBuilder let sidebar: Sidebar
  @ViewBuilder let toolbar: Toolbar
  @ViewBuilder let detail: Detail

  var body: some View {
    HStack(spacing: 0) {
      if shellModel.sidebarVisible {
        sidebar
          .transition(.move(edge: .leading).combined(with: .opacity))
      }
      VStack(spacing: 0) {
        toolbar
        ContentPanel(isSidebarVisible: shellModel.sidebarVisible) {
          VStack(spacing: 0) {
            NodeProcessGuardNotice()
            detail
          }
        }
        // The prototype's 8 pt gap between the title band and the panel.
        .padding(.top, DesignTokens.Inset.panel)
      }
    }
    .overlay(alignment: .topLeading) {
      ShellWindowControls()
    }
    .animation(.wbAnimation(DesignTokens.Motion.medium), value: shellModel.sidebarVisible)
    .ignoresSafeArea(.container, edges: .top)
    .background(Color.wbSurfaceWindow.ignoresSafeArea())
  }
}
