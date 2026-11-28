//
//  PullRequestDetailView.swift
//  AgentHub
//
//  The pull request detail of the new shell's Reviews view: a fixed-width
//  trailing panel next to the table (`.pr-detail` in the prototype). A header
//  bar (refresh, close), then the title, byline and state chips, "Review
//  with <agent>" and "Open on GitHub", the property card (Changes,
//  Reviewers, Ticket, Sessions), the checks list, the description and the
//  conversation. The panel body scrolls.
//

import AgentHubGitHub
import AppKit
import MarkdownUI
import SwiftUI

/// What the agent review controls need from their host.
struct PullRequestReviewControl {
  var agent: SessionProviderKind
  let templates: [GitHubPromptTemplate]
  let isStarting: Bool
  let isAgentAvailable: (SessionProviderKind) -> Bool
  let onSelectAgent: (SessionProviderKind) -> Void
  let onReview: (SessionProviderKind, GitHubPromptTemplate) -> Void
  let onWriteOwnMessage: (SessionProviderKind) -> Void

  /// The prompt the primary button runs: the built-in independent review.
  var primaryTemplate: GitHubPromptTemplate? {
    templates.first { $0.builtInKind == .independentReview } ?? templates.first
  }

  /// Whether "Review with <agent>" can run: the agent is installed, nothing
  /// is starting, and there is a prompt to run.
  var isPrimaryEnabled: Bool {
    isAgentAvailable(agent) && !isStarting && primaryTemplate != nil
  }

  func startPrimaryReview() {
    guard isPrimaryEnabled, let template = primaryTemplate else { return }
    onReview(agent, template)
  }

  func followUpTemplate(for followUp: GitHubReviewFollowUp) -> GitHubPromptTemplate? {
    templates.first { GitHubReviewFollowUp(template: $0) == followUp }
  }

  func startFollowUp(_ followUp: GitHubReviewFollowUp) {
    guard !isStarting, isAgentAvailable(agent), let template = followUpTemplate(for: followUp)
    else { return }
    onReview(agent, template)
  }

  static func displayName(_ agent: SessionProviderKind) -> String {
    switch agent {
    case .claude: return "Claude Code"
    case .codex: return "Codex"
    }
  }
}

/// Human review opens the exact pull request's changed files, never an agent session.
struct PullRequestChangesButton: View {
  let pullRequestURL: String
  @Environment(\.openURL) private var openURL

  var body: some View {
    Button {
      Self.openChanges(pullRequestURL: pullRequestURL) { openURL($0) }
    } label: {
      Label("Review changes", systemImage: "arrow.up.right")
    }
    .help("Review changed files on GitHub")
    .accessibilityLabel("Review changes on GitHub")
    .accessibilityIdentifier("reviews.reviewChanges")
  }

  static func openChanges(pullRequestURL: String, open: (URL) -> Void) {
    guard let url = URL(string: pullRequestURL) else { return }
    open(url.appendingPathComponent("files"))
  }
}

/// The follow-ups a linked session can get from the detail.
enum PullRequestSessionFollowUp {
  case pullAndReviewAgain
  case sendCommand
}

/// The agent and prompt menu, shared by the detail's split button and the
/// table's per-row "Review" menu.
struct PullRequestReviewMenuItems: View {
  let review: PullRequestReviewControl

  var body: some View {
    Section("Agent") {
      ForEach(SessionProviderKind.allCases, id: \.self) { agent in
        Toggle(
          PullRequestReviewControl.displayName(agent),
          isOn: Binding(
            get: { review.agent == agent },
            set: { if $0 { review.onSelectAgent(agent) } }
          )
        )
        .disabled(!review.isAgentAvailable(agent))
      }
    }
    Section("Prompt") {
      ForEach(review.templates) { template in
        Button(template.name) { review.onReview(review.agent, template) }
      }
      .disabled(!review.isAgentAvailable(review.agent))
      Button("Write Your Own Message…") { review.onWriteOwnMessage(review.agent) }
        .disabled(!review.isAgentAvailable(review.agent))
    }
  }
}

struct PullRequestDetailView: View {
  let pullRequest: GitHubProjectPullRequest
  let detail: GitHubReviewDetail?
  let isLoadingDetail: Bool
  let detailError: String?
  let detailUpdatedAt: Date?
  let tileColor: RepositoryTileColor
  let viewerLogin: String?
  let sessionLinks: [GitHubReviewSessionLink]
  let sessionFeedback: String?
  let review: PullRequestReviewControl
  let onOpenSession: (GitHubReviewSessionLink) -> Void
  let onFollowUp: (GitHubReviewSessionLink, PullRequestSessionFollowUp) -> Void
  let onRefresh: () -> Void
  let onClose: () -> Void

  @Environment(\.openURL) private var openURL

  var body: some View {
    VStack(spacing: 0) {
      panelHeader
      Color.wbBorderHairline.frame(height: 1)
      ScrollView {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xl) {
          header
          actions
          if let detailError {
            ErrorBanner(detailError)
          }
          properties
          if let detail {
            PullRequestChecksSection(items: PullRequestDetailPresentation.checkItems(detail.pullRequest.statusCheckRollup))
          }
          description
          if let detail {
            PullRequestConversationSection(
              entries: PullRequestDetailPresentation.conversation(detail),
              viewerLogin: viewerLogin
            )
          }
        }
        .padding(.top, DesignTokens.Spacing.lg)
        .padding(.horizontal, DesignTokens.Spacing.xl)
        .padding(.bottom, DesignTokens.Spacing.xxxl)
        .frame(maxWidth: .infinity, alignment: .leading)
      }
    }
    .background(Color.wbSurfaceContent)
    .accessibilityIdentifier("reviews.detail")
  }

  // MARK: - Panel header

  private var panelHeader: some View {
    HStack(spacing: DesignTokens.Spacing.xs) {
      if let detailUpdatedAt {
        Text("Refreshed \(detailUpdatedAt.formatted(date: .omitted, time: .shortened))")
          .wbText(.callout)
          .foregroundStyle(Color.wbTextTertiary)
          .lineLimit(1)
      }
      Spacer(minLength: DesignTokens.Spacing.sm)
      if isLoadingDetail {
        ProgressView().controlSize(.small).frame(width: 24, height: 24)
      } else {
        IconButton(
          systemImage: "arrow.clockwise", isSmall: true,
          accessibilityLabel: "Refresh status and comments",
          accessibilityIdentifier: "reviews.detail.refresh", action: onRefresh)
        .help("Refresh status and comments")
      }
      IconButton(
        systemImage: "xmark", isSmall: true,
        accessibilityLabel: "Close pull request details",
        accessibilityIdentifier: "reviews.detail.close", action: onClose)
      .help("Close (Esc)")
    }
    .padding(.leading, DesignTokens.Spacing.xl)
    .padding(.trailing, DesignTokens.Spacing.md)
    // The table header's height, so the two hairlines line up.
    .frame(height: ReviewsTableLayout.headerHeight)
  }

  // MARK: - Header

  private var header: some View {
    VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
      Text(pullRequest.title)
        .wbText(.title2)
        .foregroundStyle(Color.wbTextPrimary)
        .fixedSize(horizontal: false, vertical: true)
        .textSelection(.enabled)
        .accessibilityLabel(Text(verbatim: pullRequest.title))
        .accessibilityValue(Text(verbatim: pullRequest.title))
        .accessibilityAddTraits(.isHeader)
      byline
      tags
    }
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("reviews.detail.header")
  }

  /// Shows the repository owner and number above the branches.
  private var byline: some View {
    VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
      HStack(spacing: DesignTokens.Spacing.xsPlus) {
        LetterTile(letter: pullRequest.repositoryName.first ?? "?", color: tileColor)
        // Verbatim: a localized key would group the number ("#1.843").
        Text(verbatim: "\(pullRequest.repositoryNameWithOwner) #\(pullRequest.number)")
          .wbText(.codeSmall)
          .lineLimit(1)
          .truncationMode(.middle)
        Text("·").wbText(.callout)
        Text(pullRequest.authorLogin ?? "Unknown author")
          .wbText(.callout)
          .lineLimit(1)
      }
      if let detail {
        Text(verbatim: "\(detail.pullRequest.headRefName) → \(detail.pullRequest.baseRefName)")
          .wbText(.codeSmall)
          .lineLimit(1)
          .truncationMode(.middle)
          .textSelection(.enabled)
          .help("\(detail.pullRequest.headRefName) → \(detail.pullRequest.baseRefName)")
      }
    }
    .foregroundStyle(Color.wbTextSecondary)
  }

  private var tags: some View {
    let all = PullRequestDetailPresentation.headerTags(
      detail: detail?.pullRequest, pullRequest: pullRequest)
    // Not fixed-size: with many chips in the narrow panel they truncate
    // instead of widening the column.
    return HStack(spacing: DesignTokens.Spacing.xsPlus) {
      ForEach(all) { ReviewsTagChip(tag: $0) }
    }
  }

  // MARK: - Actions

  private var actions: some View {
    VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
      HStack(spacing: DesignTokens.Spacing.sm) {
        PullRequestChangesButton(pullRequestURL: pullRequest.url)
          .buttonStyle(.wbSecondary)
        Button(action: openOnGitHub) {
          HStack(spacing: DesignTokens.Spacing.xsPlus) {
            Text("Open on GitHub")
            Image(systemName: "arrow.up.right")
              .font(.system(size: 10, weight: .semibold))
          }
          .contentShape(Rectangle())
        }
        .buttonStyle(.wbPlain)
        .fixedSize()
        .accessibilityIdentifier("reviews.openOnGitHub")
      }
      reviewButton
      if let detail, detailError == nil {
        PullRequestFollowUpButtons(detail: detail, review: review)
      }
      if !review.isAgentAvailable(review.agent) {
        Text("Install \(PullRequestReviewControl.displayName(review.agent)) to ask for a review")
          .wbText(.callout)
          .foregroundStyle(Color.wbTextSecondary)
      }
    }
  }

  private func openOnGitHub() {
    guard let url = URL(string: pullRequest.url) else { return }
    openURL(url)
  }

  private var reviewButton: some View {
    let agent = review.agent
    let isAvailable = review.isAgentAvailable(agent)
    let title =
      review.isStarting ? "Starting session…" : "Ask agent to review"
    // Only the primary half disables (agent missing, no prompt), so the menu
    // stays open for picking another agent. While a review starts, both do.
    return SplitButton(
      accessibilityIdentifier: "reviews.startReview",
      isPrimaryEnabled: review.isPrimaryEnabled,
      menuAccessibilityLabel: "Choose agent and prompt",
      primaryAccessibilityLabel: "Ask \(PullRequestReviewControl.displayName(agent)) to review",
      primaryHelp: isAvailable ? "Ask \(PullRequestReviewControl.displayName(agent)) to review in a new session" : agent.notInstalledHelp
    ) {
      review.startPrimaryReview()
    } label: {
      Text(title)
    } menu: {
      PullRequestReviewMenuItems(review: review)
    }
    .disabled(review.isStarting)
    .fixedSize()
  }

  // MARK: - Properties

  private var properties: some View {
    PropertyCard {
      PropertyRow("Changes", systemImage: "plusminus") { changesValue }
      PropertyRow("Reviewers", systemImage: "person") { reviewersValue }
      if let ticketKey {
        PropertyRow("Ticket", systemImage: "ticket") {
          Text(ticketKey)
            .wbText(.code)
            .foregroundStyle(Color.wbTextPrimary)
            .textSelection(.enabled)
        }
      }
      PropertyRow(
        sessionLinks.count > 1 ? "Sessions" : "Session", systemImage: "apple.terminal",
        showsDivider: false
      ) { sessionsValue }
    }
  }

  @ViewBuilder
  private var changesValue: some View {
    if let detail {
      HStack(spacing: DesignTokens.Spacing.xsPlus) {
        Text(verbatim: "+\(detail.pullRequest.additions)").foregroundStyle(Color.wbDiffAddedText)
        Text(verbatim: "−\(detail.pullRequest.deletions)").foregroundStyle(Color.wbDiffRemovedText)
        let files = detail.pullRequest.changedFiles
        Text(verbatim: "· \(ReviewsCopy.count(files, "file"))")
          .wbText(.body)
          .foregroundStyle(Color.wbTextSecondary)
      }
      .wbText(.codeSmall)
      .monospacedDigit()
    } else {
      placeholderValue
    }
  }

  @ViewBuilder
  private var reviewersValue: some View {
    if detail != nil {
      let logins = reviewerLogins
      if logins.isEmpty {
        Text("None").foregroundStyle(Color.wbTextSecondary)
      } else {
        HStack(spacing: DesignTokens.Spacing.xsPlus) {
          ForEach(logins.prefix(2), id: \.self) { login in
            PersonChip(initials: login, name: isViewer(login) ? "You" : login)
              .lineLimit(1)
          }
          if logins.count > 2 {
            Text(verbatim: "+\(logins.count - 2)")
              .monospacedDigit()
              .foregroundStyle(Color.wbTextSecondary)
              .help(logins.dropFirst(2).joined(separator: ", "))
          }
        }
      }
    } else {
      placeholderValue
    }
  }

  @ViewBuilder
  private var sessionsValue: some View {
    if sessionLinks.isEmpty {
      Text("None").foregroundStyle(Color.wbTextSecondary)
    } else {
      VStack(alignment: .trailing, spacing: DesignTokens.Spacing.xsPlus) {
        ForEach(sessionLinks) { link in
          PullRequestSessionLinkRow(
            link: link,
            onOpen: { onOpenSession(link) },
            onFollowUp: { onFollowUp(link, $0) }
          )
        }
        if let sessionFeedback {
          Text(sessionFeedback)
            .wbText(.callout)
            .foregroundStyle(Color.wbTextSecondary)
        }
      }
      .padding(.vertical, DesignTokens.Spacing.xsPlus)
    }
  }

  private var placeholderValue: some View {
    Text(isLoadingDetail ? "Loading…" : "—").foregroundStyle(Color.wbTextTertiary)
  }

  // MARK: - Description

  private var description: some View {
    VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
      Text("Description")
        .wbText(.headline)
        .foregroundStyle(Color.wbTextPrimary)
      if let body = detail?.pullRequest.body?.trimmingCharacters(in: .whitespacesAndNewlines),
        !body.isEmpty
      {
        let shortened = PullRequestDetailPresentation.shortenedDescription(body)
        Markdown(shortened.text)
          .markdownTheme(.pullRequestDescription)
          .textSelection(.enabled)
          .frame(maxWidth: .infinity, alignment: .leading)
        if shortened.isShortened {
          Button(action: openOnGitHub) {
            Text("Read the full description on GitHub")
              .wbText(.callout)
              .foregroundStyle(Color.wbAccentText)
              .frame(minHeight: DesignTokens.Size.controlSmall)
              .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
        }
      } else {
        Text(detail == nil && isLoadingDetail ? "Loading…" : "No description.")
          .wbText(.body)
          .foregroundStyle(Color.wbTextSecondary)
      }
    }
  }

  // MARK: - Derived values

  /// Requested reviewers first, then people who already reviewed; never the author.
  private var reviewerLogins: [String] {
    guard let detail else { return [] }
    let requested = (detail.pullRequest.reviewRequests ?? []).compactMap { $0.login ?? $0.slug }
    let reviewed = detail.reviews.compactMap { $0.author?.login }
    var seen = Set<String>()
    return (requested + reviewed).filter { login in
      guard login.caseInsensitiveCompare(pullRequest.authorLogin ?? "") != .orderedSame else {
        return false
      }
      return seen.insert(login.lowercased()).inserted
    }
  }

  private func isViewer(_ login: String) -> Bool {
    guard let viewerLogin else { return false }
    return login.caseInsensitiveCompare(viewerLogin) == .orderedSame
  }

  private var ticketKey: String? {
    GitHubReviewSessionLinker.ticketKeys(inTitle: pullRequest.title).sorted().first
      ?? detail.flatMap {
        GitHubReviewSessionLinker.ticketKeys(inTitle: $0.pullRequest.headRefName).sorted().first
      }
  }
}

private struct PullRequestFollowUpButtons: View {
  let detail: GitHubReviewDetail
  let review: PullRequestReviewControl

  private var actions: [GitHubReviewFollowUp] {
    GitHubReviewFollowUp.allCases.filter {
      review.followUpTemplate(for: $0) != nil && !$0.evidence(in: detail).isEmpty
    }
  }

  var body: some View {
    if !actions.isEmpty {
      ViewThatFits(in: .horizontal) {
        HStack(spacing: DesignTokens.Spacing.sm) { buttons }
          .fixedSize(horizontal: true, vertical: false)
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) { buttons }
      }
      .disabled(review.isStarting || !review.isAgentAvailable(review.agent))
    }
  }

  private var buttons: some View {
    ForEach(actions, id: \.self) { action in
      Button(action.title) { review.startFollowUp(action) }
        .buttonStyle(.wbSecondary)
        .help("Start \(PullRequestReviewControl.displayName(review.agent)) in a separate worktree from the pull request head")
        .accessibilityIdentifier("reviews.followUp.\(action.rawValue)")
    }
  }
}

/// One linked session in the property card: name (opens it), status chip and
/// the follow-up menu ("Pull & review again", "Send command…").
private struct PullRequestSessionLinkRow: View {
  let link: GitHubReviewSessionLink
  let onOpen: () -> Void
  let onFollowUp: (PullRequestSessionFollowUp) -> Void

  var body: some View {
    HStack(spacing: DesignTokens.Spacing.sm) {
      Button(action: onOpen) {
        Text(link.displayName)
          .foregroundStyle(Color.wbAccentText)
          .lineLimit(1)
          .truncationMode(.tail)
          .frame(minHeight: DesignTokens.Size.controlSmall)
          .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .help("Open \(providerName) session \(link.displayName)")
      .accessibilityLabel("Open \(providerName) session \(link.displayName)")
      StatusChip(status: link.status, isPending: link.isPending)
        .fixedSize()
      if GitHubReviewSessionCommandPolicy.canSend(isPending: link.isPending) {
        Menu {
          Button("Pull & Review Again") { onFollowUp(.pullAndReviewAgain) }
          Button("Send Command…") { onFollowUp(.sendCommand) }
        } label: {
          Image(systemName: "paperplane")
            .font(.system(size: 11))
            .foregroundStyle(Color.wbTextSecondary)
            .frame(width: DesignTokens.Size.controlSmall, height: DesignTokens.Size.controlSmall)
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Send a follow-up command to this session")
        .accessibilityLabel("Send command to \(providerName) session \(link.displayName)")
      }
    }
  }

  private var providerName: String { PullRequestReviewControl.displayName(link.provider) }
}

extension MarkdownUI.Theme {
  /// Pull request bodies in the new shell: Inter Display 13 on the text
  /// tokens, Geist Mono for code. Computed, not stored, so a live palette
  /// switch picks up the new colours.
  @MainActor static var pullRequestDescription: Theme {
    Theme.basic
      .text {
        FontFamily(.custom(WorkbenchTypography.InterDisplay.regular))
        FontSize(13)
        ForegroundColor(Color.wbTextPrimary)
      }
      .code {
        FontFamily(.custom(DesignTokens.Typography.geistMonoRegular))
        FontSize(12)
      }
      .link {
        ForegroundColor(Color.wbAccentText)
      }
      // Headings stay below the panel title (`title2`), so a `# Title` in a
      // body never outranks the pull request or ticket it belongs to.
      .heading1 { descriptionHeading($0, level: 1) }
      .heading2 { descriptionHeading($0, level: 2) }
      .heading3 { descriptionHeading($0, level: 3) }
      .heading4 { descriptionHeading($0, level: 4) }
      .heading5 { descriptionHeading($0, level: 5) }
      .heading6 { descriptionHeading($0, level: 6) }
  }

  @MainActor
  private static func descriptionHeading(_ configuration: BlockConfiguration, level: Int) -> some View {
    let style = DescriptionMarkdownHeading.style(level: level)
    return configuration.label
      .markdownMargin(top: DescriptionMarkdownHeading.marginTop, bottom: DescriptionMarkdownHeading.marginBottom)
      .markdownTextStyle {
        FontFamily(.custom(interDisplayName(for: style.weight)))
        FontSize(style.size)
        ForegroundColor(Color.wbTextPrimary)
      }
  }

  private static func interDisplayName(for weight: Font.Weight) -> String {
    switch weight {
    case .semibold: return WorkbenchTypography.InterDisplay.semiBold
    case .medium: return WorkbenchTypography.InterDisplay.medium
    default: return WorkbenchTypography.InterDisplay.regular
    }
  }
}

/// Heading sizes in pull request and ticket descriptions, capped below the
/// detail panel's title (`title2`).
enum DescriptionMarkdownHeading {
  /// h1 = title3, h2 = headline, h3 and lower = bodyEmphasis.
  static func style(level: Int) -> WorkbenchTextStyle {
    switch level {
    case 1: return .title3
    case 2: return .headline
    default: return .bodyEmphasis
    }
  }

  /// One spacing for every level: room above to start a section, a little below.
  static let marginTop = DesignTokens.Spacing.md
  static let marginBottom = DesignTokens.Spacing.xs
}
