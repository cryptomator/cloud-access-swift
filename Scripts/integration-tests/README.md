# Integration Test Runner

`Scripts/run-integration-tests.sh` runs the [integration tests](../../Tests/CryptomatorCloudAccessIntegrationTests/README.md) of an existing `build-for-testing` build. It runs them in one parallel main pass, then re-runs the failed ones once. It judges each (test, backend) pair on its own. The script's header lists its options and environment variables, e.g. `BACKENDS` and `DERIVED_DATA_PATH`, which must match the build's DerivedData.

## Re-runs

The re-run runs every failed test on every backend that a test failed on, so a test can also run on a backend it didn't fail on. A failed provider-specific test adds all backends of its provider. A failed test of no backend, e.g. a `Runner` test, adds the main pass's whole filter, which selects all backends after an unfiltered main pass. The run passes only if each failed pair passed on the re-run, so the extra runs don't count.

The pairs that still fail go to `integration-output/still-failing.txt`. `--only <file>` runs just the pairs of such a file, so a local re-check doesn't repeat the tests that passed. In CI, every later attempt of a workflow run does this with the previous attempt's file, and its main pass then counts every pair it runs. If the previous attempt didn't finish its main pass, the later attempt runs everything.

## Issues Outside a Test

The script reads a pass's results per test case, so an issue recorded outside a test's body counts against no test or against an unrelated one.

An issue that the run's teardown records belongs to the root suite `IntegrationTests`, not to a test case. If no pair failed, the pass then counts as incomplete, and the run fails without naming a test. If another pair failed, the issue stays hidden. The teardown therefore prints its failures as `[integration-cleanup]` instead of recording them. Those lines reach the console of `xcodebuild` but not the result bundle. CI pipes that console through `xcbeautify`, which drops them, so a CI log doesn't show a failed cleanup.

An issue recorded in a shared fixture build, e.g. a failed removal of its temporary folder, lands on the test that triggered the build. In the re-run, a different test can trigger the build, so the failed pair can pass and the run can end green.

## Summary

The summary lists the pairs that passed only on the re-run, those still failing, the in-process retries, and why a pass didn't complete. It goes to the log and to the job summary, and both are public. `failure_reason.py` therefore reduces each failure message to a part that can't hold credentials, e.g. an error's domain and code. A local run shows the full message in its result bundle.

## Modules and Tests

- `pairs.py` owns which results count as passed and the line formats that the steps hand to each other.
- `selection.py` turns a list of pairs into the re-run's filter and `-only-testing` arguments.
- `parse_pass.py` reads a pass's result bundle, `retry_log.py` reads the `[integration-retry]` lines that `IntegrationTestRunner.swift` prints, and `summary.py` writes the summary.

A change to a pass/fail, selection or redaction rule needs a test in `tests/` that fails when the rule breaks. The Python must stay Python 3.9, the version of `/usr/bin/python3`. `test_run_integration_tests.py` runs the script with stubs for `xcodebuild` and `xcrun`, and the other tests import the modules directly, so none needs a build. Run them from the repository root with `python3 -I -m unittest discover -s Scripts/integration-tests/tests`. To check the script against a real build without credentials, run it with `BACKENDS=localfilesystem`.
