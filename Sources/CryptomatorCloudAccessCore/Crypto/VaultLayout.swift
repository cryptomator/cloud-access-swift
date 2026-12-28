//
//  VaultLayout.swift
//  CryptomatorCloudAccessCore
//
//  Created by Tobias Hagemann on 20.11.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import CryptomatorCryptoLib
import Foundation

/// A shortening decorator of a vault format, which a crypto decorator stacks onto.
protocol VaultShorteningDecorator: CloudProvider {
	/// The provider below the shortening decorator, which lists every item, also one whose shortened name can't be restored.
	var delegate: CloudProvider { get }
}

/// What reading a folder's dir file found at the folder's path.
enum DirIdReadResult: Equatable {
	/// The dir ID that the folder's dir file holds.
	case directory(Data)
	/// No dir file, but a regular file of the name, so that a path below it names no item.
	case confirmedFile
}

extension CloudItemMetadata {
	/// Whether the item reports the name of the path it was read at. It compares bytes, because `String` equality would take a canonically equivalent spelling for the name. The Box, Microsoft Graph and pCloud providers accept an item whose name is canonically equivalent to the path's, and Microsoft Graph also one whose name differs in case. For a shared item that was added to My files, Microsoft Graph reports the name of its target.
	func reportsName(of cloudPath: CloudPath) -> Bool {
		return name.utf8.elementsEqual(cloudPath.lastPathComponent.utf8)
	}
}

extension CloudProvider {
	/// Confirms a regular file at the path from its metadata, which must report a file of the path's name. Throws `CloudProviderError.itemTypeMismatch` for any other item, e.g., a symlink, a folder whose dir file a stale cached ID can't reach, or an item that reports another name (see `reportsName(of:)`). A failed read throws its error unchanged.
	func confirmFile(at cloudPath: CloudPath) async throws -> DirIdReadResult {
		let metadata = try await fetchItemMetadata(at: cloudPath)
		guard metadata.itemType == .file, metadata.reportsName(of: cloudPath) else {
			throw CloudProviderError.itemTypeMismatch
		}
		return .confirmedFile
	}
}

/**
 The ciphertext layout of a vault format: how `VaultProviderDecorator` names, reads and writes the ciphertext items of a cleartext item.

 Every step that differs between formats is a requirement, because generic code calls an extension-only method statically and never reaches a conforming type's own implementation. Each requirement takes the decorator, so that a layout holds no state.
 */
protocol VaultLayout: Sendable {
	associatedtype Shortening: VaultShorteningDecorator

	init()

	/// The encoding of the encrypted names.
	var fileNameEncoding: FileNameEncoding { get }

	/**
	 Reads the dir ID of a folder from its dir file, after the cache missed it or bypassing the cache.

	 Without a dir file, it confirms a regular file of the name only from physical evidence read below any shortening decorator. That is metadata that reports a file of the read path's name, or, for a shortened item that the format keeps in a folder, a complete listing of that folder whose item files all hold the file's content.

	 - Throws: `CloudProviderError.itemNotFound` if the vault finds no item of the name. A file at a `.c9s` name, a `.c9s` without an item file and a VF6 symlink, whose `1S` name isn't probed, count as none. `CloudProviderError.itemTypeMismatch` if an item exists that is no confirmed file, e.g., a symlink, or a folder whose dir file a stale cached ID can't reach. `VaultFormatError.invalidDirectoryReference` if `refusingAlias` is set and the dir file is read through an alias.
	 */
	func readDirId(_ cleartextPath: CloudPath, parentDirId: Data, refusingAlias: Bool, in decorator: VaultProviderDecorator<Self>) async throws -> DirIdReadResult

	func fileCiphertextPath(_ cleartextPath: CloudPath, parentDirId: Data, in decorator: VaultProviderDecorator<Self>) throws -> CloudPath

	/// The path of the item that refers to a folder's directory.
	func folderReferencePath(_ cleartextPath: CloudPath, parentDirId: Data, in decorator: VaultProviderDecorator<Self>) throws -> CloudPath

	/// Derives the ciphertext path of the item, checks cancellation and then reads the ciphertext metadata.
	func fetchCiphertextMetadata(_ cleartextPath: CloudPath, parentDirId: Data, in decorator: VaultProviderDecorator<Self>) async throws -> CloudItemMetadata

	/// Derives the ciphertext path of the file, checks cancellation and then downloads the ciphertext with the given closure.
	func downloadCiphertextFile(_ cleartextPath: CloudPath, parentDirId: Data, in decorator: VaultProviderDecorator<Self>, using download: (CloudPath) async throws -> CloudItemMetadata) async throws -> CloudItemMetadata

	/// Checks the target of an upload before its content is encrypted.
	func checkUploadTarget(_ cleartextPath: CloudPath, parentDirId: Data, in decorator: VaultProviderDecorator<Self>) async throws

	/// Writes what a folder creation uploads besides the dir file to the prepared file, before any request.
	func prepareFolderCreation(dirIdFileURL: URL, preparedFileURL: URL, in decorator: VaultProviderDecorator<Self>) async throws

	/// Checks the target of a folder creation before anything is created.
	func checkFolderCreationTarget(_ cleartextPath: CloudPath, parentDirId: Data, in decorator: VaultProviderDecorator<Self>) async throws

	/// Creates the item that refers to a new folder's directory, with the dir file of the given content. It's the first remote change of a folder creation.
	func createReference(at referencePath: CloudPath, dirIdFileURL: URL, in decorator: VaultProviderDecorator<Self>) async throws

	/// Completes a new folder's directory after it was created.
	func didCreateDirectory(at dirPath: CloudPath, preparedFileURL: URL, in decorator: VaultProviderDecorator<Self>) async throws

	/// Whether an error of reading the dir file of a deleted folder means that the folder has none.
	func isMissingDirFile(_ error: Error) -> Bool

	/// Checks the reference of a deleted folder before the delete commits, with the folder's dir ID if its dir file could be read.
	func checkReferenceBeforeDelete(at referencePath: CloudPath, dirId: Data?, in decorator: VaultProviderDecorator<Self>) async throws

	/// Deletes the reference of a deleted folder after its directory.
	func deleteReference(at referencePath: CloudPath, in decorator: VaultProviderDecorator<Self>) async throws

	/// Moves a folder's reference. A hook reaches the provider below any shortening decorator, which calls it before its first remote change if it is `CommitPointMoving`. Without a hook, it's the plain move.
	func moveReference(from sourceReferencePath: CloudPath, to targetReferencePath: CloudPath, beforeFirstChange: MoveCommitHook?, in decorator: VaultProviderDecorator<Self>) async throws

	/// The kind of references that the move receipts of the layout hold. Vault formats 7 and 8 share theirs, so that a receipt stays valid across a migration.
	var receiptLayout: VaultMoveReceipt.Layout { get }

	/// The path of a reference below any shortening decorator.
	func physicalReferencePath(_ referencePath: CloudPath, in decorator: VaultProviderDecorator<Self>) -> CloudPath

	/// The path of the dir file of a reference, given the reference's path below any shortening decorator.
	func physicalDirFilePath(ofPhysicalReference referencePath: CloudPath) -> CloudPath

	/// Whether a file move between the given ciphertext paths would copy a reference to a directory, because the provider below the shortening decorator moves a shortened name's folder whole. A dir file that exists but names no directory (`invalidDirectoryReference`) counts as one. Any other failure but `itemNotFound` of the probe is thrown.
	func fileMoveCopiesDirReference(from sourceCiphertextPath: CloudPath, to targetCiphertextPath: CloudPath, in decorator: VaultProviderDecorator<Self>) async throws -> Bool

	/// Whether a listing shows the reference at the physical path as a folder under its name: a shortened name's name file holds a valid name that shortens to it, and a VF7/VF8 `.c9s` holds no `contents.c9r` or `symlink.c9r`. A missing or oversized name file, a folder in its place, or a `.c9s` that can't be listed makes it unusable. Any other failure is thrown.
	func isUsableReference(atPhysical referencePath: CloudPath, in decorator: VaultProviderDecorator<Self>) async throws -> Bool

	/// Deletes the dir file of a leftover reference at the physical path, and then, without cancellation and ignoring any failure, a folder that held it if nothing else but a name file remains in it. Throws the dir file delete's error.
	func deleteSourceReference(atPhysical referencePath: CloudPath, in decorator: VaultProviderDecorator<Self>) async throws

	/// Splits a listed ciphertext name into the encrypted name and the item type, given the type that the provider listed.
	func ciphertextItem(named ciphertextName: String, itemType: CloudItemType) throws -> (baseName: String, itemType: CloudItemType)

	/// Whether the ciphertext of an item of the type holds a file header and content, so that its cleartext size is computed.
	func hasCleartextSize(_ itemType: CloudItemType) -> Bool

	/// Returns the dir IDs that an item of a directory refers to, as listed below any shortening decorator. The folder delete never passes an item that the listing marks as an alias.
	func subdirectoryIds(of item: CloudItemMetadata, in decorator: VaultProviderDecorator<Self>) async throws -> [Data]
}
