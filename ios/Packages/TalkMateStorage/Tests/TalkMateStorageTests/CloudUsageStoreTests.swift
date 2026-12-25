import Foundation
import Testing
import TalkMateCore
import TalkMateStorage

@Test func keyboardAndAppShareOnlyThisDevicesCloudRequests() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("usage.sqlite")
    let keyboard = CloudUsageStore(url: url)
    let app = CloudUsageStore(url: url)
    let now = Date(timeIntervalSince1970: 1_797_500_000)
    let request = try #require(CloudUsage.speech(.gemini, live: true, seconds: 8, date: now))
    try keyboard.append(request)
    try app.append(request)
    #expect(try app.recent(now: now) == [request, request])
    #expect(try keyboard.recent(now: now.addingTimeInterval(92 * 86400)).isEmpty)
    let other = CloudUsageStore(url: directory.appendingPathComponent("other.sqlite"))
    #expect(try other.recent(now: now).isEmpty)
}
