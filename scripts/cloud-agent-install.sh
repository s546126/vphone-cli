#!/bin/bash
# Cloud Agent bootstrap: SwiftPM binary prefetch, optional source build, release fallback, PATH symlinks.
set -euo pipefail

repo_root=$(cd "$(dirname "$0")/.." && pwd)
cd "$repo_root"

export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode-27.2.app/Contents/Developer}"
export PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:$PATH"

mkdir -p .build/release "$HOME/.local/bin"

debug_bundle=".build/XcodeBundle/Build/Products/Debug/VPhone.bundle"
release_bundle=""

prefetch_spm() {
  bash "$repo_root/scripts/cloud-agent-prefetch-spm-artifacts.sh"
}

bootstrap_spm_graph() {
  local spm_dir ws
  spm_dir="$repo_root/.build/SourcePackages"
  ws="$spm_dir/workspace-state.json"
  mkdir -p "$spm_dir"
  if [ -f "$ws" ]; then
    return 0
  fi
  # Check out source packages only; binary artifacts are prefetched separately.
  xcodebuild -workspace VPhone.xcworkspace -scheme VPhone \
    -clonedSourcePackagesDirPath "$spm_dir" \
    -onlyUsePackageVersionsFromResolvedFile \
    -resolvePackageDependencies >"$repo_root/.build/spm-bootstrap.log" 2>&1 &
  local rid=$!
  local waited=0
  while kill -0 "$rid" 2>/dev/null && [ "$waited" -lt 300 ]; do
  sleep 5
  waited=$((waited + 5))
  if [ -f "$ws" ]; then
    break
  fi
  done
  kill "$rid" 2>/dev/null || true
  wait "$rid" 2>/dev/null || true
}

try_source_build() {
  if [ "${CLOUD_AGENT_VPHONE_SKIP_SOURCE_BUILD:-}" = 1 ]; then
    return 1
  fi
  local jobs spm_dir log bpid watch
  jobs=6
  if command -v sysctl >/dev/null; then
    ncpu=$(sysctl -n hw.ncpu)
    if [ "$ncpu" -gt 8 ]; then jobs=8
    elif [ "$ncpu" -lt 4 ]; then jobs=4
    else jobs="$ncpu"
    fi
  fi
  spm_dir="$repo_root/.build/SourcePackages"
  mkdir -p "$spm_dir"
  log="$repo_root/.build/xcodebuild-install.log"

  if [ -x "$debug_bundle/Contents/MacOS/vphone-cli" ]; then
    return 0
  fi

  prefetch_spm

  xcodebuild -workspace VPhone.xcworkspace -scheme VPhone \
    -configuration Debug -destination 'platform=macOS,arch=arm64' \
    -derivedDataPath .build/XcodeBundle \
    -clonedSourcePackagesDirPath "$spm_dir" \
    -onlyUsePackageVersionsFromResolvedFile \
    -disableAutomaticPackageResolution \
    -skipPackageUpdates \
    -jobs "$jobs" \
    VPHONE_CLONED_SOURCE_PACKAGES_PATH="$spm_dir" \
    VPHONE_XCODE_JOBS="$jobs" \
    build >"$log" 2>&1 &
  bpid=$!

  watch=$bpid
  (
    while kill -0 "$watch" 2>/dev/null; do
      n=$(jq -r '.object.artifacts | length' "$spm_dir/workspace-state.json" 2>/dev/null || echo 0)
      if [ "$n" = "0" ]; then
        bash "$repo_root/scripts/cloud-agent-prefetch-spm-artifacts.sh" >/dev/null 2>&1 || true
      fi
      sleep 3
    done
  ) &

  # Give source builds up to 50 minutes; Cloud builds often need the full window.
  for _ in $(seq 1 100); do
    if ! kill -0 "$bpid" 2>/dev/null; then
      break
    fi
    if [ -x "$debug_bundle/Contents/MacOS/vphone-cli" ]; then
      kill "$bpid" 2>/dev/null || true
      wait "$bpid" 2>/dev/null || true
      return 0
    fi
    if grep -q "BUILD SUCCEEDED" "$log" 2>/dev/null; then
      kill "$bpid" 2>/dev/null || true
      wait "$bpid" 2>/dev/null || true
      return 0
    fi
    if grep -q "BUILD FAILED" "$log" 2>/dev/null; then
      kill "$bpid" 2>/dev/null || true
      wait "$bpid" 2>/dev/null || true
      return 1
    fi
    sleep 30
  done
  kill "$bpid" 2>/dev/null || true
  wait "$bpid" 2>/dev/null || true
  return 1
}

install_release_bundle() {
  local tag pattern zipdir
  release_bundle=""
  if [ -x "$debug_bundle/Contents/MacOS/vphone-cli" ]; then
    return 0
  fi
  tag=$(gh release list -R Lakr233/vphone-cli --limit 1 --json tagName -q '.[0].tagName')
  pattern="VPhone-${tag}.zip"
  zipdir="$repo_root/.build/release"
  gh release download "$tag" -R Lakr233/vphone-cli --pattern "$pattern" --dir "$zipdir" --clobber
  /usr/bin/unzip -q -o "$zipdir/$pattern" -d "$zipdir"
  release_bundle="$zipdir/VPhone.bundle"
  test -x "$release_bundle/Contents/MacOS/vphone-cli"
}

link_cli() {
  local bundle_macos
  if [ -x "$debug_bundle/Contents/MacOS/vphone-cli" ]; then
    bundle_macos="$debug_bundle/Contents/MacOS"
  else
    bundle_macos="${release_bundle}/Contents/MacOS"
  fi
  ln -sf "$bundle_macos/vphone-cli" "$HOME/.local/bin/vphone-cli"
  ln -sf "$bundle_macos/vphone-hv" "$HOME/.local/bin/vphone-hv"
  vphone-cli --help >/dev/null
  local bundle_root
  bundle_root=$(cd "$(dirname "$bundle_macos")/.." && pwd)
  zsh "$repo_root/VPhoneExecutable/VPhoneVirtualization/Build/ValidateBundle.sh" \
    "$bundle_root" 2>&1 | tail -1
}

install_launchpad_app() {
  if [ "${CLOUD_AGENT_VPHONE_SKIP_LAUNCHPAD:-}" = 1 ]; then
    return 0
  fi
  local tag zip pattern zipdir tmpdir app_path lsregister
  app_path="/Applications/vphone-launchpad.app"
  if [ -x "$app_path/Contents/MacOS/vphone-launchpad" ]; then
  if codesign -vv --deep --strict "$app_path" >/dev/null 2>&1; then
    return 0
  fi
  fi
  tag=$(gh release list -R Lakr233/vphone-cli --limit 1 --json tagName -q '.[0].tagName')
  pattern="vphone-launchpad-${tag}-notarized.zip"
  zipdir="$repo_root/.build/release"
  gh release download "$tag" -R Lakr233/vphone-cli --pattern "$pattern" --dir "$zipdir" --clobber
  rm -rf "$app_path"
  tmpdir=$(mktemp -d)
  export COPYFILE_DISABLE=1
  ditto -xk "$zipdir/$pattern" "$tmpdir"
  ditto "$tmpdir/vphone-launchpad.app" "$app_path"
  rm -rf "$tmpdir"
  codesign -vv --deep --strict "$app_path"
  lsregister="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
  if [ -x "$lsregister" ]; then
    "$lsregister" -f -R -trusted "$app_path"
  fi
  mkdir -p "$HOME/.local/bin"
  ln -sf "$app_path/Contents/MacOS/vphone-launchpad-cli" "$HOME/.local/bin/vphone-launchpad-cli"
}

bootstrap_spm_graph
try_source_build || true
install_release_bundle
link_cli
install_launchpad_app