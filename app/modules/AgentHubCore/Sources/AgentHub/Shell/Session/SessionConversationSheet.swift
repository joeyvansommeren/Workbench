import SwiftUI

/// Shows the session conversation using the same native text as the Chat view.
struct SessionConversationSheet: View {
  let request: SessionConversationRequest
  let reader: any ChatTranscriptReading
  let onDismiss: () -> Void

  var body: some View {
    VStack(spacing: 0) {
      HStack(alignment: .top, spacing: DesignTokens.Spacing.md) {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
          Text("Session transcript")
            .font(.headline)
            .accessibilityAddTraits(.isHeader)
          Text(request.target.name)
            .font(.subheadline)
            .foregroundStyle(.secondary)
        }
        Spacer()
        Button("Close", role: .cancel, action: onDismiss)
          .keyboardShortcut(.cancelAction)
      }
      .padding(DesignTokens.Spacing.lg)
      Divider()
      ChatTranscriptView(
        transcriptPath: request.path,
        providerKind: request.target.providerKind,
        reader: reader,
        onSend: nil,
        target: request.target
      )
    }
    .frame(minWidth: 360, idealWidth: 720, minHeight: 300, idealHeight: 560)
  }
}
