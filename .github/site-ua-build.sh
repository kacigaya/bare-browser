#!/usr/bin/env bash
set -euo pipefail

bare="$GITHUB_WORKSPACE/bare"
root="$RUNNER_TEMP/bare-site-ua"
src="$root/chromium/src"
out="$src/out/BareUaTest"
export PATH="$root/depot_tools:$PATH"
export CCACHE_DIR="$RUNNER_TEMP/ccache"
export CCACHE_MAXSIZE=60G
export CCACHE_DEPEND=1
export CCACHE_COMPILERTYPE=clang
export CCACHE_COMPILERCHECK="string:$CHROMIUM_REVISION"
export CCACHE_SLOPPINESS=include_file_mtime,include_file_ctime,time_macros

setup() {
  sudo rm -rf /usr/local/lib/android /usr/share/dotnet /opt/ghc /usr/local/.ghcup
  df -h "$RUNNER_TEMP"
  free -h
  availableBytes=$(df -B1 --output=avail "$RUNNER_TEMP" | tail -1)
  if (( availableBytes < 90000000000 )); then
    echo "::error::Not enough disk: $availableBytes bytes available."
    exit 1
  fi
  sudo apt-get update -q
  sudo apt-get install -qy ccache
  mkdir -p "$src" "$CCACHE_DIR"
  git clone -q --depth=1 https://chromium.googlesource.com/chromium/tools/depot_tools.git "$root/depot_tools"
  "$root/depot_tools/update_depot_tools"
  cat > "$root/chromium/.gclient" <<'CLIENT'
solutions = [{
    "name": "src",
    "url": "https://chromium.googlesource.com/chromium/src.git",
    "managed": False,
    "custom_vars": {"checkout_pgo_profiles": True},
}]
target_os = ["android"]
CLIENT
  cd "$src"
  git init -q
  git remote add origin https://chromium.googlesource.com/chromium/src.git
  for attempt in 1 2 3 4; do
    git -c http.version=HTTP/1.1 fetch -q --depth=1 origin "$CHROMIUM_REVISION" && break
    [ "$attempt" = 4 ] && exit 1
    sleep $(( attempt * 45 + RANDOM % 30 ))
  done
  git checkout -q --detach FETCH_HEAD
  for attempt in 1 2 3 4; do
    gclient sync --no-history --nohooks -j 6 && break
    [ "$attempt" = 4 ] && exit 1
    sleep $(( attempt * 45 + RANDOM % 30 ))
  done
  ./build/install-build-deps.sh --android --no-prompt
  gclient runhooks
  git apply --index "$bare"/patches/*.patch
  cp "$bare/third_party/ublock_origin/uBlockOrigin-1.75.0.crx" chrome/browser/resources/bare/ublock_origin.crx
  mkdir -p "$out"
  awk '/^```gn$/{capture=1; next} capture && /^```$/{exit} capture' "$bare/docs/build-from-source.md" |
    sed -E '/^android_override_version_(code|name)/d; s/"org.barebrowser"/"org.barebrowser.uatest"/' > "$out/args.gn"
  "$bare/tools/version.py" gn arm64 >> "$out/args.gn"
  cat >> "$out/args.gn" <<'ARGS'
use_thin_lto = false
chrome_pgo_phase = 0
clang_use_default_sample_profile = false
use_clang_modules = false
use_siso = false
cc_wrapper = "ccache"
ARGS
  cat "$out/args.gn"
  gn gen "$out"
  df -h "$RUNNER_TEMP"
}

build() {
  timeout -s INT "$1" "$src/third_party/ninja/ninja" -C "$out" "${@:2}"
}

shard() {
  cd "$src"
  "$src/third_party/ninja/ninja" -C "$out" -t inputs chrome_public_apk | grep -E '\.o$' | sort -u > "$root/objects.txt"
  awk -v n="$SHARDS" -v i="$1" 'NR % n == i' "$root/objects.txt" > "$root/shard.txt"
  wc -l "$root/objects.txt" "$root/shard.txt"
  [ -s "$root/shard.txt" ]
  if [ "$1" = 0 ]; then
    grep -E '/(navigation_request|user_agent_utils|request_desktop_site_web_contents_observer_android)\.o$' "$root/objects.txt" > "$root/patched.txt"
    cat "$root/patched.txt"
    build 120m $(cat "$root/patched.txt")
    echo "patched C++ files compile"
  fi
  status=0
  build 270m -k 0 $(cat "$root/shard.txt") || status=$?
  ccache -s
  du -sh "$CCACHE_DIR"
  tar -C "$CCACHE_DIR" -cf "$RUNNER_TEMP/ccache-$1.tar" .
  if [ "$1" = 1 ] && [ "$status" = 0 ]; then
    build 60m chrome/android:chrome_java || status=$?
  fi
  exit "$status"
}

link() {
  sudo fallocate -l 12G /mnt/bare-swap && sudo chmod 600 /mnt/bare-swap && sudo mkswap /mnt/bare-swap && sudo swapon /mnt/bare-swap || true
  for archive in "$RUNNER_TEMP"/caches/*.tar; do
    tar -C "$CCACHE_DIR" -xf "$archive"
    rm "$archive"
  done
  du -sh "$CCACHE_DIR"
  ccache -z
  cd "$src"
  status=0
  build 310m -k 0 chrome_public_apk || status=$?
  ccache -s
  df -h "$RUNNER_TEMP"
  [ "$status" = 0 ] || exit "$status"
  mkdir -p "$RUNNER_TEMP/bare-apk"
  cp "$out/apks/ChromePublic.apk" "$RUNNER_TEMP/bare-apk/Bare-UA-Test-arm64.apk"
  cd "$RUNNER_TEMP/bare-apk"
  sha256sum Bare-UA-Test-arm64.apk | tee SHA256SUMS
}

tests() {
  mkdir -p "$src/bare_tests"
  cat > "$src/bare_tests/BUILD.gn" <<'GN'
import("//testing/test.gni")

test("bare_user_agent_unittests") {
  sources = [ "//components/embedder_support/user_agent_utils_unittest.cc" ]
  deps = [
    "//base",
    "//base/test:run_all_unittests",
    "//base/test:test_support",
    "//build:branding_buildflags",
    "//components/embedder_support",
    "//components/embedder_support:user_agent",
    "//components/version_info",
    "//content/public/common",
    "//net",
    "//testing/gmock",
    "//testing/gtest",
    "//third_party/blink/public/common",
    "//third_party/re2",
    "//ui/base",
  ]
}
GN
  echo 'root_extra_deps = [ "//bare_tests:bare_user_agent_unittests" ]' >> "$out/args.gn"
  cd "$src"
  gn gen "$out"
  for archive in "$RUNNER_TEMP"/caches/*.tar; do
    tar -C "$CCACHE_DIR" -xf "$archive"
    rm "$archive"
  done
  status=0
  build 300m -k 0 bare_user_agent_unittests bare_backup_unittests || status=$?
  mkdir -p "$RUNNER_TEMP/bare-tests"
  find "$out" -name '*unittests*.apk' -size +100k -exec cp {} "$RUNNER_TEMP/bare-tests/" \;
  cp "$out"/bin/run_bare_* "$RUNNER_TEMP/bare-tests/" || true
  ls -la "$RUNNER_TEMP/bare-tests"
  exit "$status"
}

"$@"
