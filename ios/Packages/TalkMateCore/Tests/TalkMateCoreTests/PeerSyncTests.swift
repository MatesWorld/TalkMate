import Foundation
import Testing
@testable import TalkMateCore

private let fingerprint = String(repeating: "ab", count: 32)
private let secret = "q8Zr1mT0bV3xW6yE2nA9cQ"

@Test func aSyncLinkTheDesktopWritesIsRead() throws {
    // As the desktop writes it (src-tauri/src/network_sync/wire.rs `link`): every character but the
    // unreserved ones percent-encoded, a space as "%20".
    let link = try #require(SyncPairingLink(
        "talkmate://sync?v=1&code=\(secret)&fp=\(fingerprint)&port=47821&id=pc1&name=Anshy%27s%20PC&host=192.168.1.20&host=100.64.0.7&future=1"))
    #expect(link.code == secret)
    #expect(link.fingerprint == fingerprint)
    #expect(link.port == 47821)
    #expect(link.computer == "pc1")
    #expect(link.name == "Anshy's PC")
    #expect(link.hosts == ["192.168.1.20", "100.64.0.7"])
}

@Test func aSyncLinkWithoutWhatThePhoneNeedsIsRefused() {
    let rest = "port=47821&id=pc1&name=PC&host=192.168.1.20"
    #expect(SyncPairingLink("talkmate://sync?v=1&code=\(secret)&fp=\(fingerprint)&\(rest)") != nil)
    // Another version, a Connected Computer's code, or no key to trust.
    #expect(SyncPairingLink("talkmate://sync?v=2&code=\(secret)&fp=\(fingerprint)&\(rest)") == nil)
    #expect(SyncPairingLink("talkmate://pair?v=1&code=\(secret)&fp=\(fingerprint)&\(rest)") == nil)
    #expect(SyncPairingLink("talkmate://sync?v=1&code=\(secret)&\(rest)") == nil)
    // The six digits are for a computer that types them.
    #expect(SyncPairingLink("talkmate://sync?v=1&code=482913&fp=\(fingerprint)&\(rest)") == nil)
    // Addresses only, never a name someone else could answer for.
    #expect(SyncPairingLink("talkmate://sync?v=1&code=\(secret)&fp=\(fingerprint)&port=47821&id=pc1&name=PC&host=evil.example") == nil)
    #expect(SyncPairingLink("talkmate://sync?v=1&code=\(secret)&fp=\(fingerprint)&port=0&id=pc1&name=PC&host=192.168.1.20") == nil)
}

@Test func aComputerLearnsItsNameAndAddressesFromItsHello() throws {
    let computer = SyncedComputer(id: "pc1", name: "PC", fingerprint: fingerprint, port: 47821, hosts: ["192.168.1.20"])
    let hello = try JSONDecoder().decode(PeerHello.self, from: Data(
        #"{"id":"pc1","name":"Desk PC","kind":"computer","port":47822,"hosts":["10.0.0.5","not-an-address"],"api":1}"#.utf8))
    let learned = computer.learning(hello, answeredAt: "100.64.0.7")
    #expect(learned.name == "Desk PC")
    #expect(learned.port == 47822)
    #expect(learned.hosts == ["100.64.0.7", "10.0.0.5", "192.168.1.20"])
    #expect(computer.learning(nil, answeredAt: "192.168.1.20") == computer)
}

@Test func aPhonesHelloIsWhatTheDesktopAccepts() throws {
    let hello = PeerHello(id: "3f0c9a1e-7a65-4f8e-9e0b-2b6a3c9d1e42", name: "iPhone", system: "iPhone")
    let json = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(hello)) as? [String: Any])
    #expect(json["kind"] as? String == "phone")
    #expect(json["port"] as? Int == 0)
    #expect(json["api"] as? Int == 1)
}

@Test func refusalsSayWhatToDo() {
    let body = { (problem: String) in Data(#"{"error":{"problem":"\#(problem)","message":"no"}}"#.utf8) }
    #expect(PeerProblem(status: 200, body: Data()) == nil)
    #expect(PeerProblem(status: 401, body: body("unknown_device")) == .removed)
    #expect(PeerProblem(status: 403, body: body("sync_off")) == .offThere)
    #expect(PeerProblem(status: 403, body: body("wrong_code")) == .code)
    #expect(PeerProblem(status: 410, body: body("code_used")) == .code)
    #expect(PeerProblem(status: 503, body: body("off")) == .unreachable)
    #expect(PeerProblem(status: 500, body: Data("not json".utf8)) == .failed)
}

@Test func clipboardSharingStartsOff() {
    #expect(!SyncKind.defaults.contains(.clipboard))
    #expect(SyncKind.allCases.contains(.clipboard))
}

@Test func computersThatWereSwitchedOffAreLeftOut() throws {
    let saved = { (id: String, sync: String) in
        #"{"id":"\#(id)","name":"PC","fingerprint":"\#(fingerprint)","port":47821,"hosts":["192.168.1.20"]\#(sync)}"#
    }
    let old = try SyncedComputer.read(Data("[\(saved("on", #","sync":true"#)),\(saved("off", #","sync":false"#))]".utf8))
    #expect(old.paired.map(\.id) == ["on"])
    #expect(old.switchedOff == ["off"])
    // Saved since the switch went.
    let new = try SyncedComputer.read(JSONEncoder().encode(old.paired))
    #expect(new.paired == old.paired)
    #expect(new.switchedOff.isEmpty)
}
