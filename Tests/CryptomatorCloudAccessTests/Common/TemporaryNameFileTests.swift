//
//  TemporaryNameFileTests.swift
//  CryptomatorCloudAccessTests
//
//  Created by Tobias Hagemann on 25.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import Foundation
import Testing
@testable import CryptomatorCloudAccessCore

extension UnitTests {
	struct TemporaryNameFileTests {
		@Test
		func namesWrittenBetweenSuspensionsAreReadInOrder() async throws {
			let names = ["fa", "d\nb", "lü", "f"]

			let nameFile = try await TemporaryNameFile { append in
				for name in names {
					try append(name)
					await Task.yield()
				}
			}

			#expect(try names.map { _ in try nameFile.next() } == names)
			#expect(try nameFile.next() == nil)
		}
	}
}
