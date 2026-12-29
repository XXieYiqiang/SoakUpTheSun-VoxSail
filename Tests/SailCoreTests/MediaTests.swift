import Foundation
import Testing
@testable import MacBridge

@MainActor
struct MediaTests {
    @Test func closedPeerCannotStartAnotherOffer() async {
        let peer = MediaPeer()
        peer.close()
        await #expect(throws: CancellationError.self) {
            try await peer.offer(testOnly: true, operating: true)
        }
        #expect(peer.captureState == .closed)
    }

    @Test func cancelledBeforeMainActorRuns() async {
        let peer = MediaPeer()
        defer { peer.close() }
        let offer = Task { @MainActor in try await peer.offer(testOnly: true, operating: true) }
        offer.cancel()
        await #expect(throws: CancellationError.self) { try await offer.value }
        #expect(peer.captureState == .connecting)
    }
}
