#!/usr/bin/env bash
# Print the Android versionCode for a version X.Y.Z: X*1000000 + Y*10000 + Z.
# It must grow with every release, or Android refuses to update the app.
set -euo pipefail
IFS=. read -r major minor patch <<<"${1:?usage: android-version-code.bash X.Y.Z}"
echo $((major * 1000000 + minor * 10000 + patch))
