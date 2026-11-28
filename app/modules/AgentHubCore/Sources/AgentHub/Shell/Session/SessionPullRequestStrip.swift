import SwiftUI

struct SessionPullRequestStrip: View {
  let pullRequest: SessionPullRequestPresentation?
  let suggestion: SessionPublicationSuggestion?
  let onPublicationAction: () -> Void

  var body: some View {
    ViewThatFits(in: .horizontal) {
      HStack(spacing: DesignTokens.Spacing.sm) { contents }
        .fixedSize()
      VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) { contents }
    }
  }

  @ViewBuilder private var contents: some View {
    if let pullRequest {
      HStack(spacing: DesignTokens.Spacing.xs) {
        Text(pullRequest.title)
          .foregroundStyle(Color.wbTextPrimary)
        Text("·").accessibilityHidden(true)
        Text(pullRequest.checksLabel)
      }
      .wbText(.callout)
      .foregroundStyle(Color.wbTextSecondary)
      .accessibilityElement(children: .combine)
      .accessibilityIdentifier("session.pullRequestStatus")

      if let destination = pullRequest.destination {
        Link(destination: destination) {
          Label(pullRequest.linkTitle, systemImage: "arrow.up.right")
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .accessibilityHint("Opens this pull request in your browser")
        .accessibilityIdentifier("session.pullRequestLink")
      }
    }
    if let suggestion, suggestion != .open || pullRequest?.destination == nil {
      SessionPublicationButton(suggestion: suggestion, action: onPublicationAction)
    }
  }
}
