# Development

How to set up, check and test a change to this library. For how to report a bug, ask a question or contribute, see the [contribution guide](https://github.com/cryptomator/.github/blob/main/CONTRIBUTING.md).

## Code Style

This project uses [SwiftFormat](https://github.com/nicklockwood/SwiftFormat) and [SwiftLint](https://github.com/realm/SwiftLint) to enforce code style and conventions. Install these tools if you haven't already. CI uses the versions pinned in `.github/workflows/build.yml`, so raise them there when a newer local version formats differently.

Please make sure that your code is correctly formatted and passes linter validations. The easiest way to do that is to set up a pre-commit hook. Create a file at `.git/hooks/pre-commit` with this content:

```sh
./Scripts/process.sh --staged
exit $?
```

And make your pre-commit hook executable:

```sh
chmod +x .git/hooks/pre-commit
```

## Compiler Warnings

CI fails on any compiler warning in the package's own targets, deprecations included, so use a `// TODO:` comment instead of `#warning`. To check a change the same way locally, run:

```sh
CLOUD_ACCESS_WARNINGS_AS_ERRORS=1 xcodebuild build-for-testing -scheme CryptomatorCloudAccess-Package -destination 'name=iPhone 18 Pro' -derivedDataPath ~/Library/Developer/Xcode/DerivedData/strict-cloud-access-swift
```

Build in that folder (about 1.5 GB) only with the variable set, because an incremental build doesn't recompile when the variable changes. If it was ever built without the variable, add `clean` once. Set the variable on that command only, not exported for the shell, because an app you build from the same shell would otherwise compile this package with warnings as errors too.

## Unit Tests

The package is iOS-only, so `swift test` doesn't work. Run the unit tests on a simulator, and select them with `-only-testing`, because the scheme also holds the integration tests, which run against the live cloud services:

```sh
xcodebuild test -scheme CryptomatorCloudAccess-Package -destination 'name=iPhone 18 Pro' -only-testing:CryptomatorCloudAccessTests -collect-test-diagnostics never -test-timeouts-enabled YES
```

`-collect-test-diagnostics never` keeps a failed run from collecting simulator diagnostics for minutes.

To repeat tests quickly, run the built tests from their `.xctestrun` file on a simulator that is already booted, because a run otherwise boots the simulator and shuts it down again. Boot it once:

```sh
xcrun simctl bootstatus 'iPhone 18 Pro' -b
```

After each change, build with `xcodebuild build-for-testing -scheme CryptomatorCloudAccess-Package -destination 'name=iPhone 18 Pro'`, then run the tests. This form keeps the thousands of lines that `xcodebuild` prints in a log file and shows only the exit code, the summary and the failures:

```sh
results=$(mktemp -d)
xctestrun=$(ls -t ~/Library/Developer/Xcode/DerivedData/cloud-access-swift-*/Build/Products/*.xctestrun | head -n 1)
xcodebuild test-without-building -xctestrun "$xctestrun" -destination 'name=iPhone 18 Pro' -only-testing:CryptomatorCloudAccessTests -collect-test-diagnostics never -test-timeouts-enabled YES -resultBundlePath "$results/tests.xcresult" > "$results/tests.log" 2>&1
echo "exit code $?, log and result bundle in $results"
grep -E '^(✘|\*\*)|error: |Test run with' "$results/tests.log"
/usr/bin/python3 -I Scripts/print-test-failures.py "$results/tests.xcresult"
```

The recipe takes the most recently built `.xctestrun` file of any checkout whose folder is named `cloud-access-swift`. Build right before you run it, and change the path if your checkout's folder has another name. The file holds the integration tests too, so never leave out `-only-testing`. When you are done, look up the simulator's UDID with `xcrun simctl list devices booted` and shut it down with `xcrun simctl shutdown <UDID>`.

## Integration Tests

The integration tests run against the live cloud services. See [their README](../Tests/CryptomatorCloudAccessIntegrationTests/README.md) for how to run and write them.
