//
//  URLSharePointValidationTests.swift
//  CryptomatorCloudAccessTests
//
//  Created by Tobias Hagemann on 14.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import CryptomatorCloudAccessCore
import Foundation
import Testing

extension UnitTests {
	struct URLSharePointValidationTests {
		@Test(arguments: [
			"https://contoso.sharepoint.com/sites/Team",
			"https://contoso.sharepoint.com/teams/Team",
			"https://contoso.sharepoint.de/sites/Team",
			"https://contoso.sharepoint.de/teams/Team"
		])
		func siteURLIsAccepted(urlString: String) throws {
			let url = try #require(URL(string: urlString))

			#expect(try url.validateForSharePoint() == url)
		}

		@Test(arguments: [
			"https://contoso.sharepoint.us/sites/Team",
			"https://contoso.sharepoint.cn/sites/Team",
			"https://contoso.sharepoint.de.example.com/sites/Team",
			"http://contoso.sharepoint.de/sites/Team",
			"https://contoso.sharepoint.de/sites/"
		])
		func urlOutsideSharePointSiteIsRejected(urlString: String) throws {
			let url = try #require(URL(string: urlString))

			#expect(throws: SharePointURLValidationError.invalidURL) { try url.validateForSharePoint() }
		}

		@Test
		func emptyURLIsRejected() throws {
			let baseURL = try #require(URL(string: "foo"))
			// "." relative to a base without a slash resolves to an empty URL.
			let url = try #require(URL(string: ".", relativeTo: baseURL))

			#expect(throws: SharePointURLValidationError.emptyURL) { try url.validateForSharePoint() }
		}
	}
}
