import SwiftUI

struct SessionResultFeedbackSheet: View {
  @Environment(\.dismiss) private var dismiss
  let review: SessionResultFeedbackReview
  let onCopy: (String) -> String?
  @State private var items: [SessionResultFeedbackItem]
  @State private var reference = ""
  @State private var feedback = ""
  @State private var copyError: String?

  init(review: SessionResultFeedbackReview, onCopy: @escaping (String) -> String?) {
    self.review = review
    self.onCopy = onCopy
    _items = State(initialValue: review.initialItem.map { [$0] } ?? [])
  }

  var body: some View {
    let message = review.context.message(for: items)
    VStack(spacing: 0) {
      Text("Review result feedback").font(.title2).padding()
        .accessibilityAddTraits(.isHeader)
      Form {
        Section("Add feedback") {
          TextField("Reference (optional)", text: $reference, prompt: Text("Text, screen, component or file and line"))
          TextField("Feedback", text: $feedback, axis: .vertical).lineLimit(2...5)
          Button("Add feedback", action: addFeedback).disabled(!hasPendingFeedback)
        }
        if let message {
          Section("Message to copy") {
            Text(message).textSelection(.enabled)
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
              Button("Remove entry \(index + 1)") { items.removeAll { $0.id == item.id } }
            }
          }
        }
      }
      .formStyle(.grouped)
      if let copyError {
        Label(copyError, systemImage: "exclamationmark.triangle")
          .foregroundStyle(.orange)
          .padding(.horizontal)
      }
      HStack {
        Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
        Spacer()
        Button("Copy feedback") {
          guard let message, !hasPendingFeedback else { return }
          copyError = onCopy(message)
          if copyError == nil { dismiss() }
        }
        .keyboardShortcut(.return, modifiers: .command)
        .disabled(message == nil || hasPendingFeedback)
      }
      .padding()
    }
    .frame(width: 560, height: 500)
  }

  private var hasPendingFeedback: Bool {
    !feedback.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  private func addFeedback() {
    guard let item = SessionResultFeedbackItem(reference: reference, text: feedback) else { return }
    items.append(item)
    reference = ""
    feedback = ""
  }
}
