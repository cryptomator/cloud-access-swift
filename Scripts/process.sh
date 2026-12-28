#!/bin/sh
#
# Based on https://merowing.info/2021/01/improve-build-times-by-extracting-3rd-party-tooling-to-processing-script./

cd "$(dirname "$0")/.."

if [[ "$1" == "--staged" ]]; then
  staged_mode=true
  echo "Running in --staged mode"
else
  echo "Running in full mode"
fi

final_status=0

function process_output() {
  printf '\n# Running %s\n' "$1"
  local start=$(date +%s)
  local output
  local exit_status=0
  output=$(eval "$2" 2>&1) || exit_status=$?
  if [[ -z "$output" && "$exit_status" -ne 0 ]]; then
    output="$1 exited with status $exit_status."
  fi
  if [[ ! -z "$output" ]]; then
    printf -- '---\n%s\n---\n' "$output"
    final_status=1
  fi
  local end=$(date +%s)
  printf 'Execution time was %s seconds.\n' "$((end - start))"
}

# Exports the staged contents of the staged Swift files that match the pathspecs to a scratch tree, so that a tool starts once for all of them. The tree keeps the files' repository paths. Prints the tree's path.
function export_staged_swift() {
  local scratch
  scratch=$(mktemp -d "${TMPDIR:-/tmp}/process-staged.XXXXXX") || return 1
  git diff --cached --name-only --diff-filter=ACMR -z -- "$@" | git checkout-index -z --stdin --prefix="$scratch/"
  echo "$scratch"
}

# Formats the staged files one by one only if the scratch tree doesn't pass as a whole, because git-format-staged.py starts several processes per file.
function format_staged_swift() {
  local scratch
  scratch=$(export_staged_swift '*.swift') || return 1
  swiftformat --lint --quiet --cache ignore --config .swiftformat "$scratch" > /dev/null 2>&1 || python3 ./Scripts/git-format-staged.py -f 'swiftformat stdin --stdinpath "{}" --quiet' '*.swift'
  rm -rf "$scratch"
}

# Lints from a scratch tree, because SwiftLint can't be told the path of standard input, which the path-scoped custom rules need.
function lint_staged_swift() {
  local scratch
  # Only the paths of .swiftlint.yml's `included`, because SwiftLint fails with "No lintable files found" when every copied file lies outside them (e.g. Package.swift alone).
  scratch=$(export_staged_swift 'Sources/*.swift' 'Tests/*.swift') || return 1
  if [ -n "$(find "$scratch" -name '*.swift' -print -quit)" ]; then
    # Run from the scratch tree with the configuration copied there, because SwiftLint lints the configuration's own `included` paths instead of a path outside its directory.
    # Without the cache, because it is keyed by path and the scratch tree's path is never used again.
    # A failure status is printed, because the pipe drops it.
    cp .swiftlint.yml "$scratch/" && (cd "$scratch" && swiftlint lint --quiet --no-cache || echo "SwiftLint exited with status $?.") | sed "s|^.*/$(basename "$scratch")/||"
  fi
  rm -rf "$scratch"
}

# Parses the staged contents of the staged workflow files, because GitHub runs none of a workflow's jobs if its file isn't valid YAML and reports that only after the push.
function parse_staged_workflows() {
  git diff --cached --name-only --diff-filter=ACMR -z -- '.github/workflows/*.yml' '.github/workflows/*.yaml' | while IFS= read -r -d '' path; do
    git show ":$path" | ruby -ryaml -e '
      begin
        YAML.parse_stream($stdin.read, filename: ARGV[0])
      rescue Psych::SyntaxError => error
        puts error.message
        puts %q(Put a "run:" command that contains ": " in a "|" block scalar or quote it.) if error.problem == "mapping values are not allowed in this context"
      end
    ' "$path"
  done
}

if [ "$staged_mode" = true ]; then
  process_output "SwiftFormat" "format_staged_swift"
  process_output "SwiftLint" "lint_staged_swift"
  process_output "Workflow YAML parse" "parse_staged_workflows"
  if [[ "$final_status" -gt 0 ]]; then
    printf '\nChanges were made or are required. Please review the output above for further details.\n'
  fi
else
  # With --quiet alone, SwiftFormat names neither the file nor the rule, and without it, even a clean run prints output, which counts as a failure.
  process_output "SwiftFormat" "swiftformat --lint --quiet --reporter github-actions-log ."
  process_output "SwiftLint" "swiftlint --quiet ."
  if [[ "$final_status" -gt 0 ]]; then
    printf '\nChanges are required. Please review the output above for further details.\n'
  fi
fi

exit $final_status
