//
//  SMBConnection.swift
//  CryptomatorCloudAccessCore
//
//  Created by Tobias Hagemann on 25.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import Foundation

/**
 The connection to one share, which connects with the first request and again after it was lost. It stays open until it is released or closed.

 A lost connection fails every request that was waiting. Only a request that was never sent and uses no open file is sent again on the new connection. The callers decide about everything else, because only they know whether a request may be repeated.
 */
actor SMBConnection {
	private let share: SMBShareAddress
	/// It holds the client's ID, so the server sees all connections of this object as those of one client.
	private let offer: SMBNegotiationOffer
	private let timing: SMBTiming
	private let makeTransport: @Sendable () -> any TCPTransport

	private var currentSession: SMBSession?
	private var sessionOpening: Task<SMBSession, any Error>?
	private var previousSessionID: UInt64 = 0

	init(_ share: SMBShareAddress, offer: SMBNegotiationOffer = SMBNegotiationOffer(), timing: SMBTiming = SMBTiming(), makeTransport: @escaping @Sendable () -> any TCPTransport = { TCPConnection() }) {
		self.share = share
		self.offer = offer
		self.timing = timing
		self.makeTransport = makeTransport
	}

	deinit {
		currentSession?.close()
	}

	/// Returns the open session, or a new one if there is none or if the server doesn't answer on it anymore. Concurrent callers share one attempt, and a cancelled one starts none.
	func session() async throws -> SMBSession {
		if let session = currentSession {
			if await session.isAlive() {
				return session
			}
			if currentSession === session {
				currentSession = nil
			}
		}
		if let sessionOpening {
			return try await sessionOpening.value
		}
		if let currentSession {
			return currentSession
		}
		try Task.checkCancellation()
		let opening = Task { [share, offer, previousSessionID, timing, makeTransport] in
			try await SMBSession.open(share, offer: offer, previousSessionID: previousSessionID, timing: timing, transport: makeTransport())
		}
		sessionOpening = opening
		defer { sessionOpening = nil }
		let session = try await opening.value
		currentSession = session
		previousSessionID = await session.id
		return session
	}

	/**
	 Opens or creates an item. The caller closes it. Without `session`, it can sign in first, so don't call it like that in `withoutCancellation` before the commit point.

	 - Parameter session: The only session in which the item may be opened, or `nil` for the current one or a new one.
	 */
	func open(_ path: String, _ options: SMBOpenOptions, in session: SMBSession? = nil) async throws -> SMBOpenFile {
		if let session {
			return try await session.open(path, options)
		}
		do {
			return try await self.session().open(path, options)
		} catch let error as SMBConnectionLostError where !error.wasSent && !error.isTimeLimit && error.phase == .ready {
			return try await self.session().open(path, options)
		}
	}

	func close() {
		currentSession?.close()
		currentSession = nil
	}
}

extension SMBSession {
	/// Opens or creates an item in this session, without reconnecting. The caller closes it.
	func open(_ path: String, _ options: SMBOpenOptions) async throws -> SMBOpenFile {
		return try await SMBOpenFile(path, options, in: self)
	}
}

/// An open file or folder. It belongs to the session that opened it, and the server closes it when that session ends.
struct SMBOpenFile: Sendable {
	private static let listingLength = 64 * 1024
	/// Far more items than any folder holds. It ends the listing of a server that never comes to an end.
	private static let maxEntryCount = 5_000_000

	let session: SMBSession
	let version: SMBFileVersion
	/// The type that a listing shows for the item. A server that follows links itself shows its links as what they point to.
	let itemType: CloudItemType
	/// Whether this is a link that was opened itself, not its target. Deleting or renaming it leaves the target alone.
	let isLink: Bool
	private let id: SMBFileID

	fileprivate init(_ path: String, _ options: SMBOpenOptions, in session: SMBSession) async throws {
		let message: Data
		do {
			message = try await session.perform(.create(path: path, options: options))
		} catch SMBError.status(SMBStatus.objectNameNotFound.rawValue) where options.disposition == .open && options.access.contains(.delete) {
			// A share that hides what the user may not access answers a refusal in the same way.
			try await SMBOpenFile(path, .lookup, in: session).close()
			throw SMBError.status(SMBStatus.accessDenied.rawValue)
		}
		let created: SMBResponse.Create
		do {
			created = try SMBResponse.Create(message)
		} catch {
			// The item may be open on the server, and only the end of the session closes it now.
			session.close()
			throw error
		}
		self.session = session
		self.version = created.version
		self.id = created.fileID
		// An item that was just created is no link. A further request for it could be cancelled, and the caller would never learn that the item exists.
		guard created.attributes.contains(.reparsePoint), options.disposition == .open else {
			self.itemType = created.attributes.itemType(reparseTag: 0)
			self.isLink = false
			return
		}
		do {
			let output = try await SMBResponse.queryOutput(session.perform(.queryInfo(created.fileID, .attributeTag)))
			let (attributes, reparseTag) = try SMBResponse.attributesAndReparseTag(output)
			if reparseTag == 0 {
				// Samba opens the link itself, but describes its target when asked, as it does in a listing.
				self.itemType = attributes.itemType(reparseTag: 0)
				self.isLink = true
			} else {
				self.itemType = created.attributes.itemType(reparseTag: reparseTag)
				self.isLink = itemType == .symlink
			}
		} catch let SMBError.status(code) where SMBStatus(rawValue: code).isNotFound {
			// Samba describes the target of the link, which it can't find. The link itself exists, because it is open.
			self.itemType = .symlink
			self.isLink = true
		} catch {
			await SMBOpenFile.close(created.fileID, in: session)
			throw error
		}
	}

	/// Closes the item even if the task is cancelled, because the connection outlives the operation. A failure is ignored, because the server closes the item with the session at the latest.
	func close() async {
		await SMBOpenFile.close(id, in: session)
	}

	/**
	 Closes the item after it was marked for deletion, upon which the server deletes it.

	 - Throws: `SMBError.status` if the server couldn't delete it, or another `SMBError` if its reply wasn't protected or can't be used. A lost connection is no error, because the server then closes the item itself.
	 */
	func closeForDeletion() async throws {
		do {
			_ = try await withoutCancellation {
				try await session.perform(.close(id))
			}
		} catch is SMBConnectionLostError {
			CloudAccessDDLogDebug("SMBOpenFile: the connection was lost while the server deleted an item")
		}
	}

	private static func close(_ id: SMBFileID, in session: SMBSession) async {
		_ = try? await withoutCancellation {
			try await session.send(.close(id))
		}
	}

	/// Returns the next bytes, which can be fewer than asked for, or `nil` at the end of the file.
	func read(at offset: UInt64, maxLength: UInt64) async throws -> Data? {
		let length = await min(session.maxTransferLength(for: .read), Int(clamping: maxLength))
		let reply = try await session.send(.read(id, offset: offset, length: length))
		guard reply.header.status != .endOfFile else {
			return nil
		}
		guard reply.header.status == .success else {
			throw SMBError.status(reply.header.status.rawValue)
		}
		let data = try SMBResponse.readData(reply.message)
		guard data.count <= length else {
			throw SMBError.unexpectedResponse
		}
		return data.isEmpty ? nil : data
	}

	/// Writes all of the data, in as many parts as the server's credits and answers make necessary.
	func write(_ data: Data, at offset: UInt64) async throws {
		var remaining = data
		var offset = offset
		while !remaining.isEmpty {
			let block = await remaining.prefix(session.maxTransferLength(for: .write))
			let count = try await SMBResponse.writtenCount(session.perform(.write(id, offset: offset, data: block)))
			guard (1 ... block.count).contains(count) else {
				throw SMBError.unexpectedResponse
			}
			remaining = remaining.dropFirst(count)
			offset += UInt64(count)
		}
	}

	func flush() async throws {
		_ = try await session.perform(.flush(id))
	}

	/// The number that the server's file system gives the file, which it keeps when it is renamed, or `nil` if there is none.
	func fileNumber() async throws -> UInt64? {
		return try await SMBResponse.fileNumber(SMBResponse.queryOutput(session.perform(.queryInfo(id, .fileNumber))))
	}

	func currentVersion() async throws -> SMBFileVersion {
		return try await SMBResponse.fileVersion(SMBResponse.queryOutput(session.perform(.queryInfo(id, .networkOpen))))
	}

	func setDeletionMark(_ isMarked: Bool) async throws {
		_ = try await session.perform(.setDeletionMark(isMarked, on: id))
	}

	func rename(to path: String, replaceExisting: Bool) async throws {
		_ = try await session.perform(.rename(id, to: path, replaceExisting: replaceExisting))
	}

	/**
	 Passes each entry of the folder to `body`.

	 - Throws: `SMBError.unexpectedResponse` if the server lists more than `maxCount` entries, or if it goes on without listing any.
	 */
	func forEachEntry(maxCount: Int = maxEntryCount, _ body: (SMBDirectoryEntry) throws -> Void) async throws {
		var count = 0
		var isFirstReply = true
		while true {
			let reply = try await session.send(.queryDirectory(id, maxOutputLength: SMBOpenFile.listingLength))
			switch reply.header.status {
			case .success:
				let previousCount = count
				try autoreleasepool {
					try SMBDirectoryEntry.decode(SMBResponse.queryOutput(reply.message)) { entry in
						count += 1
						try body(entry)
					}
				}
				// The first reply can hold just the folder itself and its parent.
				guard count <= maxCount, isFirstReply || count > previousCount else {
					throw SMBError.unexpectedResponse
				}
				isFirstReply = false
			case .noMoreFiles, .noSuchFile:
				return
			default:
				throw SMBError.status(reply.header.status.rawValue)
			}
		}
	}
}

/// What tells an item from any other after a reconnect, during which other clients can have replaced it.
struct SMBItemIdentity {
	/// The number that the server's file system gives the item, or `nil` if there is none.
	let fileNumber: UInt64?
	let version: SMBFileVersion
	private let itemType: CloudItemType
	private let server: SMBSession.ServerIdentity?

	/// - Parameter version: The item's current version. The one from its opening costs no request, but doesn't know what was written since.
	init(of item: SMBOpenFile, version: SMBFileVersion) async throws {
		self.fileNumber = try await item.fileNumber()
		self.version = version
		// Samba answers with the number and the type of the link's target. Only the version is the link's own, so it has to be compared even if the target is a folder.
		self.itemType = item.isLink ? .symlink : item.itemType
		self.server = await item.session.serverIdentity
	}

	/**
	 File systems reuse numbers, so a file must also have the same size and date, which it keeps when it is renamed. A folder's date changes with its items.

	 Two items without a number can be the same. That is enough only for an item whose name nobody else uses, so check `fileNumber` before you look for the item under another name.
	 */
	func isSameItem(as other: SMBItemIdentity) -> Bool {
		guard server == other.server, itemType == other.itemType, fileNumber == other.fileNumber else {
			return false
		}
		return itemType == .folder || (version.size == other.version.size && version.lastWriteTime == other.version.lastWriteTime)
	}
}
