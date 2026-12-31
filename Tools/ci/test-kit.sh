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
  -derivedDataPath ../build/dd "${ONLY[@]}" -parallel-testing-enabled NO \
  CODE_SIGNING_ALLOWED=NO COMPILER_INDEX_STORE_ENABLE=NO > ../out/full.log 2>&1
STATUS=$?
cd ..

{
  echo "suites: $*  exit: $STATUS  seconds: $(( $(date +%s) - START ))"
  grep -E "(error|fatal error):|\.metal:[0-9]+:[0-9]+: (error|warning)" out/full.log | sort -u | head -150
  echo "--- tests"
  grep -E "^Test Case .*(passed|failed)|Executed [0-9]+ tests|^METRIC|Testing failed|\*\* " out/full.log | sed -E 's/^Test Case //' | tail -400
} > out/summary.txt
tail -c 200000 out/full.log > out/tail.log && rm out/full.log
cat out/summary.txt
exit $STATUS
