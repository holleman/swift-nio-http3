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

@_spi(ProtocolProvider) public import SwiftNetwork

// QPACK decoding over a `Deserializer`, which reads from a supplier of spans — so bytes arriving
// as several buffers decode in place rather than being concatenated first.
//
// Covers prefixed integers (RFC 9204 § 4.1.1) and string literals (§ 4.1.2). A Huffman-coded
// literal comes back flagged with its bytes, since Huffman decode here is `ByteBuffer`-only.
//
// Running out of bytes is `nil` ("call me again"), not an error, so these absorb `Deserializer`'s
// `bufferTooShort`. Unlike the `ByteBuffer` path they cannot rewind on `nil`: `Deserializer` is
// `~Copyable`, so bytes already consumed are gone.

@available(anyAppleOS 27, *)
extension Deserializer where Factory: ~Copyable & ~Escapable {
    /// Reads an integer encoded per RFC 9204 § 4.1.1.
    ///
    /// - Precondition: `prefix` is between 1 and 8 inclusive.
    /// - Returns: The value, or `nil` if the bytes have not all arrived.
    /// - Throws: ``QPACKDeserializerError/unrepresentable`` if the value does not fit in `Integer`.
    public mutating func qpackPrefixedInteger<Integer: FixedWidthInteger>(
        as: Integer.Type = Integer.self,
        withPrefix prefix: Int
    ) throws(QPACKDeserializerError) -> Integer? {
        precondition((1...8).contains(prefix), "Prefixed integer must have a prefix between 1 and 8")

        var firstByte: UInt8 = 0
        do {
            try self.uint8(&firstByte)
        } catch {
            return nil
        }
        return try self.qpackPrefixedInteger(as: Integer.self, continuing: firstByte, withPrefix: prefix)
    }

    /// Finishes a prefixed-integer read whose first byte the caller has already consumed.
    ///
    /// A string literal's Huffman flag shares that byte with the length's prefix, and a
    /// `~Copyable` cursor cannot be rewound, so the byte is read once and threaded through.
    public mutating func qpackPrefixedInteger<Integer: FixedWidthInteger>(
        as: Integer.Type = Integer.self,
        continuing firstByte: UInt8,
        withPrefix prefix: Int
    ) throws(QPACKDeserializerError) -> Integer? {
        let prefixMask = UInt8(truncatingIfNeeded: (1 &<< prefix) &- 1)

        let prefixBits = firstByte & prefixMask
        if prefixBits != prefixMask {
            // The prefix bits are not all '1', so they are the whole value.
            return Integer(prefixBits)
        }

        var accumulator = Integer(prefixMask)
        var shift = 0
        var byte: UInt8 = 0

        repeat {
            do {
                try self.uint8(&byte)
            } catch {
                return nil
            }

            let value = Integer(byte & 0x7F)

            let (multiplied, multiplyOverflowed) = value.multipliedReportingOverflow(by: 1 &<< shift)
            if multiplyOverflowed { throw .unrepresentable }

            let (added, addOverflowed) = accumulator.addingReportingOverflow(multiplied)
            if addOverflowed { throw .unrepresentable }

            accumulator = added

            shift &+= 7
            if shift >= Int.bitWidth { throw .unrepresentable }
        } while byte & 0x80 == 0x80

        return accumulator
    }

    /// Reads a QPACK string literal (RFC 9204 § 4.1.2): a Huffman flag in the bit above the
    /// length's prefix, a prefixed-integer length, then that many bytes.
    ///
    /// - Precondition: `prefix` is between 2 and 8 inclusive, since one bit carries the flag.
    /// - Returns: The flag and the literal's bytes, or `nil` if they have not all arrived.
    public mutating func qpackStringLiteral(
        withPrefix prefix: Int
    ) throws(QPACKDeserializerError) -> QPACKStringLiteral? {
        precondition((2...8).contains(prefix), "A string literal's prefix must be between 2 and 8")

        // The flag shares the first byte with the length's prefix bits.
        var firstByte: UInt8 = 0
        do {
            try self.uint8(&firstByte)
        } catch {
            return nil
        }

        let huffmanMask = UInt8(truncatingIfNeeded: 1 &<< (prefix - 1))
        let isHuffmanCoded = firstByte & huffmanMask == huffmanMask

        guard
            let byteCount = try self.qpackPrefixedInteger(
                as: Int.self,
                continuing: firstByte,
                withPrefix: prefix - 1
            )
        else {
            return nil
        }

        var bytes = [UInt8]()
        do {
            try self.buffer(&bytes, length: byteCount)
        } catch {
            return nil
        }

        return QPACKStringLiteral(isHuffmanCoded: isHuffmanCoded, bytes: bytes)
    }
}

/// One QPACK string literal as it appeared on the wire.
public struct QPACKStringLiteral: Hashable {
    /// Whether ``bytes`` is Huffman-coded and still needs table decoding.
    public var isHuffmanCoded: Bool
    /// The literal's bytes, Huffman-coded or not according to ``isHuffmanCoded``.
    public var bytes: [UInt8]

    public init(isHuffmanCoded: Bool, bytes: [UInt8]) {
        self.isHuffmanCoded = isHuffmanCoded
        self.bytes = bytes
    }

    /// The literal as a string, when it is not Huffman-coded.
    public var unencodedString: String? {
        self.isHuffmanCoded ? nil : String(decoding: self.bytes, as: UTF8.self)
    }
}

/// Why a `Deserializer`-driven QPACK read failed. Running out of bytes is reported as `nil`.
public enum QPACKDeserializerError: Error, Hashable {
    /// The value was well formed but too large for the requested type.
    case unrepresentable
}
