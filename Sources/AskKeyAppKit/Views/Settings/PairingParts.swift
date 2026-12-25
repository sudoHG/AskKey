import SwiftUI

/// The frame of a pairing QR code, as both pairing sheets show it (#304): the
/// code with its countdown, or once it has expired a faded, blurred
/// placeholder pattern (`expiredQRImage`), never the expired payload, with
/// "QR code expired." and **New QR Code** on top, as an expired login code
/// looks elsewhere. It has the same size before and after expiry, so the
/// sheet keeps its height.
struct PairingQRFrame: View {
    let image: NSImage?
    /// Nil once the code has expired.
    let countdown: String?
    /// The start of the accessibility identifiers in it.
    let identifier: String
    var size = PairingQRSurface.phoneSize
    let renew: () -> Void

    var body: some View {
        let _ = AppLanguage.store.resolved
        VStack(spacing: Theme.Spacing.sm) {
            ZStack {
                if let image {
                    Image(nsImage: image)
                        .interpolation(.none)
                        .resizable()
                        // The label names the image only; the payload holds the pairing secret.
                        .accessibilityLabel(appLocalized("QR code for pairing"))
                        .accessibilityIdentifier("\(identifier)-qr")
                } else if countdown == nil, let placeholder = DevicesSettingsModel.expiredQRImage {
                    Image(nsImage: placeholder)
                        .resizable()
                        .opacity(0.3)
                        .accessibilityHidden(true)
                }
            }
            .modifier(PairingQRSurface(size: size))
            .overlay {
                if countdown == nil {
                    VStack(spacing: Theme.Spacing.md) {
                        Text(PairingSheetPresentation.expiredQRCode)
                            .font(Theme.Fonts.body.weight(.semibold))
                            .foregroundStyle(Color.black)
                            .multilineTextAlignment(.center)
                            .accessibilityIdentifier("\(identifier)-qr-expired")
                        Button(appLocalized("New QR Code"), action: renew)
                            .buttonStyle(.borderedProminent)
                            .tint(Theme.accent)
                            .keyboardShortcut(.defaultAction)
                            .accessibilityIdentifier("\(identifier)-new-qr-code")
                    }
                    .padding(Theme.Spacing.md)
                }
            }
            // The countdown's line stays when it is hidden, so nothing moves.
            Text(appLocalizedFormat("Expires in %@", countdown ?? "0:00"))
                .font(Theme.Fonts.secondary.monospacedDigit())
                .foregroundStyle(Theme.textSecondary)
                .opacity(countdown == nil ? 0 : 1)
                .accessibilityHidden(countdown == nil)
        }
        .frame(maxWidth: .infinity)
    }
}

/// The white square under a pairing QR code of `size` points.
struct PairingQRSurface: ViewModifier {
    /// For an iPhone, which is held close.
    static let phoneSize: CGFloat = 184
    let size: CGFloat

    func body(content: Content) -> some View {
        content
            .frame(width: size, height: size)
            .padding(Theme.Spacing.md)
            .background(Color.white, in: .rect(cornerRadius: Theme.Radius.control))
            .clipShape(.rect(cornerRadius: Theme.Radius.control))
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.control).stroke(Theme.separator))
    }
}

extension View {
    /// The shared secondary button styles draw the same when disabled, so an
    /// unavailable Devices action is also dimmed.
    func dimmedAndDisabled(_ disabled: Bool) -> some View {
        self.disabled(disabled).opacity(disabled ? 0.45 : 1)
    }
}
