//
//  BinaryProtocol.swift
//  DartSass
//
//  Licensed under MIT (https://github.com/johnfairh/swift-sass/blob/main/LICENSE)
//

import SwiftProtobuf
import NIOCore
import NIOFoundationCompat

// Routines to send and receive messages to the embedded Sass compiler.
// Theoretically broken with payloads over 2^63 bytes in size because of signed
// 64-bit sizes in Foundation.Data.

/// Identify a sequence of requests
struct CompilationID: Hashable, Sendable {
    let value: UInt32

    init(_ value: UInt32) {
        self.value = value
    }

    /// Special ID for version messages
    static let version = CompilationID(.min)

    /// Special ID for protocol-error messages
    static let protocolError = CompilationID(.max)
}

typealias ProtobufBytes = Array<UInt8>

/// A message we want to send to the Sass compiler.
/// It has two parts: an ID and a serialized protobuf message
struct OutboundMessage: Sendable {
    let compilationID: CompilationID
    let protobufBytes: ProtobufBytes

    /// Store the fields
    init(_ compilationID: CompilationID, _ protobufBytes: ProtobufBytes) {
        self.compilationID = compilationID
        self.protobufBytes = protobufBytes
    }

    /// Encode a protobuf message - possibly slow
    init(_ compilationID: CompilationID, _ message: Sass_EmbeddedProtocol_InboundMessage) {
        // Every protobuf we make must be encodable
        self.init(compilationID, try! message.serializedBytes())
    }

    // Factories

    /// Construct a compilation request message
    static func compileRequest(_ id: CompilationID, builder: (inout Sass_EmbeddedProtocol_InboundMessage.CompileRequest) -> Void) -> OutboundMessage {
        OutboundMessage(id, .with { builder(&$0.compileRequest) })
    }

    /// Construct a version request message
    static func versionRequest(builder: (inout Sass_EmbeddedProtocol_InboundMessage.VersionRequest) -> Void) -> OutboundMessage {
        OutboundMessage(.version, .with { builder(&$0.versionRequest) })
    }
}

/// A raw message we've received from the Sass compiler.
/// It has two parts: an ID and a payload whose decode may be expensive.
struct RawInboundMessage: Sendable {
    let compilationID: CompilationID
    let protobufBytes: ProtobufBytes

    init(_ compilationID: UInt32, _ protobufBytes: ProtobufBytes) {
        self.compilationID = CompilationID(compilationID)
        self.protobufBytes = protobufBytes
    }
}

/// A decoded message received from the compiler.
struct DecodedInboundMessage: Sendable {
    let compilationID: CompilationID
    let message: Sass_EmbeddedProtocol_OutboundMessage // outbound from compiler's POV

    init(_ compilationID: UInt32, _ message: Sass_EmbeddedProtocol_OutboundMessage) {
        self.compilationID = CompilationID(compilationID)
        self.message = message
    }

    /// Try to decode bytes from the compiler to a message.
    /// Can be expensive (think returning the final stylesheet) and can fail (compiler nonsense)
    init(_ rawMessage: RawInboundMessage) throws {
        self.compilationID = rawMessage.compilationID
        self.message = try Sass_EmbeddedProtocol_OutboundMessage(serializedBytes: rawMessage.protobufBytes)
    }
}

/// Serialize Sass protocol messages down to NIO.
final class ProtocolWriter: MessageToByteEncoder {
    typealias OutboundIn = OutboundMessage

    /// Send a message to the embedded Sass compiler.
    ///
    /// - parameter message: The message to send to the compiler.
    /// - throws: Something from protobuf if it can't understand its own types.
    func encode(data: OutboundMessage, out: inout ByteBuffer) {
        let idLength = Varint.encodedLength(of: data.compilationID.value)
        out.writeVarint(UInt64(data.protobufBytes.count + idLength))
        out.writeVarint(UInt64(data.compilationID.value))
        out.writeData(data.protobufBytes)
    }

    /// Add a channel handler matching the protocol writer.
    static func addHandlerSync(to channel: Channel) throws {
        try channel.pipeline.syncOperations.addHandler(MessageToByteHandler(ProtocolWriter()))
    }
}

/// Logic to parse and decode Sass protocol messages
final class ProtocolReader: ByteToMessageDecoder {
    typealias InboundOut = RawInboundMessage

    enum State {
        /// Waiting for a new message
        case waitHeader
        /// Reading the length header
        case readingLength(Varint)
        /// Reading the compilation ID header
        case readingCompilationID(UInt64, Varint)
        /// Read the length header, read the compilationID, waiting for the body to all arrive
        case waitBody(compilationID: UInt32, bodyLength: UInt64)
    }
    var state = State.waitHeader

    /// Read and deserialize a message from the embedded sass compiler.
    /// - throws: `SwiftProtobuf.BinaryDecodingError` if it can't make sense of the bytes.
    ///           `ProtocolError` if we get a corrupt varint or a varint longer than permitted for context.
    func decode(context: ChannelHandlerContext, buffer: inout ByteBuffer) throws -> DecodingState {
        switch state {
        case .waitHeader:
            state = .readingLength(Varint())
            return .continue

        case .readingLength(let lengthVarint):
            let byte = buffer.readInteger(as: UInt8.self)!
            if let length = try lengthVarint.decode(byte: byte) {
                state = .readingCompilationID(length, Varint())
            }
            return .continue

        case .readingCompilationID(let length, let compilationIDVarint):
            let byte = buffer.readInteger(as: UInt8.self)!
            guard let compilationID = try compilationIDVarint.decode(byte: byte) else {
                return .continue
            }

            // wire-level rule that the compilationID varint must be uint32...
            guard let compilationID32 = UInt32(exactly: compilationID) else {
                throw ProtocolError("Malformed byte stream from Sass compiler.  Got length \(length), then read compilation ID of \(compilationID) which does not fit into 32 bits.")
            }

            let bodyLength = length - UInt64(compilationIDVarint.byteLength)
            state = .waitBody(compilationID: compilationID32, bodyLength: bodyLength)

            return .continue

        case .waitBody(let compilationID32, let bodyLength):
            guard buffer.readableBytes >= bodyLength else {
                return .needMoreData
            }

            let message = RawInboundMessage(
                compilationID32,
                buffer.readBytes(length: Int(bodyLength))!
            )

            state = .waitHeader
            context.fireChannelRead(wrapInboundOut(message))

            return .continue
        }
    }

    /// Just stop when we're dying off.
    func decodeLast(context: ChannelHandlerContext, buffer: inout ByteBuffer, seenEOF: Bool) throws -> DecodingState {
        .needMoreData
    }

    static func addHandlerSync(to channel: Channel) throws {
        try channel.pipeline.syncOperations.addHandler(ByteToMessageHandler(ProtocolReader()))
    }
}

typealias ProtocolChannel = NIOAsyncChannel<RawInboundMessage, OutboundMessage>

typealias ProtocolChannelWriter = NIOAsyncChannelOutboundWriter<OutboundMessage>

// MARK: Varint helpers

extension ByteBuffer {
    /// Append a value to the buffer in varint format
    mutating func writeVarint(_ value: UInt64) {
        var v = value
        while v > 127 {
            writeInteger(UInt8(v & 0x7f | 0x80))
            v >>= 7
        }
        writeInteger(UInt8(v))
    }
}

/// Progressively decode a varint from a byte stream
final class Varint {
    private var curValue = UInt64(0)
    private var curShift = 0

    /// Decode a new byte.
    /// * Returns nil -> more bytes required
    /// * Returns a value -> that's the value
    /// * Throws an error -> this isn't a varint
    func decode(byte: UInt8) throws -> UInt64? {
        curValue |= UInt64(byte & 0x7f) << curShift
        if byte & 0x80 == 0 {
            return curValue
        }
        curShift += 7
        if curShift > 63 {
            throw ProtocolError("Can't decode varint holding a value wider than 64 bits, so far: \(curValue)")
        }
        return nil
    }

    /// Probably....
    var byteLength: Int {
        (curShift / 7) + 1
    }

    /// Say how many bytes are required to store a numeric value
    static func encodedLength(of value: UInt32) -> Int {
        max(1, ((value.bitWidth - value.leadingZeroBitCount) + 6) / 7)
    }
}
