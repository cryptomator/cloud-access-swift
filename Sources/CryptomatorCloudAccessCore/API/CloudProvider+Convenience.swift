//
//  CloudProvider+Convenience.swift
//  CryptomatorCloudAccessCore
//
//  Created by Sebastian Stenzel on 26.05.20.
//  Copyright © 2020 Skymatic GmbH. All rights reserved.
//

import Foundation

public extension CloudProvider {
	/**
	 Convenience wrapper for `fetchItemList()` that returns the items of all pages in one list. The list's `hasItemLookupFailures` is `true` if it is `true` for any page.
	 */
	@concurrent
	func fetchItemListExhaustively(forFolderAt cloudPath: CloudPath, appendTo itemList: CloudItemList = CloudItemList(items: [])) async throws -> CloudItemList {
		var combinedList = itemList
		repeat {
			combinedList = try await combinedList + fetchItemList(forFolderAt: cloudPath, withPageToken: combinedList.nextPageToken)
		} while combinedList.nextPageToken != nil
		return combinedList
	}

	/**
	 Convenience wrapper for `downloadFile()` that ignores the progress and the underlying task.
	 */
	@concurrent
	func downloadFile(from cloudPath: CloudPath, to localURL: URL) async throws -> CloudItemMetadata {
		try await downloadFile(from: cloudPath, to: localURL, progress: nil, onTaskCreation: nil)
	}

	/**
	 Convenience wrapper for `uploadFile()` that ignores the progress and the underlying task.
	 */
	@concurrent
	func uploadFile(from localURL: URL, to cloudPath: CloudPath, mode: CloudUploadMode) async throws -> CloudItemMetadata {
		try await uploadFile(from: localURL, to: cloudPath, mode: mode, progress: nil, onTaskCreation: nil)
	}

	/**
	 Convenience wrapper for `createFolder()` that also satisfies if the item is present.

	 The cloud may have created the folder although it answered with a server error. If the creation fails with an error that is neither a `CloudProviderError` nor a cancellation, the item is therefore looked up. The creation's error is rethrown unless the lookup finds the item or is cancelled.
	 */
	@concurrent
	func createFolderIfMissing(at cloudPath: CloudPath) async throws {
		_ = try await createFolderUnlessPresent(at: cloudPath)
	}

	/// Creates the folder as `createFolderIfMissing(at:)` does, and returns `false` if the item is present. After a server error, that can also be the folder of this call.
	@concurrent
	internal func createFolderUnlessPresent(at cloudPath: CloudPath) async throws -> Bool {
		do {
			try await createFolder(at: cloudPath)
			return true
		} catch CloudProviderError.itemAlreadyExists {
			return false
		} catch let creationError where !(creationError is CloudProviderError) && !(creationError is CancellationError) {
			let isPresent: Bool
			do {
				isPresent = try await checkForItemExistence(at: cloudPath)
			} catch is CancellationError {
				throw CancellationError()
			} catch {
				throw creationError
			}
			guard isPresent else {
				throw creationError
			}
			return false
		}
	}

	/**
	 Convenience wrapper for `deleteFile()` that also satisfies if the item is not present.

	 A vault provider also throws `CloudProviderError.itemNotFound` when another device replaced the folder of the file, although the new folder can hold a file of the name. The error is therefore rethrown if an item exists at the path.
	 */
	@concurrent
	func deleteFileIfExisting(at cloudPath: CloudPath) async throws {
		do {
			try await deleteFile(at: cloudPath)
		} catch CloudProviderError.itemNotFound {
			if try await checkForItemExistence(at: cloudPath) {
				throw CloudProviderError.itemNotFound
			}
		}
	}

	/**
	 Convenience wrapper for `deleteFolder()` that also satisfies if the item is not present.

	 A vault provider also throws `CloudProviderError.itemNotFound` when the folder or a folder inside it exists but can't be listed. The error is therefore rethrown if the folder still exists.
	 */
	@concurrent
	func deleteFolderIfExisting(at cloudPath: CloudPath) async throws {
		do {
			try await deleteFolder(at: cloudPath)
		} catch CloudProviderError.itemNotFound {
			if try await checkForItemExistence(at: cloudPath) {
				throw CloudProviderError.itemNotFound
			}
		}
	}

	/**
	 Checks if the item exists at the given cloud path.
	 */
	@concurrent
	func checkForItemExistence(at cloudPath: CloudPath) async throws -> Bool {
		do {
			_ = try await fetchItemMetadata(at: cloudPath)
			return true
		} catch CloudProviderError.itemNotFound {
			return false
		}
	}
}
