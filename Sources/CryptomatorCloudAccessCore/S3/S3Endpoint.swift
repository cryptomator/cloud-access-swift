//
//  S3Endpoint.swift
//  CryptomatorCloudAccessCore
//
//  Created by Tobias Hagemann on 18.10.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import Foundation

/**
 Builds the URLs of a bucket's requests.

 The scheme, host, port and path of the credential's URL are used. A bucket is addressed in the host (virtual-hosted style) if it passes the bucket name rule of AWS SDK 2.41.0 and contains only characters that are valid in a host. Path style, with the bucket in the path, is used for any other bucket, for every bucket of an IP address host, and for every bucket of a credential that forces path style. As in the S3 endpoint rules of the AWS SDKs, the URL's path precedes the key in virtual-hosted style and the bucket in path style.
 */
struct S3Endpoint: Sendable {
	private static let hostLabelCharacters = Set("abcdefghijklmnopqrstuvwxyz0123456789-")

	private let scheme: String
	/// The percent-encoded host, which keeps the brackets of an IPv6 address.
	private let host: String
	private let port: Int?
	/// The path of the credential's URL without a trailing slash. Each segment is decoded and re-encoded with the SigV4 rules, slash included, so that an escaped slash stays distinct from a separator. A segment that isn't valid percent-encoded UTF-8 is kept as it is.
	private let basePath: String
	let isVirtualHosted: Bool
	let bucket: String
	/// Whether the credential's host is an endpoint that is known to honor `If-Match` when it stores an object. A server that ignores the header would overwrite a version that another writer saved meanwhile.
	let supportsConditionalWrites: Bool
	private let isOVHcloud: Bool

	/// - Throws: `URLError(.badURL)` if the credential's URL isn't an absolute HTTP or HTTPS URL with a host.
	init(credential: S3Credential) throws {
		let url = credential.url.absoluteURL
		guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false), let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https", let host = components.encodedHost, !host.isEmpty else {
			throw URLError(.badURL)
		}
		self.scheme = scheme
		self.host = host
		// An explicit default port is dropped, so that a stored `https://host:443` credential signs and sends the bare host, as AWS SDK 2.41.0 did.
		if let port = url.port, !(scheme == "https" && port == 443), !(scheme == "http" && port == 80) {
			self.port = port
		} else {
			self.port = nil
		}
		var path = components.percentEncodedPath
		while path.hasSuffix("/") {
			path.removeLast()
		}
		self.basePath = path.split(separator: "/", omittingEmptySubsequences: false).map { segment in
			segment.removingPercentEncoding.map { HTTPClientSupport.percentEncoded($0, encodeSlash: true) } ?? String(segment)
		}.joined(separator: "/")
		self.bucket = credential.bucket
		self.isVirtualHosted = credential.forcePathStyle != true && S3Endpoint.isVirtualHostedStyleCompliant(bucket: credential.bucket) && credential.bucket.allSatisfy(S3Endpoint.hostLabelCharacters.contains) && !S3Endpoint.isIPAddress(host)
		self.supportsConditionalWrites = S3Endpoint.isConditionalWriteHost(host.lowercased())
		self.isOVHcloud = S3Endpoint.isOVHcloudHost(host.lowercased())
	}

	/// Returns the value of an `If-Match` header that names the listed ETag. OVHcloud documents that it takes the ETag only without its quotes. Every other service takes it as listed, and Cloudflare R2 documents that it requires the quotes.
	func ifMatchValue(for eTag: String) -> String {
		guard isOVHcloud else {
			return eTag
		}
		return eTag.removingUTF8Prefix("\"")?.removingUTF8Suffix("\"") ?? eTag
	}

	/// Whether the host is an IPv6 address in brackets or a string that URLSession connects to as an IPv4 address. `inet_aton` covers the short, hex and octal forms such as `127.1`, and `inet_pton` covers dotted quads with a zero-padded `08` or `09`, which `inet_aton` reads as invalid octal.
	private static func isIPAddress(_ host: String) -> Bool {
		var address = in_addr()
		return host.hasPrefix("[") || inet_aton(host, &address) == 1 || inet_pton(AF_INET, host, &address) == 1
	}

	/// Whether the lowercased host is an endpoint of AWS, Cloudflare R2, Scaleway or OVHcloud whose documentation describes conditional writes. For AWS, these are the hosts that `relocatedURL(_:toRegion:)` moves.
	private static func isConditionalWriteHost(_ host: String) -> Bool {
		return ordinaryAWSHost(host) != nil
			// The first label must be an account ID (32 hex digits). Otherwise, a host with a bucket in front of the account would match, with the account read as the jurisdiction.
			|| host.wholeMatch(of: /[0-9a-f]{32}\.(?:[a-z0-9-]+\.)?r2\.cloudflarestorage\.com/) != nil
			|| host.wholeMatch(of: /s3\.[a-z0-9-]+\.scw\.cloud/) != nil
			|| isOVHcloudHost(host)
	}

	private static func isOVHcloudHost(_ host: String) -> Bool {
		return host.wholeMatch(of: /s3\.[a-z0-9-]+\.io\.cloud\.ovh\.net/) != nil
	}

	/// Returns what precedes and what follows the region in a lowercased ordinary AWS S3 host (see `relocatedURL(_:toRegion:)`), or `nil` for any other host.
	private static func ordinaryAWSHost(_ host: String) -> (prefix: String, suffix: String)? {
		if host == "s3.amazonaws.com" {
			return ("s3.", ".amazonaws.com")
		}
		guard let match = host.wholeMatch(of: /(s3\.(?:dualstack\.)?)([a-z0-9-]+)(\.amazonaws\.com(?:\.cn)?)/), match.output.2 != "dualstack", S3Signer.isValidRegion(String(match.output.2)) else {
			return nil
		}
		return (String(match.output.1), String(match.output.3))
	}

	static func isVirtualHostedStyleCompliant(bucket: String) -> Bool {
		guard (3 ... 63).contains(bucket.count), !bucket.hasSuffix("-"), !bucket.contains("_"), !bucket.contains("-."), !bucket.contains(".-"), bucket.lowercased() == bucket else {
			return false
		}
		return !bucket.contains(".")
	}

	/**
	 Returns the URL with its host moved to the region, if the host is an ordinary AWS S3 host: `s3.amazonaws.com`, `s3.<region>.amazonaws.com` or `s3.dualstack.<region>.amazonaws.com`, the latter two also with the suffix `amazonaws.com.cn`. The scheme, port, path and query are kept.

	 - Returns: `nil` for any other host, e.g., a FIPS, accelerate, legacy `s3-<region>` or PrivateLink host, whose routing is deliberate, and for a region that isn't valid.
	 */
	static func relocatedURL(_ url: URL, toRegion region: String) -> URL? {
		guard S3Signer.isValidRegion(region), var components = URLComponents(url: url, resolvingAgainstBaseURL: false), let host = (components.encodedHost?.lowercased()).flatMap(ordinaryAWSHost) else {
			return nil
		}
		components.encodedHost = "\(host.prefix)\(region)\(host.suffix)"
		return components.url
	}

	/// Returns the URL of the object with the given key, or of the bucket for an empty key. The query is sent percent-encoded exactly as it is signed.
	func url(forKey key: String, query: [URLQueryItem] = []) -> URL {
		var components = URLComponents()
		components.scheme = scheme
		components.port = port
		let encodedKey = HTTPClientSupport.percentEncoded(key, encodeSlash: false)
		if isVirtualHosted {
			components.encodedHost = "\(bucket).\(host)"
			components.percentEncodedPath = "\(basePath)/\(encodedKey)"
		} else {
			components.encodedHost = host
			components.percentEncodedPath = "\(basePath)/\(HTTPClientSupport.percentEncoded(bucket, encodeSlash: true))" + (key.isEmpty ? "" : "/\(encodedKey)")
		}
		if !query.isEmpty {
			components.percentEncodedQuery = query.map { item in
				let name = HTTPClientSupport.percentEncoded(item.name, encodeSlash: true)
				return item.value.map { "\(name)=\(HTTPClientSupport.percentEncoded($0, encodeSlash: true))" } ?? name
			}.joined(separator: "&")
		}
		guard let url = components.url else {
			preconditionFailure("A URL with a scheme, a host and an absolute path is valid")
		}
		return url
	}

	/// Returns the `x-amz-copy-source` header value that addresses the object with the given key.
	func copySource(forKey key: String) -> String {
		return "\(HTTPClientSupport.percentEncoded(bucket, encodeSlash: true))/\(HTTPClientSupport.percentEncoded(key, encodeSlash: false))"
	}
}
