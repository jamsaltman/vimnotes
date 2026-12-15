#!/bin/bash
# Build a self-contained app for the Mac doing the build.
set -euo pipefail
cd "$(dirname "$0")/.."
root=$PWD

if [[ $# -gt 1 || ( $# -eq 1 && $1 != --runtime-only ) ]]; then
  echo "Usage: scripts/build-app.sh [--runtime-only]" >&2
  exit 2
fi

version=v0.12.6
arch=$(uname -m)
case "$arch" in
  arm64) digest=1dbd148222b051ba6c307c4d17a318ed083df018a4f6a5a0ce46955ffc9ab87b ;;
  x86_64) digest=481424f1dbc85f637d57e47d27d042aa9c883e5a4fe9ee64fc4ee9573b221998 ;;
  *) echo "Unsupported architecture: $arch" >&2; exit 1 ;;
esac

cache="$root/.build/vendor"
prefix="$cache/nvim-$version-macos-$arch"
archive="$prefix.tar.gz"
mkdir -p "$cache"
# Sign outside File Provider folders, which may attach Finder metadata to bundles.
scratch=$(mktemp -d "${TMPDIR:-/tmp}/vimnotes-build.XXXXXX")
trap 'rm -rf "$scratch"' EXIT

verify_archive() {
  local actual
  actual=$(shasum -a 256 "$1")
  [[ ${actual%% *} == "$digest" ]] || { echo "Neovim checksum mismatch: $1" >&2; return 1; }
}

if [[ ! -f "$archive" ]]; then
  url="https://github.com/neovim/neovim/releases/download/$version/nvim-macos-$arch.tar.gz"
  curl --fail --location --proto '=https' --retry 2 "$url" --output "$scratch/nvim.tar.gz"
  verify_archive "$scratch/nvim.tar.gz"
  mv "$scratch/nvim.tar.gz" "$archive"
else
  verify_archive "$archive"
fi

if [[ ! -x "$prefix/bin/nvim" ]]; then
  mkdir "$scratch/prefix"
  tar -xzf "$archive" --strip-components 1 -C "$scratch/prefix"
  mv "$scratch/prefix" "$prefix"
fi
if [[ ${1:-} == --runtime-only ]]; then
  echo "$prefix/bin/nvim"
  exit 0
fi

# Keep module caches local so the build works in a restricted workspace.
export CLANG_MODULE_CACHE_PATH="$root/.build/ModuleCache"
swift_flags=(--scratch-path "${VIMNOTES_BUILD_PATH:-$root/.build}" --cache-path "$root/.build/swiftpm-cache" --manifest-cache local --disable-sandbox -debug-info-format none -c release)
swift build "${swift_flags[@]}" --product Vimnotes
bin_path=$(swift build "${swift_flags[@]}" --show-bin-path)

app="$scratch/Vimnotes Margins.app"
contents="$app/Contents"
resources="$contents/Resources"
mkdir -p "$contents/MacOS" "$resources/Neovim"
cp -X "$bin_path/Vimnotes" "$contents/MacOS/Vimnotes"
cp -X packaging/Info.plist "$contents/Info.plist"
cp -X packaging/Neovim-LICENSE.txt packaging/Vimnotes.icns Sources/Vimnotes/Resources/desk.lua Sources/Vimnotes/Resources/NightService.png "$resources/"
# Extract the complete, checksum-verified distribution, including its parsers.
tar -xzf "$archive" --strip-components 1 -C "$resources/Neovim"

codesign --force --sign - "$resources/Neovim/bin/nvim"
find "$resources/Neovim/lib" -name '*.so' -exec codesign --force --sign - '{}' \;
codesign --force --sign - "$app"
codesign --verify --deep --strict "$app"
plutil -lint "$contents/Info.plist"

# Keep the previous app available until the replacement has passed all checks.
mkdir -p "$root/dist"
install_stage=$(mktemp -d "$root/dist/.install.XXXXXX")
trap 'rm -rf "$scratch" "$install_stage"' EXIT
ditto --noextattr --norsrc "$app" "$install_stage/Vimnotes Margins.app"
codesign --verify --deep "$install_stage/Vimnotes Margins.app"
if [[ -d "$root/dist/Vimnotes Margins.app" ]]; then
  mv "$root/dist/Vimnotes Margins.app" "$install_stage/previous.app"
fi
if ! mv "$install_stage/Vimnotes Margins.app" "$root/dist/Vimnotes Margins.app"; then
  if [[ -d "$install_stage/previous.app" ]]; then mv "$install_stage/previous.app" "$root/dist/Vimnotes Margins.app"; fi
  exit 1
fi
codesign --verify --deep "$root/dist/Vimnotes Margins.app"
echo "$root/dist/Vimnotes Margins.app"
