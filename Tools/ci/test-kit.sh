#!/bin/bash
# Builds the engine package and runs one or more test suites on the Mac's own GPU.
# usage: test-kit.sh Suite[/Class] ...
set -uo pipefail
mkdir -p out/files
export TEST_RUNNER_FLUX_OUT="$PWD/out/files"

ONLY=()
for s in "$@"; do ONLY+=("-only-testing:$s"); done

cd FluxoraKit
START=$(date +%s)
xcodebuild test -scheme FluxoraKit-Package -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath ../build/dd "${ONLY[@]}" -parallel-testing-enabled NO -configuration Release ENABLE_TESTABILITY=YES \
  -test-timeouts-enabled YES -default-test-execution-time-allowance 420 -maximum-test-execution-time-allowance 600 \
  CODE_SIGNING_ALLOWED=NO COMPILER_INDEX_STORE_ENABLE=NO > ../out/full.log 2>&1
STATUS=$?
cd ..

{
  echo "suites: $*  exit: $STATUS  seconds: $(( $(date +%s) - START ))"
  # Paths are shortened, and at most two messages are kept for each source line.
  grep -E "(error|fatal error):|\.metal:[0-9]+:[0-9]+: warning" out/full.log | sed -E "s#$PWD/##; s#FluxoraKit/(Sources|Tests)/##" \
    | sort -u | awk '{ split($0, a, ": error"); if (n[a[1]]++ < 2) print substr($0, 1, 420) }' | head -90
  echo "--- tests"
  grep -E "^Test Case .*failed|Executed [0-9]+ tests|^METRIC|Fatal error|\*\* " out/full.log | sed -E 's/^Test Case //' | sort -u | tail -120
} > out/summary.txt
tail -c 300000 out/full.log > out/tail.log && rm out/full.log
cat out/summary.txt
exit $STATUS
