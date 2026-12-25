//
//  SMBVaultTests.swift
//  CryptomatorCloudAccessTests
//
//  Created by Tobias Hagemann on 25.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import CryptomatorCloudAccessTestSupport
import CryptomatorCryptoLib
import Foundation
import Testing
@testable import CryptomatorCloudAccessCore

extension UnitTests {
	/// A vault of format 8 on the provider, with a name that the vault shortens, so that the file is a folder on the server.
	final class SMBVaultTests {
		private let tmpDirURL: URL
		private let server = SMBServerFake()
		private let longPath = CloudPath("/\(String(repeating: "a", count: 200))")

		init() throws {
			self.tmpDirURL = try makeTemporaryDirectory()
			let rootDirectory = try Cryptor(masterkey: SMBVaultTests.makeMasterkey(), scheme: .sivGcm).encryptDirId(Data())
			let path = "d\\\(rootDirectory.prefix(2))\\\(rootDirectory.dropFirst(2))"
			server.withTree { _ = $0.addFolder(path) }
		}

		deinit {
			removeItemRecordingFailure(at: tmpDirURL)
		}

		/// The vault writes the new name only after a move that returned. Without it, the moved file couldn't be listed.
		@Test
		func shortenedFileIsListedUnderNewNameAfterDroppedMove() async throws {
			let vault = try makeVault()
			_ = try await vault.uploadFile(from: makeLocalFile(in: tmpDirURL), to: longPath, replaceExisting: false)
			let newPath = CloudPath("/\(String(repeating: "b", count: 200))")
			server.reactOnce(to: { if case let .rename(_, target, _) = $0 { target.hasSuffix(".c9s") } else { false } }, with: { _ in .cut(applied: true) })

			try await vault.moveFile(from: longPath, to: newPath)

			#expect(server.connectionCount == 2)
			#expect(try await makeVault().fetchItemList(forFolderAt: .root, withPageToken: nil).items.map(\.cloudPath) == [newPath])
		}

		/// The server deletes the folder of a shortened item file by file. If the connection dropped after the name was deleted, the content would stay without one, and the item couldn't be listed.
		@Test(arguments: [CloudItemType.file, .folder])
		func shortenedItemLosesItsNameLast(itemType: CloudItemType) async throws {
			let vault = try makeVault()
			if itemType == .folder {
				try await vault.createFolder(at: longPath)
				try await vault.deleteFolder(at: longPath)
			} else {
				_ = try await vault.uploadFile(from: makeLocalFile(in: tmpDirURL), to: longPath, replaceExisting: false)
				try await vault.deleteFile(at: longPath)
			}

			// The mark that an upload sets and clears has the path of its temporary file.
			let deletedNames = server.operations.compactMap { operation -> String? in
				guard case let .mark(path) = operation, path.contains(".c9s\\") else {
					return nil
				}
				return path.segments(separatedBy: "\\").last
			}
			#expect(deletedNames.filter { !TemporaryUploadName.matches($0) } == [itemType == .folder ? "dir.c9r" : "contents.c9r", "name.c9s"])
		}

		/// The server deletes the folder of a shortened file item by item.
		@Test
		func cancelledDeletionOfShortenedFileIsFinished() async throws {
			let vault = try makeVault()
			_ = try await vault.uploadFile(from: makeLocalFile(in: tmpDirURL), to: longPath, replaceExisting: false)
			let folder = try #require(server.paths.first { $0.hasSuffix(".c9s\\") })
			server.withTree { tree in (0 ..< 20).forEach { tree.addFile("\(folder)extra \($0)") } }
			let canceller = TaskCanceller<Void>()
			server.reactOnce(to: { if case .mark = $0 { true } else { false } }, with: { _ in
				canceller.cancel()
				return .proceed
			})

			try await cancellingValue(of: canceller.start { [longPath] in try await vault.deleteFile(at: longPath) })

			#expect(!server.paths.contains { $0.contains(".c9s") })
		}

		@Test
		func vaultFolderIsDeletedWithItsContent() async throws {
			let vault = try makeVault()
			let paths = server.paths
			try await vault.createFolder(at: longPath)
			try await vault.createFolder(at: longPath.appendingPathComponent("sub"))
			_ = try await vault.uploadFile(from: makeLocalFile(in: tmpDirURL), to: longPath.appendingPathComponent("sub/file"), replaceExisting: false)

			try await vault.deleteFolder(at: longPath)

			#expect(server.paths.filter { !paths.contains($0) }.allSatisfy { $0.hasPrefix("d\\") && $0.count == "d\\AB\\".count })
			#expect(try await vault.fetchItemList(forFolderAt: .root, withPageToken: nil).items.isEmpty)
		}

		// MARK: - Helpers

		private func makeVault() throws -> CloudProvider {
			let masterkey = try SMBVaultTests.makeMasterkey()
			let config = try VaultConfig.createNew(format: 8, cipherCombo: .sivGcm, shorteningThreshold: 220).toToken(keyId: "masterkeyfile:masterkey.cryptomator", rawKey: masterkey.rawKey)
			return try VaultProviderFactory.createVaultProvider(from: UnverifiedVaultConfig(token: config), masterkey: masterkey, vaultPath: .root, with: server.makeProvider())
		}

		private static func makeMasterkey() throws -> Masterkey {
			return try Masterkey.createFromRaw(rawKey: [UInt8](repeating: 0x55, count: 32) + [UInt8](repeating: 0x77, count: 32))
		}
	}
}
