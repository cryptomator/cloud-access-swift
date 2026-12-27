//
//  VaultProvider.swift
//  CryptomatorCloudAccessCore
//
//  Created by Tobias Hagemann on 01.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import Foundation

/**
 A cloud provider for a Cryptomator vault, which takes cleartext paths relative to the vault.

 A folder move on S3 copies and then deletes, so it can leave a second reference to the moved folder's directory at its source, after `CloudProviderError.moveCompletedWithSourceRemaining`, after another error whose delete outcome is unknown, or after a crash between the copy and the delete. Deleting that source, or a folder that contains it, would delete the moved folder's content. `moveFolder(from:to:onCommit:)` hands out a receipt for each move that can leave such a reference, and `cleanupMoveSource(_:)` deletes the reference once the move's target is verified. A caller can lock folder deletes in the vault from the receipt until its cleanup resolves.

 Another device can move a folder away and create a new one at its path, while the vault provider remembers the old folder from an earlier call. The next call that uses the folder notices that if the folder's parent was listed again meanwhile, or if an upload, a folder creation or a move into the folder failed. Until then, every call but a folder delete still goes to the old folder.

 If the call that notices the new folder only reads, it goes to that folder. If it would change something in the folder, it does nothing and throws. A file delete and a move out of the folder throw `CloudProviderError.itemNotFound`, although the new folder can hold an item of the name. An upload, a folder creation and a move into it throw `CloudProviderError.parentFolderDoesNotExist`. Every later call goes to the new folder.

 A folder delete checks this itself, without a listing, and throws `itemNotFound`, too. On Box, Google Drive, Microsoft Graph and pCloud, a folder that was replaced since its parent was last listed can go unnoticed, also by a folder delete, because these providers remember the identifiers of items.

 Only a vault whose storage is S3 hands out receipts. On any other storage, `moveFolder(from:to:onCommit:)` moves like `moveFolder(from:to:)` without calling `onCommit`, and the cleanup answers `.unresolved` without a request.
 */
public protocol VaultProvider: CloudProvider {
	/**
	 Moves a folder like `moveFolder(from:to:)`, and calls `onCommit` with a receipt right before the move's first remote change.

	 `onCommit` is called at most once, only when the vault's storage can leave a reference at the source (S3) and the source has a readable, non-empty dir file, after every check that can fail without a remote change. Persist the receipt before `onCommit` returns. If `onCommit` throws, the move throws that same error and copies nothing. A move to a long VF6 name may already have written the target's name file under `m/` then. A move to or from a shortened VF7 or VF8 name runs S3's checks without cancellation, so cancelling it during them doesn't stop it: `onCommit` is still called and the move goes on.

	 The move costs two requests more than the plain move on S3, to read the source's dir file, and about two per folder level of the target's parent, to read the target parent's dir IDs fresh from the root.

	 - Throws: The errors of `moveFolder(from:to:)`. `CloudProviderError.invalidPath` also if the target's parent, cached or read fresh from the root, names the moved directory or lies in the moved folder. `CloudProviderError.itemAlreadyExists` also if source and target name the same reference, e.g., for a rename that changes only the Unicode normalization.
	 */
	@concurrent
	func moveFolder(from sourceCloudPath: CloudPath, to targetCloudPath: CloudPath, onCommit: @escaping @concurrent @Sendable (VaultMoveReceipt) async throws -> Void) async throws

	/**
	 Deletes the reference that a move left at its source, if the move's target is verified to refer to the moved folder's directory.

	 It reads the target's dir IDs from the root down, then the target's reference, then the source's reference last. It skips the source if the target names the moved directory but isn't usable. It deletes the source's dir file only if both references name the moved directory, the target's reference is usable and the target's ancestors still lead to it. A reference is usable if a listing shows it as a folder under its name: a shortened name's name file, VF6's under `m/` or VF7/VF8's `name.c9s`, holds a name that shortens to it, and a VF7/VF8 `.c9s` holds no `contents.c9r` or `symlink.c9r`. The ancestors are checked the same way. It then removes the source's `.c9r` or `.c9s` folder if that holds nothing else but its `name.c9s`, ignoring a failure of that removal. It never deletes anything in a folder's directory or under `m/`. Run the cleanups of a vault one at a time, through the vault provider that serves the vault's operations, so that its cache drops the moved folder's old paths.

	 It costs four to six requests on S3 to decide, about two per folder level of the target's parent, and one per page to list each VF7/VF8 `.c9s` among the target and its ancestors. It costs two more when it deletes the dir file, then one per page to list a `.c9r` or `.c9s` folder that held it (one more if nothing is left in it), and two more if it removes that folder. On any other storage, and for a receipt of another vault or vault format, it sends no request.

	 Known limits:
	 - A crash after the receipt is persisted and before the first copy, or S3 refusing the first copy, leaves a receipt that resolves only once the source no longer names the moved directory.
	 - A receipt whose move never copied resolves once a retry of the move succeeds. Retry the move only if the receipt's target hasn't been moved on since. The cleanup answers `.unresolved` for such a receipt too, and a retry would move its leftover and resolve the receipt while a second reference to the moved directory remains.
	 - While the target names the moved directory but isn't usable, the cleanup stays unresolved, whatever the source names. This happens, e.g., after a partial copy or once another client's file of the same long name joined its `.c9s`.
	 - While the source and the target name the same directory other than the moved one, two references to that directory remain, so the cleanup stays unresolved until one of them no longer names it.
	 - Two receipts in opposite directions whose cleanups overlap, on one device or on two, can each delete the other's target, so that no reference to the moved folder remains. Running the cleanups one at a time prevents this only on one device.
	 - A copy of the vault shares its receipts, so keep the account and the vault path with each receipt.
	 - A receipt whose target was moved again stays unresolved while its source still names the moved directory.
	 - If another device moves the leftover itself, the cleanup finds the source gone and resolves, although two references remain.
	 - If another client vacates and refills the source's name between the cleanup's last read and its delete, the cleanup can delete the new folder's reference. The folder's content stays, but the folder is no longer listed. An item that another client adds to the source's `.c9r` or `.c9s` folder between the cleanup's listing of it and its removal is deleted with it, e.g., a shortened file's content.
	 - If another device replaced the source between the move's read of its dir file and the copy, the cleanup can miss the copied reference.

	 - Returns: `.resolved` once no reference at the receipt's source names the moved directory, unless a target that isn't usable names it or the source and the target name the same directory other than the moved one. `.unresolved` otherwise.
	 - Throws: A failed read or delete, apart from a missing item or a refused delete. `CancellationError` if the task is cancelled before the delete is sent. An error after the delete was sent can follow a delete that S3 applied, and the receipt stays valid for a later cleanup.
	 */
	@concurrent
	func cleanupMoveSource(_ receipt: VaultMoveReceipt) async throws -> VaultMoveCleanupResult
}

/// The answer of `VaultProvider.cleanupMoveSource(_:)`.
public enum VaultMoveCleanupResult: Sendable {
	/// No reference at the receipt's source names the moved directory any more. This doesn't mean that the vault holds no other duplicate reference, see the known limits of `VaultProvider.cleanupMoveSource(_:)`.
	case resolved
	/// A reference at the receipt's source or a target that isn't usable may still name the moved directory, or the source and the target name the same directory other than the moved one. Keep folder deletes locked and run the cleanup again later.
	case unresolved
}

/**
 Identifies a folder move that can have left a reference to the moved folder's directory at its source: the physical source and target references, the moved directory, and the target's ancestors.

 Encode it with `JSONEncoder` to persist it. Decoding validates the version, layout, references and dir IDs, and throws `DecodingError.dataCorrupted` for a receipt this library wouldn't hand out.
 */
public struct VaultMoveReceipt: Codable, Sendable, Equatable {
	enum Layout: String, Codable, Sendable {
		case vaultFormat6
		case c9r
	}

	/// A folder that contains the move's target, with the dir ID that its reference named at the move.
	struct AncestorLink: Codable, Sendable, Equatable {
		let reference: [String]
		let dirId: Data
	}

	private static let currentVersion = 1

	let version: Int
	let layout: Layout
	/// A keyed value of the vault's masterkey, which tells the vault the receipt belongs to.
	let vaultBinding: String
	/// The physical reference path of the source, relative to the vault: `d`, the two parts of its directory's digest and its name.
	let sourceReference: [String]
	let targetReference: [String]
	let dirId: Data
	/// The folders from the root down to the target's parent, empty for a target in the root.
	let targetAncestors: [AncestorLink]

	init(layout: Layout, vaultBinding: String, sourceReference: [String], targetReference: [String], dirId: Data, targetAncestors: [AncestorLink]) throws {
		self.version = VaultMoveReceipt.currentVersion
		self.layout = layout
		self.vaultBinding = vaultBinding
		self.sourceReference = sourceReference
		self.targetReference = targetReference
		self.dirId = dirId
		self.targetAncestors = targetAncestors
		guard isValid else {
			throw CloudProviderError.invalidPath
		}
	}

	public init(from decoder: Decoder) throws {
		let container = try decoder.container(keyedBy: CodingKeys.self)
		self.version = try container.decode(Int.self, forKey: .version)
		guard version == VaultMoveReceipt.currentVersion else {
			throw DecodingError.dataCorruptedError(forKey: .version, in: container, debugDescription: "Unsupported version \(version)")
		}
		self.layout = try container.decode(Layout.self, forKey: .layout)
		self.vaultBinding = try container.decode(String.self, forKey: .vaultBinding)
		self.sourceReference = try container.decode([String].self, forKey: .sourceReference)
		self.targetReference = try container.decode([String].self, forKey: .targetReference)
		self.dirId = try container.decode(Data.self, forKey: .dirId)
		self.targetAncestors = try container.decode([AncestorLink].self, forKey: .targetAncestors)
		guard isValid else {
			throw DecodingError.dataCorrupted(DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Invalid move receipt"))
		}
	}

	private var isValid: Bool {
		let references = [sourceReference, targetReference] + targetAncestors.map(\.reference)
		let dirIds = [dirId] + targetAncestors.map(\.dirId)
		return references.allSatisfy(isValidReference)
			&& dirIds.allSatisfy(VaultMoveReceipt.isValidDirId)
			&& !targetAncestors.contains { $0.dirId == dirId }
			&& !sourceReference.elementsEqual(targetReference) { $0.utf8.elementsEqual($1.utf8) }
	}

	/// `d`, then the digest of the directory split into 2 and 30 Base32 characters as `VaultProviderDecorator.dirPath(of:)` splits it, then a name of the layout.
	private func isValidReference(_ reference: [String]) -> Bool {
		guard reference.count == 4, reference[0] == "d", reference.allSatisfy(\.isSinglePathComponent) else {
			return false
		}
		return isBase32(reference[1], count: 2) && isBase32(reference[2], count: 30) && isValidName(reference[3])
	}

	private func isValidName(_ name: String) -> Bool {
		switch layout {
		case .vaultFormat6:
			if name.hasUTF8Prefix("0") {
				return true
			}
			guard let hash = name.removingUTF8Suffix(".lng") else {
				return false
			}
			return VaultFormat6ShortenedNameCache.isDeflatedHash(hash)
		case .c9r:
			return name.hasUTF8Suffix(".c9r") || name.hasUTF8Suffix(".c9s")
		}
	}

	private static func isValidDirId(_ dirId: Data) -> Bool {
		return !dirId.isEmpty && dirId.count <= vaultDirFileMaxLength
	}
}
