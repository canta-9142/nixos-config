set -euo pipefail

# shellcheck source=scripts/ci-trace.sh
source "$(dirname "${BASH_SOURCE[0]}")/ci-trace.sh"
# shellcheck source=scripts/build-cache-kernels.sh
source "$(dirname "${BASH_SOURCE[0]}")/build-cache-kernels.sh"
# shellcheck source=scripts/verify-nix-cache.sh
source "$(dirname "${BASH_SOURCE[0]}")/verify-nix-cache.sh"

test "$(git rev-parse HEAD)" = "$EXPECTED_COMMIT"

# Skip superseded push runs so an older commit queued behind update-lock does
# not rebuild or overwrite the latest Cubie cache mirror snapshot.
latest_main_line=$(git ls-remote --exit-code origin refs/heads/main)
latest_main=${latest_main_line%%[[:space:]]*}
if [[ ! $latest_main =~ ^[0-9a-f]{40}$ ]]; then
  echo "Could not resolve origin/main commit." >&2
  exit 1
fi
if [[ $latest_main != "$EXPECTED_COMMIT" ]]; then
  echo "Skipping build and publish: origin/main ($latest_main) has moved past $EXPECTED_COMMIT."
  exit 0
fi

mapfile -t targets < scripts/nix-cache-targets
build_roots_dir=$(mktemp -d "$RUNNER_TEMP/nix-cache.XXXXXX")
trap 'find "$build_roots_dir" -maxdepth 1 \( -type l -o -type f \) -delete; rmdir -- "$build_roots_dir"' EXIT

build_cache_kernels "$build_roots_dir/kernel" "${targets[@]}"
build_cache_targets 2 4 "$build_roots_dir/targets.drvs" result \
  "${targets[@]}" > "$RUNNER_TEMP/cache-build-results.json"
jq -er '[.[].outputs[]] | unique | .[]' "$RUNNER_TEMP/cache-build-results.json" \
  > "$RUNNER_TEMP/cache-paths"

test -s "$RUNNER_TEMP/cache-paths"
ci_trace nix 'nix print-dev-env' nix print-dev-env --accept-flake-config --no-update-lock-file \
  --max-jobs 2 --cores 4 --profile "$build_roots_dir/profile" \
  .#devShells.x86_64-linux.default >/dev/null
readlink -e -- "$build_roots_dir/profile" >> "$RUNNER_TEMP/cache-paths"
check_cache_flake 2 4 "$build_roots_dir/check"
mapfile -t paths < "$RUNNER_TEMP/cache-paths"
ci_trace step 'Publish signed closures' /run/wrappers/bin/sudo -n /run/current-system/sw/bin/nix-cache-publish \
  --group nixos-config "${paths[@]}"
verify_nix_cache modules/system/nix/cache.pub "${paths[@]}"
