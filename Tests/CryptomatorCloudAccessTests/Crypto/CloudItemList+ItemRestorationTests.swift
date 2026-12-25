//
//  CloudItemList+ItemRestorationTests.swift
//  CryptomatorCloudAccessTests
//
//  Created by Tobias Hagemann on 13.10.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import CryptomatorCloudAccessTestSupport
import os
import Testing
@testable import CryptomatorCloudAccessCore

extension UnitTests {
	struct CloudItemList_ItemRestorationTests {
		@Test
		func returnsEmptyPageForEmptyPage() async throws {
			let itemList = try await makePage(itemCount: 0).restoringItems(leavingOut: isUnauthorized) { $0 }
			#expect(itemList.items.isEmpty)
			#expect(!itemList.hasItemLookupFailures)
		}

		@Test
		func returnsRestoredItemsInOrderWithPageToken() async throws {
			let itemList = try await makePage(itemCount: 4).restoringItems(leavingOut: isUnauthorized) { item in
				let index = try #require(Int(item.name))
				if index.isMultiple(of: 2) {
					throw CloudProviderError.itemNotFound
				}
				try await Task.sleep(for: .milliseconds(10 * (4 - index)))
				return item
			}
			#expect(itemList.items.map(\.name) == ["1", "3"])
			#expect(itemList.nextPageToken == "next")
			#expect(itemList.hasItemLookupFailures)
		}

		@Test
		func keepsFailureOfPage() async throws {
			let itemList = try await makePage(itemCount: 1, hasItemLookupFailures: true).restoringItems(leavingOut: isUnauthorized) { $0 }
			#expect(itemList.items.map(\.name) == ["0"])
			#expect(itemList.hasItemLookupFailures)
		}

		@Test
		func cancellationStartsNoFurtherRestorations() async {
			let startedCount = OSAllocatedUnfairLock(initialState: 0)
			let gate = Gate()
			let limitStarted = TestSignal("as many restorations started as may run at a time", expectedCount: vaultItemConcurrencyLimit, allowsOverFulfillment: true)
			let restoring = Task {
				try await makePage(itemCount: vaultItemConcurrencyLimit + 2).restoringItems(leavingOut: isUnauthorized) { item in
					startedCount.withLock { $0 += 1 }
					limitStarted.fulfill()
					await gate.wait()
					return item
				}
			}

			await limitStarted.wait()
			restoring.cancel()
			gate.open()

			await #expect(throws: CancellationError.self) { try await cancellingValue(of: restoring) }
			#expect(startedCount.withLock { $0 } == vaultItemConcurrencyLimit)
		}

		/// The other restorations of the first batch end only by cancellation.
		@Test
		func missingConnectionCancelsRunningRestorationsAndStartsNoFurtherOnes() async {
			let startedCount = OSAllocatedUnfairLock(initialState: 0)
			let limitStarted = TestSignal("as many restorations started as may run at a time", expectedCount: vaultItemConcurrencyLimit, allowsOverFulfillment: true)
			let cancelledCount = OSAllocatedUnfairLock(initialState: 0)
			await #expect(throws: CloudProviderError.noInternetConnection) {
				try await makePage(itemCount: vaultItemConcurrencyLimit + 2).restoringItems(leavingOut: isUnauthorized) { item in
					startedCount.withLock { $0 += 1 }
					limitStarted.fulfill()
					if item.name == "0" {
						await limitStarted.wait()
						throw CloudProviderError.noInternetConnection
					}
					do {
						try await Task.sleep(for: testWaitTimeout)
					} catch {
						cancelledCount.withLock { $0 += 1 }
						throw error
					}
					return item
				}
			}
			#expect(startedCount.withLock { $0 } == vaultItemConcurrencyLimit)
			#expect(cancelledCount.withLock { $0 } == vaultItemConcurrencyLimit - 1)
		}

		@Test
		func throwsLastErrorOtherThanItemNotFoundIfNoItemWasRestored() async {
			let errors = [CloudProviderError.quotaInsufficient, .pageTokenInvalid, .itemNotFound]
			await #expect(throws: CloudProviderError.pageTokenInvalid) {
				try await makePage(itemCount: errors.count).restoringItems(leavingOut: isUnauthorized) { throw try errors[#require(Int($0.name))] }
			}
		}

		@Test
		func reportsFailureIfAllItemsWereNotFound() async throws {
			let itemList = try await makePage(itemCount: 2).restoringItems(leavingOut: isUnauthorized) { _ in throw CloudProviderError.itemNotFound }
			#expect(itemList.items.isEmpty)
			#expect(itemList.hasItemLookupFailures)
		}

		@Test
		func reportsNoFailureIfAllItemsWereLeftOut() async throws {
			let itemList = try await makePage(itemCount: 2).restoringItems(leavingOut: isUnauthorized) { _ in throw CloudProviderError.unauthorized }
			#expect(itemList.items.isEmpty)
			#expect(!itemList.hasItemLookupFailures)
		}

		@Test
		func throwsFailureIfTheOtherItemsWereLeftOut() async {
			let errors = [CloudProviderError.quotaInsufficient, .unauthorized]
			await #expect(throws: CloudProviderError.quotaInsufficient) {
				try await makePage(itemCount: errors.count).restoringItems(leavingOut: isUnauthorized) { throw try errors[#require(Int($0.name))] }
			}
		}

		@Test
		func throwsCancellationErrorIfOneRestorationWasCancelled() async {
			await #expect(throws: CancellationError.self) {
				try await makePage(itemCount: 2).restoringItems(leavingOut: isUnauthorized) { item in
					if item.name == "1" {
						throw CancellationError()
					}
					return item
				}
			}
		}

		/// A cancelled listing whose restoration then finds no connection still counts as cancelled.
		@Test
		func throwsCancellationErrorIfConnectionIsMissingAfterCancellation() async {
			let gate = Gate()
			let started = TestSignal("restoration started")
			let restoring = Task {
				try await makePage(itemCount: 1).restoringItems(leavingOut: isUnauthorized) { _ in
					started.fulfill()
					await gate.wait()
					throw CloudProviderError.noInternetConnection
				}
			}

			await started.wait()
			restoring.cancel()
			gate.open()

			await #expect(throws: CancellationError.self) { try await cancellingValue(of: restoring) }
		}

		@Test
		func throwsCancellationErrorInCancelledTask() async {
			let restoring = cancelledTask {
				try await makePage(itemCount: 2).restoringItems(leavingOut: isUnauthorized) { $0 }
			}
			await #expect(throws: CancellationError.self) { try await cancellingValue(of: restoring) }
		}
	}
}

/// Makes a page whose items are named by their index.
private func makePage(itemCount: Int, hasItemLookupFailures: Bool = false) -> CloudItemList {
	let items = (0 ..< itemCount).map { CloudItemMetadata(name: "\($0)", cloudPath: CloudPath("/\($0)"), itemType: .file, lastModifiedDate: nil, size: nil) }
	return CloudItemList(items: items, nextPageToken: "next", hasItemLookupFailures: hasItemLookupFailures)
}

private func isUnauthorized(_ error: Error) -> Bool {
	return error as? CloudProviderError == .unauthorized
}
