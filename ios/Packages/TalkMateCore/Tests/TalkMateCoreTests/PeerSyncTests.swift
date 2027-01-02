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

@Test func eitherSideCanRequestFreshPreferencesWhenPairingAgain() throws {
    let phone = PeerHello(id: "phone", name: "iPad", system: "iPad")
    let data = PeerRequest.pair(secret: secret, phone: phone, fresh: true)
    let sent = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(sent["fresh"] as? Bool == true)
    let current = Data(#"{"key":"test","device":{"id":"desk"},"fresh":true}"#.utf8)
    let older = Data(#"{"key":"test","device":{"id":"desk"}}"#.utf8)
    #expect(try JSONDecoder().decode(PeerRequest.Paired.self, from: current).fresh == true)
    #expect(try JSONDecoder().decode(PeerRequest.Paired.self, from: older).fresh == nil)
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

@Test func newPairsStartWithAllListsButNoTranscription() {
    var choices = PeerChoices.initial(SyncKind.defaults)
    #expect(choices.sharedKinds == SyncKind.allCases)
    #expect(choices["transcription"]?.on == false)
    choices.change("clipboard", on: false)
    #expect(!choices.sharedKinds.contains(.clipboard))
    #expect(choices["clipboard"]?.merged(with: PeerChoice(true, revision: 1)).on == false)
    #expect(choices["clipboard"]?.merged(with: PeerChoice(true, revision: 2)).on == true)
}

@Test func keyboardSharesCopiesOnlyWhenEnabledAndLeavesNotesAndDictationsToTheApp() {
    var choices = PeerChoices.initial(SyncKind.defaults)
    #expect(choices.keyboardKinds == [.shortcut, .vocabulary, .clipboard])
    choices.change("clipboard", on: false)
    #expect(choices.keyboardKinds == [.shortcut, .vocabulary])
    #expect(PeerChoices.initial([.clipboard]).keyboardKinds == [.clipboard])
    #expect(PeerChoices.initial([.note, .dictation]).keyboardKinds.isEmpty)
}

@Test func aConfirmedRemovalSurvivesReloadButDoesNotDisableANewPairing() throws {
    let suite = "removal.\(UUID())"
    let shared = try #require(UserDefaults(suiteName: suite))
    defer { shared.removePersistentDomain(forName: suite) }
    let link = try #require(SyncPairingLink("talkmate://sync?v=1&code=\(secret)&fp=\(fingerprint)&port=47821&id=pc&name=PC&host=192.168.1.20"))
    let first = SyncedComputer(link)
    let saved = try JSONEncoder().encode([first])
    let keyboard = try #require(SyncedComputer.read(saved).paired.first)
    #expect(!keyboard.wasRemoved(in: shared))
    first.recordRemoval(in: shared)
    #expect(keyboard.wasRemoved(in: shared))
    let pairedAgain = SyncedComputer(link)
    #expect(!pairedAgain.wasRemoved(in: shared))
    pairedAgain.recordRemoval(in: shared)
    keyboard.recordRemoval(in: shared)
    #expect(pairedAgain.wasRemoved(in: shared))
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

@Test func aSingleScanKeepsBothPairingCodesAndTheirSeparateIdentities() throws {
    let sync = "talkmate://sync?v=1&code=\(secret)&fp=\(fingerprint)&port=47821&id=pc&name=PC&host=192.168.1.20"
    let server = String(repeating: "cd", count: 32)
    let models = "talkmate%3A%2F%2Fpair%3Fv%3D2%26code%3D\(secret)%26fp%3D\(server)%26port%3D47956%26id%3Dai%26name%3DMy%2BPC%26host%3D"
    let offer = try #require(SyncPairingLink(sync + "&models=" + models + "192.168.1.20"))
    #expect(offer.computer == "pc" && offer.fingerprint == fingerprint)
    #expect(offer.models?.server == "ai" && offer.models?.fingerprint == server)
    #expect(offer.models?.name == "My PC")
    #expect(SyncPairingLink(sync)?.models == nil)
    #expect(SyncPairingLink(sync + "&models=invalid") == nil)
    #expect(SyncPairingLink(sync + "&models=" + models + "192.168.1.21") == nil)
}
