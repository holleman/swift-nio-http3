//===----------------------------------------------------------------------===//
//
// This source file is part of the SwiftNIO open source project
//
// Copyright (c) 2026 Apple Inc. and the SwiftNIO project authors
// Licensed under Apache License v2.0
//
// See LICENSE.txt for license information
// See CONTRIBUTORS.txt for the list of SwiftNIO project authors
//
// SPDX-License-Identifier: Apache-2.0
//
//===----------------------------------------------------------------------===//

import NIOCore
import Testing

@_spi(ProtocolProvider) import SwiftNetwork

@_spi(ProtocolProvider) @testable import QPACK

/// QPACK decoded by a `Deserializer` rather than a NIO `ByteBuffer`.
///
/// Two claims: the `Deserializer` path returns what the `ByteBuffer` path returns for every input
/// (differential, so the oracle is the shipping encoder), and it also decodes inputs split across
/// several chunks, which a `ByteBuffer` reader cannot do without concatenating them first.
struct QPACKDeserializerDecodingTests {

    // MARK: - Encoding helper

    /// Encodes through the shipping `ByteBuffer` encoder, so inputs are ones it really produces.
    @available(anyAppleOS 27, *)
    private static func encodedPrefixedInteger(_ value: Int, prefix: Int, prefixBits: UInt8 = 0) -> [UInt8] {
        var buffer = ByteBuffer()
        buffer.writeQPACKPrefixedInteger(value, prefix: prefix, prefixBits: prefixBits)
        return [UInt8](buffer: buffer)
    }

    /// Splits `bytes` into chunks of at most `size`, to model arrival in separate buffers.
    private static func chunked(_ bytes: [UInt8], every size: Int) -> [[UInt8]] {
        guard size > 0 else { return [bytes] }
        return stride(from: 0, to: bytes.count, by: size).map {
            Array(bytes[$0..<min($0 + size, bytes.count)])
        }
    }

    // MARK: - Decoding through each path

    @available(anyAppleOS 27, *)
    private static func decodeViaByteBuffer(_ bytes: [UInt8], prefix: Int) throws -> Int? {
        var buffer = ByteBuffer(bytes: bytes)
        return try buffer.readQPACKPrefixedInteger(as: Int.self, withPrefix: prefix)
    }

    @available(anyAppleOS 27, *)
    private static func decodeViaDeserializer(chunks: [[UInt8]], prefix: Int) throws -> Int? {
        var decoded: Int?
        var thrown: QPACKDeserializerError?
        var factory = ChunkedSpanFactory(chunks)
        defer { factory.deallocate() }

        _ = Deserializer.deserialize(&factory) {
            (read: inout Deserializer<ChunkedSpanFactory>) throws(DeserializationError) in
            do throws(QPACKDeserializerError) {
                decoded = try read.qpackPrefixedInteger(as: Int.self, withPrefix: prefix)
            } catch {
                thrown = error
            }
        }

        if let thrown { throw thrown }
        return decoded
    }

    // MARK: - Equivalence with the ByteBuffer path

    /// Every prefix width, against values that straddle each encoding-length boundary.
    @available(anyAppleOS 27, *)
    @Test(arguments: 1...8)
    func matchesByteBufferAcrossPrefixWidths(prefix: Int) throws {
        let prefixMax = (1 << prefix) - 1
        let values = Set([
            0, 1, 2,
            prefixMax - 1, prefixMax, prefixMax + 1, prefixMax + 2,
            126, 127, 128, 129,
            255, 256,
            16383, 16384,
            1 << 20,
            Int(UInt32.max),
        ]).sorted()

        for value in values {
            let bytes = Self.encodedPrefixedInteger(value, prefix: prefix)

            let viaByteBuffer = try Self.decodeViaByteBuffer(bytes, prefix: prefix)
            let viaDeserializer = try Self.decodeViaDeserializer(chunks: [bytes], prefix: prefix)

            #expect(
                viaDeserializer == viaByteBuffer,
                "prefix \(prefix), value \(value): deserializer \(viaDeserializer as Any) vs bytebuffer \(viaByteBuffer as Any)"
            )
            #expect(viaDeserializer == value, "prefix \(prefix): round trip of \(value)")
        }
    }

    /// Prefix bits already set in the first byte must not leak into the value.
    @available(anyAppleOS 27, *)
    @Test func ignoresBitsAboveThePrefix() throws {
        for prefix in 1...7 {
            let abovePrefix = UInt8(truncatingIfNeeded: ~((1 << prefix) - 1))
            for value in [0, 1, (1 << prefix) - 1, (1 << prefix), 300] {
                let bytes = Self.encodedPrefixedInteger(value, prefix: prefix, prefixBits: abovePrefix)
                let viaByteBuffer = try Self.decodeViaByteBuffer(bytes, prefix: prefix)
                let viaDeserializer = try Self.decodeViaDeserializer(chunks: [bytes], prefix: prefix)
                #expect(viaDeserializer == viaByteBuffer, "prefix \(prefix), value \(value)")
            }
        }
    }

    // MARK: - Truncation reports "call me again", not a wrong value

    @available(anyAppleOS 27, *)
    @Test func reportsTruncatedInputAsNil() throws {
        // 1337 with a 5-bit prefix needs 3 bytes; every strict prefix of it is incomplete.
        let full = Self.encodedPrefixedInteger(1337, prefix: 5)
        #expect(full.count > 1, "expected a multi-byte encoding to truncate")

        for truncatedLength in 0..<full.count {
            let truncated = Array(full.prefix(truncatedLength))
            let viaDeserializer = try Self.decodeViaDeserializer(chunks: [truncated], prefix: 5)
            #expect(viaDeserializer == nil, "\(truncatedLength) of \(full.count) bytes should need more")
        }

        #expect(try Self.decodeViaDeserializer(chunks: [full], prefix: 5) == 1337)
    }

    // MARK: - Discontiguity: what ByteBuffer cannot do

    /// The same value decodes identically however the bytes are split across arrivals.
    @available(anyAppleOS 27, *)
    @Test(arguments: [1, 2, 3, 4, 5])
    func decodesAcrossChunkBoundaries(chunkSize: Int) throws {
        for prefix in 1...8 {
            for value in [0, 1, 127, 128, 1337, 16384, 1 << 20, Int(UInt32.max)] {
                let bytes = Self.encodedPrefixedInteger(value, prefix: prefix)
                let chunks = Self.chunked(bytes, every: chunkSize)

                let decoded = try Self.decodeViaDeserializer(chunks: chunks, prefix: prefix)
                #expect(
                    decoded == value,
                    "prefix \(prefix), value \(value), \(chunks.count) chunks of \(chunkSize)"
                )
            }
        }
    }

    /// One byte per chunk, for an encoding long enough that most bytes land in their own buffer.
    @available(anyAppleOS 27, *)
    @Test func decodesWithEveryByteInItsOwnChunk() throws {
        let value = Int(UInt32.max)
        let bytes = Self.encodedPrefixedInteger(value, prefix: 1)
        let chunks = bytes.map { [$0] }

        #expect(chunks.count == bytes.count)
        #expect(chunks.count >= 5, "expected a long encoding, got \(chunks.count) bytes")
        #expect(try Self.decodeViaDeserializer(chunks: chunks, prefix: 1) == value)
    }

    /// Empty chunks interleaved with real ones must not be read as end-of-input.
    @available(anyAppleOS 27, *)
    @Test func toleratesEmptyChunks() throws {
        let bytes = Self.encodedPrefixedInteger(1337, prefix: 5)
        var chunks: [[UInt8]] = [[]]
        for byte in bytes {
            chunks.append([byte])
            chunks.append([])
        }
        #expect(try Self.decodeViaDeserializer(chunks: chunks, prefix: 5) == 1337)
    }

    // MARK: - String literals

    @available(anyAppleOS 27, *)
    private static func decodeLiteralViaDeserializer(
        chunks: [[UInt8]],
        prefix: Int
    ) throws -> QPACKStringLiteral? {
        var decoded: QPACKStringLiteral?
        var thrown: QPACKDeserializerError?
        var factory = ChunkedSpanFactory(chunks)
        defer { factory.deallocate() }

        _ = Deserializer.deserialize(&factory) {
            (read: inout Deserializer<ChunkedSpanFactory>) throws(DeserializationError) in
            do throws(QPACKDeserializerError) {
                decoded = try read.qpackStringLiteral(withPrefix: prefix)
            } catch {
                thrown = error
            }
        }

        if let thrown { throw thrown }
        return decoded
    }

    /// A non-Huffman literal matches the `ByteBuffer` path, whole and split one byte per chunk.
    @available(anyAppleOS 27, *)
    @Test(arguments: ["", "a", ":method", "hello, world", String(repeating: "x", count: 300)])
    func decodesStringLiteral(value: String) throws {
        var buffer = ByteBuffer()
        buffer.writeQPACKEncodedString(value, preferHuffmanEncoding: false, prefix: 8)
        let bytes = [UInt8](buffer: buffer)

        var oracleBuffer = ByteBuffer(bytes: bytes)
        let viaByteBuffer = try oracleBuffer.readQPACKEncodedString(withPrefix: 8)

        let whole = try Self.decodeLiteralViaDeserializer(chunks: [bytes], prefix: 8)
        #expect(whole?.isHuffmanCoded == false)
        #expect(whole?.unencodedString == value)
        #expect(whole?.unencodedString == viaByteBuffer)

        let perByte = try Self.decodeLiteralViaDeserializer(chunks: bytes.map { [$0] }, prefix: 8)
        #expect(perByte?.unencodedString == value, "split one byte per chunk")
    }

    /// A Huffman-coded literal is reported as such, with its bytes intact for a table decode.
    @available(anyAppleOS 27, *)
    @Test func reportsHuffmanCodedLiteralWithoutDecodingIt() throws {
        let value = "hello, world"
        var buffer = ByteBuffer()
        buffer.writeQPACKEncodedString(value, preferHuffmanEncoding: true, prefix: 8)
        let bytes = [UInt8](buffer: buffer)

        let literal = try Self.decodeLiteralViaDeserializer(chunks: [bytes], prefix: 8)
        #expect(literal?.isHuffmanCoded == true)
        #expect(literal?.unencodedString == nil)
        #expect(literal?.bytes.isEmpty == false)
        // The flag and length are consumed, so what is left is exactly the coded payload.
        #expect(literal?.bytes.count == bytes.count - 1)
    }
}
