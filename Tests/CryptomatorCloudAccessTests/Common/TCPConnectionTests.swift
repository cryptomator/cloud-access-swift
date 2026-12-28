//
//  TCPConnectionTests.swift
//  CryptomatorCloudAccessTests
//
//  Created by Tobias Hagemann on 25.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import CryptomatorCloudAccessTestSupport
import dnssd
import Foundation
import Network
import os
import Testing
@testable import CryptomatorCloudAccessCore

extension UnitTests {
	final class TCPConnectionTests {
		private let server: LoopbackServer
		private let connection = TCPConnection()

		init() async throws {
			self.server = try await LoopbackServer()
		}

		deinit {
			connection.close()
			server.stop()
		}

		// MARK: - Reading and Writing

		@Test
		func readsJoinSplitDataAndSplitJoinedData() async throws {
			let peer = try await connect()

			try await peer.send("ab")
			let read = Task { [connection] in try await connection.read(exactly: 5) }
			try await peer.send("cdefg")

			#expect(try await cancellingValue(of: read) == Data("abcde".utf8))
			#expect(try await connection.read(atMost: 100) == Data("fg".utf8))
		}

		@Test
		func readsMoreThanOneReceiveReturns() async throws {
			let peer = try await connect()
			let data = Data((0 ..< 300_000).map { UInt8(truncatingIfNeeded: $0 / 7) })

			let read = Task { [connection] in try await connection.read(exactly: data.count) }
			try await peer.send(data)

			#expect(try await cancellingValue(of: read) == data)
		}

		@Test
		func finalBytesAreReadBeforePeerClose() async throws {
			let peer = try await connect()

			try await peer.send("end", isFinal: true)

			#expect(try await connection.read(exactly: 3) == Data("end".utf8))
			await expectClosedByPeer { try await self.connection.read(atMost: 10) }
			await expectClosedByPeer { try await self.connection.read(atMost: 10) }
		}

		@Test
		func peerCloseWithinExactReadThrows() async throws {
			let peer = try await connect()

			try await peer.send("end", isFinal: true)

			await expectClosedByPeer { try await self.connection.read(exactly: 4) }
		}

		@Test
		func writesOfOneActorArriveInOrder() async throws {
			let peer = try await connect()
			let writer = WriterActor(connection: connection)

			try await withThrowingTaskGroup(of: Void.self) { group in
				for _ in 0 ..< 200 {
					group.addTask { try await writer.writeNextNumber() }
				}
				try await group.waitForAll()
			}

			let received = try await peer.receive(count: 200 * 4)
			#expect(received == (0 ..< 200).reduce(into: Data()) { data, number in withUnsafeBytes(of: UInt32(number).bigEndian) { data.append(contentsOf: $0) } })
		}

		// MARK: - Closing

		@Test
		func closeFailsPendingReadsAndWritesAndLaterCalls() async throws {
			_ = try await connect()
			let read = Task { [connection] in try await connection.read(exactly: 1) }
			// The peer doesn't read, so the data exceeds what the system buffers and the write can't finish.
			let write = Task { [connection] in try await connection.write(Data(count: 64 * 1024 * 1024)) }
			try await Task.sleep(for: .milliseconds(100))

			connection.close()
			connection.close()

			await expectUnreachable { try await cancellingValue(of: read) }
			await expectUnreachable { try await cancellingValue(of: write) }
			await expectUnreachable { try await self.connection.read(atMost: 1) }
			await expectUnreachable { try await self.connection.write(Data([1])) }
		}

		@Test
		func cancelledCallerLeavesConnectionOpen() async throws {
			let peer = try await connect()
			let read = Task { [connection] in try await connection.read(exactly: 2) }

			read.cancel()
			try await peer.send("ab")

			#expect(try await cancellingValue(of: read) == Data("ab".utf8))
			try await connection.write(Data("c".utf8))
			#expect(try await peer.receive(count: 1) == Data("c".utf8))
		}

		// MARK: - Connecting

		@Test
		func refusedPortThrowsUnreachable() async throws {
			let port = try ReservedPort()

			await expectUnreachable { try await self.connection.connect(host: "127.0.0.1", port: port.number, timeout: testWaitTimeout) }
		}

		@Test
		func closeBeforeConnectThrows() async {
			connection.close()

			await expectUnreachable { try await self.connection.connect(host: "127.0.0.1", port: self.server.port, timeout: testWaitTimeout) }
		}

		@Test(arguments: [NWError.posix(.ECONNREFUSED), .posix(.ETIMEDOUT), .dns(DNSServiceErrorType(kDNSServiceErr_NoSuchRecord))])
		func finalFailureEndsAttemptWithoutDeadline(error: NWError) async {
			await expectUnreachable { try await TCPConnection.waitUntilReady(makeEvents([.state(.preparing, isLocalNetworkDenied: false), .state(.waiting(error), isLocalNetworkDenied: false), .state(.ready, isLocalNetworkDenied: false)])) }
		}

		@Test
		func otherFailureWaitsUntilDeadline() async throws {
			let waiting = TCPConnection.ConnectEvent.state(.waiting(.posix(.ENETDOWN)), isLocalNetworkDenied: false)

			try await TCPConnection.waitUntilReady(makeEvents([waiting, .state(.ready, isLocalNetworkDenied: false)]))
			await expectConnectionError(where: { if case .timedOut = $0 { true } else { false } }, from: { try await TCPConnection.waitUntilReady(makeEvents([waiting, .deadline, .state(.ready, isLocalNetworkDenied: false)])) })
		}

		@Test(arguments: [(NWError.posix(.ECONNREFUSED), true), (.dns(DNSServiceErrorType(kDNSServiceErr_PolicyDenied)), false)])
		func deniedLocalNetworkWaitsForPermissionUntilDeadline(error: NWError, isLocalNetworkDenied: Bool) async throws {
			let denied = TCPConnection.ConnectEvent.state(.waiting(error), isLocalNetworkDenied: isLocalNetworkDenied)
			let preparing = TCPConnection.ConnectEvent.state(.preparing, isLocalNetworkDenied: false)

			try await TCPConnection.waitUntilReady(makeEvents([denied, preparing, .state(.ready, isLocalNetworkDenied: false), .deadline]))
			await #expect(throws: LocalNetworkAccessDeniedError.self) {
				try await TCPConnection.waitUntilReady(makeEvents([denied, preparing, .deadline]))
			}
		}

		// MARK: - Helpers

		private func connect() async throws -> LoopbackPeer {
			try await connection.connect(host: "127.0.0.1", port: server.port, timeout: testWaitTimeout)
			return try await server.nextPeer()
		}

		private func makeEvents(_ events: [TCPConnection.ConnectEvent]) -> AsyncStream<TCPConnection.ConnectEvent> {
			return AsyncStream { continuation in
				for event in events {
					continuation.yield(event)
				}
			}
		}

		private func expectConnectionError(where isExpected: (TCPConnectionError) -> Bool, sourceLocation: SourceLocation = #_sourceLocation, from operation: () async throws -> some Any) async {
			guard let error = await #expect(throws: TCPConnectionError.self, sourceLocation: sourceLocation, performing: { _ = try await operation() }) else {
				return
			}
			#expect(isExpected(error), "\(error)", sourceLocation: sourceLocation)
		}

		private func expectClosedByPeer(sourceLocation: SourceLocation = #_sourceLocation, _ operation: () async throws -> some Any) async {
			await expectConnectionError(where: { if case .closedByPeer = $0 { true } else { false } }, sourceLocation: sourceLocation, from: operation)
		}

		private func expectUnreachable(sourceLocation: SourceLocation = #_sourceLocation, _ operation: () async throws -> some Any) async {
			await expectConnectionError(where: { if case .unreachable = $0 { true } else { false } }, sourceLocation: sourceLocation, from: operation)
		}
	}
}

/// Writes consecutive numbers, taking each number and handing it over without a suspension in between.
private actor WriterActor {
	private let connection: TCPConnection
	private var nextNumber: UInt32 = 0

	init(connection: TCPConnection) {
		self.connection = connection
	}

	func writeNextNumber() async throws {
		let data = withUnsafeBytes(of: nextNumber.bigEndian) { Data($0) }
		nextNumber += 1
		try await connection.write(data)
	}
}

/// A TCP server on a free port of the loopback interface.
private final class LoopbackServer: Sendable {
	private let listener: NWListener
	private let peers: AsyncStream<NWConnection>

	var port: UInt16 {
		return listener.port?.rawValue ?? 0
	}

	init() async throws {
		let parameters = NWParameters.tcp
		parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
		let listener = try NWListener(using: parameters)
		let (peers, peerContinuation) = AsyncStream.makeStream(of: NWConnection.self)
		listener.newConnectionHandler = { connection in
			connection.start(queue: .global())
			peerContinuation.yield(connection)
		}
		let ready = TestSignal("Listener is ready")
		listener.stateUpdateHandler = { state in
			if case .ready = state {
				ready.fulfill()
			}
		}
		listener.start(queue: .global())
		await ready.wait()
		self.listener = listener
		self.peers = peers
	}

	func nextPeer() async throws -> LoopbackPeer {
		var iterator = peers.makeAsyncIterator()
		return try await LoopbackPeer(connection: #require(iterator.next()))
	}

	func stop() {
		listener.cancel()
	}
}

/// A port of the loopback interface that is taken, but on which nothing listens, so that every connection to it is refused.
private final class ReservedPort {
	let number: UInt16
	private let descriptor: Int32

	init() throws {
		self.descriptor = socket(AF_INET, SOCK_STREAM, 0)
		var address = sockaddr_in()
		address.sin_family = sa_family_t(AF_INET)
		address.sin_addr.s_addr = inet_addr("127.0.0.1")
		var length = socklen_t(MemoryLayout<sockaddr_in>.size)
		let result = withUnsafeMutablePointer(to: &address) { [descriptor] pointer in
			pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
				bind(descriptor, address, length) == 0 ? getsockname(descriptor, address, &length) : -1
			}
		}
		self.number = UInt16(bigEndian: address.sin_port)
		try #require(result == 0)
	}

	deinit {
		Darwin.close(descriptor)
	}
}

private struct LoopbackPeer {
	let connection: NWConnection

	func send(_ string: String, isFinal: Bool = false) async throws {
		try await send(Data(string.utf8), isFinal: isFinal)
	}

	func send(_ data: Data, isFinal: Bool = false) async throws {
		try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
			connection.send(content: data, contentContext: isFinal ? .finalMessage : .defaultMessage, isComplete: isFinal, completion: .contentProcessed { error in
				continuation.resume(with: error.map { .failure($0) } ?? .success(()))
			})
		}
	}

	func receive(count: Int) async throws -> Data {
		return try await withCheckedThrowingContinuation { continuation in
			connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, error in
				continuation.resume(with: error.map { .failure($0) } ?? .success(data ?? Data()))
			}
		}
	}
}
