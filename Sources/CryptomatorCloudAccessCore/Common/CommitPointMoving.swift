//
//  CommitPointMoving.swift
//  CryptomatorCloudAccessCore
//
//  Created by Tobias Hagemann on 01.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import Foundation

/// The hook that a move calls right before its first remote change, see `CommitPointMoving`.
typealias MoveCommitHook = @Sendable () async throws -> Void

/**
 A provider whose moves can leave the moved item at the source and that calls a hook right before a move's first remote change.

 A conformer calls `beforeFirstChange` at most once per move, after every check that can fail without a remote change and after its last cancellation check, right before its first remote change. It runs no cancellation check between the hook and that change, and an error of the hook aborts the move without a remote change.

 A vault takes part in move receipts, their cleanup and the VF6 listing's removal of duplicate references only if the provider below its shortening decorator conforms. Conform only a provider whose move copies and then deletes (today S3). The shortening decorators forward the hook without conforming, so a check of the physical provider decides participation.
 */
protocol CommitPointMoving: CloudProvider {
	@concurrent
	func moveFile(from sourceCloudPath: CloudPath, to targetCloudPath: CloudPath, beforeFirstChange: @escaping MoveCommitHook) async throws

	@concurrent
	func moveFolder(from sourceCloudPath: CloudPath, to targetCloudPath: CloudPath, beforeFirstChange: @escaping MoveCommitHook) async throws
}

extension CloudProvider {
	/// Moves the file with the hook if the provider is `CommitPointMoving`, and with the plain move otherwise, without calling the hook.
	func moveFile(from sourceCloudPath: CloudPath, to targetCloudPath: CloudPath, committingWith beforeFirstChange: MoveCommitHook?) async throws {
		if let beforeFirstChange, let provider = self as? CommitPointMoving {
			try await provider.moveFile(from: sourceCloudPath, to: targetCloudPath, beforeFirstChange: beforeFirstChange)
		} else {
			try await moveFile(from: sourceCloudPath, to: targetCloudPath)
		}
	}

	/// Moves the folder with the hook if the provider is `CommitPointMoving`, and with the plain move otherwise, without calling the hook.
	func moveFolder(from sourceCloudPath: CloudPath, to targetCloudPath: CloudPath, committingWith beforeFirstChange: MoveCommitHook?) async throws {
		if let beforeFirstChange, let provider = self as? CommitPointMoving {
			try await provider.moveFolder(from: sourceCloudPath, to: targetCloudPath, beforeFirstChange: beforeFirstChange)
		} else {
			try await moveFolder(from: sourceCloudPath, to: targetCloudPath)
		}
	}
}
