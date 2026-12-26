//
//  IntegrationTestError.swift
//  CryptomatorCloudAccessIntegrationTests
//
//  Created by Philipp Schmid on 13.05.20.
//  Copyright © 2020 Skymatic GmbH. All rights reserved.
//

import CryptomatorCloudAccessCore
import Foundation

enum IntegrationTestError: Error, Equatable {
	case consistencyTimeout
	case itemNotVisible(CloudPath)
	case fixtureTimeout(Duration)
	case budgetExceeded(Duration)
	case driveNotFound(name: String)
	/// An upload ended before the test could save another version in the middle of it.
	case uploadNotInterrupted
}
