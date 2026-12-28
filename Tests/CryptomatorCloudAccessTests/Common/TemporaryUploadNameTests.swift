//
//  TemporaryUploadNameTests.swift
//  CryptomatorCloudAccessTests
//
//  Created by Tobias Hagemann on 25.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import Foundation
import Testing
@testable import CryptomatorCloudAccessCore

extension UnitTests {
	struct TemporaryUploadNameTests {
		@Test
		func madeNameMatches() {
			let name = TemporaryUploadName.make()

			#expect(TemporaryUploadName.matches(name))
			#expect(name.isSinglePathComponent)
			#expect(name != TemporaryUploadName.make())
		}

		@Test(arguments: [
			"",
			".cryptomator-upload-",
			".cryptomator-upload-notes.txt",
			".cryptomator-upload-e621e1f8-c36c-495a-93fc-0c247a3e6e5f",
			".cryptomator-upload-E621E1F8-C36C-495A-93FC-0C247A3E6E5F.txt",
			".cryptomator-upload-E621E1F8-C36C-495A-93FC-0C247A3E6E5F\u{301}",
			".Cryptomator-upload-E621E1F8-C36C-495A-93FC-0C247A3E6E5F",
			"cryptomator-upload-E621E1F8-C36C-495A-93FC-0C247A3E6E5F"
		])
		func similarNameDoesNotMatch(name: String) {
			#expect(!TemporaryUploadName.matches(name))
		}
	}
}
