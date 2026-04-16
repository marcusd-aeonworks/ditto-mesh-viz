import SwiftUI
import DittoSwift

struct PresenceGraphView: View {
    let ditto: Ditto

    @State private var localPeer: Peer?
    @State private var remotePeers: [Peer] = []
    @State private var observer: DittoObserver?

    var body: some View {
        GeometryReader { geo in
            let center = CGPoint(x: geo.size.width / 2, y: geo.size.height / 2)
            let radius = min(geo.size.width, geo.size.height) * 0.38

            ZStack {
                Canvas { ctx, _ in
                    for (i, peer) in remotePeers.enumerated() {
                        let p = peerPosition(i, total: remotePeers.count, center: center, radius: radius)
                        var path = Path()
                        path.move(to: center)
                        path.addLine(to: p)
                        ctx.stroke(
                            path,
                            with: .color(edgeColor(for: peer)),
                            style: StrokeStyle(lineWidth: 2, dash: peer.connections.isEmpty ? [4, 4] : [])
                        )
                    }
                }

                PeerNode(label: localPeer?.displayName ?? "me", isLocal: true)
                    .position(center)

                ForEach(Array(remotePeers.enumerated()), id: \.element.peerKeyString) { i, peer in
                    PeerNode(label: peer.displayName, isLocal: false)
                        .position(peerPosition(i, total: remotePeers.count, center: center, radius: radius))
                }
            }
        }
        .background(Color(white: 0.08))
        .onAppear { startObserving() }
        .onDisappear { observer?.stop() }
    }

    private func peerPosition(_ i: Int, total: Int, center: CGPoint, radius: CGFloat) -> CGPoint {
        guard total > 0 else { return center }
        let angle = (2 * .pi / Double(total)) * Double(i) - .pi / 2
        return CGPoint(x: center.x + radius * cos(angle), y: center.y + radius * sin(angle))
    }

    private func edgeColor(for peer: Peer) -> Color {
        guard let type = peer.connections.first?.type else { return .gray.opacity(0.4) }
        switch type {
        case .bluetooth:   return .blue
        case .accessPoint: return .green
        case .p2pWifi:     return .orange
        case .webSocket:   return .purple
        @unknown default:  return .gray
        }
    }

    private func startObserving() {
        observer = ditto.presence.observe { graph in
            DispatchQueue.main.async {
                self.localPeer = graph.localPeer
                self.remotePeers = graph.remotePeers
            }
        }
    }
}

private struct PeerNode: View {
    let label: String
    let isLocal: Bool

    var body: some View {
        VStack(spacing: 4) {
            Circle()
                .fill(isLocal ? Color.white : Color.cyan)
                .frame(width: isLocal ? 28 : 20, height: isLocal ? 28 : 20)
                .overlay(Circle().stroke(Color.black.opacity(0.3), lineWidth: 1))
            Text(label)
                .font(.caption2)
                .foregroundStyle(.white)
                .lineLimit(1)
        }
    }
}

private extension Peer {
    var displayName: String {
        if let data = metadata["name"] as? String { return data }
        return String(peerKeyString.prefix(6))
    }
}
