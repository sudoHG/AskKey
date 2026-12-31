import AppKit
import SwiftUI

struct AgentOnboardingView: View {
    @Environment(VaultViewModel.self) private var vault
    @Environment(\.openURL) private var openURL
    @State private var showingRecoveryNotes = false
    @State private var copiedPromptClient: AgentClient?

    private var onboarding: AgentOnboardingCoordinator { vault.onboarding }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Spacing.xl) {
                    PageHeader(
                        title: appLocalized("Agent access"),
                        subtitle: FrozenSettingsContract.agentAccessSubtitle
                    )
                    ForEach(AgentAccessStatus.allCases, id: \.self) { group in
                        let clients = onboarding.clients(in: group)
                        if !clients.isEmpty {
                            GroupedList(header: group.title) {
                                if group == .notFound {
                                    missingClients(clients)
                                } else {
                                    ForEach(clients) { client in
                                        if client != clients.first { divider }
                                        clientRow(client, group: group)
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(Theme.Spacing.xxl)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .onChange(of: expansion) {
                if let client = onboarding.expandedClient { proxy.scrollTo(client) }
            }
        }
        .background(Theme.windowBackground)
        .onAppear { vault.onboarding.appear() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            onboarding.refreshSettings()
        }
        .onDisappear { vault.onboarding.disappear() }
    }

    private struct Expansion: Equatable {
        let client: AgentClient
        let phase: AgentOnboardingPhase
    }

    private var expansion: Expansion? {
        onboarding.expandedClient.map { Expansion(client: $0, phase: onboarding.session(for: $0).attempt.phase) }
    }

    private var divider: some View {
        Rectangle().fill(Theme.separator).frame(height: 1)
    }

    private func clientRow(_ client: AgentClient, group: AgentAccessStatus) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            rowButton(client, group: group)
            if onboarding.expandedClient == client { expandedRow(client, group: group) }
        }
        .id(client)
    }

    private func missingClients(_ clients: [AgentClient]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            AgentNameLayout {
                ForEach(clients) { client in
                    rowButton(client, group: .notFound)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Theme.Spacing.lg)
            if let client = onboarding.expandedClient, clients.contains(client) {
                expandedRow(client, group: .notFound).id(client)
            }
        }
    }

    private func rowButton(_ client: AgentClient, group: AgentAccessStatus) -> some View {
        let session = onboarding.session(for: client)
        let presentation = AgentAccessPresentation(client: client, session: session, group: group)
        let expanded = onboarding.expandedClient == client
        let compact = group == .notFound
        let title = presentation.actionTitle(expanded: expanded)
        let name = appLocalized(client.rawValue)
        let identifier = "onboarding-review-\(client.proofID)"
        let activate: () -> Void = {
            copiedPromptClient = nil
            Task { await onboarding.activate(client) }
        }
        return Button(action: activate) {
            HStack(spacing: compact ? Theme.Spacing.sm : Theme.Spacing.md) {
                AgentClientLogo(client: client, compact: compact)
                Text(name)
                    .font(compact ? Theme.Fonts.body : Theme.Fonts.headline)
                    .foregroundStyle(compact ? Theme.textTertiary : Theme.text)
                    .lineLimit(1)
                if !compact { Spacer(minLength: Theme.Spacing.md) }
                if session.attempt.phase.isInFlight {
                    ProgressView().controlSize(.small)
                } else if group == .connected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(Theme.Fonts.headline)
                        .foregroundStyle(Theme.onAccent, Theme.connected)
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(Theme.Fonts.caption)
                        .foregroundStyle(Theme.textTertiary)
                } else if !compact && session.attempt.phase != .readyToConfirm {
                    Text(title)
                        .font(Theme.Fonts.body.weight(.medium))
                        .foregroundStyle(Theme.text)
                        .padding(.horizontal, Theme.Spacing.lg)
                        .frame(height: Theme.controlHeight)
                        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.control)
                            .stroke(Theme.neutral(0.16), lineWidth: 1))
                }
            }
            .padding(.horizontal, compact ? 0 : Theme.Spacing.lg)
            .frame(height: compact ? 18 : 56)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(name), \(title)")
        .accessibilityValue(presentation.accessibilityValue(expanded: expanded))
        .accessibilityIdentifier(identifier)
        .onboardingActivateWithKeyboard(activate)
        .registerAction(identifier, action: activate)
        .disabled(session.attempt.phase.isWriteInFlight)
    }

    @ViewBuilder
    private func expandedRow(_ client: AgentClient, group: AgentAccessStatus) -> some View {
        let session = onboarding.session(for: client)
        let presentation = AgentAccessPresentation(
            client: client, session: session,
            hasSampleCredential: AgentOnboardingCopy.sampleCredentialName(in: vault.credentials) != nil,
            group: group
        )
        divider
        expandedSection(client, session: session, presentation: presentation)
            .padding(.leading, Self.detailInset)
            .padding(.trailing, Theme.Spacing.lg)
            .padding(.vertical, Theme.Spacing.lg)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.windowBackground)
    }

    // MARK: - Expanded

    @ViewBuilder
    private func expandedSection(
        _ client: AgentClient,
        session: AgentClientOnboardingSession,
        presentation: AgentAccessPresentation
    ) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            if session.attempt.phase == .readyToConfirm {
                Text(presentation.headline)
                    .font(Theme.Fonts.body)
                    .foregroundStyle(Theme.text)
                    .fixedSize(horizontal: false, vertical: true)
            } else if !presentation.headline.isEmpty {
                headlineBlock(client, presentation: presentation)
            }
            clientNotes(client, presentation: presentation)
            if let plan = session.plan, session.attempt.phase == .readyToConfirm {
                AgentPlanDetails(plan: plan)
            }
            if presentation.showsConnectedGuide {
                samplePrompt(client)
                Text(AgentOnboardingCopy.reminderNote(for: client).attributed(argumentFonts: [Theme.Fonts.mono]))
                    .font(Theme.Fonts.secondary)
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("onboarding-ssh-note-\(client.proofID)")
            }
            actionButtons(client, session: session, presentation: presentation)
        }
    }

    @ViewBuilder
    private func headlineBlock(_ client: AgentClient, presentation: AgentAccessPresentation) -> some View {
        if presentation.showsConnectedGuide && presentation.status == .connected && onboarding.session(for: client).attempt.failure == nil {
            // One element so the completion reads as a single announcement.
            HStack(alignment: .top, spacing: 0) {
                headlineTexts(presentation)
                Spacer(minLength: 0)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("onboarding-completion-\(client.proofID)")
        } else if presentation.headlineIsDiscoveryStatus {
            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                Text(presentation.headline)
                    .font(Theme.Fonts.headline)
                    .foregroundStyle(Theme.text)
                    .accessibilityIdentifier("onboarding-discovery-\(client.proofID)")
                detailText(presentation.detail)
            }
        } else {
            headlineTexts(presentation)
        }
    }

    @ViewBuilder
    private func clientNotes(_ client: AgentClient, presentation: AgentAccessPresentation) -> some View {
        if !presentation.notes.isEmpty {
            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                ForEach(presentation.notes, id: \.self) { note in
                    Text(note)
                        .font(Theme.Fonts.secondary)
                        .foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("onboarding-client-notes-\(client.proofID)")
        }
    }

    private func headlineTexts(_ presentation: AgentAccessPresentation) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            Text(presentation.headline)
                .font(Theme.Fonts.headline)
                .foregroundStyle(Theme.text)
                .fixedSize(horizontal: false, vertical: true)
            detailText(presentation.detail)
        }
    }

    @ViewBuilder
    private func detailText(_ detail: String) -> some View {
        if !detail.isEmpty {
            Text(detail)
                .font(Theme.Fonts.secondary)
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func samplePrompt(_ client: AgentClient) -> some View {
        Group {
            if let name = AgentOnboardingCopy.sampleCredentialName(in: vault.credentials) {
                let prompt = AgentOnboardingCopy.samplePrompt(credentialName: name)
                HStack(spacing: Theme.Spacing.md) {
                    Text(prompt.attributed(argumentFonts: [Theme.Fonts.mono, Theme.Fonts.mono]))
                        .font(Theme.Fonts.body)
                        .foregroundStyle(Theme.text)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("onboarding-sample-prompt-\(client.proofID)")
                    Spacer(minLength: Theme.Spacing.md)
                    Button(copiedPromptClient == client ? appLocalized("Copied") : appLocalized("Copy")) {
                        copySamplePrompt(prompt.plainText, for: client)
                    }
                    .buttonStyle(.secondaryAction)
                    .accessibilityIdentifier("onboarding-copy-prompt-\(client.proofID)")
                    .onboardingActivateWithKeyboard { copySamplePrompt(prompt.plainText, for: client) }
                }
            } else {
                VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
                    Text(AgentOnboardingCopy.samplePromptEmptyTitle)
                        .font(Theme.Fonts.body.weight(.medium))
                        .foregroundStyle(Theme.text)
                    detailText(AgentOnboardingCopy.samplePromptEmptyDetail)
                    Button(appLocalized("Create credential")) { vault.pendingAddSecret = true }
                        .buttonStyle(.secondaryAction)
                        .accessibilityIdentifier("onboarding-create-credential-\(client.proofID)")
                        .onboardingActivateWithKeyboard { vault.pendingAddSecret = true }
                        .registerAction("onboarding-create-credential-\(client.proofID)", action: {
                            vault.pendingAddSecret = true
                        })
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("onboarding-sample-empty-\(client.proofID)")
            }
        }
        .padding(.leading, Theme.Spacing.lg)
        .padding(.trailing, Theme.Spacing.sm)
        .padding(.vertical, Theme.Spacing.sm)
        .background(Theme.surface, in: .rect(cornerRadius: Theme.Radius.group))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Radius.group)
                .stroke(Theme.separator, lineWidth: 1)
        )
    }

    // MARK: - Actions

    @ViewBuilder
    private func actionButtons(
        _ client: AgentClient,
        session: AgentClientOnboardingSession,
        presentation: AgentAccessPresentation
    ) -> some View {
        HStack(spacing: Theme.Spacing.sm) {
            if session.attempt.phase == .readyToConfirm {
                Button(appLocalized(session.plan?.configurationPresent == true ? "Repair reminder" : "Confirm connection")) {
                    Task { await onboarding.confirm(client) }
                }
                .buttonStyle(AgentAccessButtonStyle(prominent: true))
                .disabled(session.attempt.changeStatus == .restoreFailed)
                .accessibilityIdentifier("onboarding-confirm-\(client.proofID)")
                .onboardingActivateWithKeyboard { Task { await onboarding.confirm(client) } }
                .registerAction(
                    "onboarding-confirm-\(client.proofID)",
                    action: { Task { await onboarding.confirm(client) } }
                )
                Button(appLocalized("Cancel")) {
                    onboarding.collapse()
                }
                .buttonStyle(.secondaryAction)
                .accessibilityIdentifier("onboarding-not-now-\(client.proofID)")
                .onboardingActivateWithKeyboard { onboarding.collapse() }
                .registerAction(
                    "onboarding-not-now-\(client.proofID)",
                    action: { onboarding.collapse() }
                )
            } else if !session.attempt.phase.isWriteInFlight {
                checkOrCancelButton(client, session: session, presentation: presentation)
            }
            if presentation.offersRecoveryNotes {
                Button(appLocalized("Recovery notes")) { showingRecoveryNotes = true }
                    .buttonStyle(.secondaryAction)
                    .accessibilityIdentifier("onboarding-recovery-\(client.proofID)")
                    .onboardingActivateWithKeyboard { showingRecoveryNotes = true }
                    .popover(isPresented: $showingRecoveryNotes) {
                        Text(AgentOnboardingCopy.recoveryNotes(for: client, files: session.attempt.recoveryFiles))
                            .font(Theme.Fonts.secondary)
                            .foregroundStyle(Theme.text)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(Theme.Spacing.md)
                            .frame(width: Self.recoveryNotesWidth, alignment: .leading)
                    }
            }
            if presentation.offersIssueLink {
                Link(appLocalized("Report on GitHub Issues"), destination: AgentOnboardingCopy.issuesURL)
                    .font(Theme.Fonts.body)
                    .foregroundStyle(Theme.accent)
                    .accessibilityIdentifier("onboarding-report-\(client.proofID)")
                    .onboardingActivateWithKeyboard { openURL(AgentOnboardingCopy.issuesURL) }
            }
        }
    }

    private func checkOrCancelButton(
        _ client: AgentClient,
        session: AgentClientOnboardingSession,
        presentation: AgentAccessPresentation
    ) -> some View {
        let checking = session.attempt.phase == .checking
        let title = checking ? appLocalized("Cancel check") : appLocalized("Check Again")
        let identifier = checking
            ? "onboarding-cancel-\(client.proofID)"
            : "onboarding-check-\(client.proofID)"
        // The page's one primary action, except while cancelling, once the
        // client is connected, or when only recovery can help.
        let prominent = !checking
            && !presentation.showsConnectedGuide
            && session.attempt.phase != .recoveryRequired
        return Button(title) {
            if checking {
                onboarding.cancelCheck(client)
            } else {
                Task { await onboarding.startCheck(client) }
            }
        }
        .buttonStyle(AgentAccessButtonStyle(prominent: prominent))
        .disabled(!checking && session.attempt.phase.isInFlight)
        .accessibilityIdentifier(identifier)
        .onboardingActivateWithKeyboard {
            if checking {
                onboarding.cancelCheck(client)
            } else {
                Task { await onboarding.startCheck(client) }
            }
        }
        .registerAction(identifier, action: {
            if checking {
                onboarding.cancelCheck(client)
            } else {
                Task { await onboarding.startCheck(client) }
            }
        })
        .id("onboarding-primary-\(client.proofID)")
    }

    private func copySamplePrompt(_ text: String, for client: AgentClient) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        copiedPromptClient = client
    }

    private static let detailInset = Theme.Spacing.lg + AgentClientLogo.size + Theme.Spacing.md
    private static let recoveryNotesWidth: CGFloat = 320
}

private struct AgentPlanDetails: View {
    let plan: AgentOnboardingPlan
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            Button {
                expanded.toggle()
            } label: {
                Label(appLocalized("Details"), systemImage: expanded ? "chevron.down" : "chevron.right")
            }
            .buttonStyle(.plain)
            .onboardingActivateWithKeyboard { expanded.toggle() }
            .accessibilityValue(expanded ? appLocalized("Expanded") : appLocalized("Collapsed"))
            .accessibilityIdentifier("onboarding-details-\(plan.client.proofID)")
            if expanded {
                Text(plan.scopeSummary)
                Text(plan.preconditionSummary)
                if plan.codexHookPlan != nil {
                    Text(CodexOnboardingSetup.reviewedHookDescription)
                } else if plan.commandHookPlan != nil {
                    Text(CommandHookOnboardingSetup.reviewedHookDescription(for: plan.client))
                }
            }
        }
        .font(Theme.Fonts.secondary)
        .foregroundStyle(Theme.textSecondary)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// The primary or secondary look for one button whose role changes with
/// the phase, so it keeps one identity across the swap.
private struct AgentAccessButtonStyle: ButtonStyle {
    let prominent: Bool

    @ViewBuilder
    func makeBody(configuration: Configuration) -> some View {
        if prominent {
            FrozenPrimaryButtonStyle().makeBody(configuration: configuration)
        } else {
            SecondaryButtonStyle().makeBody(configuration: configuration)
        }
    }
}

private extension View {
    /// Tab still uses a SwiftUI focus node. Bare `.focusable()` does not
    /// activate a `Button`; Space/Return must call the same action here.
    func onboardingActivateWithKeyboard(_ action: @escaping () -> Void) -> some View {
        focusable()
            .onKeyPress(.space) {
                action()
                return .handled
            }
            .onKeyPress(.return) {
                action()
                return .handled
            }
    }
}
