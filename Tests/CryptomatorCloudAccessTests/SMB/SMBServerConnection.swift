//
//  SMBServerConnection.swift
//  CryptomatorCloudAccessTests
//
//  Created by Tobias Hagemann on 25.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import CryptoKit
import Foundation
@testable import CryptomatorCloudAccessCore

/// The server's end of one connection to `SMBServerFake`, whose lock guards it.
final class SMBServerConnection {
	/// The keys of the session, which both sides derive.
	private struct Keys {
		let protection: SMBMessageProtection
		let encryptionKey: Data
		let decryptionKey: Data
	}

	private struct Reply {
		var status = SMBStatus.success
		var body = SMBServerConnection.errorBody
		var keys: Keys?
	}

	fileprivate static let errorBody = Data([9, 0, 0, 0, 0, 0, 0, 0, 0])

	private unowned let server: SMBServerFake
	private(set) weak var transport: SMBTransportFake?
	private let index: Int
	private(set) var isClosed = false
	/// Whether nothing of the client arrives anymore.
	var isSilent = false
	private(set) var sessionID: UInt64 = 0

	private var dialect: SMBDialect?
	private var cipher: SMBCipher?
	private var clientGUID = Data()
	private var clientOffer = Data()
	private var preauthenticationHash = Data(count: 64)
	private var challenge = Data()
	private var keys: Keys?
	private var encryptsData = false
	private var share: SMBShareFake?
	private var handles = [SMBHandleFake]()
	private var pipeAnswers = [Data]()
	private var heldReplies = Data()
	private var credits = 1
	private var usedMessageIDs = Set<UInt64>()
	private var nonceCounter: UInt64 = 0

	init(server: SMBServerFake, transport: SMBTransportFake, index: Int) {
		self.server = server
		self.transport = transport
		self.index = index
	}

	private var configuration: SMBServerConfiguration {
		return server.configuration
	}

	private var tree: SMBTreeFake {
		return server.tree
	}

	/// Closes the client's files, which deletes those that are marked.
	func end() {
		guard !isClosed else {
			return
		}
		isClosed = true
		handles.forEach(tree.close)
		handles = []
		transport?.endByServer()
	}

	func closedByClient() {
		if !isSilent {
			end()
		}
	}

	// MARK: - Messages

	func receive(_ frame: Data) {
		guard !isClosed, !isSilent else {
			return
		}
		if frame.starts(with: [0xFF]) {
			answerSMB1Negotiation(frame)
			return
		}
		guard !configuration.speaksOnlySMB1, let (message, isEncrypted) = decrypt(frame) else {
			end()
			return
		}
		var reader = SMBByteReader(message)
		guard let header = try? SMBHeader(from: &reader), let command = SMBCommand(rawValue: header.command), takeCredits(for: header), isProtected(message, header: header, isEncrypted: isEncrypted) else {
			end()
			return
		}
		let request = SMBRequestRecord(operation: decodeOperation(command, message), connection: index, messageID: header.messageID, creditCharge: header.creditCharge, isSigned: header.flags.contains(.signed), isEncrypted: isEncrypted)
		if keys == nil {
			updatePreauthenticationHash(with: message)
		}
		react(to: request, command: command, header: header, message: message)
	}

	private func react(to request: SMBRequestRecord, command: SMBCommand, header: SMBHeader, message: Data) {
		let send: (Reply) -> Void = { [unowned self] reply in
			respond(reply, to: request, header: header)
		}
		switch server.reaction(to: request) {
		case .proceed:
			send(answer(command, message, header: header))
		case let .fail(status):
			send(Reply(status: status))
		case let .cut(applied):
			if applied {
				_ = answer(command, message, header: header)
			}
			end()
		case let .ignore(applied):
			if applied {
				_ = answer(command, message, header: header)
			}
		case let .hold(gate):
			let reply = answer(command, message, header: header)
			let box = UncheckedBox { send(reply) }
			Task { [server] in
				await gate.wait()
				server.lock.withLock { box.value() }
			}
		case .announce:
			respond(Reply(status: .pending), to: request, header: header)
			send(answer(command, message, header: header))
		case .combine:
			heldReplies = encode(answer(command, message, header: header), to: request, header: header, isFollowed: true)
		}
	}

	private func respond(_ reply: Reply, to request: SMBRequestRecord, header: SMBHeader) {
		guard !isClosed else {
			return
		}
		let message = heldReplies + encode(reply, to: request, header: header, isFollowed: false)
		heldReplies = Data()
		let isEncrypted = encryptsData && reply.keys == nil && keys != nil && request.isEncrypted && configuration.encryptsReplies
		let frame = isEncrypted ? encrypt(message) : message
		let tamperedFrame = server.tampered(frame, answering: request)
		transport?.deliver(SMBFrame.header(forLength: tamperedFrame.count) + tamperedFrame)
	}

	/// - Parameter isFollowed: Whether another reply follows in the same frame, so that this one is padded.
	private func encode(_ reply: Reply, to request: SMBRequestRecord, header requestHeader: SMBHeader, isFollowed: Bool) -> Data {
		var header = SMBHeader(command: requestHeader.command, credits: grantCredits(requested: Int(requestHeader.credits)), messageID: requestHeader.messageID)
		header.status = reply.status
		header.flags = .serverToClient
		if reply.status == .pending {
			header.flags.insert(.asynchronous)
		}
		header.sessionID = sessionID
		header.treeID = share == nil ? 0 : 5
		var body = reply.body
		if isFollowed {
			body.append(Data(count: (8 - body.count % 8) % 8))
			header.nextOffset = UInt32(SMBHeader.length + body.count)
		}
		let signingKeys = reply.keys ?? keys
		if signingKeys != nil, reply.status != .pending, !request.isEncrypted || !configuration.encryptsReplies {
			header.flags.insert(.signed)
		}
		var message = encoded(header) + body
		if header.flags.contains(.signed), let signingKeys {
			message.replaceSubrange(SMBHeader.signatureRange, with: signingKeys.protection.signature(of: message))
		}
		if reply.keys != nil {
			keys = reply.keys
		} else if keys == nil, reply.status != .pending {
			updatePreauthenticationHash(with: message)
		}
		return message
	}

	private func encoded(_ header: SMBHeader) -> Data {
		var writer = SMBByteWriter()
		header.encode(to: &writer)
		return writer.data
	}

	private func updatePreauthenticationHash(with message: Data) {
		preauthenticationHash = Data(SHA512.hash(data: preauthenticationHash + message))
	}

	private func decrypt(_ frame: Data) -> (Data, isEncrypted: Bool)? {
		guard frame.starts(with: SMBTransformHeader.protocolID) else {
			return (frame, false)
		}
		guard let keys, let cipher, let message = try? SMBTestCipher.decrypt(frame, key: keys.decryptionKey, cipher: cipher) else {
			return nil
		}
		return (message, true)
	}

	private func encrypt(_ message: Data) -> Data {
		guard let keys, let cipher else {
			return message
		}
		nonceCounter += 1
		let nonce = withUnsafeBytes(of: nonceCounter.littleEndian) { Data($0) } + Data(count: cipher.nonceLength - 8)
		return (try? SMBTestCipher.encrypt(message, key: keys.encryptionKey, cipher: cipher, nonce: nonce, sessionID: sessionID)) ?? message
	}

	/// Whether the client signed or encrypted a message that needs it.
	private func isProtected(_ message: Data, header: SMBHeader, isEncrypted: Bool) -> Bool {
		guard let keys else {
			return true
		}
		if header.flags.contains(.signed), !keys.protection.isSigned(message, header: header) {
			return false
		}
		return encryptsData ? isEncrypted : isEncrypted || header.flags.contains(.signed)
	}

	// MARK: - Credits

	/// Checks that the client has the credits and hasn't used the message IDs before.
	private func takeCredits(for header: SMBHeader) -> Bool {
		let charge = max(1, Int(header.creditCharge))
		guard charge <= credits else {
			return false
		}
		credits -= charge
		return (0 ..< charge).allSatisfy { usedMessageIDs.insert(header.messageID + UInt64($0)).inserted }
	}

	private func grantCredits(requested: Int) -> UInt16 {
		let granted = min(max(1, requested), max(0, server.creditLimit - credits))
		credits += granted
		return UInt16(granted)
	}

	// MARK: - Answers

	private func answer(_ command: SMBCommand, _ message: Data, header: SMBHeader) -> Reply {
		do {
			switch command {
			case .negotiate:
				return try negotiate(message)
			case .sessionSetup:
				return try setUpSession(message)
			case .treeConnect:
				return try connectTree(message)
			case .create:
				return try create(message)
			case .echo:
				return Reply(body: Data([4, 0, 0, 0]))
			case .ioctl:
				return try control(message)
			default:
				return try answerHandleRequest(command, message)
			}
		} catch let failure as SMBFailure {
			return Reply(status: failure.status)
		} catch {
			return Reply(status: SMBServerFake.invalidParameter)
		}
	}

	private func answerSMB1Negotiation(_ frame: Data) {
		if configuration.speaksOnlySMB1 {
			let reply = Data([0xFF, 0x53, 0x4D, 0x42, 0x72]) + Data(count: 60)
			transport?.deliver(SMBFrame.header(forLength: reply.count) + reply)
		} else {
			end()
		}
	}

	private func negotiate(_ message: Data) throws -> Reply {
		var reader = try bodyReader(message)
		try reader.skip(2)
		let count = try Int(reader.readUInt16())
		let securityMode = try reader.readUInt16()
		try reader.skip(2)
		let capabilities = try reader.readUInt32()
		clientGUID = try Data(reader.readBytes(16))
		let contextOffset = try Int(reader.readUInt32())
		try reader.skip(4)
		let dialectIDs = try (0 ..< count).map { _ in try reader.readUInt16() }
		clientOffer = makeData { writer in
			writer.append(capabilities)
			writer.append(clientGUID)
			writer.append(securityMode)
			writer.append(UInt16(count))
			dialectIDs.forEach { writer.append($0) }
		}
		guard let dialect = configuration.dialects.filter({ dialectIDs.contains($0.rawValue) }).max() else {
			throw SMBFailure(SMBStatus(rawValue: 0xC000_00BB))
		}
		self.dialect = dialect
		if dialect == .smb311 {
			cipher = try chooseCipher(message, contextOffset: contextOffset)
		} else if dialect >= .smb300, SMBCapabilities(rawValue: capabilities).contains(.encryption), configuration.ciphers.contains(.aes128CCM) {
			cipher = .aes128CCM
		}
		return Reply(body: encodeNegotiation(dialect))
	}

	private func chooseCipher(_ message: Data, contextOffset: Int) throws -> SMBCipher? {
		var reader = SMBByteReader(message)
		try reader.seek(to: contextOffset)
		try reader.skip(8 + 38)
		try reader.align(to: 8)
		guard try reader.readUInt16() == 2 else {
			throw SMBFailure(SMBServerFake.invalidParameter)
		}
		try reader.skip(6)
		let ciphers = try (0 ..< Int(reader.readUInt16())).compactMap { _ in try SMBCipher(rawValue: reader.readUInt16()) }
		return ciphers.first { configuration.ciphers.contains($0) }
	}

	private var capabilities: SMBCapabilities {
		var capabilities = SMBCapabilities()
		if configuration.supportsMultipleCredits, let dialect, dialect > .smb202 {
			capabilities.insert(.largeMTU)
		}
		if dialect == .smb300 || dialect == .smb302, cipher != nil {
			capabilities.insert(.encryption)
		}
		return capabilities
	}

	private func encodeNegotiation(_ dialect: SMBDialect) -> Data {
		return makeData { writer in
			writer.append(UInt16(65))
			writer.append(UInt16(1))
			writer.append(dialect.rawValue)
			writer.append(UInt16(dialect == .smb311 ? 2 : 0))
			writer.append(server.guid.data)
			writer.append(capabilities.rawValue)
			for _ in 0 ..< 3 {
				writer.append(UInt32(1024 * 1024))
			}
			writer.appendZeros(16)
			writer.append(UInt16(128))
			writer.append(UInt16(0))
			writer.append(UInt32(dialect == .smb311 ? 128 : 0))
			guard dialect == .smb311 else {
				return
			}
			writer.append(UInt16(1))
			writer.append(UInt16(38))
			writer.append(UInt32(0))
			writer.append(UInt16(1))
			writer.append(UInt16(32))
			writer.append(UInt16(1))
			writer.appendZeros(32)
			writer.align(to: 8)
			writer.append(UInt16(2))
			writer.append(UInt16(4))
			writer.append(UInt32(0))
			writer.append(UInt16(1))
			writer.append(cipher?.rawValue ?? 0)
		}
	}

	private func setUpSession(_ message: Data) throws -> Reply {
		var reader = try bodyReader(message)
		try reader.skip(12)
		let offset = try Int(reader.readUInt16())
		let token = try reader.bytes(at: offset, count: Int(reader.readUInt16()))
		try server.endSession(withID: reader.readUInt64())
		if sessionID == 0 {
			sessionID = server.makeSessionID()
			challenge = makeChallenge()
			let state = SMBASN1.encode(SMBASN1.contextTag(0), SMBASN1.encode(SMBASN1.enumeratedTag, Data([1])))
			return Reply(status: .moreProcessingRequired, body: encodeSessionSetup(state, token: challenge, flags: []))
		}
		let completed = SMBASN1.encode(SMBASN1.contextTag(0), SMBASN1.encode(SMBASN1.enumeratedTag, Data([0])))
		if configuration.admitsOnlyGuests {
			return Reply(body: encodeSessionSetup(completed, token: nil, flags: .guest))
		}
		let sequence = try SMBASN1.decodeContent(of: SMBASN1.decodeContent(of: token, tag: 0xA1), tag: 0x30)
		let fields = try SMBASN1.decodeElements(sequence)
		guard let sessionKey = try fields.first.flatMap({ try authenticate(SMBASN1.decodeContent(of: $0.content, tag: 4)) }) else {
			throw SMBFailure(.logonFailure)
		}
		guard try fields.last.map({ try SMBASN1.decodeContent(of: $0.content, tag: 4) }) == NTLMSignature.sign(SPNEGO.mechanismList, from: .client, exportedSessionKey: sessionKey), let dialect else {
			throw SMBFailure(SMBServerFake.invalidParameter)
		}
		encryptsData = configuration.encryptsSessions
		let mic = SMBASN1.encode(SMBASN1.contextTag(3), SMBASN1.encode(4, NTLMSignature.sign(SPNEGO.mechanismList, from: .server, exportedSessionKey: sessionKey)))
		let body = encodeSessionSetup(completed + (configuration.profile == .samba ? mic : Data()), token: nil, flags: encryptsData ? .encryptData : [])
		return Reply(body: body, keys: makeKeys(sessionKey: sessionKey, dialect: dialect))
	}

	/// The server's encryption key is the client's decryption key.
	private func makeKeys(sessionKey: Data, dialect: SMBDialect) -> Keys {
		let protection = SMBMessageProtection(sessionKey: sessionKey, dialect: dialect, cipher: cipher, preauthenticationHash: preauthenticationHash)
		let derive: (String, String) -> Data = { [preauthenticationHash] label, context in
			SMBCrypto.deriveKey(from: sessionKey, label: Data("\(label)\0".utf8), context: dialect == .smb311 ? preauthenticationHash : Data("\(context)\0".utf8))
		}
		let labels = dialect == .smb311 ? ("SMBS2CCipherKey", "SMBC2SCipherKey") : ("SMB2AESCCM", "SMB2AESCCM")
		return Keys(protection: protection, encryptionKey: derive(labels.0, "ServerOut"), decryptionKey: derive(labels.1, "ServerIn "))
	}

	private func encodeSessionSetup(_ fields: Data, token: Data?, flags: SMBSessionFlags) -> Data {
		let responseToken = token.map { SMBASN1.encode(SMBASN1.contextTag(2), SMBASN1.encode(4, $0)) } ?? Data()
		let response = SMBASN1.encode(SMBASN1.contextTag(1), SMBASN1.encode(0x30, fields, responseToken))
		return makeData { writer in
			writer.append(UInt16(9))
			writer.append(flags.rawValue)
			writer.append(UInt16(SMBHeader.length + 8))
			writer.append(UInt16(response.count))
			writer.append(response)
		}
	}

	private func makeChallenge() -> Data {
		let targetInfo = makeData { writer in
			for (id, value) in [(UInt16(2), "FAKE".utf16LittleEndianData), (1, "FAKE".utf16LittleEndianData), (7, Data(count: 7) + Data([1])), (0, Data())] {
				writer.append(id)
				writer.append(UInt16(value.count))
				writer.append(value)
			}
		}
		return makeData { writer in
			writer.append(Data("NTLMSSP\0".utf8))
			writer.append(UInt32(2))
			writer.appendZeros(8)
			writer.append(SMBNTLM.Flags.requested.rawValue)
			writer.append(Data(0 ..< 8))
			writer.appendZeros(8)
			writer.append(UInt16(targetInfo.count))
			writer.append(UInt16(targetInfo.count))
			writer.append(UInt32(48))
			writer.append(targetInfo)
		}
	}

	/// Returns the key of the session, or `nil` if the username or the password is wrong.
	private func authenticate(_ message: Data) throws -> Data? {
		let field: (Int) throws -> Data = { offset in
			var reader = SMBByteReader(message)
			try reader.seek(to: offset)
			let count = try Int(reader.readUInt16())
			try reader.skip(2)
			return try Data(reader.bytes(at: Int(reader.readUInt32()), count: count))
		}
		let (response, domain, username, encryptedKey) = try (field(20), field(28), field(36), field(52))
		guard let domain = String(utf16LittleEndian: domain), String(utf16LittleEndian: username) == configuration.username else {
			return nil
		}
		let responseKey = SMBNTLM.responseKey(username: configuration.username, password: configuration.password, domain: domain)
		let proof = SMBCrypto.hmacMD5(key: responseKey, Data(0 ..< 8) + response.dropFirst(16))
		guard proof == response.prefix(16) else {
			return nil
		}
		return SMBCrypto.rc4(key: SMBCrypto.hmacMD5(key: responseKey, proof), encryptedKey)
	}

	private func connectTree(_ message: Data) throws -> Reply {
		var reader = try bodyReader(message)
		try reader.skip(4)
		let offset = try Int(reader.readUInt16())
		let path = try String(utf16LittleEndian: Data(reader.bytes(at: offset, count: Int(reader.readUInt16())))) ?? ""
		guard let share = configuration.shares.first(where: { path.hasUTF8Suffix("\\" + $0.name) }) else {
			throw SMBFailure(.badNetworkName)
		}
		if let refusal = share.refusal {
			throw SMBFailure(refusal)
		}
		self.share = share
		defer { encryptsData = encryptsData || share.encryptsData }
		return Reply(body: makeData { writer in
			writer.append(UInt16(16))
			writer.append(share.type.rawValue)
			writer.append(UInt8(0))
			writer.append(UInt32(share.encryptsData ? 0x8000 : 0))
			writer.appendZeros(8)
		})
	}

	// MARK: - Files

	private func create(_ message: Data) throws -> Reply {
		let (path, options) = try decodeCreate(message)
		if share?.type == .pipe {
			guard path == SMBShareList.pipeName, configuration.sharesInList != nil else {
				throw SMBFailure(.accessDenied)
			}
			// A real server only ignores the forbidden flags.
			guard options.sharing.isEmpty else {
				throw SMBFailure(SMBServerFake.invalidParameter)
			}
			return Reply(body: encodeCreation(attributes: 0x80, version: SMBFileVersion(size: 0, lastWriteTime: .init(rawValue: 0), changeTime: .init(rawValue: 0)), handleID: 0))
		}
		let handle = try tree.open(path, options).get()
		handles.append(handle)
		var attributes = handle.node.kind == .link ? 0x420 : shownAttributes(of: handle.node)
		if options.disposition == .create, configuration.marksNewItemsAsReparsePoints {
			attributes |= 0x400
		}
		return Reply(body: encodeCreation(attributes: attributes, version: version(of: handle.node), handleID: handle.id))
	}

	private func encodeCreation(attributes: UInt32, version: SMBFileVersion, handleID: UInt64) -> Data {
		return makeData { writer in
			writer.append(UInt16(89))
			writer.appendZeros(6 + 16)
			writer.append(version.lastWriteTime.rawValue)
			writer.append(version.changeTime.rawValue)
			writer.append(version.size)
			writer.append(version.size)
			writer.append(attributes)
			writer.append(UInt32(0))
			writer.append(handleID)
			writer.append(handleID)
			writer.appendZeros(8)
		}
	}

	private func answerHandleRequest(_ command: SMBCommand, _ message: Data) throws -> Reply {
		if share?.type == .pipe {
			guard command == .read, !pipeAnswers.isEmpty else {
				return Reply(status: SMBServerFake.invalidParameter)
			}
			let data = pipeAnswers.removeFirst()
			return Reply(status: pipeAnswers.isEmpty ? .success : .bufferOverflow, body: encodeRead(data))
		}
		let handle = try handle(of: command, message)
		guard handle.options.access.isSuperset(of: SMBServerConnection.neededAccess(for: command)) else {
			return Reply(status: .accessDenied)
		}
		switch command {
		case .close:
			tree.close(handle)
			handles.removeAll { $0 === handle }
			return Reply(body: Data([60, 0]) + Data(count: 58))
		case .flush:
			return Reply(body: Data([4, 0, 0, 0]))
		case .read:
			return try read(message, handle)
		case .write:
			return try write(message, handle)
		case .queryDirectory:
			return try list(message, handle)
		case .queryInfo:
			return try query(message, handle)
		default:
			return try setInfo(message, handle)
		}
	}

	/// The rights to delete, to rename and to read the attributes are checked with the request itself.
	private static func neededAccess(for command: SMBCommand) -> SMBOpenOptions.Access {
		switch command {
		case .read, .queryDirectory:
			return .readData
		case .write, .flush:
			return .writeData
		default:
			return []
		}
	}

	private func read(_ message: Data, _ handle: SMBHandleFake) throws -> Reply {
		var reader = try bodyReader(message)
		try reader.skip(4)
		let length = try Int(reader.readUInt32())
		let offset = try Int(reader.readUInt64())
		let data = handle.node.content.dropFirst(offset).prefix(length)
		guard !data.isEmpty else {
			throw SMBFailure(.endOfFile)
		}
		return Reply(body: encodeRead(data + Data(count: server.surplusCount)))
	}

	private func encodeRead(_ data: Data) -> Data {
		return makeData { writer in
			writer.append(UInt16(17))
			writer.append(UInt8(SMBHeader.length + 16))
			writer.append(UInt8(0))
			writer.append(UInt32(data.count))
			writer.appendZeros(8)
			writer.append(data)
		}
	}

	private func write(_ message: Data, _ handle: SMBHandleFake) throws -> Reply {
		var reader = try bodyReader(message)
		try reader.skip(2)
		let dataOffset = try Int(reader.readUInt16())
		let data = try reader.bytes(at: dataOffset, count: Int(reader.readUInt32())).prefix(server.maxWrittenCount)
		if !data.isEmpty {
			try tree.write(Data(data), at: Int(reader.readUInt64()), to: handle)
		}
		return Reply(body: makeData { writer in
			writer.append(UInt16(17))
			writer.append(UInt16(0))
			writer.append(UInt32(data.count + server.surplusCount))
			writer.appendZeros(8)
		})
	}

	/// Goes on by position, so that an item deleted during the listing makes it skip another one.
	private func list(_ message: Data, _ handle: SMBHandleFake) throws -> Reply {
		var reader = try bodyReader(message)
		try reader.skip(28)
		let maxLength = try Int(reader.readUInt32())
		guard handle.node.kind == .folder else {
			throw SMBFailure(SMBServerFake.invalidParameter)
		}
		let entries = [(".", handle.node), ("..", handle.node)] + handle.node.children.filter { !isHidden($0) }.map { ($0.name, $0) }
		var output = SMBByteWriter()
		var lastEntryStart = 0
		while handle.listedCount < entries.count {
			let (name, node) = entries[handle.listedCount]
			let entry = encodeEntry(name: name, node)
			let start = (output.data.count + 7) / 8 * 8
			guard start + entry.count <= maxLength else {
				break
			}
			output.align(to: 8)
			if start > 0 {
				output.patch(UInt32(start - lastEntryStart), at: lastEntryStart)
			}
			output.append(entry)
			lastEntryStart = start
			handle.listedCount += 1
		}
		if server.repeatsListings {
			handle.listedCount = 0
		}
		guard !output.data.isEmpty else {
			throw SMBFailure(.noMoreFiles)
		}
		return Reply(body: encodeOutput(output.data))
	}

	private func encodeEntry(name: String, _ node: SMBNodeFake) -> Data {
		let name = name.utf16LittleEndianData
		let version = version(of: configuration.profile == .samba ? node.linkTarget ?? node : node)
		return makeData { writer in
			writer.appendZeros(8 + 16)
			writer.append(version.lastWriteTime.rawValue)
			writer.append(version.changeTime.rawValue)
			writer.append(version.size)
			writer.append(version.size)
			writer.append(shownAttributes(of: node))
			writer.append(UInt32(name.count))
			writer.append(reparseTag(of: node))
			writer.appendZeros(28)
			writer.append(node.number)
			writer.append(name)
		}
	}

	private func query(_ message: Data, _ handle: SMBHandleFake) throws -> Reply {
		var reader = try bodyReader(message)
		try reader.skip(3)
		guard let informationClass = try SMBFileInformationClass(rawValue: reader.readUInt8()) else {
			throw SMBFailure(SMBServerFake.invalidParameter)
		}
		guard informationClass == .fileNumber || handle.options.access.contains(.readAttributes) else {
			throw SMBFailure(.accessDenied)
		}
		guard !isHidden(handle.node) else {
			throw SMBFailure(.objectNameNotFound)
		}
		let version = version(of: handle.node)
		return Reply(body: encodeOutput(makeData { writer in
			switch informationClass {
			case .fileNumber:
				// Samba describes what a link points to.
				writer.append((configuration.profile == .samba ? handle.node.linkTarget : nil)?.number ?? handle.node.number)
			case .networkOpen:
				writer.appendZeros(16)
				writer.append(version.lastWriteTime.rawValue)
				writer.append(version.changeTime.rawValue)
				writer.append(version.size)
				writer.append(version.size)
				writer.append(shownAttributes(of: handle.node))
				writer.append(UInt32(0))
			case .attributeTag:
				writer.append(shownAttributes(of: handle.node))
				writer.append(reparseTag(of: handle.node))
			}
		}))
	}

	private func setInfo(_ message: Data, _ handle: SMBHandleFake) throws -> Reply {
		let status = switch try decodeSetInfo(message) {
		case let .mark(isMarked):
			tree.setDeletionMark(isMarked, handle)
		case let .rename(path, replaceExisting):
			tree.rename(handle, to: path, replaceExisting: replaceExisting)
		}
		return Reply(status: status, body: status == .success ? Data([2, 0]) : SMBServerConnection.errorBody)
	}

	/// The attributes in a listing and in the answer to a query. Samba shows a link as what it points to there.
	private func shownAttributes(of node: SMBNodeFake) -> UInt32 {
		switch node.kind {
		case .file:
			return 0x80
		case .folder:
			return 0x10
		case .link:
			return configuration.profile == .apple ? 0x420 : node.linkTarget.map(shownAttributes) ?? 0
		}
	}

	/// Samba leaves out a link whose target is missing, but opens it.
	private func isHidden(_ node: SMBNodeFake) -> Bool {
		return node.kind == .link && node.linkTarget == nil && configuration.profile == .samba
	}

	private func reparseTag(of node: SMBNodeFake) -> UInt32 {
		return node.kind == .link && configuration.profile == .apple ? 0xA000_000C : 0
	}

	private func version(of node: SMBNodeFake) -> SMBFileVersion {
		return SMBFileVersion(size: UInt64(node.content.count), lastWriteTime: SMBFileTime(rawValue: node.lastWriteTime), changeTime: SMBFileTime(rawValue: node.changeTime))
	}

	// MARK: - Control Codes

	private func control(_ message: Data) throws -> Reply {
		var reader = try bodyReader(message)
		try reader.skip(4)
		let code = try reader.readUInt32()
		try reader.skip(16)
		let inputOffset = try Int(reader.readUInt32())
		let input = try Data(reader.bytes(at: inputOffset, count: Int(reader.readUInt32())))
		guard code == 0x0014_0204 else {
			return try callPipe(input)
		}
		guard input == clientOffer, let dialect else {
			end()
			return Reply(status: .accessDenied)
		}
		return Reply(body: encodeControlOutput(makeData { writer in
			writer.append(capabilities.rawValue)
			writer.append(server.guid.data)
			writer.append(UInt16(1))
			writer.append(dialect.rawValue)
		}))
	}

	private func callPipe(_ input: Data) throws -> Reply {
		guard let shares = configuration.sharesInList else {
			throw SMBFailure(.accessDenied)
		}
		if input[2] == SMBShareList.PacketType.bind.rawValue {
			return Reply(body: encodeControlOutput(SMBShareListFake.bindAcknowledgment))
		}
		var answer = SMBShareListFake.encode(shares, fragmentLength: configuration.listFragmentLength).reduce(Data(), +)
		let first = Data(answer.prefix(SMBShareList.maxFragmentLength))
		answer = Data(answer.dropFirst(first.count))
		pipeAnswers = stride(from: 0, to: answer.count, by: SMBShareList.maxFragmentLength).map { Data(answer.dropFirst($0).prefix(SMBShareList.maxFragmentLength)) }
		return Reply(status: pipeAnswers.isEmpty ? .success : .bufferOverflow, body: encodeControlOutput(first))
	}

	private func encodeControlOutput(_ output: Data) -> Data {
		return makeData { writer in
			writer.append(UInt16(49))
			writer.appendZeros(2 + 4 + 16 + 8)
			writer.append(UInt32(SMBHeader.length + 48))
			writer.append(UInt32(output.count))
			writer.appendZeros(8)
			writer.append(output)
		}
	}

	private func encodeOutput(_ output: Data) -> Data {
		return makeData { writer in
			writer.append(UInt16(9))
			writer.append(UInt16(SMBHeader.length + 8))
			writer.append(UInt32(output.count))
			writer.append(output)
		}
	}

	// MARK: - Decoding

	private enum SetInfo {
		case mark(Bool)
		case rename(String, replaceExisting: Bool)
	}

	private func bodyReader(_ message: Data) throws -> SMBByteReader {
		var reader = SMBByteReader(message)
		try reader.seek(to: SMBHeader.length)
		return reader
	}

	private func decodeCreate(_ message: Data) throws -> (String, SMBOpenOptions) {
		var reader = try bodyReader(message)
		try reader.skip(24)
		let access = try SMBOpenOptions.Access(rawValue: reader.readUInt32())
		try reader.skip(4)
		let sharing = try SMBOpenOptions.Sharing(rawValue: reader.readUInt32())
		let disposition = try SMBOpenOptions.Disposition(rawValue: reader.readUInt32()) ?? .open
		let createOptions = try SMBOpenOptions.CreateOptions(rawValue: reader.readUInt32())
		let offset = try Int(reader.readUInt16())
		let path = try String(utf16LittleEndian: Data(reader.bytes(at: offset, count: Int(reader.readUInt16())))) ?? ""
		return (path, SMBOpenOptions(access: access, sharing: sharing, disposition: disposition, createOptions: createOptions))
	}

	private func decodeSetInfo(_ message: Data) throws -> SetInfo {
		var reader = try bodyReader(message)
		try reader.skip(3)
		let informationClass = try reader.readUInt8()
		let length = try Int(reader.readUInt32())
		var information = try SMBByteReader(reader.bytes(at: Int(reader.readUInt16()), count: length))
		let flag = try information.readUInt8() != 0
		guard informationClass == 10 else {
			return .mark(flag)
		}
		try information.skip(15)
		return try .rename(String(utf16LittleEndian: Data(information.readBytes(Int(information.readUInt32())))) ?? "", replaceExisting: flag)
	}

	private func handle(of command: SMBCommand, _ message: Data) throws -> SMBHandleFake {
		let offset = switch command {
		case .close, .flush, .queryDirectory: 8
		case .queryInfo: 24
		default: 16
		}
		var reader = try bodyReader(message)
		try reader.skip(offset)
		let id = try reader.readUInt64()
		guard let handle = handles.first(where: { $0.id == id }) else {
			throw SMBFailure(SMBStatus(rawValue: 0xC000_0128))
		}
		return handle
	}

	private func decodeOperation(_ command: SMBCommand, _ message: Data) -> SMBRequestRecord.Operation {
		switch command {
		case .negotiate:
			return .negotiate
		case .sessionSetup:
			var reader = SMBByteReader(message)
			return .sessionSetup(previousSessionID: (try? reader.seek(to: 80)).flatMap { try? reader.readUInt64() } ?? 0)
		case .treeConnect:
			return .treeConnect(String(utf16LittleEndian: Data(message.dropFirst(72))) ?? "?")
		case .create:
			return decodeCreateOperation(message)
		case .ioctl:
			return message.dropFirst(68).starts(with: [0x04, 0x02, 0x14, 0x00]) ? .validateNegotiation : .callPipe
		case .echo:
			return .echo
		default:
			return decodeHandleOperation(command, message, path: (try? handle(of: command, message))?.node.path ?? "?")
		}
	}

	private func decodeHandleOperation(_ command: SMBCommand, _ message: Data, path: String) -> SMBRequestRecord.Operation {
		switch command {
		case .close:
			return .close(path)
		case .flush:
			return .flush(path)
		case .read:
			return .read(path)
		case .write:
			return .write(path, count: message.count - 112)
		case .queryDirectory:
			return .list(path)
		case .queryInfo:
			return .query(path, SMBFileInformationClass(rawValue: message[67]) ?? .networkOpen)
		default:
			return decodeSetInfoOperation(message, path: path)
		}
	}

	private func decodeCreateOperation(_ message: Data) -> SMBRequestRecord.Operation {
		guard let (path, options) = try? decodeCreate(message) else {
			return .open("?")
		}
		guard options.disposition == .create else {
			return .open(path)
		}
		return options.createOptions.contains(.directory) ? .createFolder(path) : .createFile(path)
	}

	private func decodeSetInfoOperation(_ message: Data, path: String) -> SMBRequestRecord.Operation {
		switch try? decodeSetInfo(message) {
		case let .rename(target, replaceExisting):
			return .rename(path, to: target, replaceExisting: replaceExisting)
		case .mark(false):
			return .unmark(path)
		default:
			return .mark(path)
		}
	}
}

/// The server's side of `SMBShareList`.
enum SMBShareListFake {
	static let bindAcknowledgment = packet(.bindAcknowledgment, flags: 3, makeData { writer in
		writer.appendZeros(8)
		writer.append(UInt16(3))
		writer.append(Data([0x31, 0x33, 0]))
		writer.align(to: 4)
		writer.append(UInt32(1))
		writer.appendZeros(4 + 20)
	})

	static func encode(_ shares: [SMBShareList.Share], fragmentLength: Int) -> [Data] {
		let stub = encodeStub(shares)
		let offsets = Array(stride(from: 0, to: stub.count, by: fragmentLength))
		return offsets.map { offset in
			let flags = (offset == 0 ? 1 : 0) | (offset == offsets.last ? 2 : 0)
			return packet(.response, flags: UInt8(flags), Data(count: 8) + stub.dropFirst(offset).prefix(fragmentLength))
		}
	}

	static func encodeStub(_ shares: [SMBShareList.Share], returnCode: UInt32 = 0) -> Data {
		return makeData { writer in
			for value in [1, 1, 0x20000, UInt32(shares.count), shares.isEmpty ? 0 : 0x20004] {
				writer.append(value)
			}
			if !shares.isEmpty {
				writer.append(UInt32(shares.count))
				for share in shares {
					writer.append(UInt32(0x20008))
					writer.append(share.type)
					writer.append(UInt32(0x2000C))
				}
				for string in shares.flatMap({ [$0.name, "remark"] }) {
					let codeUnits = (string + "\0").utf16LittleEndianData
					writer.append(UInt32(codeUnits.count / 2))
					writer.append(UInt32(0))
					writer.append(UInt32(codeUnits.count / 2))
					writer.append(codeUnits)
					writer.align(to: 4)
				}
			}
			writer.append(UInt32(shares.count))
			writer.append(UInt32(0))
			writer.append(returnCode)
		}
	}

	private static func packet(_ type: SMBShareList.PacketType, flags: UInt8, _ content: Data) -> Data {
		return makeData { writer in
			writer.append(Data([5, 0, type.rawValue, flags, 0x10, 0, 0, 0]))
			writer.append(UInt16(16 + content.count))
			writer.append(UInt16(0))
			writer.append(UInt32(1))
			writer.append(content)
		}
	}
}

/// Carries a value into a task that uses it only under the server's lock.
private struct UncheckedBox<Value>: @unchecked Sendable {
	let value: Value

	init(_ value: Value) {
		self.value = value
	}
}

func makeData(_ body: (inout SMBByteWriter) -> Void) -> Data {
	var writer = SMBByteWriter()
	body(&writer)
	return writer.data
}

extension SMBByteWriter {
	/// Replaces a field that was written before.
	mutating func patch(_ value: UInt32, at offset: Int) {
		var bytes = data
		bytes.replaceSubrange(offset ..< offset + 4, with: withUnsafeBytes(of: value.littleEndian) { Data($0) })
		self = SMBByteWriter()
		append(bytes)
	}
}
