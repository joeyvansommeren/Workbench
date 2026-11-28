//
//  ShellOverlays.swift
//  AgentHub
//
//  The new shell's palette, shortcut guide, and New session sheet.
//  Per window, like the rest of the shell state.
//

import SwiftUI

/// Per-window palette and shortcut guide state. The New session request
/// lives on the window's `SessionsActionCoordinator`, so any view with
/// `ShellSessionActions` can ask for the sheet.
@MainActor
@Observable
final class ShellOverlayModel {
  private(set) var isPaletteOpen = false
  private(set) var recentEntryIDs: [String] = []
  var isShortcutSheetOpen = false

  func openPalette() {
    guard !isPaletteOpen else { return }
    isPaletteOpen = true
    MainThreadStallMonitor.breadcrumb("palette: open")
  }

  func closePalette() {
    guard isPaletteOpen else { return }
    isPaletteOpen = false
    MainThreadStallMonitor.breadcrumb("palette: close")
  }

  func togglePalette() {
    isPaletteOpen ? closePalette() : openPalette()
  }

  func showKeyboardShortcuts() {
    closePalette()
    isShortcutSheetOpen = true
  }

  func recordPick(_ entry: CommandPaletteEntry) {
    // The guide already has a fixed place in the Commands group.
    guard entry.target != .command(.keyboardShortcuts) else { return }
    recentEntryIDs.removeAll { $0 == entry.id }
    recentEntryIDs.insert(entry.id, at: 0)
    if recentEntryIDs.count > CommandPaletteEntries.recentLimit {
      recentEntryIDs.removeLast()
    }
  }
}

/// Presents the palette and the New session sheet over the shell, and runs
/// what the palette picks.
struct ShellOverlayHost: ViewModifier {
  let agentHub: AgentHubProvider
  let overlays: ShellOverlayModel
  let shellModel: WorkbenchShellModel
  @Bindable var coordinator: SessionsActionCoordinator
  let navigationModel: SessionNavigationModel
  let onNewSession: () -> Void
  let onResumeSessionByID: () -> Void
  let onNavigateAttention: (Bool) -> Void

  @Environment(\.openSettings) private var openSettings
  /// Set by "More options…"; presented once the sheet is gone (two sheets
  /// cannot show at once).
  @State private var legacyLauncherFollowUp: MultiSessionLaunchViewModel?
  @State private var launchGate = NewSessionNavigationGate()

  func body(content: Content) -> some View {
    content
      .overlay {
        ZStack(alignment: .top) {
          if overlays.isPaletteOpen {
            Color.wbSurfaceScrim
              .ignoresSafeArea()
              .onTapGesture { overlays.closePalette() }
              .transition(.opacity)
            WorkbenchCommandPalette(
              sessions: paletteSessions,
              pullRequests: palettePullRequests,
              recentEntryIDs: overlays.recentEntryIDs,
              onRun: run,
              onClose: { overlays.closePalette() }
            )
            .padding(.top, 104)
            // Opacity only, no scale (Joey's rule). A 120 ms fade in and out
            // softens the scrim without delaying typing: the field takes focus
            // on the first frame. Instant under Reduce Motion.
            .transition(.opacity)
          }
        }
        .animation(.wbAnimation(DesignTokens.Motion.fast), value: overlays.isPaletteOpen)
      }
      .sheet(item: $coordinator.newSessionSheetRequest, onDismiss: presentLegacyLauncherIfRequested) {
        request in
        NewSessionSheetContainer(
          model: request.model,
          onCancel: {
            launchGate.cancel(request.id)
            request.model.launchViewModel.cancelLaunch()
            coordinator.newSessionSheetRequest = nil
          },
          onMoreOptions: {
            request.model.applyToLaunchViewModel()
            legacyLauncherFollowUp = request.model.launchViewModel
            coordinator.newSessionSheetRequest = nil
          },
          onLaunchCancelled: { launchGate.cancel(request.id) },
          onSessionCreated: {
            guard launchGate.complete(request.id) else { return }
            shellModel.select(.sessions)
            coordinator.newSessionSheetRequest = nil
            coordinator.startSessionSheetContext = nil
          }
        )
        .wbRedrawsOnPaletteChange()
        .onAppear { launchGate.begin(request.id) }
        .interactiveDismissDisabled(request.model.launchViewModel.isLaunching)
      }
  }

  private func presentLegacyLauncherIfRequested() {
    guard let launchViewModel = legacyLauncherFollowUp else { return }
    legacyLauncherFollowUp = nil
    coordinator.startSessionSheetContext = StartSessionSheetContext(launchViewModel: launchViewModel)
  }

  // MARK: Palette inputs

  private var paletteSessions: [CommandPaletteSessionInput] {
    let claude = agentHub.claudeSessionsViewModel
    let codex = agentHub.codexSessionsViewModel
    return ShellSessionItems.items(claude: claude, codex: codex).map { item in
      let viewModel = item.providerKind == .claude ? claude : codex
      return CommandPaletteSessionInput(
        itemID: item.id,
        title: viewModel.displayName(for: item.session),
        branch: item.session.branchName ?? item.session.projectName,
        status: item.status,
        isPending: item.isPending
      )
    }
  }

  private var palettePullRequests: [CommandPalettePullRequestInput] {
    agentHub.gitHubReviewsViewModel.pullRequests.map {
      CommandPalettePullRequestInput(
        id: $0.id,
        title: $0.title,
        number: $0.number,
        repositoryName: $0.repositoryName,
        repositoryNameWithOwner: $0.repositoryNameWithOwner
      )
    }
  }

  // MARK: Running a pick

  private func run(_ entry: CommandPaletteEntry) {
    overlays.recordPick(entry)
    overlays.closePalette()
    // Next turn: let the palette leave before a sheet or Settings opens.
    DispatchQueue.main.async { perform(entry.target) }
  }

  private func perform(_ target: CommandPaletteTarget) {
    switch target {
    case .session(let itemID):
      shellModel.select(.sessions)
      navigationModel.selectSession(itemID)
      navigationModel.scrollToSessionId = itemID
    case .pullRequest(_, let nameWithOwner, let number):
      let parts = nameWithOwner.split(separator: "/", maxSplits: 1).map(String.init)
      if parts.count == 2 {
        agentHub.gitHubReviewsViewModel.focusPullRequest(owner: parts[0], repository: parts[1], number: number)
      }
      shellModel.select(.reviews)
    case .destination(let destination):
      shellModel.select(destination)
    case .command(let command):
      perform(command)
    }
  }

  private func perform(_ command: CommandPaletteCommand) {
    switch command {
    case .newSession: onNewSession()
    case .resumeSessionByID: onResumeSessionByID()
    case .keyboardShortcuts: overlays.showKeyboardShortcuts()
    case .nextAttention: onNavigateAttention(true)
    case .previousAttention: onNavigateAttention(false)
    case .toggleSidePanel: shellModel.toggleSidePanel()
    case .toggleSidebar: shellModel.toggleSidebar()
    case .openSettings: openSettings()
    case .switchAppearance:
      let next = WorkbenchAppearanceController.toggledAppearance(
        currentlyDark: WorkbenchAppearanceController.isShowingDark
      )
      MainThreadStallMonitor.breadcrumb("appearance: \(next.rawValue)")
      let window = NSApp.keyWindow
      // One window crossfade instead of a brightness cut (motion plan item 13).
      // The palette is still fading out here; a snapshot now would freeze
      // it into the crossfade, so wait until its exit is done.
      DispatchQueue.main.asyncAfter(deadline: .now() + Self.paletteExitDuration) {
        ThemeCrossfade.perform(in: window) {
          WorkbenchAppearanceController.selectAppearance(next)
        }
      }
    }
  }

  /// How long the palette's exit (`DesignTokens.Motion.fast`) runs; zero
  /// under Reduce Motion, where it does not animate.
  @MainActor static var paletteExitDuration: TimeInterval {
    guard Animation.wbAnimation(DesignTokens.Motion.fast) != nil else { return 0 }
    // Same spring as `Motion.fast`.
    return Spring(response: 0.12, dampingRatio: 1).settlingDuration
  }
}

/// Keeps the form visible until this request creates a terminal. Failed
/// preparation leaves both the destination and entered choices intact.
private struct NewSessionSheetContainer: View {
  let model: NewSessionSheetModel
  let onCancel: () -> Void
  let onMoreOptions: () -> Void
  let onLaunchCancelled: () -> Void
  let onSessionCreated: () -> Void

  var body: some View {
    NewSessionSheet(model: model, onCancel: onCancel, onMoreOptions: onMoreOptions)
      .onAppear {
        model.launchViewModel.waitsForCreatedSession = true
        model.launchViewModel.onSessionCreated = { _, _ in onSessionCreated() }
        model.launchViewModel.onLaunchPresentationCancelled = onLaunchCancelled
      }
  }
}
