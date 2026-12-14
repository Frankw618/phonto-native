#!/usr/bin/env bash
# Internal helper build, not a separate end-user product.
set -Eeuo pipefail
if [[ "${1:-}" == --help ]]; then echo 'Internal build: ./script/build_core.sh'; exit 0; fi
[[ $# == 0 ]] || { echo 'No options expected' >&2; exit 2; }
source "$(dirname "$0")/lib/common.sh"
cd "$PHONTO_ROOT"
phonto_require_rust
phonto_require_idle
mkdir -p dist
host_triple="$(rustc -vV | awk '/^host: / {print $2}')"
[[ "$host_triple" == *-apple-darwin ]] || { echo 'A native macOS Rust toolchain is required' >&2; exit 1; }
# Preserve explicit caller flags, then remap source paths in panic locations.
phonto_encoded_flags="${CARGO_ENCODED_RUSTFLAGS-}"
if [[ -z "${CARGO_ENCODED_RUSTFLAGS+x}" && -n "${RUSTFLAGS:-}" ]]; then
  read -r -a phonto_rust_flags <<< "$RUSTFLAGS"
  for phonto_flag in "${phonto_rust_flags[@]}"; do
    phonto_encoded_flags+="${phonto_encoded_flags:+$'\x1f'}$phonto_flag"
  done
fi
export CARGO_ENCODED_RUSTFLAGS="${phonto_encoded_flags}${phonto_encoded_flags:+$'\x1f'}--remap-path-prefix=$PHONTO_ROOT=/src/phonto-native"
cargo build --release --frozen --offline --target "$host_triple" --target-dir target
binary="$PHONTO_ROOT/target/$host_triple/release/phonto"
"$binary" --version
for command in activate-lockscreen-wallpaper maintain-lockscreen-resources upgrade-lockscreen-catalog list-lockscreen-wallpapers probe-lockscreen-video install-live-lockscreen remove-lockscreen-wallpaper rename-lockscreen-wallpaper reorder-lockscreen-wallpapers restore-lockscreen-backup adopt-lockscreen-ownership cleanup-lockscreen-backups uninstall-lockscreen-wallpapers finalize-uninstall-state diagnose-lockscreen-video analyze-lockscreen-loop check-lockscreen-video; do
  "$binary" "$command" --help >/dev/null
done
stage="$PHONTO_ROOT/dist/.phonto-$$"
trap 'rm -f "$stage"' EXIT
cp "$binary" "$stage"
chmod 755 "$stage"
mv -f "$stage" "$PHONTO_ROOT/dist/phonto"
echo 'Built bundled native wallpaper core'
