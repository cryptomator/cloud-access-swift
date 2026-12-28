//
//  DirectoryContentCacheMock.swift
//  CryptomatorCloudAccessTests
//
//  Created by Philipp Schmid on 11.07.22.
//  Copyright © 2022 Skymatic GmbH. All rights reserved.
//

import Foundation
@testable import CryptomatorCloudAccessCore

// swiftlint:disable all
/// `@unchecked Sendable`: no test accesses it concurrently. A test that uses it in a task sets the mock up before it starts the task and reads it only after awaiting the task.
final class DirectoryContentCacheMock: DirectoryContentCache, @unchecked Sendable {
	// MARK: - save

	/// Saves each element on its own by default, so that a test sees the index of each one and can fail its save.
	var maxElementsPerSave = 1

	var saveStartingAtThrowableError: Error?
	var saveStartingAtCallsCount = 0
	var saveStartingAtCalled: Bool {
		saveStartingAtCallsCount > 0
	}

	var saveStartingAtReceivedArguments: (elements: [CloudItemMetadata], snapshot: DirectoryContentSnapshot, index: Int64)?
	var saveStartingAtReceivedInvocations: [(elements: [CloudItemMetadata], snapshot: DirectoryContentSnapshot, index: Int64)] = []
	var saveStartingAtClosure: (([CloudItemMetadata], DirectoryContentSnapshot, Int64) throws -> Void)?

	func save(_ elements: [CloudItemMetadata], in snapshot: DirectoryContentSnapshot, startingAt index: Int64) throws {
		if let error = saveStartingAtThrowableError {
			throw error
		}
		saveStartingAtCallsCount += 1
		saveStartingAtReceivedArguments = (elements: elements, snapshot: snapshot, index: index)
		saveStartingAtReceivedInvocations.append((elements: elements, snapshot: snapshot, index: index))
		try saveStartingAtClosure?(elements, snapshot, index)
	}

	// MARK: - discard

	var discardThrowableError: Error?
	var discardCallsCount = 0
	var discardCalled: Bool {
		discardCallsCount > 0
	}

	var discardReceivedSnapshot: DirectoryContentSnapshot?
	var discardReceivedInvocations: [DirectoryContentSnapshot] = []
	var discardClosure: ((DirectoryContentSnapshot) throws -> Void)?

	func discard(_ snapshot: DirectoryContentSnapshot) throws {
		if let error = discardThrowableError {
			throw error
		}
		discardCallsCount += 1
		discardReceivedSnapshot = snapshot
		discardReceivedInvocations.append(snapshot)
		try discardClosure?(snapshot)
	}

	// MARK: - publish

	var publishThrowableError: Error?
	var publishCallsCount = 0
	var publishCalled: Bool {
		publishCallsCount > 0
	}

	var publishReceivedSnapshot: DirectoryContentSnapshot?
	var publishReceivedInvocations: [DirectoryContentSnapshot] = []
	var publishReturnValue: CloudItemList!
	var publishClosure: ((DirectoryContentSnapshot) throws -> CloudItemList)?

	func publish(_ snapshot: DirectoryContentSnapshot) throws -> CloudItemList {
		if let error = publishThrowableError {
			throw error
		}
		publishCallsCount += 1
		publishReceivedSnapshot = snapshot
		publishReceivedInvocations.append(snapshot)
		return try publishClosure.map({ try $0(snapshot) }) ?? publishReturnValue
	}

	// MARK: - getPage

	var getPageForPageTokenThrowableError: Error?
	var getPageForPageTokenCallsCount = 0
	var getPageForPageTokenCalled: Bool {
		getPageForPageTokenCallsCount > 0
	}

	var getPageForPageTokenReceivedArguments: (folderPath: CloudPath, pageToken: String)?
	var getPageForPageTokenReceivedInvocations: [(folderPath: CloudPath, pageToken: String)] = []
	var getPageForPageTokenReturnValue: CloudItemList!
	var getPageForPageTokenClosure: ((CloudPath, String) throws -> CloudItemList)?

	func getPage(for folderPath: CloudPath, pageToken: String) throws -> CloudItemList {
		if let error = getPageForPageTokenThrowableError {
			throw error
		}
		getPageForPageTokenCallsCount += 1
		getPageForPageTokenReceivedArguments = (folderPath: folderPath, pageToken: pageToken)
		getPageForPageTokenReceivedInvocations.append((folderPath: folderPath, pageToken: pageToken))
		return try getPageForPageTokenClosure.map({ try $0(folderPath, pageToken) }) ?? getPageForPageTokenReturnValue
	}
}

// swiftlint:enable all
