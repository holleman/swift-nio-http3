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

@_spi(ProtocolProvider) import SwiftNetwork

/// A span factory over separately-allocated byte chunks — one chunk per arrival, which is what a
/// single `RawSpan` cannot express and what `Deserializer` refills across.
///
/// Depends on nothing beyond the standard library, so a test can build any arrival pattern.
/// Owns its allocations: call ``deallocate()`` when done.
@available(anyAppleOS 27, *)
struct ChunkedSpanFactory: ~Copyable, ~Escapable, DeserializerSpanFactory {
    /// Pointers rather than `[[UInt8]]`: subscripting a nested array yields a temporary, and a
    /// span over a temporary cannot escape.
    private let chunks: [UnsafeMutableRawBufferPointer]
    private var nextChunkIndex = 0

    let availableByteCount: Int

    @_lifetime(immortal)
    init(_ chunks: [[UInt8]]) {
        self.chunks = chunks.map { chunk in
            let buffer = UnsafeMutableRawBufferPointer.allocate(
                byteCount: chunk.count,
                alignment: 1
            )
            chunk.withUnsafeBytes { buffer.copyMemory(from: $0) }
            return buffer
        }
        self.availableByteCount = chunks.reduce(0) { $0 + $1.count }
    }

    /// Releases every chunk's allocation.
    func deallocate() {
        for chunk in self.chunks {
            chunk.deallocate()
        }
    }

    @_lifetime(&self)
    mutating func nextSpan() -> RawSpan? {
        guard self.nextChunkIndex < self.chunks.count else { return nil }
        let chunk = self.chunks[self.nextChunkIndex]
        self.nextChunkIndex += 1
        return _overrideLifetime(RawSpan(_unsafeBytes: UnsafeRawBufferPointer(chunk)), borrowing: self)
    }
}
