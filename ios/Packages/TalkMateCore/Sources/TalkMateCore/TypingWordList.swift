// Adapted from Hex (github.com/anomalyco/hex, ios/HEXShared/Spelling/HexWordList.swift), MIT License,
// Copyright (c) 2026 Christopher Langton. English only here.
import Darwin
import Foundation

/// One of Hex's sorted word lists beside the typing model. Each line is a lowercase word, alone or
/// followed by a tab and a value, sorted by its UTF-8 bytes. The file is memory-mapped read-only and
/// searched in place, so it costs only the clean pages a lookup touches, which iOS can drop.
public final class TypingWordList: @unchecked Sendable {
    /// How often books write a word with a capital, in percent, for words that often have one.
    public static let names = bundled("names")
    /// Words with a spelling of their own ("github" → "GitHub").
    public static let spellings = bundled("spellings")
    /// Real words the typing model leaves out.
    public static let valid = bundled("valid")

    private let base: UnsafePointer<UInt8>
    private let byteCount: Int

    private static func bundled(_ kind: String) -> TypingWordList? {
        Bundle.module.url(forResource: "en", withExtension: kind).flatMap(TypingWordList.init(url:))
    }

    public init?(url: URL) {
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_size > 0 else { return nil }
        let size = Int(info.st_size)
        guard let mapped = mmap(nil, size, PROT_READ, MAP_PRIVATE, fd, 0), mapped != MAP_FAILED else { return nil }
        let bytes = UnsafePointer(mapped.assumingMemoryBound(to: UInt8.self))
        guard bytes[size - 1] == 10 else { munmap(mapped, size); return nil }
        base = bytes
        byteCount = size
    }

    deinit { munmap(UnsafeMutableRawPointer(mutating: base), byteCount) }

    /// Whether the list has `word`, given in lowercase.
    public func contains(_ word: String) -> Bool { line(of: word) != nil }

    /// The number after `word`'s tab, or nil.
    public func percent(of word: String) -> Int? { text(of: word).flatMap { Int($0) } }

    /// The text after `word`'s tab, or nil.
    public func text(of word: String) -> String? {
        guard let (end, next) = line(of: word), end < next else { return nil }
        return String(decoding: UnsafeBufferPointer(start: base + end + 1, count: next - end - 1), as: UTF8.self)
    }

    /// Where `word`'s line ends (its tab or newline) and where its newline is.
    private func line(of word: String) -> (end: Int, next: Int)? {
        var word = word
        return word.withUTF8 { key -> (Int, Int)? in
            guard !key.isEmpty else { return nil }
            var lo = 0, hi = byteCount
            while lo < hi {
                // The line holding the middle byte: back to its start, on to its tab or newline.
                var start = (lo + hi) / 2
                while start > lo, base[start - 1] != 10 { start -= 1 }
                var end = start
                while base[end] != 10, base[end] != 9 { end += 1 }
                var next = end
                while base[next] != 10 { next += 1 }
                var order = 0
                var k = 0
                while order == 0, k < key.count, start + k < end {
                    order = Int(base[start + k]) - Int(key[k])
                    k += 1
                }
                if order == 0 { order = (end - start) - key.count }
                if order == 0 { return (end, next) }
                if order < 0 { lo = next + 1 } else { hi = start }
            }
            return nil
        }
    }
}
