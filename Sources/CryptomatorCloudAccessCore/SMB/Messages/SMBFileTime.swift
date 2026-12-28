//
//  SMBFileTime.swift
//  CryptomatorCloudAccessCore
//
//  Created by Tobias Hagemann on 25.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import Foundation

/// A time in SMB, counted in units of 100 ns since 1601.
struct SMBFileTime: RawRepresentable, Equatable, Sendable {
	private static let unitsPerSecond: UInt64 = 10_000_000
	/// The time of `Date`'s reference date, 2001-01-01.
	private static let referenceRawValue: UInt64 = 126_227_808_000_000_000

	let rawValue: UInt64

	init(rawValue: UInt64) {
		self.rawValue = rawValue
	}

	init(_ date: Date) {
		self.init(rawValue: UInt64(max(0, Double(SMBFileTime.referenceRawValue) + date.timeIntervalSinceReferenceDate * Double(SMBFileTime.unitsPerSecond))))
	}

	/// `nil` for 0, with which a server says that it doesn't know the time.
	var date: Date? {
		guard rawValue != 0 else {
			return nil
		}
		// The whole seconds are split off first, because a `Double` can't hold all digits of the raw value.
		let (seconds, remainder) = rawValue.quotientAndRemainder(dividingBy: SMBFileTime.unitsPerSecond)
		let referenceSeconds = SMBFileTime.referenceRawValue / SMBFileTime.unitsPerSecond
		return Date(timeIntervalSinceReferenceDate: Double(Int64(seconds) - Int64(referenceSeconds)) + Double(remainder) / Double(SMBFileTime.unitsPerSecond))
	}
}
