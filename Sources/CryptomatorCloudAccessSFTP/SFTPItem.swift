//
//  SFTPItem.swift
//  CryptomatorCloudAccessSFTP
//
//  Created by Tobias Hagemann on 25.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import CryptomatorCloudAccessCore
import Foundation

struct SFTPItem {
	/// The item's own attributes, i.e., those of a link rather than of its target.
	let ownAttributes: SFTPAttributes
	/// The attributes of what a link leads to. A link whose target can't be reached keeps its own, because its name is taken.
	let attributes: SFTPAttributes

	init(attributes: SFTPAttributes, targetAttributes: SFTPAttributes? = nil) {
		self.ownAttributes = attributes
		self.attributes = targetAttributes ?? attributes
	}

	var isLink: Bool {
		return ownAttributes.itemType == .symlink
	}

	var itemType: CloudItemType {
		return attributes.itemType
	}

	func metadata(at cloudPath: CloudPath, isAlias: Bool) -> CloudItemMetadata {
		return CloudItemMetadata(name: cloudPath.lastPathComponent, cloudPath: cloudPath, itemType: itemType, lastModifiedDate: attributes.lastModifiedDate, size: attributes.size.map(Int.init(clamping:)), version: attributes.version, isAlias: isAlias)
	}
}

extension SFTPAttributes {
	/// The size and the date of a file. It is `nil` for anything but a file and if the server didn't report both.
	var version: CloudItemVersion? {
		guard itemType == .file, let size, let modificationTime else {
			return nil
		}
		return CloudItemVersion("\(size)-\(modificationTime)")
	}

	/// Whether the attributes belong to the same item, as far as its type, its date and a file's size can prove that. Attributes that the server didn't report prove nothing.
	func isProvablySame(as other: SFTPAttributes) -> Bool {
		guard itemType == other.itemType, let modificationTime, modificationTime == other.modificationTime else {
			return false
		}
		return itemType != .file || size != nil && size == other.size
	}

	/// Whether the attributes prove that the item isn't the other one.
	func isProvablyDifferent(from other: SFTPAttributes) -> Bool {
		func differs(_ keyPath: KeyPath<SFTPAttributes, (some Equatable)?>) -> Bool {
			guard let value = self[keyPath: keyPath], let otherValue = other[keyPath: keyPath] else {
				return false
			}
			return value != otherValue
		}
		return differs(\.size) || differs(\.modificationTime)
	}
}

extension SFTPFolderEntry {
	/// The name, or `nil` if no cloud path could name the item. That includes a name with a NUL, which would cut it off.
	var validName: String? {
		guard let name = String(bytes: name, encoding: .utf8), name.isSinglePathComponent, !name.utf8.contains(0) else {
			return nil
		}
		return name
	}

	/// Whether the entry is the folder itself or its parent.
	var isFolderReference: Bool {
		return name == Array(".".utf8) || name == Array("..".utf8)
	}

	/// The name to show in a listing, or `nil` for an entry that a listing leaves out.
	var listedName: String? {
		guard !isFolderReference else {
			return nil
		}
		guard let name = validName else {
			CloudAccessDDLogDebug("SFTPCloudProvider: skipping an item, because its name is no single path component: \(String(bytes: name, encoding: .utf8) ?? "\(name)")")
			return nil
		}
		return attributes.itemType == .file && TemporaryUploadName.matches(name) ? nil : name
	}
}

extension SFTPChannel {
	/// Throws `CloudProviderError.itemNotFound` if no item is at the path.
	func lookUp(_ path: [UInt8]) async throws -> SFTPItem {
		guard let attributes = try await attributesIfExisting(at: path) else {
			throw CloudProviderError.itemNotFound
		}
		return try await followLink(attributes, at: path)
	}

	/// Returns the attributes of the item itself, without following a link.
	func attributesIfExisting(at path: [UInt8]) async throws -> SFTPAttributes? {
		do {
			return try await attributes(ofItemAt: path, followsLink: false)
		} catch SFTPError.status(SFTPStatus.noSuchFile) {
			return nil
		}
	}

	/// - Parameter ownAttributes: The attributes of the item itself, which is only looked up if it is a link.
	func followLink(_ ownAttributes: SFTPAttributes, at path: [UInt8]) async throws -> SFTPItem {
		guard ownAttributes.itemType == .symlink else {
			return SFTPItem(attributes: ownAttributes)
		}
		do {
			return try await SFTPItem(attributes: ownAttributes, targetAttributes: attributes(ofItemAt: path, followsLink: true))
		} catch SFTPError.status {
			return SFTPItem(attributes: ownAttributes)
		}
	}

	/// Returns the source of a delete or move. A link counts as what it leads to, and as a file if its target can't be reached. The check is needed, because OpenSSH answers the removal of a folder like that of a missing item if a file or a link is there.
	func requireItem(at path: [UInt8], type: CloudItemType) async throws -> SFTPItem {
		let item = try await lookUp(path)
		guard item.itemType.isTaken(byOperationOn: type) else {
			throw CloudProviderError.itemTypeMismatch
		}
		return item
	}

	/// Throws `SFTPError.basePathNotFound` if the base path is no folder. It never throws `CloudProviderError.itemNotFound`, because a drive that isn't mounted would otherwise look like a deleted vault.
	func requireBasePath(_ path: [UInt8]) async throws {
		guard try await isFolder(at: path) else {
			throw SFTPError.basePathNotFound
		}
	}

	func requireParentFolder(at path: [UInt8]) async throws {
		guard try await isFolder(at: path) else {
			throw CloudProviderError.parentFolderDoesNotExist
		}
	}

	/// Whether a folder, or a link to one, is at the path.
	private func isFolder(at path: [UInt8]) async throws -> Bool {
		do {
			return try await attributes(ofItemAt: path, followsLink: true).itemType == .folder
		} catch SFTPError.status(SFTPStatus.noSuchFile) {
			return false
		}
	}

	/// Runs requests that show why the server refused another one. Returns `nil` if it refuses one of these, too, so that the caller goes on with the first refusal.
	func diagnosing<T>(_ body: () async throws -> T) async throws -> T? {
		do {
			return try await body()
		} catch SFTPError.status {
			return nil
		}
	}

	/// Runs the requests of a delete. Throws `CloudProviderError.itemNotFound` for a missing item, and `CloudProviderError.deletionIncomplete` for the statuses 3 and 4, after which the item may still exist.
	func deletingItem<T>(_ body: () async throws -> T) async throws -> T {
		do {
			return try await body()
		} catch SFTPError.status(SFTPStatus.noSuchFile) {
			throw CloudProviderError.itemNotFound
		} catch SFTPError.status(SFTPStatus.permissionDenied), SFTPError.status(SFTPStatus.failure) {
			throw CloudProviderError.deletionIncomplete
		}
	}

	/// Runs a request that creates an item at the path and throws the error for its refusal, as `creationError(for:at:replacesFile:)` returns it.
	func creatingItem<T>(at path: [UInt8], replacesFile: Bool, _ body: () async throws -> T) async throws -> T {
		do {
			return try await body()
		} catch let SFTPError.status(status) {
			throw try await creationError(for: status, at: path, replacesFile: replacesFile)
		}
	}

	/// Returns the error for a plain rename that the server refused with the status. OpenSSH answers a missing source like a missing folder of the target.
	func moveError(for status: UInt32, from sourcePath: [UInt8], to targetPath: [UInt8]) async throws -> any Error {
		if status == SFTPStatus.noSuchFile, try await diagnosing({ try await attributesIfExisting(at: sourcePath) == nil }) == true {
			return CloudProviderError.itemNotFound
		}
		return try await creationError(for: status, at: targetPath, replacesFile: false)
	}

	/**
	 Returns the error for a request that creates an item at the path and that the server refused with the status.

	 OpenSSH reports both a taken name and a full disk with the status 4, so further requests tell them apart. If the server refuses one of these, too, the error is the original status.

	 - Parameter replacesFile: Whether the request may replace a file, so that only another item at the path is in its way.
	 */
	func creationError(for status: UInt32, at path: [UInt8], replacesFile: Bool) async throws -> any Error {
		switch status {
		case SFTPStatus.noSuchFile:
			return CloudProviderError.parentFolderDoesNotExist
		case SFTPStatus.failure:
			let error: CloudProviderError? = try await diagnosing {
				if let attributes = try await attributesIfExisting(at: path), !replacesFile || attributes.itemType != .file {
					return .itemAlreadyExists
				}
				let parentPath = path.lastIndex(of: UInt8(ascii: "/")).map { Array(path[...$0]) } ?? path
				return try await freeSpace(at: parentPath) == 0 ? .quotaInsufficient : nil
			} ?? nil
			return error ?? SFTPError.status(status)
		default:
			return SFTPError.status(status)
		}
	}
}
