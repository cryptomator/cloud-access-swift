//
//  TCPConnection.swift
//  CryptomatorCloudAccessCore
//
//  Created by Tobias Hagemann on 25.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import dnssd
import Foundation
import Network
import os

package enum TCPConnectionError: Error {
	case closedByPeer
	case timedOut
	/// The connection can't be made or failed, also because `TCPConnection.close()` ended it.
	case unreachable(underlying: any Error)
}

/// The user denied the app the access to devices in the local network, or hasn't answered iOS's question yet.
package struct LocalNetworkAccessDeniedError: Error {}

/// The bytes of one connection to a server, which `TCPConnection` transports. Tests replace it with a server in memory.
package protocol TCPTransport: Sendable {
	func connect(host: String, port: UInt16, timeout: Duration) async throws
	func read(exactly count: Int) async throws -> Data
	func read(atMost count: Int) async throws -> Data
	func write(_ data: Data) async throws
	func close()
}

/**
 A TCP connection that several operations can share. It connects once and isn't used again after it failed or was closed.

 Cancelling the task of a caller doesn't close the connection. Only one `read` may run at a time.
 */
package final class TCPConnection: TCPTransport {
	enum ConnectEvent: Sendable {
		case state(NWConnection.State, isLocalNetworkDenied: Bool)
		case deadline
	}

	private struct State {
		var connection: NWConnection?
		var isClosed = false
		/// The end of the stream or the failure that arrived together with the last bytes. The next read throws it.
		var readError: TCPConnectionError?
	}

	private static let maxReceiveLength = 64 * 1024

	private let queue = DispatchQueue(label: "org.cryptomator.cloudaccess.TCPConnection")
	private let state = OSAllocatedUnfairLock(initialState: State())

	package init() {}

	deinit {
		close()
	}

	/**
	 Connects to the host, unless `close()` was called before. Must be called only once.

	 While iOS asks the user for the access to the local network, or if the user denied it, the attempt goes on until the timeout, because the connection continues by itself after the user allows it.

	 - Throws: `LocalNetworkAccessDeniedError` if the access to the local network is still denied when the timeout runs out, `CancellationError` if the task is cancelled, and otherwise `TCPConnectionError`. The connection is closed then.
	 */
	package func connect(host: String, port: UInt16, timeout: Duration) async throws {
		let options = NWProtocolTCP.Options()
		options.noDelay = true
		options.connectionTimeout = max(1, Int(timeout.components.seconds))
		let connection = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(integerLiteral: port), using: NWParameters(tls: nil, tcp: options))
		let (events, continuation) = AsyncStream.makeStream(of: ConnectEvent.self)
		connection.stateUpdateHandler = { [weak connection] state in
			continuation.yield(.state(state, isLocalNetworkDenied: connection?.currentPath?.unsatisfiedReason == .localNetworkDenied))
		}
		let isClosed = state.withLock { state in
			precondition(state.connection == nil, "A TCPConnection connects only once")
			state.connection = connection
			return state.isClosed
		}
		guard !isClosed else {
			throw TCPConnection.closedError
		}
		connection.start(queue: queue)
		let timer = Task {
			try await Task.sleep(for: timeout)
			continuation.yield(.deadline)
		}
		defer {
			timer.cancel()
			connection.stateUpdateHandler = nil
		}
		do {
			try await TCPConnection.waitUntilReady(events)
		} catch {
			close()
			throw error
		}
	}

	/// Reads the given number of bytes. Bytes that arrive before the connection ends, but are fewer, are dropped.
	package func read(exactly count: Int) async throws -> Data {
		var data = Data(capacity: count)
		while data.count < count {
			let remaining = count - data.count
			try await data.append(receive(atLeast: min(remaining, TCPConnection.maxReceiveLength), atMost: remaining))
		}
		return data
	}

	/// Reads at least one byte. Bytes that arrive together with the end of the stream or a failure are returned, and the next read throws.
	package func read(atMost count: Int) async throws -> Data {
		return try await receive(atLeast: 1, atMost: count)
	}

	/// Sends the data after that of every earlier call. It hands the data over before it suspends, so calls from one actor keep their order.
	package func write(_ data: Data) async throws {
		let connection = try openConnection()
		try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
			connection.send(content: data, completion: .contentProcessed { error in
				if let error {
					continuation.resume(throwing: TCPConnectionError.unreachable(underlying: error))
				} else {
					continuation.resume()
				}
			})
		}
	}

	/// Aborts the connection, so that data that is still queued isn't sent anymore, and fails every pending call. Further calls do nothing.
	package func close() {
		let connection = state.withLock { state in
			state.isClosed = true
			return state.connection
		}
		connection?.forceCancel()
	}

	// MARK: - Internal

	/// Returns once the connection is ready. The first event that decides the attempt counts.
	static func waitUntilReady(_ events: AsyncStream<ConnectEvent>) async throws {
		var isLocalNetworkDenied = false
		for await event in events {
			switch event {
			case .state(.ready, _):
				return
			case let .state(.waiting(error), isDenied):
				isLocalNetworkDenied = isDenied || error == .dns(DNSServiceErrorType(kDNSServiceErr_PolicyDenied))
				if !isLocalNetworkDenied, isFinal(error) {
					throw TCPConnectionError.unreachable(underlying: error)
				}
			case let .state(.failed(error), _):
				throw TCPConnectionError.unreachable(underlying: error)
			case .state(.cancelled, _):
				throw closedError
			case .state:
				break
			case .deadline:
				throw isLocalNetworkDenied ? LocalNetworkAccessDeniedError() : TCPConnectionError.timedOut
			}
		}
		throw CancellationError()
	}

	private static var closedError: TCPConnectionError {
		return .unreachable(underlying: POSIXError(.ECANCELED))
	}

	/// `NWConnection` reports these failures as waiting, because it would try again once the network changes.
	private static func isFinal(_ error: NWError) -> Bool {
		switch error {
		case .posix(.ECONNREFUSED), .posix(.ETIMEDOUT), .dns:
			return true
		default:
			return false
		}
	}

	private func openConnection() throws -> NWConnection {
		return try state.withLock { state in
			guard let connection = state.connection, !state.isClosed else {
				throw TCPConnection.closedError
			}
			return connection
		}
	}

	private func receive(atLeast minimumLength: Int, atMost maximumLength: Int) async throws -> Data {
		let connection = try openConnection()
		if let readError = state.withLock({ $0.readError }) {
			throw readError
		}
		return try await withCheckedThrowingContinuation { continuation in
			connection.receive(minimumIncompleteLength: minimumLength, maximumLength: maximumLength) { [state] data, _, isComplete, error in
				let readError: TCPConnectionError? = if let error {
					.unreachable(underlying: error)
				} else {
					isComplete ? .closedByPeer : nil
				}
				state.withLock { $0.readError = readError }
				if let data, !data.isEmpty {
					continuation.resume(returning: data)
				} else {
					continuation.resume(throwing: readError ?? .closedByPeer)
				}
			}
		}
	}
}
