//
//  PCloudTests.swift
//  CryptomatorCloudAccessIntegrationTests
//
//  Created by Tobias Hagemann on 26.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import Foundation
import Testing
@testable import CryptomatorCloudAccessCore

extension IntegrationTests.ProviderSpecific {
	@Suite(.enabled(if: IntegrationBackend.isSelected(.pCloud)))
	struct PCloudTests {
		/// pCloud stores a refused upload as a "[conflicted]" copy next to the file, which the provider then deletes.
		@Test
		func versionSavedDuringUploadIsKept() async throws {
			try await withIntegrationFixture(IntegrationBackend(.pCloud, .plain)) { context in
				let cloudPath = try await expectSingleRequestUploadToLoseRace(in: context)
				let provider = try context.makeProvider()
				var names = [String]()
				do {
					_ = try await eventually(on: .pCloud) {
						names = try await provider.fetchItemListExhaustively(forFolderAt: cloudPath.deletingLastPathComponent()).items.map(\.name)
						return names == [cloudPath.lastPathComponent]
					}
				} catch IntegrationTestError.consistencyTimeout {
					// The test runner would run the test again after this timeout, which would hide a copy that was never deleted. pCloud lists a deleted file for less than a second, so a copy that is still listed after the wait was never deleted.
				}
				#expect(names == [cloudPath.lastPathComponent])
			}
		}
	}
}
