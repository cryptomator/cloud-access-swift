//
//  S3Credential.swift
//  CryptomatorCloudAccessCore
//
//  Created by Philipp Schmid on 15.06.22.
//  Copyright © 2022 Skymatic GmbH. All rights reserved.
//

import Foundation

/// The access to an S3 bucket. It holds the secret key, so persist it in the keychain.
public struct S3Credential: Codable, Equatable, Sendable {
	public let accessKey: String
	public let secretKey: String
	/// The endpoint of the S3 service, without the bucket name, e.g., `https://s3.us-east-1.amazonaws.com`.
	public let url: URL
	/// The name of an existing bucket.
	public let bucket: String
	public let region: String
	/// Whether every request addresses the bucket in the path, for a server that can't address it in the host, e.g., without wildcard DNS. With `nil` or `false`, the bucket name and the host decide.
	public let forcePathStyle: Bool?
	public let identifier: String

	public init(accessKey: String, secretKey: String, url: URL, bucket: String, region: String, forcePathStyle: Bool? = nil, identifier: String = UUID().uuidString) {
		self.accessKey = accessKey
		self.secretKey = secretKey
		self.url = url
		self.bucket = bucket
		self.region = region
		self.forcePathStyle = forcePathStyle
		self.identifier = identifier
	}
}
