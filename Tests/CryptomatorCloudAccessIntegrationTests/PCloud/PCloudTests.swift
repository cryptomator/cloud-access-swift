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
				let items = try await context.makeProvider().fetchItemListExhaustively(forFolderAt: cloudPath.deletingLastPathComponent()).items
				#expect(items.map(\.name) == [cloudPath.lastPathComponent])
			}
		}
	}
}
