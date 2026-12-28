//
//  VaultFormat6Layout.swift
//  CryptomatorCloudAccessCore
//
//  Created by Tobias Hagemann on 26.08.20.
//  Copyright © 2020 Skymatic GmbH. All rights reserved.
//

import CryptomatorCryptoLib
import Foundation

/// Cloud provider decorator for Cryptomator vaults in vault format 6 (without name shortening). To be fully compatible with vault format 6, stack it onto a `VaultFormat6ShorteningProviderDecorator`.
typealias VaultFormat6ProviderDecorator = VaultProviderDecorator<VaultFormat6Layout>

/// Splits a listed vault format 6 ciphertext name into the encrypted name and the item type that its prefix marks: `0` for a folder's dir file, `1S` for a symlink, none for a file.
func parseVaultFormat6CiphertextName(_ ciphertextName: String) -> (baseName: String, itemType: CloudItemType) {
	if let baseName = ciphertextName.removingUTF8Prefix("0") {
		return (baseName, .folder)
	} else if let baseName = ciphertextName.removingUTF8Prefix("1S") {
		return (baseName, .symlink)
	} else {
		return (ciphertextName, .file)
	}
}

/**
 The ciphertext layout of vault format 6, see the [security architecture page of the 1.4 documentation](https://github.com/cryptomator/docs/blob/1.4.17/docs/security/architecture.md): Base32 names, and a folder's dir ID in a dir file named like the folder with a `0` prefix.

 A folder delete lists the directories below the shortening decorator and reads a `.lng` name file only to tell whether the item is a dir file. A dir file whose name file can't be read therefore fails its item and keeps its parent. A listing through the shortening decorator would leave it out, which would orphan its directory. A legacy `.lng` dir file is followed where it lies, without moving it to its original name. A dir file that a download reaches through an alias fails its item.
 */
struct VaultFormat6Layout: VaultLayout {
	typealias Shortening = VaultFormat6ShorteningProviderDecorator

	var fileNameEncoding: FileNameEncoding {
		return .base32
	}

	/// The file of the name is read below the shortening decorator, because that one takes a `.lng` item's type from the original name instead of the physical item.
	func readDirId(_ cleartextPath: CloudPath, parentDirId: Data, refusingAlias: Bool, in decorator: VaultFormat6ProviderDecorator) async throws -> DirIdReadResult {
		let folderCiphertextPath = try folderReferencePath(cleartextPath, parentDirId: parentDirId, in: decorator)
		do {
			return try await .directory(decorator.delegate.downloadDirFile(at: folderCiphertextPath, refusingAlias: refusingAlias))
		} catch CloudProviderError.itemNotFound {
			let fileCiphertextPath = try fileCiphertextPath(cleartextPath, parentDirId: parentDirId, in: decorator)
			let physicalPath = decorator.shortening?.shortenedNameCache.getShortenedPath(fileCiphertextPath).cloudPath ?? fileCiphertextPath
			try Task.checkCancellation()
			// A symlink's `1S` name isn't probed, so a path below a symlink throws `itemNotFound`.
			return try await decorator.physicalProvider.confirmFile(at: physicalPath)
		}
	}

	func fileCiphertextPath(_ cleartextPath: CloudPath, parentDirId: Data, in decorator: VaultFormat6ProviderDecorator) throws -> CloudPath {
		let ciphertextName = try decorator.ciphertextName(of: cleartextPath, parentDirId: parentDirId)
		return try decorator.dirPath(of: parentDirId).appendingPathComponent(ciphertextName)
	}

	func folderReferencePath(_ cleartextPath: CloudPath, parentDirId: Data, in decorator: VaultFormat6ProviderDecorator) throws -> CloudPath {
		let ciphertextBaseName = try decorator.ciphertextName(of: cleartextPath, parentDirId: parentDirId)
		return try decorator.dirPath(of: parentDirId).appendingPathComponent("0\(ciphertextBaseName)")
	}

	/// A folder's metadata is that of its dir file, which is read once no file of the name exists.
	func fetchCiphertextMetadata(_ cleartextPath: CloudPath, parentDirId: Data, in decorator: VaultFormat6ProviderDecorator) async throws -> CloudItemMetadata {
		let fileCiphertextPath = try fileCiphertextPath(cleartextPath, parentDirId: parentDirId, in: decorator)
		try Task.checkCancellation()
		do {
			return try await decorator.delegate.fetchItemMetadata(at: fileCiphertextPath)
		} catch CloudProviderError.itemNotFound {
			let folderCiphertextPath = try folderReferencePath(cleartextPath, parentDirId: parentDirId, in: decorator)
			try Task.checkCancellation()
			return try await decorator.delegate.fetchItemMetadata(at: folderCiphertextPath)
		}
	}

	/// Throws `CloudProviderError.itemTypeMismatch` for a folder of the name.
	func downloadCiphertextFile(_ cleartextPath: CloudPath, parentDirId: Data, in decorator: VaultFormat6ProviderDecorator, using download: (CloudPath) async throws -> CloudItemMetadata) async throws -> CloudItemMetadata {
		let fileCiphertextPath = try fileCiphertextPath(cleartextPath, parentDirId: parentDirId, in: decorator)
		try Task.checkCancellation()
		do {
			return try await download(fileCiphertextPath)
		} catch CloudProviderError.itemNotFound {
			let folderCiphertextPath = try folderReferencePath(cleartextPath, parentDirId: parentDirId, in: decorator)
			try Task.checkCancellation()
			if try await decorator.delegate.checkForItemExistence(at: folderCiphertextPath) {
				throw CloudProviderError.itemTypeMismatch
			} else {
				throw CloudProviderError.itemNotFound
			}
		}
	}

	/// A file and a folder of the same name have different ciphertext names, so the upload checks that no folder holds the name.
	func checkUploadTarget(_ cleartextPath: CloudPath, parentDirId: Data, in decorator: VaultFormat6ProviderDecorator) async throws {
		let folderCiphertextPath = try folderReferencePath(cleartextPath, parentDirId: parentDirId, in: decorator)
		try Task.checkCancellation()
		if try await decorator.delegate.checkForItemExistence(at: folderCiphertextPath) {
			throw CloudProviderError.itemAlreadyExists
		}
	}

	func prepareFolderCreation(dirIdFileURL: URL, preparedFileURL: URL, in decorator: VaultFormat6ProviderDecorator) async throws {}

	/// A file and a folder of the same name have different ciphertext names, so the folder creation checks that no file holds the name.
	func checkFolderCreationTarget(_ cleartextPath: CloudPath, parentDirId: Data, in decorator: VaultFormat6ProviderDecorator) async throws {
		let fileCiphertextPath = try fileCiphertextPath(cleartextPath, parentDirId: parentDirId, in: decorator)
		try Task.checkCancellation()
		if try await decorator.delegate.checkForItemExistence(at: fileCiphertextPath) {
			throw CloudProviderError.itemAlreadyExists
		}
	}

	func createReference(at referencePath: CloudPath, dirIdFileURL: URL, in decorator: VaultFormat6ProviderDecorator) async throws {
		_ = try await decorator.delegate.uploadFile(from: dirIdFileURL, to: referencePath, mode: .createOnly)
	}

	func didCreateDirectory(at dirPath: CloudPath, preparedFileURL: URL, in decorator: VaultFormat6ProviderDecorator) async throws {}

	func isMissingDirFile(_ error: Error) -> Bool {
		return false
	}

	func checkReferenceBeforeDelete(at referencePath: CloudPath, dirId: Data?, in decorator: VaultFormat6ProviderDecorator) async throws {}

	func deleteReference(at referencePath: CloudPath, in decorator: VaultFormat6ProviderDecorator) async throws {
		try await decorator.delegate.deleteFile(at: referencePath)
	}

	func moveReference(from sourceReferencePath: CloudPath, to targetReferencePath: CloudPath, beforeFirstChange: MoveCommitHook?, in decorator: VaultFormat6ProviderDecorator) async throws {
		if let shortening = decorator.shortening {
			try await shortening.moveFile(from: sourceReferencePath, to: targetReferencePath, beforeFirstChange: beforeFirstChange)
		} else {
			try await decorator.delegate.moveFile(from: sourceReferencePath, to: targetReferencePath, committingWith: beforeFirstChange)
		}
	}

	var receiptLayout: VaultMoveReceipt.Layout {
		return .vaultFormat6
	}

	func physicalReferencePath(_ referencePath: CloudPath, in decorator: VaultFormat6ProviderDecorator) -> CloudPath {
		return decorator.shortening?.shortenedNameCache.getShortenedPath(referencePath).cloudPath ?? referencePath
	}

	func physicalDirFilePath(ofPhysicalReference referencePath: CloudPath) -> CloudPath {
		return referencePath
	}

	/// A VF6 file move moves one file, whose ciphertext name never names a folder's dir file (those carry the `0` prefix).
	func fileMoveCopiesDirReference(from sourceCiphertextPath: CloudPath, to targetCiphertextPath: CloudPath, in decorator: VaultFormat6ProviderDecorator) async throws -> Bool {
		return false
	}

	func isUsableReference(atPhysical referencePath: CloudPath, in decorator: VaultFormat6ProviderDecorator) async throws -> Bool {
		let lngName = referencePath.lastPathComponent
		guard lngName.hasUTF8Suffix(".lng") else {
			return true
		}
		guard let shortening = decorator.shortening else {
			return false
		}
		do {
			return try await shortening.shortenedNameCache.restores(lngName, fromNameFile: decorator.physicalProvider.downloadNameFile(at: shortening.nameFilePath(ofShortenedName: lngName)))
		} catch CloudProviderError.itemNotFound, CloudProviderError.itemTypeMismatch, VaultFormatError.invalidNameFile {
			return false
		}
	}

	func deleteSourceReference(atPhysical referencePath: CloudPath, in decorator: VaultFormat6ProviderDecorator) async throws {
		try await decorator.physicalProvider.deleteFile(at: referencePath)
	}

	func ciphertextItem(named ciphertextName: String, itemType: CloudItemType) -> (baseName: String, itemType: CloudItemType) {
		return parseVaultFormat6CiphertextName(ciphertextName)
	}

	func hasCleartextSize(_ itemType: CloudItemType) -> Bool {
		return itemType == .file || itemType == .symlink
	}

	func subdirectoryIds(of item: CloudItemMetadata, in decorator: VaultFormat6ProviderDecorator) async throws -> [Data] {
		let originalName: String
		do {
			originalName = try await decorator.shortening?.originalName(ofPhysicalItemAt: item.cloudPath) ?? item.name
		} catch where isInvalidNameFile(error) {
			// The library never addresses such an item. Its directory stays without a reference, as after Desktop's directory delete, whose health check reports it as an orphan.
			return []
		}
		guard parseVaultFormat6CiphertextName(originalName).itemType == .folder else {
			return []
		}
		return try await [decorator.physicalProvider.downloadDirFile(at: item.cloudPath, refusingAlias: true)]
	}
}
