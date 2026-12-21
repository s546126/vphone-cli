#!/bin/bash
# Prefetch SwiftPM binary xcframeworks with curl (SwiftPM's downloader can hang in some CI/VM setups)
# and register them in SourcePackages/workspace-state.json so xcodebuild can skip downloading.
set -euo pipefail

repo_root=$(cd "$(dirname "$0")/.." && pwd)
art_root="$repo_root/.build/SourcePackages/artifacts"
ws_path="$repo_root/.build/SourcePackages/workspace-state.json"

export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:$PATH"

fetch_unzip() {
  local pkg="$1" target="$2" url="$3"
  local dir="$art_root/$pkg/$target"
  mkdir -p "$dir"
  if find "$dir" -maxdepth 1 -name '*.xcframework' | grep -q .; then
    return 0
  fi
  local zip="$dir/download.zip"
  curl -fL --retry 3 --connect-timeout 30 -o "$zip" "$url"
  /usr/bin/unzip -q -o "$zip" -d "$dir"
  rm -f "$zip"
}

mkdir -p "$art_root"

fetch_unzip libghostty-spm libghostty \
  "https://github.com/Lakr233/libghostty-spm/releases/download/upstream.3c47ca159368-2/GhosttyKit.xcframework.zip"
fetch_unzip openssl-spm libssl \
  "https://github.com/Lakr233/openssl-spm/releases/download/storage.3.6.2/libssl.xcframework.zip"
fetch_unzip libarchive.xcframework libarchive \
  "https://github.com/Lakr233/libarchive.xcframework/releases/download/upstream.27cbc7827172.2/libarchive.xcframework.zip"

amd_base="https://github.com/Lakr233/AppleMobileDeviceLibrary/releases/download/storage.46A6477C-63BC-448A-8EB1-D7A06EC9407D"
fetch_unzip applemobiledevicelibrary libimobiledevice "$amd_base/libimobiledevice.xcframework.zip"
fetch_unzip applemobiledevicelibrary libimobiledevice_glue "$amd_base/libimobiledevice_glue.xcframework.zip"
fetch_unzip applemobiledevicelibrary libplist "$amd_base/libplist.xcframework.zip"
fetch_unzip applemobiledevicelibrary libtatsu "$amd_base/libtatsu.xcframework.zip"
fetch_unzip applemobiledevicelibrary libusbmuxd "$amd_base/libusbmuxd.xcframework.zip"

if [ ! -f "$ws_path" ]; then
  echo "workspace-state.json missing; run xcodebuild once to fetch source packages first" >&2
  exit 1
fi

# Map package identity + target -> directory under artifacts/
artifact_dir_for() {
  case "$1/$2" in
    libghostty-spm/libghostty) echo "$art_root/libghostty-spm/libghostty" ;;
    openssl-spm/libssl) echo "$art_root/openssl-spm/libssl" ;;
    libarchive.xcframework/libarchive) echo "$art_root/libarchive.xcframework/libarchive" ;;
    applemobiledevicelibrary/libimobiledevice) echo "$art_root/applemobiledevicelibrary/libimobiledevice" ;;
    applemobiledevicelibrary/libimobiledevice_glue) echo "$art_root/applemobiledevicelibrary/libimobiledevice_glue" ;;
    applemobiledevicelibrary/libplist) echo "$art_root/applemobiledevicelibrary/libplist" ;;
    applemobiledevicelibrary/libtatsu) echo "$art_root/applemobiledevicelibrary/libtatsu" ;;
    applemobiledevicelibrary/libusbmuxd) echo "$art_root/applemobiledevicelibrary/libusbmuxd" ;;
    *) return 1 ;;
  esac
}

targets=(
  libghostty-spm/libghostty
  openssl-spm/libssl
  libarchive.xcframework/libarchive
  applemobiledevicelibrary/libimobiledevice
  applemobiledevicelibrary/libimobiledevice_glue
  applemobiledevicelibrary/libplist
  applemobiledevicelibrary/libtatsu
  applemobiledevicelibrary/libusbmuxd
)

tmp_json=$(mktemp)
for entry in "${targets[@]}"; do
  identity=${entry%%/*}
  target=${entry#*/}
  dir=$(artifact_dir_for "$identity" "$target")
  fw=$(find "$dir" -maxdepth 1 -name '*.xcframework' -print | head -1)
  if [ -z "$fw" ]; then
    echo "no xcframework in $dir" >&2
    exit 1
  fi
  pkg_ref=$(jq -c --arg id "$identity" \
    '.object.dependencies[] | select(.packageRef.identity == $id) | .packageRef' "$ws_path")
  if [ -z "$pkg_ref" ]; then
    echo "no packageRef for $identity" >&2
    exit 1
  fi
  jq -n --argjson pkg "$pkg_ref" --arg target "$target" --arg path "$fw" \
    '{packageRef:$pkg,targetName:$target,path:$path}' >>"$tmp_json"
done

artifacts=$(jq -s '.' "$tmp_json")
rm -f "$tmp_json"

jq --argjson artifacts "$artifacts" '.object.artifacts = $artifacts' "$ws_path" >"$ws_path.new"
mv "$ws_path.new" "$ws_path"
echo "Registered $(echo "$artifacts" | jq 'length') binary artifacts in workspace-state.json"