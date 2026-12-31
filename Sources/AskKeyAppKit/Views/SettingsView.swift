import AppKit
import SwiftUI

struct SettingsView: View {
    @Environment(VaultViewModel.self) private var vault
    @State private var onboardingRoute: CredentialWorkspaceRoute?
    @State var navigation = ManagementNavigation()

    var body: some View {
        let _ = AppLanguage.store.resolved
        rootContent
        .tint(Theme.accent)
        .environment(\.locale, vault.appLocale)
        .preferredColorScheme(vault.colorScheme)
        .onAppear {
            updateWindowTitle()
            navigation.applyPendingNotification(to: vault)
        }
        .onChange(of: navigation.notificationRevision) { _, _ in
            navigation.applyPendingNotification(to: vault)
        }
        .onChange(of: vault.settingsEntryState) { previous, current in
            if current != .management { navigation.interaction.reset() }
            if previous == .management && (current == .onboarding || current == .empty) {
                navigation.section = .all
                navigation.route = .library
                onboardingRoute = nil
            }
            navigation.applyPendingNotification(to: vault)
        }
        .onChange(of: vault.languageMode) { _, _ in updateWindowTitle() }
        .alert(appLocalized("Error"), isPresented: Binding(
            get: { vault.errorMessage != nil },
            set: { if !$0 { vault.errorMessage = nil } }
        )        ) {
            Button(appLocalized("OK")) { vault.errorMessage = nil }
        } message: {
            Text(displayedUserMessage(vault.errorMessage ?? ""))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea(.container, edges: .top)
    }

    @ViewBuilder
    private var rootContent: some View {
        switch vault.settingsEntryState {
        case .onboarding, .empty:
            prototypeShell {
                onboardingContent
            }
        case .locked:
            prototypeShell { lockedView }
        case .eraseReview:
            prototypeShell { LocalEraseReviewPage() }
        case .management:
            CredentialManagementView(
                selectedSection: $navigation.section,
                route: $navigation.route,
                interaction: navigation.interaction
            )
            .id(navigation.notificationRevision)
            .environment(vault)
        }
    }

    @ViewBuilder
    private var onboardingContent: some View {
        switch onboardingRoute {
        case .templateChooser:
            FrozenTemplateChooserPage(
                onBack: { onboardingRoute = nil },
                onSelect: { onboardingRoute = .editor(template: $0, credentialID: nil) }
            )
        case .editor(let template, _):
            CredentialEditorView(
                credential: nil,
                initialTemplate: template,
                onClose: {
                    vault.reloadCredentials()
                    onboardingRoute = nil
                },
                onChooseAnotherType: { onboardingRoute = .templateChooser }
            )
            .environment(vault)
        case .fileImport:
            FrozenFileImportPage(
                group: nil,
                onCancel: { onboardingRoute = nil },
                onSaved: {
                    vault.reloadCredentials()
                    onboardingRoute = nil
                }
            )
            .environment(vault)
        default:
            Self.welcomePage(
                in: vault, navigation: navigation, onboardingRoute: $onboardingRoute,
                onJoinLibrary: joinLibrary,
                onRestoreFromICloud: restoreFromICloud
            )
            .environment(vault)
        }
    }

    static func welcomePage(
        in vault: VaultViewModel,
        navigation: ManagementNavigation,
        onboardingRoute: Binding<CredentialWorkspaceRoute?>,
        onJoinLibrary: (() -> Void)? = nil,
        onRestoreFromICloud: (() -> Void)? = nil
    ) -> FirstRunOnboardingView {
        func begin(_ destination: CredentialWorkspaceRoute) {
            if vault.beginOnboardingManagement() {
                onboardingRoute.wrappedValue = destination
            }
        }
        return FirstRunOnboardingView(
            onCreateCredential: { begin(.templateChooser) },
            onImportCredential: { begin(.fileImport) },
            onConnectAgent: {
                navigation.section = .agentAccess
                navigation.route = .agentAccess
                vault.unlock()
            },
            onJoinLibrary: onJoinLibrary,
            onRestoreFromICloud: onRestoreFromICloud
        )
    }

    /// Only where the page has the sync group, and nobody is in a library.
    private var joinLibrary: (() -> Void)? {
        guard #available(macOS 26, *), let model = VaultViewModel.syncSettingsModel, model.isOfferedAtFirstRun else { return nil }
        return { Task { await model.joinFromFirstRun(in: vault, navigation) } }
    }

    private var restoreFromICloud: (() -> Void)? {
        guard #available(macOS 26, *), let model = VaultViewModel.syncSettingsModel, model.offersRestoreAtFirstRun else { return nil }
        return { Task { await model.restoreFromFirstRun(in: vault, navigation) } }
    }

    private func prototypeShell<Content: View>(
        @ViewBuilder content: @escaping () -> Content
    ) -> some View {
        HStack(spacing: 0) {
            prototypeSidebar.frame(width: WorkspaceVisualContract.sidebarWidth)
            Divider().overlay(Theme.neutralSubtle)
            ManagementContentColumn(content: content)
        }
    }

    private var prototypeSidebar: some View {
        CredentialWorkspaceSidebar(
            selectedSection: $navigation.section,
            route: $navigation.route,
            allowsCredentialChanges: false,
            clearCredentialSelection: { onboardingRoute = nil }
        )
    }

    private var lockedView: some View {
        let copy = WorkspaceVisualContract.lockedCopy(
            language: AppLanguage.resolve(mode: vault.languageMode),
            pendingRequestCount: vault.pendingApprovalCount
        )
        return VStack(spacing: Theme.Spacing.md) {
            Image(systemName: "lock.fill")
                .font(Theme.Icon.lockedState)
                .foregroundStyle(Theme.textTertiary)
                .accessibilityHidden(true)
            Text(copy.title)
                .font(Theme.Fonts.headline)
                .foregroundStyle(Theme.text)
            Text(copy.message)
                .font(Theme.Fonts.secondary)
                .foregroundStyle(Theme.textSecondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 340)
            Button(copy.action) { vault.unlock() }
                .buttonStyle(FrozenPrimaryButtonStyle())
                .accessibilityIdentifier("unlock-management")
                .padding(.top, Theme.Spacing.xs)
            if let pendingMessage = copy.pendingMessage,
               let pendingAction = copy.pendingAction {
                VStack(spacing: Theme.Spacing.sm) {
                    Text(pendingMessage)
                        .font(Theme.Fonts.secondary)
                        .foregroundStyle(Theme.textSecondary)
                        .multilineTextAlignment(.center)
                    Button(pendingAction) {
                        NotificationCenter.default.post(
                            name: .presentNextAgentApproval,
                            object: nil
                        )
                    }
                    .buttonStyle(.secondaryAction)
                }
                .frame(maxWidth: 340)
                .padding(.top, Theme.Spacing.xl)
            }
        }
        .padding(Theme.Spacing.xxl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func updateWindowTitle() {
        NSApp.windows.first { $0.identifier?.rawValue == "settings" }?.title = vault.brandName
    }
}
