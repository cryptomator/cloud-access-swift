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
	public static func createVaultProvider(from unverifiedVaultConfig: UnverifiedVaultConfig, masterkey: Masterkey, vaultPath: CloudPath, with provider: CloudProvider) throws -> any VaultProvider {
		guard isSupported(unverifiedVaultConfig: unverifiedVaultConfig) else {
			throw VaultProviderFactoryError.unsupportedVaultConfig
		}
		let verifiedVaultConfig = try unverifiedVaultConfig.verify(rawKey: masterkey.rawKey)
		let cryptor = Cryptor(masterkey: masterkey, scheme: verifiedVaultConfig.cipherCombo)
		let shorteningDecorator = try VaultFormat7ShorteningProviderDecorator(delegate: provider, vaultPath: vaultPath, threshold: verifiedVaultConfig.shorteningThreshold)
		return try VaultFormat8ProviderDecorator(shortening: shorteningDecorator, vaultPath: vaultPath, cryptor: cryptor)
	}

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
