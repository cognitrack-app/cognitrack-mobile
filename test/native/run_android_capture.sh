#!/usr/bin/env bash
# Run after building the liveDebug APK. Tests use the classes compiled for the app.
set -euo pipefail
cd "$(dirname "$0")/../.."
classes=build/app/tmp/kotlin-classes/liveDebug
gradle_home=${GRADLE_USER_HOME:-"$HOME/.gradle"}
lib=$(find "$gradle_home/wrapper/dists" -type d -path '*/gradle-8.14/lib' -print -quit)
json=${JSON_JAR:-$(find "$gradle_home/caches/modules-2/files-2.1/org.json/json" -name 'json-*.jar' -print -quit)}
if [[ ! -d "$classes" || -z "$lib" || ! -f "$json" ]]; then
  echo 'Build liveDebug first. Set JSON_JAR to an org.json JVM jar if missing from Gradle.' >&2
  exit 1
fi
dest=$(mktemp -d)
trap 'rm -rf "$dest"' EXIT
stdlib=("$lib"/kotlin-stdlib-[0-9]*.jar)
cp="$classes:${stdlib[0]}:$json:$dest"
javac -cp "$cp" -d "$dest" test/native/CaptureBoundarySmoke.java
java -cp "$cp" CaptureBoundarySmoke
java -cp "$lib/*" org.jetbrains.kotlin.cli.jvm.K2JVMCompiler \
  -no-stdlib -no-reflect -cp "$cp" -d "$dest" test/native/*.kt
for suite in UsageTimelineSmokeKt UsageBatchSmokeKt ClockProvenanceSmokeKt; do
  java -cp "$cp" "com.cognitrack.cognitrack_mobile.$suite"
done
