//
//  JSONLReader.swift
//  ClaudeIsland
//
//  Chunked, incremental reading of Claude JSONL files (up to several hundred MB)
//

import Foundation

enum JSONLReader {
    private nonisolated static let chunkSize = 4 << 20

    /// Call `body` with each non-empty line found after `offset`, and return the offset to resume from.
    /// Reads in chunks so that large files never sit in memory as a whole.
    /// A last line still being written is left for the next call.
    /// The buffer passed to `body` is only valid during the call.
    nonisolated static func forEachLine(
        inFile path: String,
        from offset: UInt64,
        _ body: (UnsafeRawBufferPointer) -> Void
    ) -> UInt64 {
        guard let fileHandle = FileHandle(forReadingAtPath: path) else { return offset }
        defer { try? fileHandle.close() }
        guard (try? fileHandle.seek(toOffset: offset)) != nil else { return offset }

        let newline: Int32 = 0x0A
        var nextOffset = offset
        var pending = Data()
        var reachedEnd = false

        while !reachedEnd {
            autoreleasepool {
                guard let chunk = try? fileHandle.read(upToCount: chunkSize), !chunk.isEmpty else {
                    reachedEnd = true
                    return
                }

                var searchStart = pending.count  // No newline before this point
                var lineStart = 0
                pending.append(chunk)

                pending.withUnsafeBytes { buffer in
                    guard let base = buffer.baseAddress else { return }
                    while let match = memchr(base + searchStart, newline, buffer.count - searchStart) {
                        let lineEnd = UnsafeRawPointer(match) - base
                        if lineEnd > lineStart {
                            autoreleasepool {
                                body(UnsafeRawBufferPointer(rebasing: buffer[lineStart..<lineEnd]))
                            }
                        }
                        lineStart = lineEnd + 1
                        searchStart = lineStart
                    }
                }

                pending = Data(pending.dropFirst(lineStart))
                nextOffset += UInt64(lineStart)
            }
        }

        // Accept an unterminated last line only if it is already a complete JSON object
        pending.withUnsafeBytes { buffer in
            guard !buffer.isEmpty, jsonObject(from: buffer) != nil else { return }
            body(buffer)
            nextOffset += UInt64(buffer.count)
        }

        return nextOffset
    }

    nonisolated static func jsonObject(from line: UnsafeRawBufferPointer) -> [String: Any]? {
        guard let base = line.baseAddress else { return nil }
        let data = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: base), count: line.count, deallocator: .none)
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    nonisolated static func contains(_ line: UnsafeRawBufferPointer, _ needle: StaticString) -> Bool {
        memmem(line.baseAddress, line.count, needle.utf8Start, needle.utf8CodeUnitCount) != nil
    }

    /// Value of the first `marker…"` in the line, `marker` being `"key":"`, without decoding the JSON.
    /// Returns nil if the value holds an escape sequence or exceeds `maxLength`.
    nonisolated static func stringValue(
        in line: UnsafeRawBufferPointer,
        after marker: StaticString,
        maxLength: Int = 1024
    ) -> String? {
        guard let base = line.baseAddress,
              let match = memmem(base, line.count, marker.utf8Start, marker.utf8CodeUnitCount) else { return nil }
        let from = UnsafeRawPointer(match) - base + marker.utf8CodeUnitCount
        let limit = min(line.count, from + maxLength + 1)
        guard let to = line[from..<limit].firstIndex(where: { $0 == 0x22 || $0 == 0x5C }),
              line[to] == 0x22 else { return nil }
        return String(decoding: line[from..<to], as: UTF8.self)
    }
}
