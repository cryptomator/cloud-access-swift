//
//  VaultProviderDecorator.swift
//  CryptomatorCloudAccessCore
//
//  Created by Tobias Hagemann on 20.11.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import CryptomatorCryptoLib
import Foundation

/// Wraps an error of a move's `onCommit`, so that no layer below converts it or takes it for a move that changed something. Its description names no detail of the underlying error, so that a provider's failure log doesn't print the caller's error.
private struct CommitHookFailure: Error, CustomStringConvertible {
	let underlying: Error

	var description: String {
		return "The move's commit hook failed"
	}
}

/**
 Cloud provider decorator for Cryptomator vaults, in the vault format of its layout.

 With this decorator, you can call the cloud provider methods with cleartext paths (relative to `vaultPath`) and the decorator passes ciphertext paths (absolute) to the delegate. It transparently encrypts/decrypts filenames and file contents according to the vault format of its layout.

 Use `VaultProviderFactory` to create a new crypto decorator. It stacks the decorator onto the shortening decorator of its format, which is needed to be fully compatible with the format.

 The decorator remembers which directory belongs to a folder, but another device can move the folder away and create a new one at its path. The decorator therefore reads the folder's dir file again on the first use after a page of its parent's listing arrived, or after an upload, a folder creation or a move into the folder failed. A folder delete always reads the dir files. Without such a read, an operation still reaches the directory of the folder that was moved away. On a provider that resolves paths through cached item IDs, the listing also has to refresh the ID of the folder's reference.

 If the folder was replaced, a metadata read, a download and a listing go to the new one. Any other operation changes nothing and throws. It throws `CloudProviderError.parentFolderDoesNotExist` for the folder that an upload, a folder creation or a move goes into, and `CloudProviderError.itemNotFound` for a folder delete and for the folder of a file delete or of a move's source. The next call goes to the new folder.
 */
final class VaultProviderDecorator<Layout: VaultLayout>: VaultProvider {
	private static var moveReceiptBindingInput: Data {
		return Data("org.cryptomator.cloudaccess.move-receipt".utf8)
	}

	let layout: Layout
	/// The provider that the decorator passes ciphertext paths to, the shortening decorator if there is one.
	let delegate: CloudProvider
	let shortening: Layout.Shortening?
	let vaultPath: CloudPath
	let cryptor: VaultCryptor
	let dirIdCache: DirectoryIdCache
	let tmpDirURL: URL

	/// The provider below any shortening decorator, which lists every item, also one whose shortened name can't be restored.
	var physicalProvider: CloudProvider {
		return shortening?.delegate ?? delegate
	}

	/// Stacks the decorator onto the provider directly, without name shortening.
	convenience init(provider: CloudProvider, vaultPath: CloudPath, cryptor: VaultCryptor) throws {
		try self.init(delegate: provider, shortening: nil, vaultPath: vaultPath, cryptor: cryptor)
	}

	/// Stacks the decorator onto the shortening decorator of its format.
	convenience init(shortening: Layout.Shortening, vaultPath: CloudPath, cryptor: VaultCryptor) throws {
		try self.init(delegate: shortening, shortening: shortening, vaultPath: vaultPath, cryptor: cryptor)
	}

	private init(delegate: CloudProvider, shortening: Layout.Shortening?, vaultPath: CloudPath, cryptor: VaultCryptor) throws {
		self.layout = Layout()
		self.delegate = delegate
		self.shortening = shortening
		self.vaultPath = vaultPath
		self.cryptor = cryptor
		self.dirIdCache = try DirectoryIdCache()
		self.tmpDirURL = try ProcessTemporaryDirectory.shared.makeDirectory()
	}

	deinit {
		try? FileManager.default.removeItem(at: tmpDirURL)
	}

	// MARK: - CloudProvider API

	@concurrent
	func fetchItemMetadata(at cleartextCloudPath: CloudPath) async throws -> CloudItemMetadata {
		try Task.checkCancellation()
		if cleartextCloudPath == .root {
			return try await fetchRootMetadata()
		}
		try cleartextCloudPath.checkAsSource()
		let parentDirId = try await parentDirId(of: cleartextCloudPath, refusingReplaced: false)
		let ciphertextMetadata = try await layout.fetchCiphertextMetadata(cleartextCloudPath, parentDirId: parentDirId, in: self)
		return try cleartextMetadata(ciphertextMetadata, cleartextParentPath: cleartextCloudPath.deletingLastPathComponent(), parentDirId: parentDirId)
	}

	/// A page token names the listed directory, because the items of a directory that no longer belongs to the folder couldn't be decrypted and would be left out. If the folder was replaced since the page before, the call throws `CloudProviderError.pageTokenInvalid` once the replacement is noticed.
	@concurrent
	func fetchItemList(forFolderAt cleartextCloudPath: CloudPath, withPageToken pageToken: String?) async throws -> CloudItemList {
		try Task.checkCancellation()
		let dirId = try await dirId(of: cleartextCloudPath)
		let dirPath = try dirPath(of: dirId)
		let pageTokenPrefix = try cryptor.encryptDirId(dirId) + ":"
		let ciphertextPageToken = try pageToken.map { pageToken in
			guard let ciphertextPageToken = pageToken.removingUTF8Prefix(pageTokenPrefix) else {
				throw CloudProviderError.pageTokenInvalid
			}
			return ciphertextPageToken
		}
		try Task.checkCancellation()
		let ciphertextList = try await delegate.fetchItemList(forFolderAt: dirPath, withPageToken: ciphertextPageToken)
		// Only now, because the page refreshes the item IDs through which some providers read the dir files.
		try dirIdCache.markSubfolders(of: cleartextCloudPath)
		return cleartextList(ciphertextList, cleartextParentPath: cleartextCloudPath, parentDirId: dirId).prefixingPageToken(with: pageTokenPrefix)
	}

	@concurrent
	func downloadFile(from cleartextCloudPath: CloudPath, to cleartextLocalURL: URL, progress: Progress?, onTaskCreation: (@concurrent @Sendable (URLSessionDownloadTask) async -> Void)?) async throws -> CloudItemMetadata {
		precondition(cleartextLocalURL.isFileURL)
		try Task.checkCancellation()
		try cleartextCloudPath.checkAsSource()
		let phases = Progress.phases(of: progress, 799, 200)
		let ciphertextLocalURL = ProcessTemporaryDirectory.makeFileURL(in: tmpDirURL)
		defer {
			try? FileManager.default.removeItem(at: ciphertextLocalURL)
		}
		let parentDirId = try await parentDirId(of: cleartextCloudPath, refusingReplaced: false)
		let ciphertextMetadata = try await layout.downloadCiphertextFile(cleartextCloudPath, parentDirId: parentDirId, in: self) { ciphertextCloudPath in
			try await delegate.downloadFile(from: ciphertextCloudPath, to: ciphertextLocalURL, progress: phases[0], onTaskCreation: onTaskCreation)
		}
		let cleartextMetadata = try await DownloadOperation.download(to: cleartextLocalURL, transfer: { stagedFile in
			try await cryptor.decryptContent(from: ciphertextLocalURL, to: stagedFile, progress: phases[1])
			return try self.cleartextMetadata(ciphertextMetadata, cleartextParentPath: cleartextCloudPath.deletingLastPathComponent(), parentDirId: parentDirId)
		})
		phases.completeTransfer()
		return cleartextMetadata
	}

	@concurrent
	func uploadFile(from cleartextLocalURL: URL, to cleartextCloudPath: CloudPath, mode: CloudUploadMode, progress: Progress?, onTaskCreation: (@concurrent @Sendable (URLSessionUploadTask) async -> Void)?) async throws -> CloudItemMetadata {
		precondition(cleartextLocalURL.isFileURL)
		try Task.checkCancellation()
		let cleartextFile = try LocalUploadFile(cleartextLocalURL)
		try cleartextCloudPath.checkAsTarget()
		let phases = Progress.phases(of: progress, 799, 200)
		let ciphertextLocalURL = ProcessTemporaryDirectory.makeFileURL(in: tmpDirURL)
		defer {
			try? FileManager.default.removeItem(at: ciphertextLocalURL)
		}
		let parentDirId = try await parentDirId(ofTarget: cleartextCloudPath)
		let ciphertextMetadata = try await markingParentOnFailure(ofTarget: cleartextCloudPath) {
			try await layout.checkUploadTarget(cleartextCloudPath, parentDirId: parentDirId, in: self)
			let ciphertextCloudPath = try layout.fileCiphertextPath(cleartextCloudPath, parentDirId: parentDirId, in: self)
			do {
				try await cryptor.encryptContent(from: cleartextFile.url, to: ciphertextLocalURL, progress: phases[1])
			} catch CocoaError.fileReadNoSuchFile, POSIXError.ENOENT {
				throw CloudProviderError.itemNotFound
			} catch POSIXError.EISDIR {
				throw CloudProviderError.itemTypeMismatch
			}
			try Task.checkCancellation()
			return try await delegate.uploadFile(from: ciphertextLocalURL, to: ciphertextCloudPath, mode: mode, progress: phases[0], onTaskCreation: onTaskCreation)
		}
		let cleartextMetadata = try cleartextMetadata(ciphertextMetadata, cleartextParentPath: cleartextCloudPath.deletingLastPathComponent(), parentDirId: parentDirId)
		phases.completeTransfer()
		return cleartextMetadata
	}

	@concurrent
	func createFolder(at cleartextCloudPath: CloudPath) async throws {
		try Task.checkCancellation()
		try cleartextCloudPath.checkAsTarget()
		let dirId = UUID().uuidString.data(using: .utf8)!
		let dirIdFileURL = ProcessTemporaryDirectory.makeFileURL(in: tmpDirURL)
		let preparedFileURL = ProcessTemporaryDirectory.makeFileURL(in: tmpDirURL)
		defer {
			try? FileManager.default.removeItem(at: dirIdFileURL)
			try? FileManager.default.removeItem(at: preparedFileURL)
		}
		try dirId.write(to: dirIdFileURL)
		try await layout.prepareFolderCreation(dirIdFileURL: dirIdFileURL, preparedFileURL: preparedFileURL, in: self)
		let dirPath = try dirPath(of: dirId)
		let invalidationGeneration = dirIdCache.invalidationGeneration()
		let markBeforeCreation = dirIdCache.latestMarkNumber()
		let parentDirId = try await parentDirId(ofTarget: cleartextCloudPath)
		try await markingParentOnFailure(ofTarget: cleartextCloudPath) {
			try await layout.checkFolderCreationTarget(cleartextCloudPath, parentDirId: parentDirId, in: self)
			let referencePath = try layout.folderReferencePath(cleartextCloudPath, parentDirId: parentDirId, in: self)
			try Task.checkCancellation()
			try await withoutCancellation {
				try await self.layout.createReference(at: referencePath, dirIdFileURL: dirIdFileURL, in: self)
				try await self.delegate.createFolderIfMissing(at: dirPath.deletingLastPathComponent())
				// The dir ID is new, so a directory that is present is the one that this call created despite a server error.
				try await self.delegate.createFolderIfMissing(at: dirPath)
				try await self.layout.didCreateDirectory(at: dirPath, preparedFileURL: preparedFileURL, in: self)
				try self.dirIdCache.addOrUpdate(cleartextCloudPath, dirId: dirId, confirmingMarksUpTo: markBeforeCreation, unlessInvalidatedSince: invalidationGeneration)
			}
		}
	}

	@concurrent
	func deleteFile(at cleartextCloudPath: CloudPath) async throws {
		try Task.checkCancellation()
		try cleartextCloudPath.checkAsSource()
		let parentDirId = try await parentDirId(of: cleartextCloudPath, refusingReplaced: true)
		let ciphertextCloudPath = try layout.fileCiphertextPath(cleartextCloudPath, parentDirId: parentDirId, in: self)
		try Task.checkCancellation()
		try await delegate.deleteFile(at: ciphertextCloudPath)
	}

	/**
	 Reads the dir IDs of the folder and of its ancestors from their dir files instead of the cache, because another device may have moved the folder away and created a new one at its path. Throws `VaultFormatError.invalidDirectoryReference` before deleting anything if a download reaches one of these dir files through an alias, or if one of them names the root or an ancestor. Throws `CloudProviderError.itemTypeMismatch` before deleting anything if the layout confirms a regular file at the name, or finds a shortened file's content in its reference, which is a folder to the provider below.

	 The folder's directory and those of its subfolders are deleted before its reference, see `CiphertextDirectoryDeletion`. The delete lists the directories below any shortening decorator, and the layout resolves each listed item to the dir IDs it refers to.
	 */
	@concurrent
	func deleteFolder(at cleartextCloudPath: CloudPath) async throws {
		try Task.checkCancellation()
		try cleartextCloudPath.checkAsSource()
		let directory = try await dirIdCache.verifiedDirectory(cleartextCloudPath, readDirId: { try await self.layout.readDirId($0, parentDirId: $1, refusingAlias: true, in: self) }, treatingAsMissing: layout.isMissingDirFile)
		let referencePath = try layout.folderReferencePath(cleartextCloudPath, parentDirId: directory.parentDirId, in: self)
		try await layout.checkReferenceBeforeDelete(at: referencePath, dirId: directory.dirId, in: self)
		try await withoutCancellation {
			if let dirId = directory.dirId {
				try await self.deleteCiphertextDirectory(of: dirId, containingDirIds: directory.containingDirIds)
			}
			do {
				try await self.layout.deleteReference(at: referencePath, in: self)
			} catch {
				// The folder's directory is gone by now, and the provider may have deleted the reference although it threw, so the path may not keep its cached dir ID. A failed invalidation must not replace the delete's error.
				try? self.dirIdCache.invalidate(cleartextCloudPath)
				throw error
			}
			try self.dirIdCache.invalidate(cleartextCloudPath)
		}
	}

	@concurrent
	func moveFile(from cleartextSourceCloudPath: CloudPath, to cleartextTargetCloudPath: CloudPath) async throws {
		try Task.checkCancellation()
		try cleartextSourceCloudPath.checkAsSource()
		try cleartextTargetCloudPath.checkAsTarget()
		// The target's parent first, so that a missing source parent can't hide a missing target parent.
		let targetParentDirId = try await parentDirId(ofTarget: cleartextTargetCloudPath)
		let ciphertextTargetCloudPath = try layout.fileCiphertextPath(cleartextTargetCloudPath, parentDirId: targetParentDirId, in: self)
		let sourceParentDirId = try await parentDirId(of: cleartextSourceCloudPath, refusingReplaced: true)
		let ciphertextSourceCloudPath = try layout.fileCiphertextPath(cleartextSourceCloudPath, parentDirId: sourceParentDirId, in: self)
		try await markingParentOnFailure(ofTarget: cleartextTargetCloudPath) {
			// A storage that can leave a moved item at its source must not copy a folder's reference through a file move, because no receipt covers it.
			if physicalProvider is CommitPointMoving, try await layout.fileMoveCopiesDirReference(from: ciphertextSourceCloudPath, to: ciphertextTargetCloudPath, in: self) {
				throw CloudProviderError.itemTypeMismatch
			}
			try Task.checkCancellation()
			try await delegate.moveFile(from: ciphertextSourceCloudPath, to: ciphertextTargetCloudPath)
		}
	}

	/// Moves the folder that is at the source now, also if it replaced the one that the cache holds.
	@concurrent
	func moveFolder(from cleartextSourceCloudPath: CloudPath, to cleartextTargetCloudPath: CloudPath) async throws {
		try Task.checkCancellation()
		try cleartextSourceCloudPath.checkAsSource()
		try cleartextTargetCloudPath.checkAsTarget()
		try checkTarget(cleartextTargetCloudPath, isOutside: cleartextSourceCloudPath)
		// The target's parent first, so that a missing source parent can't hide a missing target parent.
		let targetParentDirId = try await parentDirId(ofTarget: cleartextTargetCloudPath)
		let targetReferencePath = try layout.folderReferencePath(cleartextTargetCloudPath, parentDirId: targetParentDirId, in: self)
		let sourceParentDirId = try await parentDirId(of: cleartextSourceCloudPath, refusingReplaced: true)
		let sourceReferencePath = try layout.folderReferencePath(cleartextSourceCloudPath, parentDirId: sourceParentDirId, in: self)
		try Task.checkCancellation()
		try await moveReference(from: sourceReferencePath, to: targetReferencePath, beforeFirstChange: nil, uncaching: cleartextSourceCloudPath, and: cleartextTargetCloudPath)
	}

	// MARK: - VaultProvider API

	@concurrent
	func moveFolder(from cleartextSourceCloudPath: CloudPath, to cleartextTargetCloudPath: CloudPath, onCommit: @escaping @concurrent @Sendable (VaultMoveReceipt) async throws -> Void) async throws {
		try Task.checkCancellation()
		try cleartextSourceCloudPath.checkAsSource()
		try cleartextTargetCloudPath.checkAsTarget()
		try checkTarget(cleartextTargetCloudPath, isOutside: cleartextSourceCloudPath)
		guard physicalProvider is CommitPointMoving else {
			return try await moveFolder(from: cleartextSourceCloudPath, to: cleartextTargetCloudPath)
		}
		// The target's parent first, so that a missing source parent can't hide a missing target parent.
		let cachedTargetParentDirId = try await parentDirId(ofTarget: cleartextTargetCloudPath)
		let sourceParentDirId = try await parentDirId(of: cleartextSourceCloudPath, refusingReplaced: true)
		let sourceReferencePath = try layout.folderReferencePath(cleartextSourceCloudPath, parentDirId: sourceParentDirId, in: self)
		let physicalSourceReferencePath = layout.physicalReferencePath(sourceReferencePath, in: self)
		// Without a readable, non-empty dir file, the move copies no reference to a directory, and the plain move reports what is at the source.
		guard let dirId = try await physicalDirId(ofReference: physicalSourceReferencePath), !dirId.isEmpty else {
			return try await moveFolder(from: cleartextSourceCloudPath, to: cleartextTargetCloudPath)
		}
		// The cached target parent names the moved directory, e.g., a leftover of an earlier move or a stale entry after another device renamed folders. Dropping the parent's path and every path of the moved directory makes a later move resolve the parent again, and an operation that is still running caches no path below them.
		guard cachedTargetParentDirId != dirId else {
			try? dirIdCache.invalidate(cleartextTargetCloudPath.deletingLastPathComponent())
			try? dirIdCache.invalidate(dirId: dirId)
			throw CloudProviderError.invalidPath
		}
		let targetAncestors = try await verifiedAncestorLinks(ofTarget: cleartextTargetCloudPath, excluding: dirId)
		let targetReferencePath = try layout.folderReferencePath(cleartextTargetCloudPath, parentDirId: targetAncestors.last?.dirId ?? Data(), in: self)
		let physicalTargetReferencePath = layout.physicalReferencePath(targetReferencePath, in: self)
		guard !physicalSourceReferencePath.path.utf8.elementsEqual(physicalTargetReferencePath.path.utf8) else {
			throw CloudProviderError.itemAlreadyExists
		}
		let receipt = try VaultMoveReceipt(layout: layout.receiptLayout, vaultBinding: vaultBinding(), sourceReference: relativeReference(physicalSourceReferencePath), targetReference: relativeReference(physicalTargetReferencePath), dirId: dirId, targetAncestors: targetAncestors)
		let beforeFirstChange: MoveCommitHook = {
			do {
				try await onCommit(receipt)
			} catch {
				throw CommitHookFailure(underlying: error)
			}
		}
		try Task.checkCancellation()
		do {
			try await moveReference(from: sourceReferencePath, to: targetReferencePath, beforeFirstChange: beforeFirstChange, uncaching: cleartextSourceCloudPath, and: cleartextTargetCloudPath)
		} catch let failure as CommitHookFailure {
			// The hook runs before the first remote change, so nothing was moved.
			throw failure.underlying
		}
	}

	@concurrent
	func cleanupMoveSource(_ receipt: VaultMoveReceipt) async throws -> VaultMoveCleanupResult {
		try Task.checkCancellation()
		guard physicalProvider is CommitPointMoving, receipt.layout == layout.receiptLayout, try receipt.vaultBinding == vaultBinding() else {
			return .unresolved
		}
		let sourceReferencePath = absoluteReference(receipt.sourceReference)
		let targetReferencePath = absoluteReference(receipt.targetReference)
		let isTargetReachable = try await isReachable(targetReferencePath, through: receipt.targetAncestors, excluding: receipt.dirId)
		try Task.checkCancellation()
		let targetDirId = try await physicalDirId(ofReference: targetReferencePath)
		// A target that names the moved directory but isn't usable, e.g., after a partial copy, still refers to it, whatever the source names.
		if targetDirId == receipt.dirId, try await !layout.isUsableReference(atPhysical: targetReferencePath, in: self) {
			return .unresolved
		}
		try Task.checkCancellation()
		// The source is read last, so that a source that still names the moved directory is deleted only after the target was confirmed.
		let sourceDirId = try await physicalDirId(ofReference: sourceReferencePath)
		try Task.checkCancellation()
		switch sourceDirId {
		case receipt.dirId:
			// A target that names the moved directory is usable by now.
			guard targetDirId == receipt.dirId, isTargetReachable else {
				return .unresolved
			}
			return try await deleteSourceReference(at: sourceReferencePath, of: receipt.dirId)
		case let otherDirId? where targetDirId == otherDirId:
			// Two references to that directory remain, so folder deletes stay locked.
			return .unresolved
		default:
			break
		}
		try dirIdCache.invalidate(dirId: receipt.dirId)
		return .resolved
	}

	// MARK: - Encryption

	/// Throws `CloudProviderError.itemTypeMismatch` for a file at the path.
	func dirId(of cleartextPath: CloudPath) async throws -> Data {
		guard case let .directory(dirId) = try await cachedDirIdReadResult(of: cleartextPath, refusingReplaced: false) else {
			throw CloudProviderError.itemTypeMismatch
		}
		return dirId
	}

	/// Throws `CloudProviderError.itemNotFound` for a file at the parent's path, because no item lies below a file, and with `refusingReplaced` if the read of a dir file shows that the parent or a folder that contains it was replaced.
	func parentDirId(of cleartextPath: CloudPath, refusingReplaced: Bool) async throws -> Data {
		guard case let .directory(dirId) = try await cachedDirIdReadResult(of: cleartextPath.deletingLastPathComponent(), refusingReplaced: refusingReplaced) else {
			throw CloudProviderError.itemNotFound
		}
		return dirId
	}

	func parentDirId(ofTarget cleartextPath: CloudPath) async throws -> Data {
		do {
			return try await parentDirId(of: cleartextPath, refusingReplaced: true)
		} catch CloudProviderError.itemNotFound {
			throw CloudProviderError.parentFolderDoesNotExist
		}
	}

	func dirPath(of dirId: Data) throws -> CloudPath {
		let digest = try cryptor.encryptDirId(dirId)
		let i = digest.index(digest.startIndex, offsetBy: 2)
		return vaultPath.appendingPathComponent("d/\(digest[..<i])/\(digest[i...])")
	}

	/// The encrypted name of the item in the directory of the given dir ID.
	func ciphertextName(of cleartextPath: CloudPath, parentDirId: Data) throws -> String {
		return try cryptor.encryptFileName(cleartextPath.lastPathComponent, dirId: parentDirId, encoding: layout.fileNameEncoding)
	}

	private func cachedDirIdReadResult(of cleartextPath: CloudPath, refusingReplaced: Bool) async throws -> DirIdReadResult {
		return try await dirIdCache.get(cleartextPath, refusingReplaced: refusingReplaced, onMiss: { try await self.layout.readDirId($0, parentDirId: $1, refusingAlias: false, in: self) })
	}

	// MARK: - Decryption

	private func cleartextMetadata(_ ciphertextMetadata: CloudItemMetadata, cleartextParentPath: CloudPath, parentDirId: Data) throws -> CloudItemMetadata {
		let (ciphertextBaseName, itemType) = try layout.ciphertextItem(named: ciphertextMetadata.name, itemType: ciphertextMetadata.itemType)
		let cleartextName = try cryptor.decryptFileName(ciphertextBaseName, dirId: parentDirId, encoding: layout.fileNameEncoding)
		let cleartextPath = cleartextParentPath.appendingPathComponent(cleartextName)
		let cleartextSize = try cleartextSize(ciphertextMetadata.size, itemType: itemType)
		// A folder's or symlink's metadata can be that of its ciphertext file, which has a version.
		let version = itemType == .file ? ciphertextMetadata.version : nil
		return CloudItemMetadata(name: cleartextName, cloudPath: cleartextPath, itemType: itemType, lastModifiedDate: ciphertextMetadata.lastModifiedDate, size: cleartextSize, version: version)
	}

	private func cleartextSize(_ ciphertextSize: Int?, itemType: CloudItemType) throws -> Int? {
		guard let ciphertextSize else {
			return nil
		}
		if layout.hasCleartextSize(itemType), ciphertextSize >= cryptor.fileHeaderSize {
			return try cryptor.calculateCleartextSize(ciphertextSize - cryptor.fileHeaderSize)
		} else {
			return ciphertextSize
		}
	}

	private func cleartextList(_ ciphertextList: CloudItemList, cleartextParentPath: CloudPath, parentDirId: Data) -> CloudItemList {
		let cleartextItems = ciphertextList.items.compactMap { try? self.cleartextMetadata($0, cleartextParentPath: cleartextParentPath, parentDirId: parentDirId) }.filter(\.name.isSinglePathComponent)
		return ciphertextList.replacingItems(cleartextItems)
	}

	// MARK: - Convenience

	/// The root has no encrypted name to decrypt, so its metadata comes from its ciphertext directory. If that directory is gone, the root counts as missing.
	private func fetchRootMetadata() async throws -> CloudItemMetadata {
		let rootDirPath = try await dirPath(of: dirId(of: .root))
		let metadata = try await delegate.fetchItemMetadata(at: rootDirPath)
		guard metadata.itemType == .folder else {
			throw CloudProviderError.itemTypeMismatch
		}
		return CloudItemMetadata(name: CloudPath.root.lastPathComponent, cloudPath: .root, itemType: .folder, lastModifiedDate: metadata.lastModifiedDate, size: nil)
	}

	/// Throws `CloudProviderError.invalidPath` for a target strictly below the source. Names are compared in the form in which the cryptor encrypts them, which `String` equality doesn't match for every name (e.g. with U+0F73 before or after another combining mark).
	private func checkTarget(_ cleartextTargetCloudPath: CloudPath, isOutside cleartextSourceCloudPath: CloudPath) throws {
		let sourceComponents = cleartextSourceCloudPath.pathComponents
		let targetComponents = cleartextTargetCloudPath.pathComponents
		if targetComponents.count > sourceComponents.count, targetComponents.starts(with: sourceComponents, by: { $0.nfcNormalized().utf8.elementsEqual($1.nfcNormalized().utf8) }) {
			throw CloudProviderError.invalidPath
		}
	}

	/// Moves a folder's reference and drops the cached dir IDs of both cleartext paths, also if the move throws, because the provider may have applied it nevertheless. They stay only if the hook threw. A failed invalidation doesn't replace the error of a move that failed.
	private func moveReference(from sourceReferencePath: CloudPath, to targetReferencePath: CloudPath, beforeFirstChange: MoveCommitHook?, uncaching cleartextSourceCloudPath: CloudPath, and cleartextTargetCloudPath: CloudPath) async throws {
		do {
			try await completingMove {
				try await markingParentOnFailure(ofTarget: cleartextTargetCloudPath) {
					try await layout.moveReference(from: sourceReferencePath, to: targetReferencePath, beforeFirstChange: beforeFirstChange, in: self)
				}
			} finalize: {
				try uncacheMove(from: cleartextSourceCloudPath, to: cleartextTargetCloudPath)
			}
		} catch let error where !(error is CommitHookFailure) && error as? CloudProviderError != .moveCompletedWithSourceRemaining {
			try? uncacheMove(from: cleartextSourceCloudPath, to: cleartextTargetCloudPath)
			throw error
		}
	}

	/// Drops the cached dir IDs of both paths of a folder move. The target caches none, because the one cached for the source can be outdated.
	private func uncacheMove(from cleartextSourceCloudPath: CloudPath, to cleartextTargetCloudPath: CloudPath) throws {
		try dirIdCache.invalidate(cleartextSourceCloudPath)
		try dirIdCache.invalidate(cleartextTargetCloudPath)
	}

	/**
	 Runs the checks and requests that put an item into the target's parent folder, and marks that folder if they fail, except if only leftovers remain at a move's source.

	 The folder can be gone by then, and the item can lie in a directory that no folder refers to anymore. Without the mark, a retry would reach that directory through the cached dir ID, find its own item there and count as done, or write into it. Marking this one folder is enough even if the other device deleted a folder above it, because that delete also removes this folder's dir file. A failed write of the mark doesn't replace the error of the requests.
	 */
	private func markingParentOnFailure<T>(ofTarget cleartextPath: CloudPath, _ requests: () async throws -> T) async throws -> T {
		do {
			return try await requests()
		} catch let error where error as? CloudProviderError != .moveCompletedWithSourceRemaining {
			try? dirIdCache.markFolder(cleartextPath.deletingLastPathComponent())
			throw error
		}
	}

	// MARK: - Move Receipts

	/// A keyed, deterministic value of the masterkey that tells a vault's receipts from another vault's. Its input is a constant that no dir ID (a UUID string) equals, so the binding never matches a directory's hash. It stays the same when the vault is moved or migrated from vault format 7 to 8.
	private func vaultBinding() throws -> String {
		return try cryptor.encryptDirId(VaultProviderDecorator.moveReceiptBindingInput)
	}

	/// Reads the dir ID of a reference below any shortening decorator, or `nil` if it has no readable dir file: none, a folder in its place, an oversized one, or one read through an alias.
	private func physicalDirId(ofReference physicalReferencePath: CloudPath) async throws -> Data? {
		do {
			return try await physicalProvider.downloadDirFile(at: layout.physicalDirFilePath(ofPhysicalReference: physicalReferencePath), refusingAlias: true)
		} catch CloudProviderError.itemNotFound, CloudProviderError.itemTypeMismatch, VaultFormatError.invalidDirectoryReference {
			return nil
		}
	}

	/**
	 Reads the dir IDs of the target's ancestors from their dir files, from the root down, and returns a link for each with its physical reference.

	 - Throws: `CloudProviderError.invalidPath` if the moved directory is among them, because the target would lie in the moved folder. `CloudProviderError.parentFolderDoesNotExist` if an ancestor is missing, no folder, or no longer the directory that the cache held. `VaultFormatError.invalidDirectoryReference` if an ancestor's dir file names the root or another ancestor.
	 */
	private func verifiedAncestorLinks(ofTarget cleartextTargetCloudPath: CloudPath, excluding movedDirId: Data) async throws -> [VaultMoveReceipt.AncestorLink] {
		let targetParentPath = cleartextTargetCloudPath.deletingLastPathComponent()
		guard targetParentPath != .root else {
			return []
		}
		let directory: DirectoryIdCache.VerifiedDirectory
		do {
			directory = try await dirIdCache.verifiedDirectory(targetParentPath, readDirId: { try await self.layout.readDirId($0, parentDirId: $1, refusingAlias: true, in: self) }, treatingAsMissing: { _ in false })
		} catch let error as CloudProviderError where [.itemNotFound, .itemTypeMismatch].contains(error) {
			throw CloudProviderError.parentFolderDoesNotExist
		}
		guard let targetParentDirId = directory.dirId else {
			throw CloudProviderError.parentFolderDoesNotExist
		}
		let dirIds = directory.containingDirIdChain + [targetParentDirId]
		guard !dirIds.contains(movedDirId) else {
			throw CloudProviderError.invalidPath
		}
		var ancestorPath = CloudPath.root
		var links = [VaultMoveReceipt.AncestorLink]()
		for (index, component) in targetParentPath.pathComponents.dropFirst().enumerated() {
			ancestorPath = ancestorPath.appendingPathComponent(component)
			let referencePath = try layout.folderReferencePath(ancestorPath, parentDirId: dirIds[index], in: self)
			try links.append(VaultMoveReceipt.AncestorLink(reference: relativeReference(layout.physicalReferencePath(referencePath, in: self)), dirId: dirIds[index + 1]))
		}
		return links
	}

	/// Whether the target's ancestors, read fresh from the root down, still name the dir IDs that the receipt recorded, lie in the directories of the ones above them, are usable, and lead to the directory that holds the target's reference, and none names the moved directory.
	private func isReachable(_ targetReferencePath: CloudPath, through ancestors: [VaultMoveReceipt.AncestorLink], excluding movedDirId: Data) async throws -> Bool {
		var parentDirId = Data()
		for ancestor in ancestors {
			let referencePath = absoluteReference(ancestor.reference)
			guard try referencePath.deletingLastPathComponent() == dirPath(of: parentDirId) else {
				return false
			}
			try Task.checkCancellation()
			guard let dirId = try await physicalDirId(ofReference: referencePath), dirId == ancestor.dirId, dirId != movedDirId, try await layout.isUsableReference(atPhysical: referencePath, in: self) else {
				return false
			}
			parentDirId = dirId
		}
		return try targetReferencePath.deletingLastPathComponent() == dirPath(of: parentDirId)
	}

	/// Deletes the leftover reference. Whatever the outcome, it drops every cached path of the moved directory, so no lookup reaches it through the old source from the cache, even after a delete that the provider applied and then threw.
	private func deleteSourceReference(at sourceReferencePath: CloudPath, of dirId: Data) async throws -> VaultMoveCleanupResult {
		let result: VaultMoveCleanupResult
		do {
			try await layout.deleteSourceReference(atPhysical: sourceReferencePath, in: self)
			result = .resolved
		} catch CloudProviderError.deletionIncomplete {
			result = .unresolved
		} catch CloudProviderError.itemNotFound {
			result = .resolved
		} catch {
			// A failed invalidation must not replace the delete's error.
			try? dirIdCache.invalidate(dirId: dirId)
			throw error
		}
		try dirIdCache.invalidate(dirId: dirId)
		return result
	}

	/// The physical path of a reference relative to the vault, as a receipt holds it.
	private func relativeReference(_ physicalReferencePath: CloudPath) throws -> [String] {
		let vaultComponents = vaultPath.pathComponents
		let components = physicalReferencePath.pathComponents
		guard components.starts(with: vaultComponents) else {
			throw CloudProviderError.invalidPath
		}
		return Array(components.dropFirst(vaultComponents.count))
	}

	private func absoluteReference(_ reference: [String]) -> CloudPath {
		return reference.reduce(vaultPath) { $0.appendingPathComponent($1) }
	}

	/// Must run inside `withoutCancellation`, because stopping halfway leaves folders whose directory is missing.
	private func deleteCiphertextDirectory(of dirId: Data, containingDirIds: Set<Data>) async throws {
		let deletion = CiphertextDirectoryDeletion(provider: physicalProvider, directoryPath: { try self.dirPath(of: $0) }, subdirectoryIds: { try await self.layout.subdirectoryIds(of: $0, in: self) })
		try await deletion.deleteDirectory(of: dirId, containingDirIds: containingDirIds)
	}
}
