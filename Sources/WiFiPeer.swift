import Foundation
import CryptoKit
import MultipeerConnectivity

final class WiFiPeer: NSObject, MCSessionDelegate, MCNearbyServiceAdvertiserDelegate, MCNearbyServiceBrowserDelegate, ObservableObject {
    @Published private(set) var status = "Idle"
    private let peer: MCPeerID
    private let session: MCSession
    private var advertiser: MCNearbyServiceAdvertiser?
    private var browser: MCNearbyServiceBrowser?
    private var code = ""
    private let service = "multispeaker"
    var onData: ((Data, MCPeerID) -> Void)?
    var onConnected: (() -> Void)?
    var onDisconnected: (() -> Void)?

    override init() {
        peer = MCPeerID(displayName: String(ProcessInfo.processInfo.hostName.prefix(45)))
        session = MCSession(peer: peer, securityIdentity: nil, encryptionPreference: .required)
        super.init()
        session.delegate = self
    }

    private static func fingerprint(_ code: String) -> String {
        SHA256.hash(data: Data(code.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func host() -> String {
        stop()
        code = String(format: "%08d", Int.random(in: 0...99_999_999))
        let advertiser = MCNearbyServiceAdvertiser(peer: peer, discoveryInfo: ["pair": Self.fingerprint(code)], serviceType: service)
        advertiser.delegate = self
        self.advertiser = advertiser
        advertiser.startAdvertisingPeer()
        status = "Waiting for receiver"
        return code
    }

    func join(_ code: String) {
        stop()
        self.code = code
        let browser = MCNearbyServiceBrowser(peer: peer, serviceType: service)
        browser.delegate = self
        self.browser = browser
        browser.startBrowsingForPeers()
        status = "Looking for host"
    }

    func stop() {
        advertiser?.stopAdvertisingPeer()
        browser?.stopBrowsingForPeers()
        advertiser = nil
        browser = nil
        session.disconnect()
        status = "Idle"
    }

    func send(_ data: Data, to peer: MCPeerID? = nil, reliable: Bool = false) {
        let peers = peer.map { [$0] } ?? session.connectedPeers
        guard !peers.isEmpty else { return }
        try? session.send(data, toPeers: peers, with: reliable ? .reliable : .unreliable)
    }

    func browser(_ browser: MCNearbyServiceBrowser, foundPeer peerID: MCPeerID, withDiscoveryInfo info: [String: String]?) {
        guard self.browser === browser, info?["pair"] == Self.fingerprint(code), session.connectedPeers.isEmpty else { return }
        browser.invitePeer(peerID, to: session, withContext: Data(code.utf8), timeout: 10)
    }
    func browser(_ browser: MCNearbyServiceBrowser, lostPeer peerID: MCPeerID) {}
    func advertiser(_ advertiser: MCNearbyServiceAdvertiser, didReceiveInvitationFromPeer peerID: MCPeerID,
                    withContext context: Data?, invitationHandler: @escaping (Bool, MCSession?) -> Void) {
        let accepted = self.advertiser === advertiser && context == Data(code.utf8)
        invitationHandler(accepted, accepted ? session : nil)
    }
    func browser(_ browser: MCNearbyServiceBrowser, didNotStartBrowsingForPeers error: Error) {
        DispatchQueue.main.async { self.status = error.localizedDescription }
    }
    func advertiser(_ advertiser: MCNearbyServiceAdvertiser, didNotStartAdvertisingPeer error: Error) {
        DispatchQueue.main.async { self.status = error.localizedDescription }
    }
    func session(_ session: MCSession, peer peerID: MCPeerID, didChange state: MCSessionState) {
        DispatchQueue.main.async {
            guard self.advertiser != nil || self.browser != nil else { return }
            if state == .connected { self.onConnected?() }
            if state == .notConnected && self.session.connectedPeers.isEmpty { self.onDisconnected?() }
            let names = self.session.connectedPeers.map(\.displayName)
            self.status = names.isEmpty ? (state == .connecting ? "Connecting…" : "Waiting for peer") : names.joined(separator: ", ")
        }
    }
    func session(_ session: MCSession, didReceive data: Data, fromPeer peerID: MCPeerID) {
        DispatchQueue.main.async { self.onData?(data, peerID) }
    }
    func session(_ session: MCSession, didReceive stream: InputStream, withName streamName: String, fromPeer peerID: MCPeerID) {}
    func session(_ session: MCSession, didStartReceivingResourceWithName resourceName: String, fromPeer peerID: MCPeerID, with progress: Progress) {}
    func session(_ session: MCSession, didFinishReceivingResourceWithName resourceName: String, fromPeer peerID: MCPeerID, at localURL: URL?, withError error: Error?) {}
}

enum WiFiWire {
    static var now: UInt64 { DispatchTime.now().uptimeNanoseconds }
    static let leadNs: UInt64 = 200_000_000
    static func append<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var value = value.littleEndian
        withUnsafeBytes(of: &value) { data.append(contentsOf: $0) }
    }
    static func read<T: FixedWidthInteger>(_ data: Data, _ offset: Int, as: T.Type) -> T {
        data.withUnsafeBytes { T(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: T.self)) }
    }
}
