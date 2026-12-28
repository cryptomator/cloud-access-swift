# Integration Tests

Test the individual `CloudProvider` implementations against the live API of the respective cloud. The SFTP tests run against servers that a script starts (see [SFTP](#sftp)).

## Secrets

If you would like to run integration tests that require authentication, you have to set some secrets for them. Create a `.integration-test-secrets.sh` file in the root directory. Its contents should look something like this:

```sh
#!/bin/sh
export BOX_CLIENT_ID=...
export BOX_CLIENT_SECRET=...
export BOX_ENTERPRISE_ID=...
export DROPBOX_APP_KEY=...
export DROPBOX_REFRESH_TOKEN=...
export GOOGLE_DRIVE_CLIENT_ID=...
export GOOGLE_DRIVE_REFRESH_TOKEN=...
export MICROSOFT_GRAPH_CLIENT_ID=...
export MICROSOFT_GRAPH_REDIRECT_URI_SCHEME=...
export MICROSOFT_GRAPH_REFRESH_TOKEN=...
export MICROSOFT_GRAPH_SHAREPOINT_TENANT_ID=...
export MICROSOFT_GRAPH_SHAREPOINT_CLIENT_ID=...
export MICROSOFT_GRAPH_SHAREPOINT_CLIENT_SECRET=...
export MICROSOFT_GRAPH_SHAREPOINT_SITE_URL=...
export MICROSOFT_GRAPH_SHAREPOINT_DRIVE_NAME=...
export PCLOUD_ACCESS_TOKEN=...
export PCLOUD_HTTP_API_HOST_NAME=...
export S3_ACCESS_KEY=...
export S3_SECRET_KEY=...
export S3_URL=...
export S3_BUCKET=...
export S3_REGION=...
export WEBDAV_BASE_URL=...
export WEBDAV_USERNAME=...
export WEBDAV_PASSWORD=...
export SMB_HOST=...
export SMB_PORT=...
export SMB_SHARE=...
export SMB_ENCRYPTED_SHARE=...
export SMB_USERNAME=...
export SMB_PASSWORD=...
# printed by Scripts/start-sftp-test-server.sh
export SFTP_...=...
```

The tests read this file when they run, so a build needs no secrets and a changed secret needs no rebuild. They don't run the file as a script but read only its `export KEY=value` lines, skipping empty lines and lines starting with `#`. A line whose value a shell would expand, unescape or split (a `$`, a backslash, an unquoted space or `~`) fails every test that needs a secret, and the error names the line's number. Put a value in single quotes if it holds anything but letters, digits and `_./:+=@%,-`.

CI writes every value in single quotes, so a secret that CI passes can't hold a single quote.

The tests find the file through the path of their own source, so they have to run on the machine that built them. Before it runs the tests, CI writes the file from its secrets and appends what `Scripts/start-sftp-test-server.sh` prints.

### How to Get the Secrets

#### Box

The Box tests authenticate as the service account of a Box Platform app that uses the client credentials grant (CCG), so they need no stored login. Take `BOX_CLIENT_ID` and `BOX_CLIENT_SECRET` from the app's configuration in the Box Developer Console, and set `BOX_ENTERPRISE_ID` to the ID of the enterprise whose admin authorized the app.

#### Dropbox

The Dropbox tests refresh `DROPBOX_REFRESH_TOKEN`, a refresh token of the test account, with the app key `DROPBOX_APP_KEY` and no client secret. Dropbox refreshes a token without a client secret only if it came from a PKCE login. So mint it once with the offline code flow with PKCE for that app key (see the [OAuth Guide from Dropbox](https://developers.dropbox.com/oauth-guide)):

1. Create a random code verifier of 43 to 128 characters, and its `S256` code challenge.
2. Open `https://www.dropbox.com/oauth2/authorize?client_id=<app key>&response_type=code&token_access_type=offline&code_challenge=<challenge>&code_challenge_method=S256` in a browser, sign in with the test account and allow access.
3. Exchange the shown code with `curl https://api.dropboxapi.com/oauth2/token -d grant_type=authorization_code -d code=<code> -d code_verifier=<verifier> -d client_id=<app key>`. Its `refresh_token` is `DROPBOX_REFRESH_TOKEN`.

Dropbox's refresh tokens don't expire, so the token stays valid until the app is unlinked from the test account.

#### Google Drive

To get the refresh token for Google Drive, sign in once with `GOOGLE_DRIVE_CLIENT_ID` in a debug build of the iOS app that prints what the library saves. For that, its `GoogleDriveSetup` gets `OAuthPersistence.custom(storage:tokenLockDirectory:)` with the following storage. The saved data is JSON, and its `refreshToken` is the token:

```swift
import CryptomatorCloudAccessCore
import Foundation

final class PrintingTokenStorage: OAuthTokenStorage {
  func load(_ key: OAuthAccountKey) throws -> Data? {
    return nil
  }

  func save(_ data: Data, for key: OAuthAccountKey) throws {
    let token = try JSONSerialization.jsonObject(with: data) as? [String: Any]
    print("GOOGLE_DRIVE_REFRESH_TOKEN=\(token?["refreshToken"] ?? "nil")")
  }

  func delete(_ key: OAuthAccountKey) throws {}
}
```

#### Microsoft Graph

To get the refresh token for Microsoft Graph, extract it from the keychain after a successful login. MSAL stores credentials as JSON in the keychain. The following method queries all keychain entries and filters for refresh tokens:

```swift
import Security

func extractMicrosoftGraphRefreshToken() {
  let query: [String: Any] = [
    kSecClass as String: kSecClassGenericPassword,
    kSecReturnAttributes as String: true,
    kSecReturnData as String: true,
    kSecMatchLimit as String: kSecMatchLimitAll
  ]
  var result: AnyObject?
  let status = withUnsafeMutablePointer(to: &result) {
    SecItemCopyMatching(query as CFDictionary, UnsafeMutablePointer($0))
  }
  if status == noErr, let array = result as? [[String: Any]] {
    for item in array {
      if let data = item[kSecValueData as String] as? Data,
         let string = String(data: data, encoding: .utf8),
         string.contains("\"credential_type\":\"RefreshToken\"") {
        if let jsonData = string.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
           let refreshToken = json["secret"] as? String {
          print("MICROSOFT_GRAPH_REFRESH_TOKEN=\(refreshToken)")
        }
      }
    }
  }
}
```

#### SharePoint

The SharePoint tests authenticate as an app of the test tenant with the client credentials grant, so they need no stored login. The app holds only the Microsoft Graph application permission `Sites.Selected`, so it can reach only the sites it is granted:

1. Register a single-tenant app in the Microsoft Entra admin center. Under API permissions, add the Microsoft Graph application permission `Sites.Selected` and grant admin consent for the tenant.
2. Create a client secret for the app. Its value is `MICROSOFT_GRAPH_SHAREPOINT_CLIENT_SECRET`, which usually holds a `~` and therefore needs single quotes. The app's client ID is `MICROSOFT_GRAPH_SHAREPOINT_CLIENT_ID`, and the tenant's ID is `MICROSOFT_GRAPH_SHAREPOINT_TENANT_ID`. A secret expires after at most 24 months, and the SharePoint tests fail until it is replaced.
3. Grant the app the test site as an admin, e.g. in Graph Explorer with the delegated permission `Sites.FullControl.All`. Look up the site's ID with `GET https://graph.microsoft.com/v1.0/sites/<host>:/sites/<name>`. Then grant the role `write` with `POST https://graph.microsoft.com/v1.0/sites/<site ID>/permissions` and the body `{"roles": ["write"], "grantedToIdentities": [{"application": {"id": "<client ID>", "displayName": "<app name>"}}]}`.

`MICROSOFT_GRAPH_SHAREPOINT_SITE_URL` is the site's URL, e.g. `https://<tenant>.sharepoint.com/sites/<name>`. `MICROSOFT_GRAPH_SHAREPOINT_DRIVE_NAME` is the name of the document library that the tests work in, as the site shows it.

#### pCloud

To get the access token and API host name for pCloud, sign in once in a debug build of the iOS app whose `PCloudSetup` gets a storage like the one in the Google Drive section. Make the storage print the `accessToken` of the saved JSON as `PCLOUD_ACCESS_TOKEN` and its `apiHost` as `PCLOUD_HTTP_API_HOST_NAME`.

#### S3

`S3_URL` must be an ordinary endpoint of AWS, Cloudflare R2, Scaleway or OVHcloud, whose host `S3Endpoint` recognizes as supporting conditional writes. Files on any other host, e.g. a FIPS endpoint of AWS, have no version, so the tests of `CloudUploadMode.replaceVersion` fail there.

#### WebDAV

The server must report strong ETags and honor `If-Match` for a `PUT`, as Nextcloud does. Without strong ETags, files have no version, so all tests of `CloudUploadMode.replaceVersion` fail. If the server only ignores `If-Match`, `WebDAVTests.versionSavedDuringUploadIsKept` fails.

#### SMB

The SMB tests need a Samba server with two shares of the same folder, of which `SMB_ENCRYPTED_SHARE` requires encryption (`server smb encrypt = required`). It must offer SMB 2.0.2 to 3.1.1 and must not lock the account after wrong passwords, because the tests send some.

CI starts such a server itself with `Scripts/start-samba-test-server.sh`, which needs Homebrew's `samba`. It serves a temporary folder and appends the variables to `.integration-test-secrets.sh`, so CI has no secrets for SMB. The script is made for a machine that is discarded after the job: the server keeps running. To test locally, run it in a virtual machine, pass the address under which the tests reach that machine as `SMB_HOST`, and copy the lines that it appends into your own secrets file. The conformance tests also run against the file sharing of macOS, but `SMBTests` doesn't, because that server offers no SMB 3.1.1 and replaces a file that is open.

#### SFTP

The SFTP tests need no account. `Scripts/start-sftp-test-server.sh` starts the servers on the machine that runs it and prints all their secrets, which you append to the secrets file:

```sh
venv="$(mktemp -d)"
python3 -m venv "$venv"
"$venv/bin/pip" install --require-hashes -r Scripts/sftp-test-server/requirements.txt
Scripts/start-sftp-test-server.sh --with-python "$venv/bin/python3" >> .integration-test-secrets.sh
```

`Scripts/start-sftp-test-server.sh --stop` ends them and deletes their files. Then remove the lines from the secrets file, because the next start prints new ones. Without `--with-python`, the tests that sign in with a password fail.

The servers give whoever has a printed key or the password access to your user account. They listen only on this machine unless you pass `--listen`. To keep them off your machine, run the script in a macOS virtual machine or on another Mac with `--listen <its address>`, and copy what it prints into the secrets file here.

## Running the Tests

The tests are Swift Testing suites that run in parallel in one process, so the tests of a provider share its credentials and fixtures. A backend is a provider combined with a vault format (`plain`, `vf6`, `vf8`) and is named by a token like `pcloud-vf8`. The conformance tests in `CloudProviderConformanceTests.swift` run once per selected backend.

A vault backend builds its providers through `VaultProviderFactory`, like the app does, so each is a crypto decorator over a shortening decorator. `IntegrationVaultFormat` says why vault format 7 has no backend.

`INTEGRATION_BACKENDS` selects the backends: comma-separated provider tokens (`pcloud`) or backend tokens (`pcloud-vf8`). Unset or empty selects all backends. `none` selects none, so only the tests that don't depend on the selection run. The provider tokens are the raw values of `IntegrationProvider`. An unknown token fails `backendSelectionIsValid`, which lists the valid ones, so a typo can't pass a run that tested nothing. `xcodebuild` passes a variable to the tests only with the prefix `TEST_RUNNER_`, which it strips, so set `TEST_RUNNER_INTEGRATION_BACKENDS` in its environment.

The package's scheme, `CryptomatorCloudAccess-Package`, holds the unit tests too, so select the integration tests with `-only-testing`. It doesn't narrow the backends, so always set the backends as well. A selector that matches no test runs nothing and still succeeds. To run the tests of one provider, or one conformance test on one backend:

```sh
xcodebuild build-for-testing -scheme CryptomatorCloudAccess-Package -destination 'name=<simulator>'
TEST_RUNNER_INTEGRATION_BACKENDS=pcloud xcodebuild test-without-building -scheme CryptomatorCloudAccess-Package -destination 'name=<simulator>' -only-testing:CryptomatorCloudAccessIntegrationTests -collect-test-diagnostics never
TEST_RUNNER_INTEGRATION_BACKENDS=pcloud-plain xcodebuild test-without-building -scheme CryptomatorCloudAccess-Package -destination 'name=<simulator>' -only-testing:'CryptomatorCloudAccessIntegrationTests/IntegrationTests/Conformance/<method>(backend:)' -collect-test-diagnostics never
```

The runner's own tests (`IntegrationTests/Runner`) need no secrets. Run them with `TEST_RUNNER_INTEGRATION_BACKENDS=localfilesystem`, because without a filter the start-of-run sweep contacts every account.

To run the tests like CI does, build the same way and then run `DEVICE='<simulator>' BACKENDS=pcloud ./Scripts/run-integration-tests.sh`. Its [README](../../Scripts/integration-tests/README.md) describes the re-runs and how to repeat only the tests that still fail.

## Writing Tests

A conformance test takes `IntegrationBackend.selected` as its arguments, or a subset (`selectedPlain`, `selectedPlainRemote`, `selectedVaults`) if it only applies to some backends. Each test of a backend runs its body through `withIntegrationFixture(_:_:)`, which hands each attempt a new `IntegrationTestContext` with the backend's provider:

- The read-only tree at `context.treeRoot` (`test 0…4.txt` and `testFolder` with `EmptySubfolder` and `test 0…4.txt`) is built once per backend and read by all of its tests in parallel, so it must not be changed.
- A test that changes anything works in a folder of its own from `context.makeSandbox()` and creates its items with `createPrerequisiteFolder(at:)` and `uploadPrerequisite(_:to:)`, which wait until the item is visible. `sandboxPath()` returns a unique path without creating anything.
- Remote calls come before the expectations, because a retried test keeps the issues it recorded. For the same reason, expected errors go through `expectCloudProviderError(_:sourceLocation:_:)` or, for any other error type, `expectError(_:sourceLocation:_:)`, which rethrow a transient error instead of recording it. Use `eventually(on:_:)` to wait out the visibility lag after a change. After a move, `eventually` alone isn't enough on pCloud. A listing can still show the item at its old path for a moment, and a lookup in that time caches the item's ID there, so every later lookup finds it. Wait a second before the first lookup of the old path, as `expectMove` does.

A test that has to cross an upload threshold or a chunk boundary lowers that threshold or chunk length through the provider's internal init parameter, as far as the cloud allows, instead of transferring files of the default size. The permit budget (see Retries) includes the transfer, which a slow uplink can't finish for files of several MiB.

What another device does while an upload runs is tested per provider, because where a test can hold an upload back depends on the provider. The helpers are in `Support/`: `CompetingSave.swift` for another version of the file, and `DeletedUploadFolder.swift` for the deletion of its folder. Both hold the upload back with a `CompetingChange`, which a provider's own test can use for any other change, such as moving a folder to Google Drive's trash.

The conformance tests check only what `CloudProvider` promises. Behavior that they can't observe through it, such as an upload session or a download URL, needs a provider-specific suite. Such a suite is nested in `IntegrationTests.ProviderSpecific`, so it runs within the sweep and cleanup of the run. It is gated with `.enabled(if: IntegrationBackend.isSelected(.<provider>))`. Its name is the provider token followed by `Tests`, compared case-insensitively, e.g. `S3Tests` or `GoogleDriveTests`, because `Scripts/run-integration-tests.sh` re-runs a failed test with the provider whose token it derives from the name. The script tests fail for a suite whose name doesn't match the provider it is gated on. A test that needs no fixture runs its body through `withIntegrationRetries(on:_:)`, which retries and bounds it the same way.

Record issues only inside a test's body. An issue that the run's teardown or a shared fixture build records counts against no test or against the wrong one (see [Issues Outside a Test](../../Scripts/integration-tests/README.md#issues-outside-a-test)).

To add a provider, add a case to `IntegrationProvider` and create its providers in `IntegrationProvider+Factory.swift`. Read its secrets through `IntegrationTestSecrets`, add them to the sample above, and add each to the `env` of the step in `.github/workflows/build.yml` that writes the secrets file, with the prefix `SECRET_`. A provider whose server CI starts itself (SMB) needs none there.

## Retries

An attempt that fails with a transient error is retried in-process with a new context, at most twice. An error is transient if a second attempt is expected to pass, e.g. a lost connection, an HTTP 429 or 5xx, or an eventually consistent provider that didn't catch up in time. `isTransientIntegrationError(_:)` decides. Each retry is logged as `[integration-retry]`. Any other error fails the test without a retry.

An attempt runs while it holds one of its provider's few permits (`IntegrationProvider.concurrencyLimit`), so the account isn't overloaded. It fails once it has held the permit for 5 minutes, and it is left running, because a running request doesn't respond to cancellation.

`Scripts/run-integration-tests.sh` re-runs the failed tests once against the same build. See [its README](../../Scripts/integration-tests/README.md) for how it selects the re-runs and reports the results.

## Remote Folders

Each run works in `/iOS-IntegrationTests-<timestamp>-<runID>` on each provider and deletes it at the end. A root of its own per run avoids the eventual consistency races on S3 and pCloud, where deleting a path and immediately recreating it can fail. A run that is killed can't delete its root, so each run starts by deleting such folders that are older than 24 hours.
