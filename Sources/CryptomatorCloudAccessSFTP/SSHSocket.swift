//
//  SSHSocket.swift
//  CryptomatorCloudAccessSFTP
//
//  Created by Tobias Hagemann on 25.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import Foundation

/**
 The bytes that libssh2 sends and receives. They stay in memory, and `SSHConnection` passes them on.

 It isn't thread-safe. Only the connection that owns it uses it, also through the callbacks of libssh2.
 */
final class SSHSocket {
	private(set) var outgoing = Data()
	private var received = [UInt8]()
	private var receivedOffset = 0
	/// Counts the bytes that libssh2 took or produced, so that a change shows progress of a call.
	private(set) var transferredByteCount = 0
	/// Once it is set, libssh2 still gets the bytes received before, and then only failures.
	var isLost = false
	/// Whether libssh2 learned of the loss. Its result is then no answer of the server.
	private(set) var didReportLoss = false
	/// Whether the server ended the connection with a message.
	var didReceiveDisconnect = false
	/// Whether libssh2 can't go on, e.g., because a packet was damaged.
	var hasFailed = false
	var passwordPrompt = SSHPasswordPrompt(password: "")

	var receivedByteCount: Int {
		return received.count - receivedOffset
	}

	/// Always takes all bytes, because libssh2 sends nothing else while a packet is sent only partly.
	func send(_ bytes: UnsafeRawBufferPointer) -> Int {
		guard !isLost else {
			didReportLoss = true
			return -Int(EPIPE)
		}
		outgoing.append(contentsOf: bytes)
		transferredByteCount += bytes.count
		return bytes.count
	}

	func receive(into buffer: UnsafeMutableRawBufferPointer) -> Int {
		let count = min(buffer.count, receivedByteCount)
		guard count > 0 else {
			guard isLost else {
				return -Int(EAGAIN)
			}
			didReportLoss = true
			return -Int(ECONNRESET)
		}
		received.withUnsafeBytes { buffer.copyMemory(from: UnsafeRawBufferPointer(rebasing: $0[receivedOffset ..< receivedOffset + count])) }
		receivedOffset += count
		transferredByteCount += count
		if receivedOffset == received.count {
			received.removeAll(keepingCapacity: receivedOffset <= 64 * 1024)
			receivedOffset = 0
		}
		return count
	}

	func didReceive(_ data: Data) {
		received.removeFirst(receivedOffset)
		receivedOffset = 0
		received.append(contentsOf: data)
	}

	func takeOutgoing() -> Data {
		defer {
			outgoing = Data()
		}
		return outgoing
	}
}

/// Answers a server that asks for the password through a prompt.
struct SSHPasswordPrompt {
	let password: String
	private var didAnswer = false
	/// Whether the server asked for something else than the password.
	private(set) var didMeetOtherQuestion = false

	init(password: String) {
		self.password = password
	}

	/// Gives the password once, to a question that is alone in its round and whose answer stays hidden, and only if no other question came before. Every other question gets an empty text.
	mutating func answers(toQuestionsWithEcho questions: [Bool]) -> [String] {
		if questions == [false], !didAnswer, !didMeetOtherQuestion {
			didAnswer = true
			return [password]
		}
		if !questions.isEmpty {
			didMeetOtherQuestion = true
		}
		return questions.map { _ in "" }
	}
}
