import SwiftUI

/// One pairing sheet screen (#304): an optional compact banner at the top;
/// the screen's symbol, title and one line, or the pairing code, centered in
/// the space above the actions; and the actions at the bottom, as iOS
/// onboarding screens place them. The sheet's scroll view makes the screen
/// at least as tall as the visible area (`tabScaffold`), so the actions stay
/// at the bottom; at large text sizes the whole screen scrolls.
struct PairingScreen<Banner: View, Center: View, Actions: View>: View {
    @ViewBuilder var banner: Banner
    @ViewBuilder var center: Center
    @ViewBuilder var actions: Actions

    var body: some View {
        VStack(spacing: 0) {
            banner
                .padding(.horizontal, 16)
                .padding(.top, 16)
            Spacer(minLength: 32)
            center
                .padding(.horizontal, 32)
                .frame(maxWidth: .infinity)
            Spacer(minLength: 32)
            VStack(spacing: 12) { actions }
                .padding(.horizontal, 24)
                .padding(.bottom, 16)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

extension PairingScreen where Banner == EmptyView {
    init(@ViewBuilder center: () -> Center, @ViewBuilder actions: () -> Actions) {
        self.init(banner: { EmptyView() }, center: center, actions: actions)
    }
}

/// A large tinted symbol, the title and one line, centered: the request
/// outcome page's look (#347), so a paired or failed pairing reads like an
/// allowed or denied request.
struct PairingMessage: View {
    let symbol: String
    let tint: Color
    let title: Text
    var detail: Text?
    @ScaledMetric(relativeTo: .largeTitle) private var symbolSize: CGFloat = 64

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: symbolSize))
                .foregroundStyle(tint)
                .padding(.bottom, 8)
                .accessibilityHidden(true)
            title
                .font(.title.bold())
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            if let detail {
                detail
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity)
    }
}

/// A pairing screen's buttons, in the request page's style: the main action
/// filled, Cancel and Done gray, Cancel Pairing red.
struct PairingButton: View {
    enum Kind {
        case primary
        case neutral
        case destructive
    }

    let title: LocalizedStringKey
    var kind: Kind = .primary
    let action: () -> Void

    var body: some View {
        switch kind {
        case .primary:
            Button(action: action) { Text(title, bundle: .kit).frame(maxWidth: .infinity) }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .buttonBorderShape(.capsule)
        case .neutral:
            Button(action: action) { NeutralButtonLabel { Text(title, bundle: .kit) } }
                .neutralActionStyle()
        case .destructive:
            Button(action: action) { Text(title, bundle: .kit).frame(maxWidth: .infinity) }
                .buttonStyle(.bordered)
                .tint(.red)
                .controlSize(.large)
                .buttonBorderShape(.capsule)
        }
    }
}

/// A pairing link was refused because this pairing is open (#304): one
/// compact line at the top of the screen with Close.
struct LinkRefusedNotice: View {
    let onDismiss: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: "hand.raised.fill")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            Text("pairing.link.refused", bundle: .kit)
                .font(.subheadline)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            Button(action: onDismiss) {
                Text("common.close", bundle: .kit)
                    .font(.subheadline.weight(.semibold))
            }
            .buttonStyle(.borderless)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.orange.opacity(0.12)))
    }
}

/// A QR code or link the app can't pair with: its symbol, a short title and
/// one line, for the scanner and for a pairing link alike.
struct PairingProblemMessage: View {
    let problem: ScanProblem

    var body: some View {
        PairingMessage(symbol: Self.symbol(problem), tint: .orange,
                       title: Text(Self.title(problem), bundle: .kit),
                       detail: Text(Self.detail(problem), bundle: .kit))
    }

    static func symbol(_ problem: ScanProblem) -> String {
        switch problem {
        case .expired: return "clock.badge.exclamationmark"
        case .notAPairingCode, .invalid: return "qrcode.viewfinder"
        case .keyConflict, .deviceLimitReached, .failed: return "exclamationmark.triangle.fill"
        }
    }

    static func title(_ problem: ScanProblem) -> LocalizedStringKey {
        switch problem {
        case .expired: return "pairing.link.expired.title"
        case .notAPairingCode, .invalid: return "pairing.link.invalid.title"
        case .keyConflict, .deviceLimitReached, .failed: return "pairing.link.problem.title"
        }
    }

    static func detail(_ problem: ScanProblem) -> LocalizedStringKey {
        switch problem {
        case .expired: return "pairing.link.expired.detail"
        case .invalid: return "pairing.link.invalid.detail"
        case .notAPairingCode: return "scanner.problem.notAPairingCode"
        case .keyConflict: return "scanner.problem.keyConflict"
        case .deviceLimitReached: return "scanner.problem.deviceLimitReached"
        case .failed: return "scanner.problem.failed"
        }
    }
}
