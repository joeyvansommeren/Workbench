import AgentHubSessionGraph
import AgentWorkflowCore
import SwiftUI

struct OrchestratorThreadsPane: View {
  let snapshot: OrchestratorThreadSnapshot
  let agentHub: AgentHubProvider
  let refreshFailed: Bool
  let refresh: () -> Void

  @State private var filter: OrchestratorThreadFilter = .all
  @State private var search = ""
  @State private var selectedThreadID: UUID?
  @FocusState private var focusedThreadID: UUID?

  private var threads: OrchestratorThreadsPresentation {
    OrchestratorThreadsPresentation(snapshot: snapshot) { thread in
      guard let target = target(for: thread) else { return (false, nil) }
      let model = sessions(for: target.provider)
      let monitor = model.monitorStates[target.session.id]
      guard let monitor, let cursor = SessionReadCursor.observed(provider: target.provider,
        sessionID: target.session.id, state: monitor)
      else { return (true, nil) }
      let unread = agentHub.sessionReadCursors.isUnread(provider: cursor.provider,
        sessionID: cursor.sessionID, activity: cursor.activity)
      let status = model.activeTerminals[target.session.id]?.confirmedProcessExitAt == nil ? monitor.status : .idle
      return (true, .init(status: status, unread: unread))
    }
  }

  var body: some View {
    let presentation = threads
    let group = presentation.groups.first { $0.rows.contains { $0.id == selectedThreadID } }
    let selection = group?.rows.first { $0.id == selectedThreadID }
    ZStack {
      list(presentation)
        .opacity(selection == nil ? 1 : 0)
        .allowsHitTesting(selection == nil)
        .accessibilityHidden(selection != nil)
      if let group, let selection { conversation(selection, ticketKey: group.ticketKey) }
    }
    .background(Color.wbSurfaceContent)
    .task { await agentHub.sessionReadCursors.load() }
  }

  private func list(_ presentation: OrchestratorThreadsPresentation) -> some View {
    VStack(alignment: .leading, spacing: 0) {
      filters(presentation).padding(DesignTokens.Spacing.md)
      Divider()
      let groups = presentation.matching(filter, search: search)
      if presentation.groups.isEmpty {
        ContentUnavailableView("No saved threads yet", systemImage: "bubble.left.and.bubble.right")
      } else if groups.isEmpty {
        ContentUnavailableView("No matching threads", systemImage: "bubble.left.and.bubble.right")
      } else {
        ScrollView {
          LazyVStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
            ForEach(groups) { group in
              VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                Text(group.ticketKey)
                  .font(WorkbenchTextStyle.headline.font())
                  .accessibilityAddTraits(.isHeader)
                ForEach(group.rows) { row in threadButton(row) }
              }
            }
          }
          .padding(DesignTokens.Spacing.md)
        }
      }
    }
  }

  private func filters(_ presentation: OrchestratorThreadsPresentation) -> some View {
    VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
      HStack {
        TextField("Search threads", text: $search)
        Button(action: refresh) { Image(systemName: "arrow.clockwise") }
          .help("Refresh saved threads")
          .accessibilityLabel("Refresh saved threads")
      }
      Picker("Thread status", selection: $filter) {
        ForEach(OrchestratorThreadFilter.allCases, id: \.self) { filter in
          Text("\(filter.rawValue) \(presentation.count(filter))").tag(filter)
        }
      }
      .pickerStyle(.segmented)
      .labelsHidden()
      if refreshFailed {
        Text("Could not refresh the saved threads.")
          .font(WorkbenchTextStyle.subheadline.font())
          .foregroundStyle(.secondary)
      }
    }
  }

  private func threadButton(_ row: OrchestratorThreadRowPresentation) -> some View {
    Button {
      selectedThreadID = row.id
    } label: {
      HStack(alignment: .top, spacing: DesignTokens.Spacing.sm) {
        VStack(alignment: .leading, spacing: 2) {
          Text("\(row.providerName) · \(row.roleName)")
          Text(row.stateLabel).foregroundStyle(.secondary)
          Text(row.requiredAction ?? row.ticketStateLabel).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        if row.observation?.unread == true {
          Image(systemName: "circle.fill").font(.system(size: 7))
            .foregroundStyle(Color.accentColor)
            .accessibilityLabel("Unread")
        }
      }
      .padding(.vertical, DesignTokens.Spacing.xs)
      .contentShape(Rectangle())
    }
    .buttonStyle(.bordered)
    .focused($focusedThreadID, equals: row.id)
  }

  private func conversation(_ row: OrchestratorThreadRowPresentation, ticketKey: String) -> some View {
    let target = target(for: row.thread)
    return VStack(spacing: 0) {
      HStack {
        Button("Back to threads", systemImage: "chevron.left") {
          selectedThreadID = nil
          focusedThreadID = row.id
        }
        Spacer()
        if target != nil {
          Button("Open session") { open(row.thread) }
        }
      }
      .padding(DesignTokens.Spacing.md)
      VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
        Text(ticketKey).font(WorkbenchTextStyle.headline.font()).accessibilityAddTraits(.isHeader)
        Text("\(row.providerName) · \(row.roleName)")
        if let target { Text(target.session.displayName) }
      }
      .font(WorkbenchTextStyle.subheadline.font())
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding([.horizontal, .bottom], DesignTokens.Spacing.md)
      Divider()
      if let target {
        ChatTranscriptView(transcriptPath: target.session.sessionFilePath, providerKind: target.provider,
          reader: agentHub.chatTranscriptReader, onSend: nil,
          target: ChatSessionTarget(name: target.session.displayName, providerKind: target.provider, scope: nil))
          .id(row.id)
      } else {
        ContentUnavailableView(row.stateLabel, systemImage: "bubble.left")
      }
    }
    .background(Color.wbSurfaceContent)
  }

  private func sessions(for provider: SessionProviderKind) -> CLISessionsViewModel {
    provider == .claude ? agentHub.claudeSessionsViewModel : agentHub.codexSessionsViewModel
  }

  private func target(for thread: OrchestratorThread) -> OrchestratorThreadSessionTarget? {
    OrchestratorThreadSessionTarget(binding: thread.session,
      lookup: { provider, id in sessions(for: provider).findSession(byId: id) },
      monitoredLookup: { provider, id in
        sessions(for: provider).monitoredCLISessions.first { $0.id.utf8.elementsEqual(id.utf8) }
      })
  }

  private func open(_ thread: OrchestratorThread) {
    guard let target = target(for: thread) else { return }
    agentHub.globalSessionSelectionRouter.select(providerKind: target.provider,
      sessionId: target.session.id, projectPath: target.session.projectPath, session: target.session)
  }
}
