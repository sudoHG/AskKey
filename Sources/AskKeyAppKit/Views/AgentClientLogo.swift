import SwiftUI

/// Product marks retain their original colors on a white tile in either appearance.
struct AgentClientLogo: View {
    let client: AgentClient
    var compact = false

    private static let marks: [AgentClient: NSImage] = {
        var result: [AgentClient: NSImage] = [:]
        for client in AgentClient.allCases {
            let name = client == .claudeCode ? "claude-code" : client.proofID
            if let url = Bundle.module.url(forResource: name, withExtension: "png") {
                result[client] = NSImage(contentsOf: url)
            }
        }
        return result
    }()

    var body: some View {
        let size: CGFloat = compact ? 17 : 21
        let image = Image(nsImage: Self.marks[client] ?? NSImage())
            .renderingMode(compact ? .template : .original)
            .resizable()
            .scaledToFit()
            .frame(width: size, height: size)
            .accessibilityHidden(true)
        if compact {
            image.foregroundStyle(Theme.textTertiary)
        } else {
            let shape = RoundedRectangle(cornerRadius: 8)
            image.frame(width: 34, height: 34)
                .background(.white, in: shape)
                .overlay(shape.strokeBorder(Color.black.opacity(0.12), lineWidth: 1))
        }
    }
}

/// Keep names together and let a long list of missing clients wrap.
struct AgentNameLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        layout(subviews, width: proposal.width ?? .infinity).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let positions = layout(subviews, width: bounds.width).positions
        for (view, point) in zip(subviews, positions) {
            view.place(at: CGPoint(x: bounds.minX + point.x, y: bounds.minY + point.y),
                       anchor: .topLeading, proposal: .unspecified)
        }
    }

    private func layout(_ views: Subviews, width: CGFloat) -> (size: CGSize, positions: [CGPoint]) {
        var positions: [CGPoint] = []
        var size = CGSize.zero
        var point = CGPoint.zero
        for view in views {
            let item = view.sizeThatFits(.unspecified)
            if point.x > 0 && point.x + item.width > width {
                point = CGPoint(x: 0, y: size.height + Theme.Spacing.sm)
            }
            positions.append(point)
            size.width = max(size.width, point.x + item.width)
            size.height = max(size.height, point.y + item.height)
            point.x += item.width + Theme.Spacing.xl
        }
        return (size, positions)
    }
}
