# Development

How to set up, check and test a change to this library. For how to report a bug, ask a question or contribute, see the [contribution guide](https://github.com/cryptomator/.github/blob/main/CONTRIBUTING.md).

## Code Style

This project uses [SwiftFormat](https://github.com/nicklockwood/SwiftFormat) and [SwiftLint](https://github.com/realm/SwiftLint) to enforce code style and conventions. Install these tools if you haven't already.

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
CLOUD_ACCESS_WARNINGS_AS_ERRORS=1 xcodebuild clean build-for-testing -scheme CryptomatorCloudAccess-Package -destination 'name=iPhone 18 Pro'
```

Keep `clean`, because an incremental build doesn't recompile when the variable changes. Set the variable on that command only, not exported for the shell, because an app you build from the same shell would otherwise compile this package with warnings as errors too.

## Unit Tests

The package is iOS-only, so `swift test` doesn't work. Run the unit tests on a simulator, and select them with `-only-testing`, because the scheme also holds the integration tests, which run against the live cloud services:

```sh
xcodebuild test -scheme CryptomatorCloudAccess-Package -destination 'name=iPhone 18 Pro' -only-testing:CryptomatorCloudAccessTests
```

## Integration Tests

The integration tests run against the live cloud services. See [their README](../Tests/CryptomatorCloudAccessIntegrationTests/README.md) for how to run and write them.
