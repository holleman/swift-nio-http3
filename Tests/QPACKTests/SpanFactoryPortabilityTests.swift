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

/// A span factory over NIO `ByteBuffer`s, showing the protocol is not tied to one buffer type.
/// One buffer is the single-span case; a sequence of them is what a channel delivers.
///
/// The region recording is a finding about the protocol, not about `ByteBuffer`: `nextSpan()` must
/// return a span tied to `self`, but `buffers[i]` yields a temporary whose span cannot escape. A
/// `withNextSpan { }` form, or an index-based accessor, would avoid it.
@available(anyAppleOS 27, *)
struct ByteBufferListSpanFactory: ~Copyable, ~Escapable, DeserializerSpanFactory {
    /// Retained so the storage the regions point into stays alive.
    private let buffers: [ByteBuffer]
    /// Stable views of each buffer's readable bytes, valid because `buffers` is never mutated.
    private let regions: [UnsafeRawBufferPointer]
    private var nextBufferIndex = 0

    let availableByteCount: Int

    @_lifetime(immortal)
    init(_ buffers: [ByteBuffer]) {
        self.buffers = buffers
        self.regions = buffers.map { buffer in
            buffer.withUnsafeReadableBytes { UnsafeRawBufferPointer($0) }
        }
        self.availableByteCount = buffers.reduce(0) { $0 + $1.readableBytes }
    }

    @_lifetime(&self)
    mutating func nextSpan() -> RawSpan? {
        guard self.nextBufferIndex < self.regions.count else { return nil }
        let region = self.regions[self.nextBufferIndex]
        self.nextBufferIndex += 1
        return _overrideLifetime(RawSpan(_unsafeBytes: region), borrowing: self)
    }
}

/// One decoder reading two unrelated buffer types through the same protocol.
///
/// The point for adoption: this is not "take Swift Network's buffer." A `ByteBuffer` conforms as
/// readily as a `FrameArray`, and a NIO-only consumer gains decoding across arrivals without
/// accumulating them.
struct SpanFactoryPortabilityTests {

    @available(anyAppleOS 27, *)
    private static func encodedPrefixedInteger(_ value: Int, prefix: Int) -> [UInt8] {
        var buffer = ByteBuffer()
        buffer.writeQPACKPrefixedInteger(value, prefix: prefix)
        return [UInt8](buffer: buffer)
    }

    /// Decodes through a factory over NIO `ByteBuffer`s.
    @available(anyAppleOS 27, *)
    private static func decodeViaByteBuffers(_ buffers: [ByteBuffer], prefix: Int) throws -> Int? {
        var decoded: Int?
        var thrown: QPACKDeserializerError?
        var factory = ByteBufferListSpanFactory(buffers)

        _ = Deserializer.deserialize(&factory) {
            (read: inout Deserializer<ByteBufferListSpanFactory>) throws(DeserializationError) in
            do throws(QPACKDeserializerError) {
                decoded = try read.qpackPrefixedInteger(as: Int.self, withPrefix: prefix)
            } catch {
                thrown = error
            }
        }
        if let thrown { throw thrown }
        return decoded
    }

    /// Decodes through a factory over plain, separately-allocated chunks.
    @available(anyAppleOS 27, *)
    private static func decodeViaChunks(_ chunks: [[UInt8]], prefix: Int) throws -> Int? {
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

    /// The same decoder, the same answers, over two unrelated buffer types.
    @available(anyAppleOS 27, *)
    @Test(arguments: 1...8)
    func sameDecoderReadsByteBufferAndRawChunks(prefix: Int) throws {
        for value in [0, 1, 127, 128, 1337, 16384, 1 << 20, Int(UInt32.max)] {
            let bytes = Self.encodedPrefixedInteger(value, prefix: prefix)

            // One buffer: the contiguous case a ByteBuffer reader already handles.
            let whole = try Self.decodeViaByteBuffers([ByteBuffer(bytes: bytes)], prefix: prefix)
            #expect(whole == value, "single ByteBuffer, prefix \(prefix), value \(value)")

            // Several buffers: what a channel delivers, and what the accumulating path copies.
            let perByte = bytes.map { ByteBuffer(bytes: [$0]) }
            let split = try Self.decodeViaByteBuffers(perByte, prefix: prefix)
            #expect(split == value, "\(perByte.count) ByteBuffers, prefix \(prefix), value \(value)")

            // Same answer through an unrelated storage type.
            let viaChunks = try Self.decodeViaChunks(bytes.map { [$0] }, prefix: prefix)
            #expect(viaChunks == split, "ByteBuffer chain and raw chunks must agree")
        }
    }

    /// A value straddling two `ByteBuffer`s decodes without concatenating them — what the
    /// accumulating path cannot do, since it appends each arrival into one owned buffer.
    @available(anyAppleOS 27, *)
    @Test func decodesValueStraddlingTwoByteBuffers() throws {
        let bytes = Self.encodedPrefixedInteger(1337, prefix: 5)
        #expect(bytes.count == 3, "expected a 3-byte encoding to straddle")

        for splitPoint in 1..<bytes.count {
            let first = ByteBuffer(bytes: bytes[0..<splitPoint])
            let second = ByteBuffer(bytes: bytes[splitPoint...])
            let decoded = try Self.decodeViaByteBuffers([first, second], prefix: 5)
            #expect(decoded == 1337, "split after \(splitPoint) of \(bytes.count) bytes")
        }
    }
}
