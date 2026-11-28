import AgentHubGitDiff
import SwiftUI

struct SessionResultSourceReviewView: View {
  let session: CLISession
  let provider: SessionProviderKind
  let library: SessionResultLibrary
  let key: SessionResultSourceReviewKey
  @State private var model: SessionResultSourceReviewModel
  @State private var showingFullDiff = false

  init(session: CLISession, result: SessionResult, library: SessionResultLibrary) {
    self.session = session
    provider = result.provider
    self.library = library
    key = SessionResultSourceReviewKey(resultID: result.id, projectPath: session.projectPath)
    _model = State(initialValue: SessionResultSourceReviewModel(projectPath: session.projectPath))
  }

  var body: some View {
    let review = library.sourceReview(for: key)
    VStack(alignment: .leading, spacing: 10) {
      Divider()
      Text("Changes since last look").font(.headline).accessibilityAddTraits(.isHeader)
      Text("Visual before/after is unavailable because no matched viewport snapshots are saved.")
        .font(.caption).foregroundStyle(.secondary)
      if let baseline = review.baseline {
        Text("Last look · \(baseline.commit.prefix(12)) · \(baseline.capturedAt.formatted())")
          .font(.callout).textSelection(.enabled)
          .help(baseline.commit)
      } else {
        Text("Set a clean commit as your baseline. Last look and viewed files are kept until Workbench quits.")
          .font(.caption).foregroundStyle(.secondary)
      }
      actions(baseline: review.baseline)
      switch model.state {
      case .idle:
        EmptyView()
      case .loading:
        ProgressView("Checking the checkout…").controlSize(.small)
      case .unavailable(let message):
        Label(message, systemImage: "exclamationmark.triangle").font(.callout)
      case .compared(let comparison) where comparison.baseline == review.baseline:
        comparisonContent(comparison, review: review)
      case .compared:
        Text("Last look changed. Compare again for the updated baseline.").font(.caption)
      }
    }
    .sheet(isPresented: $showingFullDiff) {
      GitDiffView(session: session, projectPath: session.projectPath, onDismiss: { showingFullDiff = false },
        providerKind: provider)
        .frame(minWidth: 700, minHeight: 500)
    }
  }

  @ViewBuilder private func actions(baseline: SessionResultSourceBaseline?) -> some View {
    if let baseline {
      Button("Compare source commits") {
        Task { await model.compare(to: baseline) }
      }
      .disabled(model.state == .loading)
    }
    Button(baseline == nil ? "Set last look" : "Update last look") {
      Task {
        if let updated = await model.markLastLook(), library.sourceReview(for: key).baseline == baseline {
          library.markLastLook(updated, for: key)
        }
      }
    }
    .disabled(model.state == .loading)
    Button("Open full checkout diff") { showingFullDiff = true }
  }

  @ViewBuilder private func comparisonContent(
    _ comparison: SessionResultSourceComparison, review: SessionResultSourceReview
  ) -> some View {
    Text("Compared commit · \(comparison.commits.after.prefix(12))")
      .font(.callout).textSelection(.enabled)
      .help(comparison.commits.after)
    if comparison.files.isEmpty {
      Text("No file differences between the compared commits.").font(.callout)
    } else {
      let viewed = comparison.files.filter { review.isViewed($0, in: comparison) }.count
      Text("\(comparison.files.count) changed · \(viewed) viewed")
        .font(.caption).foregroundStyle(.secondary)
      Picker("Changed file", selection: $model.selectedFileID) {
        ForEach(comparison.files) { file in
          Text(review.isViewed(file, in: comparison) ? "\(file.relativePath) (Viewed)" : file.relativePath)
            .lineLimit(1).truncationMode(.middle)
            .tag(Optional(file.id))
        }
      }
      if let file = comparison.files.first(where: { $0.id == model.selectedFileID }) {
        Text("\(file.status.rawValue.capitalized) · +\(file.additions) −\(file.deletions)").font(.caption)
        Toggle("Viewed", isOn: Binding(
          get: { library.sourceReview(for: key).isViewed(file, in: comparison) },
          set: { library.setSourceFileViewed($0, file: file, in: comparison, for: key) }))
          .accessibilityLabel("Viewed \(file.relativePath)")
        SidePanelFileDiffBody(state: model.patchState(for: file), onShowFullDiff: nil)
          .task(id: file.id) { await model.loadPatch(for: file, in: comparison) }
      }
    }
  }
}
