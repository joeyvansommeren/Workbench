import SwiftUI

struct ShellKeyboardShortcuts: View {
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
      Text(CommandPaletteCommand.keyboardShortcuts.title)
        .wbText(.title2)
        .accessibilityAddTraits(.isHeader)

      List {
        Section("Navigate") {
          ForEach(ShellDestination.allCases, id: \.self) { destination in
            row(destination.title, destination.shortcut)
          }
          row("Search commands, sessions, and pull requests", .search)
          row("Refresh Reviews or the current ticket board", .refresh)
        }
        Section("Sessions") {
          row("New session", .newSession)
          row("Resume session by ID", .resumeSessionByID)
          row(CommandPaletteCommand.nextAttention.title, .nextAttention)
          row(CommandPaletteCommand.previousAttention.title, .previousAttention)
          row("Archive current session", .archiveCurrentSession)
        }
        Section("Window") {
          row("Toggle sidebar", .toggleSidebar)
          row("Toggle side panel", .toggleSidePanel)
          row("Open Settings", .openSettings)
          row(CommandPaletteCommand.keyboardShortcuts.title, .keyboardShortcuts)
        }
      }
      .listStyle(.inset)
      .accessibilityLabel("Workbench shortcuts")

      Button("Done") { dismiss() }
        .keyboardShortcut(.defaultAction)
        .frame(maxWidth: .infinity, alignment: .trailing)
    }
    .padding(DesignTokens.Spacing.lg)
    .frame(width: 480, height: 520)
    .onExitCommand { dismiss() }
  }

  private func row(_ title: String, _ shortcut: ShellShortcut) -> some View {
    HStack(spacing: DesignTokens.Spacing.md) {
      Text(title)
      Spacer(minLength: 0)
      KeyCaps(shortcut.keyCaps)
        .accessibilityHidden(true)
    }
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("\(title), \(shortcut.spokenKeys)")
  }
}
