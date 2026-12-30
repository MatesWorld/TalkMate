import Foundation
import Testing
@testable import TalkMateCore

private let fingerprint = "5cd252fb0ce8932436faf8ccd1040981b89ee4ad6b9fe9e2a2b7e71aacb27cd3"
/// A code's secret, as the server README's example link has it.
private let secret = "q8Zr1mT0bV3xW6yE2nA9cQ"

@Test func aLinkTheServerWritesIsRead() throws {
    // A link as ServeMate writes it (server/src/network.rs `pairing_link`): the secret is 16
    // random bytes in URL-safe base64, and the query is a form's.
    var bytes = [UInt8](repeating: 0, count: 16)
    for index in bytes.indices { bytes[index] = UInt8.random(in: 0...255) }
    let code = Data(bytes).base64EncodedString().replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    let link = try #require(PairingLink("talkmate://pair?v=2&code=\(code)&fp=\(fingerprint)&port=47956&id=dccf27f5d3d24830&name=Anshuman%E2%80%99s+MacBook+Air&host=192.168.86.35"))
    #expect(link.code == code && link.name == "Anshuman’s MacBook Air" && link.port == 47956)
}

@Test func pairingLinkParses() throws {
    // As the server writes it: a form's query, where a space is "+".
    let link = try #require(PairingLink(" talkmate://pair?v=2&code=\(secret)&fp=\(fingerprint)&port=47823&id=9f2c41d07ab3e658&name=Anshy%27s+Mac%2BPro&host=192.168.1.20&host=100.101.102.103&future=1\n"))
    #expect(link.code == secret)
    #expect(link.fingerprint == fingerprint)
    #expect(link.port == 47823)
    #expect(link.server == "9f2c41d07ab3e658")
    #expect(link.name == "Anshy's Mac+Pro")
    #expect(link.hosts == ["192.168.1.20", "100.101.102.103"])

    let rest = "port=47823&id=abc&name=Mac&host=192.168.1.20"
    #expect(PairingLink("talkmate://pair?v=2&code=\(secret)&fp=\(fingerprint)&\(rest)") != nil)
    #expect(PairingLink("https://pair?v=2&code=\(secret)&fp=\(fingerprint)&\(rest)") == nil)
    // The six digits are for a computer that types them; a phone's link carries the secret.
    for code in ["482913", String(secret.dropLast()), secret + "A", "q8Zr1mT0bV3xW6yE2nA9c=", "q8Zr1mT0bV3xW6yE2nA9c+"] {
        #expect(PairingLink("talkmate://pair?v=2&code=\(code)&fp=\(fingerprint)&\(rest)") == nil)
    }
    #expect(PairingLink("talkmate://pair?v=2&code=q8Zr1mT0-V3xW6yE2nA9_Q&fp=\(fingerprint)&\(rest)") != nil)
    #expect(PairingLink("talkmate://pair?v=2&code=\(secret)&fp=\(fingerprint)&port=0&id=abc&name=Mac&host=192.168.1.20") == nil)
    #expect(PairingLink("talkmate://pair?v=2&code=\(secret)&fp=\(fingerprint)&port=47823&id=abc&name=Mac") == nil)
    // A link names addresses only, never a name someone else could answer for.
    #expect(PairingLink("talkmate://pair?v=2&code=\(secret)&fp=\(fingerprint)&port=47823&id=abc&name=Mac&host=evil.example.com") == nil)
    // Without the key's fingerprint, as an older TalkMate shows it, the user is asked for a new code.
    for old in ["talkmate://pair?v=1&code=\(secret)&\(rest)", "talkmate://pair?v=2&code=\(secret)&\(rest)",
                "talkmate://pair?v=2&code=\(secret)&fp=\(fingerprint.uppercased())&\(rest)",
                "talkmate://pair?v=2&code=\(secret)&fp=\(fingerprint.dropLast())&\(rest)"] {
        #expect(PairingLink(old) == nil)
        #expect(PairingLink.isOutdated(old))
    }
    #expect(!PairingLink.isOutdated("hello"))
}

@Test func aKeysFingerprintIsTheHashOfItsSubjectPublicKeyInfo() throws {
    // The server README's worked example: a P-256 key's SubjectPublicKeyInfo and its fingerprint.
    let info = try #require(Data(base64Encoded: "MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEaxfR8uEsQkf4vOblY6RA8ncDfYEt6zOg9KE5RdiYwpZP40Li/hp/m47n60p8D54WK84zV2sxXs7LtkBoN79R9Q=="))
    // Security reads a public key as its point alone, which is the structure's last 65 bytes.
    let attributes: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeyClass: kSecAttrKeyClassPublic]
    let key = try #require(SecKeyCreateWithData(info.suffix(65) as CFData, attributes as CFDictionary, nil))
    #expect(ServerKey.fingerprint(of: key) == fingerprint)
    #expect(ServerKey.isFingerprint(fingerprint))

    // Any other key has another fingerprint, and a key that is not P-256 has none.
    let other = try #require(SecKeyCreateRandomKey([kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeySizeInBits: 256] as CFDictionary, nil))
    #expect(ServerKey.fingerprint(of: try #require(SecKeyCopyPublicKey(other))) != fingerprint)
    let rsa = try #require(SecKeyCreateRandomKey([kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 2048] as CFDictionary, nil))
    #expect(ServerKey.fingerprint(of: try #require(SecKeyCopyPublicKey(rsa))) == nil)
}

@Test func aMovedComputerIsAskedAtItsNewAddressFirst() {
    let computer = ConnectedComputer(id: "abc", name: "Mac", port: 47800, hosts: ["192.168.1.20", "100.64.0.2"], device: "d1",
                                     fingerprint: fingerprint)
    let moved = computer.moved(to: "192.168.1.31", port: 47801)
    #expect(moved.hosts == ["192.168.1.31", "192.168.1.20", "100.64.0.2"])
    #expect(moved.port == 47801)
    #expect(moved.id == "abc" && moved.device == "d1" && moved.fingerprint == fingerprint)
    // An address it already had moves to the front, once.
    #expect(computer.moved(to: "100.64.0.2", port: 47800).hosts == ["100.64.0.2", "192.168.1.20"])
}

@Test func theAddressesAComputerGivesAreKeptAfterTheOneItAnsweredAt() {
    let computer = ConnectedComputer(id: "abc", name: "Mac", port: 47800, hosts: ["192.168.1.20", "100.64.0.2"], device: "d1",
                                     fingerprint: fingerprint)
    let added = computer.adding(["192.168.1.20", "100.64.0.9", "fd7a::1", "mac.local"], answeredAt: "192.168.1.20")
    #expect(added.hosts == ["192.168.1.20", "100.64.0.9", "100.64.0.2"])
    // Nothing new keeps the computer as it was, and the list never grows past its limit.
    #expect(computer.adding(["192.168.1.20"], answeredAt: "192.168.1.20") == computer)
    let many = (1...20).map { "10.0.0.\($0)" }
    #expect(computer.adding(many, answeredAt: "192.168.1.20").hosts.count == ConnectedComputer.mostHosts)
}

@Test func theComputersChoicesDecideWhatItRuns() throws {
    func status(speech: String?, installed: Bool = true, times: String = "", cleanup: String = "null") throws -> ComputerStatus {
        let json = """
        {"name":"TalkMate Server","version":"0.1.0","api":2,"id":"abc","computer":"Mac","system":"macOS",
         "models":[{"id":"fluid_speech_pro","kind":"speech","installed":\(installed)\(times)},{"id":"s1_mini","kind":"text","installed":true}],
         "speech":\(speech.map { "\"\($0)\"" } ?? "null"),"cleanup":\(cleanup),"devices":[]}
        """
        return try JSONDecoder().decode(ComputerStatus.self, from: Data(json.utf8))
    }
    #expect(try status(speech: "fluid_speech_pro").speechModel == "fluid_speech_pro")
    // Nothing chosen, or a choice still downloading, leaves speech to this device.
    #expect(try status(speech: nil).speechModel == nil)
    #expect(try status(speech: "fluid_speech_pro", installed: false).speechModel == nil)
    // Only a model that says it times its tokens is asked for their times.
    #expect(try status(speech: "fluid_speech_pro", times: #","token_times":true"#).speechModelTimesTokens)
    #expect(try !status(speech: "fluid_speech_pro").speechModelTimesTokens)

    #expect(try status(speech: nil).cleanupChoice == nil)
    let own = #"{"provider":"local","kind":"completion","model":"s1_mini","ready":true,"writing_style":true}"#
    #expect(try status(speech: nil, cleanup: own).cleanupChoice == .model(.precise))
    let imported = own.replacingOccurrences(of: "s1_mini", with: "custom-example")
    #expect(try status(speech: nil, cleanup: imported).cleanupChoice == nil)
    let miniDictate = own.replacingOccurrences(of: "s1_mini", with: "minidictate_01")
    #expect(try status(speech: nil, cleanup: miniDictate).cleanupChoice == .model(.miniDictate))
    let chat = #"{"provider":"chatgpt","kind":"chat","model":"gpt-5.6-luna","ready":true}"#
    #expect(try status(speech: nil, cleanup: chat).cleanupChoice == .chat(provider: "chatgpt", model: "gpt-5.6-luna"))
    // A provider that is not ready, or a model TalkMate does not know, cannot clean there.
    #expect(try status(speech: nil, cleanup: chat.replacingOccurrences(of: "true", with: "false")).cleanupChoice == nil)
    #expect(try status(speech: nil, cleanup: own.replacingOccurrences(of: "s1_mini", with: "other")).cleanupChoice == nil)
}

@Test func audioTravelsAs16BitSamples() throws {
    let body = ComputerRequest.speech(model: "fluid_speech_pro", samples: [0, 1, -1, 2], tokenTimes: true)
    let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
    #expect(json["model"] as? String == "fluid_speech_pro")
    #expect(json["token_times"] as? Bool == true)
    let audio = try #require((json["audio"] as? String).flatMap { Data(base64Encoded: $0) })
    // Little-endian, and a sample past full scale is held at it.
    #expect(Array(audio) == [0, 0, 0xFF, 0x7F, 0x01, 0x80, 0xFF, 0x7F])
}

@Test func aTranscriptsTokensKeepTheirTimes() throws {
    let reply = #"{"text":"Hello there","tokens":[{"id":1,"p":null,"t0_ms":80,"t1_ms":160,"text":" Hello"},{"id":2,"p":null,"t0_ms":480,"t1_ms":560,"text":" there"}]}"#
    let heard = try JSONDecoder().decode(ComputerRequest.Heard.self, from: Data(reply.utf8))
    #expect(heard.text == "Hello there")
    #expect(heard.timedTokens.map(\.text) == [" Hello", " there"])
    #expect(heard.timedTokens.map(\.start) == [0.08, 0.48])
    #expect(RecentSpeech.keptText(tokens: heard.timedTokens, from: 0.4) == "there")
}

@Test func aCompletionEndsWhereThisDeviceWouldHaveStoppedIt() throws {
    func completed(_ text: String, _ finish: String) throws -> ComputerRequest.Completed {
        try JSONDecoder().decode(ComputerRequest.Completed.self, from: JSONSerialization.data(withJSONObject: ["text": text, "finish": finish]))
    }
    #expect(try completed("Hello there.", "stop").end { _ in false } == .finished("Hello there."))
    // The computer wrote on past the point the text after the cursor resumed.
    #expect(try completed("Hello there. And more", "stop").end { $0.hasSuffix(".") } == .finished("Hello there."))
    #expect(try completed("Hello there and", "length").end { _ in false } == .ranOn)
    #expect(try completed("", "context").end { _ in false } == .contextLimit)
}

@Test func aRefusalNamesItsProblem() {
    func problem(_ name: String) -> ComputerProblem { ComputerProblem(body: Data(#"{"error":{"problem":"\#(name)","message":"m"}}"#.utf8)) }
    #expect(problem("wrong_code") == .wrongCode)
    #expect(problem("too_many_tries") == .wrongCode)
    #expect(problem("wrong_key") == .wrongKey)
    #expect(problem("upstream") == .other)
    #expect(ComputerProblem(body: Data("not json".utf8)) == .other)
}

@Test func aFieldWithoutAValueIsLeftOut() throws {
    let body = ComputerRequest.text(provider: "claude_code", model: nil, instructions: "Clean.", input: "hello")
    let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: String])
    #expect(json == ["provider": "claude_code", "instructions": "Clean.", "input": "hello"])
}

@Test func theScreenSaysWhyTheIPhoneTookOver() {
    #expect(ComputerTakeover.Reason.away.message.hasSuffix("Using this device instead"))
    #expect(ComputerTakeover.Reason.broken.message.hasSuffix("Using this device instead"))
    var said: ComputerTakeover.Reason?
    #expect(ComputerTakeover.note(computerWorked: false, tookOver: .away, said: &said))
    // Every dictation after, until the computer does the work again, says nothing.
    #expect(!ComputerTakeover.note(computerWorked: false, tookOver: .away, said: &said))
    #expect(!ComputerTakeover.note(computerWorked: true, tookOver: nil, said: &said))
    #expect(ComputerTakeover.note(computerWorked: false, tookOver: .away, said: &said))
    // A computer that answers but is broken is said on every dictation.
    #expect(ComputerTakeover.note(computerWorked: false, tookOver: .broken, said: &said))
    #expect(ComputerTakeover.note(computerWorked: false, tookOver: .broken, said: &said))
    // Away again after that is a new switch, said once.
    #expect(ComputerTakeover.note(computerWorked: false, tookOver: .away, said: &said))
    #expect(!ComputerTakeover.note(computerWorked: false, tookOver: .away, said: &said))
    // Without a paired computer there is nothing to take over from.
    said = nil
    #expect(!ComputerTakeover.note(computerWorked: false, tookOver: nil, said: &said))
}

@Test func theComputerDoesAllTheWorkOnlyWhenEverythingChosenThereWorks() throws {
    func state(speech: String? = "fluid_speech_pro", installed: Bool = true, cleanup: String = "null") throws -> ComputerState {
        let json = """
        {"api":2,"id":"abc","speech":\(speech.map { "\"\($0)\"" } ?? "null"),"cleanup":\(cleanup),
         "models":[{"id":"fluid_speech_pro","installed":\(installed)}]}
        """
        return ComputerState(try JSONDecoder().decode(ComputerStatus.self, from: Data(json.utf8)))
    }
    let own = #"{"provider":"local","kind":"completion","model":"s1_mini","ready":true}"#
    #expect(ComputerState(nil) == .away)
    // Speech ready, and cleanup ready or not chosen there.
    #expect(try state() == .ready)
    #expect(try state(cleanup: own) == .ready)
    // Speech not chosen or not downloaded, or cleanup chosen but not ready or unknown.
    #expect(try state(speech: nil) == .broken)
    #expect(try state(installed: false) == .broken)
    #expect(try state(cleanup: own.replacingOccurrences(of: "true", with: "false")) == .broken)
    #expect(try state(cleanup: own.replacingOccurrences(of: "s1_mini", with: "other")) == .broken)
    #expect(try state(speech: nil, cleanup: own) == .broken)
}

/// A new dictation and Re-transcribe both clean by the AI Text Cleanup setting of now.
@Test func cleanupRunsWhereTheSettingsOfNowSay() {
    // Off now: never cleaned, whatever the first run did.
    #expect(CleanupPlace(cleanupOn: false, transcribedOnComputer: false, computerCleans: false) == .none)
    #expect(CleanupPlace(cleanupOn: false, transcribedOnComputer: true, computerCleans: true) == .none)
    // On now: cleaned, on this device unless the computer transcribed it.
    #expect(CleanupPlace(cleanupOn: true, transcribedOnComputer: false, computerCleans: true) == .device)
    #expect(CleanupPlace(cleanupOn: true, transcribedOnComputer: true, computerCleans: true) == .computer)
    // The computer transcribed it with no cleanup chosen there: it stays as transcribed.
    #expect(CleanupPlace(cleanupOn: true, transcribedOnComputer: true, computerCleans: false) == .none)
}

// Settings › Computer › Use computer.

private let pairedComputer = ConnectedComputer(id: "abc", name: "Mac", port: 47800, hosts: ["192.168.1.20"], device: "d1",
                                               fingerprint: fingerprint)

@Test func useComputerIsOnForAPairingSavedBeforeTheSwitch() {
    let suite = "ComputerUseTests.\(UUID().uuidString)"
    let store = UserDefaults(suiteName: suite)!
    defer { store.removePersistentDomain(forName: suite) }
    #expect(ComputerUse.isOn(in: store))
    #expect(ComputerUse.active(pairedComputer, in: store) == pairedComputer)
}

@Test func useComputerOffKeepsThePairingButNoDictationUsesIt() {
    let suite = "ComputerUseTests.\(UUID().uuidString)"
    let store = UserDefaults(suiteName: suite)!
    defer { store.removePersistentDomain(forName: suite) }
    store.set(false, forKey: ComputerUse.key)
    #expect(!ComputerUse.isOn(in: UserDefaults(suiteName: suite)))
    #expect(ComputerUse.active(pairedComputer, in: store) == nil)
    // Back on without pairing again.
    store.set(true, forKey: ComputerUse.key)
    #expect(ComputerUse.active(pairedComputer, in: store) == pairedComputer)
}

@Test func forgettingOrPairingAgainStartsWithTranscriptionOff() {
    let suite = "ComputerUseTests.\(UUID().uuidString)"
    let store = UserDefaults(suiteName: suite)!
    defer { store.removePersistentDomain(forName: suite) }
    store.set(false, forKey: ComputerUse.key)
    ComputerUse.reset(in: store)
    #expect(!ComputerUse.isOn(in: store))
}

@Test func aStandaloneComputerRecognizesOnlyTheStylesItsOwnerChanged() throws {
    let json = """
    {"id":"abc","api":2,"devices":[],"models":[],
     "own_instructions":{"base":"Old base","formal":"Old formal"},
     "instructions":{"base":null,"formal":"Custom","semi_formal":null}}
    """
    let computer = try JSONDecoder().decode(ComputerStatus.self, from: Data(json.utf8))
    var settings = DictationSettings()
    settings.style = .formal
    settings.format = .email
    let formal = computer.cleanupInstructions(CleanupPrompt.instructions(for: settings), style: settings.style)
    #expect(formal.hasPrefix("Old base\n\nOld formal\n\nFormat: an email"))
    settings.style = .semiFormal
    let casual = CleanupPrompt.instructions(for: settings)
    #expect(computer.cleanupInstructions(casual, style: settings.style) == casual)
}

@Test func aChatWarmupSendsTheFinalInstructionsWithoutTheMessage() throws {
    var settings = DictationSettings()
    settings.format = .email
    settings.vocabulary = [.init("TalkMate")]
    settings.shortcuts = [.init(phrase: "brb", replacement: "be right back")]
    let instructions = CleanupPrompt.instructions(for: settings)
    let body = ComputerRequest.warm(provider: "claude_code", model: "opus", instructions: instructions)
    let json = try #require(try JSONSerialization.jsonObject(with: body) as? [String: String])
    #expect(json["input"] == nil)
    _ = try CleanupPipeline.clean("um hi", settings: settings, context: nil, chat: { actual, _ in
        #expect(json["instructions"] == actual)
        return "<cleaned>Hi</cleaned>"
    })
}
