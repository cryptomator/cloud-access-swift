//
//  VaultProviderFactory.swift
//  CryptomatorCloudAccessCore
//
//  Created by Philipp Schmid on 05.05.21.
//  Copyright © 2021 Skymatic GmbH. All rights reserved.
//

import CryptomatorCryptoLib
import Foundation

public enum VaultProviderFactoryError: Error {
	case unsupportedVaultConfig
	case unsupportedVaultVersion(version: Int)
}

public enum VaultProviderFactory {
	/**
	 Creates the provider of a vault of format 8 from the config in its `vault.cryptomator` file.

	 - Throws: `VaultProviderFactoryError.unsupportedVaultConfig` if `isSupported(unverifiedVaultConfig:)` is `false` for the config, and otherwise what verifying the config throws, or an error of the file system or of SQLite if the provider can't create its temporary folders or its cache.
	 */
	public static func createVaultProvider(from unverifiedVaultConfig: UnverifiedVaultConfig, masterkey: Masterkey, vaultPath: CloudPath, with provider: CloudProvider) throws -> any VaultProvider {
		guard isSupported(unverifiedVaultConfig: unverifiedVaultConfig) else {
			throw VaultProviderFactoryError.unsupportedVaultConfig
		}
		let verifiedVaultConfig = try unverifiedVaultConfig.verify(rawKey: masterkey.rawKey)
		let cryptor = Cryptor(masterkey: masterkey, scheme: verifiedVaultConfig.cipherCombo)
		let shorteningDecorator = try VaultFormat7ShorteningProviderDecorator(delegate: provider, vaultPath: vaultPath, threshold: verifiedVaultConfig.shorteningThreshold)
		return try VaultFormat8ProviderDecorator(shortening: shorteningDecorator, vaultPath: vaultPath, cryptor: cryptor)
	}

	/**
	 Creates the provider of a vault of format 6 or 7, which has no vault config.

	 - Parameter vaultVersion: The `version` of the vault's `MasterkeyFile`.
	 - Throws: `VaultProviderFactoryError.unsupportedVaultVersion` for another version, and otherwise an error of the file system or of SQLite if the provider can't create its temporary folders or its cache.
	 */
	public static func createLegacyVaultProvider(from masterkey: Masterkey, vaultVersion: Int, vaultPath: CloudPath, with provider: CloudProvider) throws -> any VaultProvider {
		let cryptor = Cryptor(masterkey: masterkey, scheme: .sivCtrMac)
		switch vaultVersion {
		case 6:
			let shorteningDecorator = try VaultFormat6ShorteningProviderDecorator(delegate: provider, vaultPath: vaultPath)
			return try VaultFormat6ProviderDecorator(shortening: shorteningDecorator, vaultPath: vaultPath, cryptor: cryptor)
		case 7:
			let shorteningDecorator = try VaultFormat7ShorteningProviderDecorator(delegate: provider, vaultPath: vaultPath)
			return try VaultFormat7ProviderDecorator(shortening: shorteningDecorator, vaultPath: vaultPath, cryptor: cryptor)
		default:
			throw VaultProviderFactoryError.unsupportedVaultVersion(version: vaultVersion)
		}
	}

	public static func isSupported(unverifiedVaultConfig: UnverifiedVaultConfig) -> Bool {
		guard CryptorScheme(rawValue: unverifiedVaultConfig.allegedCipherCombo) != nil, unverifiedVaultConfig.allegedFormat == 8 else {
			return false
		}
		switch VaultConfigHelper.getType(for: unverifiedVaultConfig) {
		case .hub, .masterkeyFile:
			return true
		case .unknown:
			return false
		}
	}
}
