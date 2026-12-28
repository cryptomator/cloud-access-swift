//
//  CloudItemList+ItemRestoration.swift
//  CryptomatorCloudAccessCore
//
//  Created by Tobias Hagemann on 13.10.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import Foundation

extension CloudItemList {
	/**
	 Returns this page with each item replaced by the one that `restore` returns for it, in the same order. An item whose restoration fails is left out. At most `vaultItemConcurrencyLimit` restorations run at a time.

	 Once the task is cancelled or a restoration throws `CloudProviderError.noInternetConnection`, no further restoration starts and the running ones are cancelled.

	 - Parameter isLeftOut: Whether an error leaves its item out on purpose, so that it doesn't count as a failure.
	 - Returns: The page, whose `hasItemLookupFailures` is `true` if a restoration failed.
	 - Throws:
	   - `CloudProviderError.noInternetConnection` if a restoration throws it, even if other items were restored.
	   - `CancellationError` if the task or a restoration was cancelled.
	   - The last other failure if no item was restored, unless every failure is `CloudProviderError.itemNotFound`. That error is never thrown, because a listing reports a missing folder with it.
	 */
	func restoringItems(leavingOut isLeftOut: (Error) -> Bool, _ restore: @escaping @Sendable (CloudItemMetadata) async throws -> CloudItemMetadata) async throws -> CloudItemList {
		let results = try await mapConcurrently(items, limit: vaultItemConcurrencyLimit) { item -> Result<CloudItemMetadata, Error> in
			do {
				return try await .success(restore(item))
			} catch CloudProviderError.noInternetConnection {
				// The throw skips the check after `mapConcurrently`, and a cancelled listing must throw `CancellationError`.
				try Task.checkCancellation()
				throw CloudProviderError.noInternetConnection
			} catch {
				return .failure(error)
			}
		}
		try Task.checkCancellation()
		var restoredItems = [CloudItemMetadata]()
		var failures = [Error]()
		for result in results {
			switch result {
			case let .success(item):
				restoredItems.append(item)
			case let .failure(error):
				if error is CancellationError {
					throw error
				}
				if !isLeftOut(error) {
					failures.append(error)
				}
			}
		}
		if restoredItems.isEmpty, let lastFailure = failures.last(where: { $0 as? CloudProviderError != .itemNotFound }) {
			throw lastFailure
		}
		return CloudItemList(items: restoredItems, nextPageToken: nextPageToken, hasItemLookupFailures: hasItemLookupFailures || !failures.isEmpty)
	}

	/// Returns this page with other items, keeping its page token and `hasItemLookupFailures`.
	func replacingItems(_ items: [CloudItemMetadata]) -> CloudItemList {
		return CloudItemList(items: items, nextPageToken: nextPageToken, hasItemLookupFailures: hasItemLookupFailures)
	}

	/// Returns this page with the prefix in front of its page token, if it has one.
	func prefixingPageToken(with prefix: String) -> CloudItemList {
		return CloudItemList(items: items, nextPageToken: nextPageToken.map { prefix + $0 }, hasItemLookupFailures: hasItemLookupFailures)
	}
}
