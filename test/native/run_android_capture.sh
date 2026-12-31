#!/usr/bin/env bash
# Default: run against liveDebug classes. --source: compile pure Kotlin from source.
set -euo pipefail
cd "$(dirname "$0")/../.."
classes=build/app/tmp/kotlin-classes/liveDebug
gradle_home=${GRADLE_USER_HOME:-"$HOME/.gradle"}
lib=${GRADLE_LIB:-$(find "$gradle_home/wrapper/dists" -type d -path '*/gradle-8.14/lib' -print -quit)}
json=${JSON_JAR:-$(find "$gradle_home/caches/modules-2/files-2.1/org.json/json" -name 'json-*.jar' -print -quit)}
if [[ -z "$lib" || ! -d "$lib" || ! -f "$json" ]]; then
  echo 'Install Gradle 8.14. Set JSON_JAR to an org.json JVM jar if missing from Gradle.' >&2
  exit 1
fi
dest=$(mktemp -d)
trap 'rm -rf "$dest"' EXIT
stdlib=("$lib"/kotlin-stdlib-[0-9]*.jar)
cp="$classes:${stdlib[0]}:$json:$dest"
if [[ "${1:-}" == "--source" ]]; then
  src=android/app/src/main/kotlin/com/cognitrack/cognitrack_mobile
  classes="$dest"
  cp="${stdlib[0]}:$json:$dest"
  java -cp "$lib/*" org.jetbrains.kotlin.cli.jvm.K2JVMCompiler \
    -no-stdlib -no-reflect -jvm-target 17 -cp "$cp" -d "$dest" \
    "$src"/{CaptureBoundary,UsageBatch,UsageTimeline,ExcludedPackages,ClockProvenance,AndroidDualSourceCaptureEngine,AndroidCapabilityReport,LiveTransitionWindow}.kt
elif [[ ! -d "$classes" ]]; then
  echo 'Build liveDebug first or use --source.' >&2
  exit 1
fi
javac -cp "$cp" -d "$dest" test/native/CaptureBoundarySmoke.java
java -cp "$cp" CaptureBoundarySmoke
java -cp "$lib/*" org.jetbrains.kotlin.cli.jvm.K2JVMCompiler \
  -no-stdlib -no-reflect -Xfriend-paths="$classes" -cp "$cp" -d "$dest" test/native/*.kt
for suite in UsageTimelineSmokeKt UsageBatchSmokeKt ClockProvenanceSmokeKt DualSourceCaptureSmokeKt LiveTransitionSmokeKt; do
  java -cp "$cp" "com.cognitrack.cognitrack_mobile.$suite"
done
