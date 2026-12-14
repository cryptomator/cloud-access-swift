# Move Receipts

On S3, a vault folder move copies and then deletes. A refused delete, an unknown delete outcome or a crash between the two can leave a second reference to the moved folder's directory at the source. Deleting that source, or a folder that contains it, would delete the moved folder's content.

The vault factories return a `VaultProvider`, which guards against this with two methods:

- `moveFolder(from:to:onCommit:)` hands out a receipt right before the move's first remote change.
- `cleanupMoveSource(_:)` deletes the leftover reference once the move's target is verified.

Persist each receipt with the account and the vault path, and lock folder deletes in the vault until its cleanup resolves:

```swift
let vaultProvider = try VaultProviderFactory.createVaultProvider(...)
try await vaultProvider.moveFolder(from: sourcePath, to: targetPath) { receipt in
  // persist the receipt before returning, e.g., `try JSONEncoder().encode(receipt)`
  try persist(receipt)
}

// later, for a receipt whose move threw or never returned (e.g., after a crash)
// if the cleanup throws, keep the receipt
switch try await vaultProvider.cleanupMoveSource(receipt) {
case .resolved:
  // no reference at the receipt's source names the moved directory any more
  try removePersisted(receipt)
case .unresolved:
  // keep the receipt and the lock, and try again later
  break
}
```

Run the cleanups of a vault one at a time, through the vault provider that serves the vault's operations. The doc comments of both methods describe when `onCommit` is called, what a cleanup costs, and its known limits.
