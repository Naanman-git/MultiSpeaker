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
    private let service = "multispeaker-v2"

    private struct SessionKeys {
        let send: SymmetricKey
        let receive: SymmetricKey

        init(code: String, hosting: Bool) {
            let secret = SymmetricKey(data: Data(code.utf8))
            let host = HMAC<SHA256>.authenticationCode(for: Data("MultiSpeaker v2 host".utf8), using: secret)
            let receiver = HMAC<SHA256>.authenticationCode(for: Data("MultiSpeaker v2 receiver".utf8), using: secret)
            send = SymmetricKey(data: Data(hosting ? host : receiver))
            receive = SymmetricKey(data: Data(hosting ? receiver : host))
        }
    }
    private var keys: SessionKeys?

    static func normalizedCode(_ code: String) -> String? {
        let value = code.filter { !$0.isWhitespace && $0 != "-" }.lowercased()
        guard value.utf8.count == 32, value.utf8.allSatisfy({
            (48...57).contains($0) || (97...102).contains($0)
        }) else { return nil }
        return value
    }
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
        SHA256.hash(data: Data(code.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    func host() -> String {
        stop()
        code = SymmetricKey(size: .bits128).withUnsafeBytes { bytes in
            bytes.map { String(format: "%02x", $0) }.joined()
        }
        keys = SessionKeys(code: code, hosting: true)
        let advertiser = MCNearbyServiceAdvertiser(peer: peer, discoveryInfo: ["pair": Self.fingerprint(code)], serviceType: service)
        advertiser.delegate = self
        self.advertiser = advertiser
        advertiser.startAdvertisingPeer()
        status = "Waiting for receiver"
        return code
    }

    func join(_ code: String) {
        stop()
        guard let code = Self.normalizedCode(code) else {
            status = "Invalid pairing key"
            return
        }
        self.code = code
        keys = SessionKeys(code: code, hosting: false)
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
        keys = nil
        code = ""
        session.disconnect()
        status = "Idle"
    }

    func send(_ data: Data, to peer: MCPeerID? = nil, reliable: Bool = false) {
        let peers = peer.map { [$0] } ?? session.connectedPeers
        guard !peers.isEmpty, let keys,
              let sealed = try? AES.GCM.seal(data, using: keys.send),
              let encrypted = sealed.combined else { return }
        try? session.send(encrypted, toPeers: peers, with: reliable ? .reliable : .unreliable)
    }

    func browser(_ browser: MCNearbyServiceBrowser, foundPeer peerID: MCPeerID, withDiscoveryInfo info: [String: String]?) {
        DispatchQueue.main.async {
            guard self.browser === browser, info?["pair"] == Self.fingerprint(self.code),
                  self.session.connectedPeers.isEmpty else { return }
            browser.invitePeer(peerID, to: self.session, withContext: nil, timeout: 10)
        }
    }
    func browser(_ browser: MCNearbyServiceBrowser, lostPeer peerID: MCPeerID) {}
    func advertiser(_ advertiser: MCNearbyServiceAdvertiser, didReceiveInvitationFromPeer peerID: MCPeerID,
                    withContext context: Data?, invitationHandler: @escaping (Bool, MCSession?) -> Void) {
        DispatchQueue.main.async {
            let accepted = self.advertiser === advertiser && context == nil
            invitationHandler(accepted, accepted ? self.session : nil)
        }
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
        DispatchQueue.main.async {
            guard data.count <= 1024, let keys = self.keys,
                  let sealed = try? AES.GCM.SealedBox(combined: data),
                  let plaintext = try? AES.GCM.open(sealed, using: keys.receive) else { return }
            self.onData?(plaintext, peerID)
        }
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
