import SwiftUI

@MainActor
struct JiraQueuePreviewSheet: View {
  private enum LoadState {
    case loading
    case loaded(JiraQueuePreview)
    case failed(String)
  }

  let scope: JiraQueuePreviewScope
  let load: @MainActor (JiraQueuePreviewScope) async throws -> JiraQueuePreview

  @Environment(\.dismiss) private var dismiss
  @State private var state = LoadState.loading
  @State private var reload = 0

  var body: some View {
    VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
      Text("My Jira queue").font(.title2).accessibilityAddTraits(.isHeader)
      Text("\(scope.board.name) · \(scope.sprint.name) · \(scope.column)")
        .foregroundStyle(.secondary)
      Text("\(scope.account.email) · \(scope.account.site)")
        .font(.caption).foregroundStyle(.secondary)
      content
        .frame(maxWidth: .infinity, minHeight: 200, maxHeight: 340, alignment: .topLeading)
      HStack {
        Spacer()
        Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
      }
    }
    .padding(DesignTokens.Spacing.lg)
    .frame(minWidth: 420, idealWidth: 500)
    .task(id: reload) { await refresh() }
  }

  @ViewBuilder
  private var content: some View {
    switch state {
    case .loaded(let preview):
      if preview.isLimited {
        Text("Only the first \(JiraQueuePreview.ticketLimit) Jira matches were checked.").font(.callout)
      }
      if preview.tickets.isEmpty {
        Text("No matching tickets assigned to you were found.").foregroundStyle(.secondary)
      } else {
        List(preview.tickets, id: \.key) { ticket in
          VStack(alignment: .leading) {
            Text(ticket.key).font(.caption).foregroundStyle(.secondary)
            Text(ticket.summary)
          }
          .accessibilityElement(children: .combine)
        }
      }
    case .failed(let message):
      Text(message)
      Button("Retry") { reload += 1 }
    case .loading:
      ProgressView("Checking the selected sprint…")
    }
  }

  private func refresh() async {
    state = .loading
    do {
      let result = try await load(scope)
      try Task.checkCancellation()
      state = .loaded(result)
    } catch is CancellationError {
      return
    } catch {
      guard !Task.isCancelled else { return }
      state = .failed((error as? JiraQueuePreviewError)?.localizedDescription
        ?? "Unable to read the Jira queue. Check your connection and Jira access.")
    }
  }
}
