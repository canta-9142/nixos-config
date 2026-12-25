set -euo pipefail

# shellcheck source=scripts/ci-trace.sh
source "$(dirname "${BASH_SOURCE[0]}")/ci-trace.sh"
# shellcheck source=scripts/build-cache-kernels.sh
source "$(dirname "${BASH_SOURCE[0]}")/build-cache-kernels.sh"
# shellcheck source=scripts/verify-nix-cache.sh
source "$(dirname "${BASH_SOURCE[0]}")/verify-nix-cache.sh"

test "$(git rev-parse HEAD)" = "$EXPECTED_COMMIT"
mapfile -t targets < scripts/nix-cache-targets
build_roots_dir=$(mktemp -d "$RUNNER_TEMP/nix-cache.XXXXXX")
trap 'find "$build_roots_dir" -maxdepth 1 -type l -delete; rmdir -- "$build_roots_dir"' EXIT

build_cache_kernels "$build_roots_dir/kernel" "${targets[@]}"
ci_trace nix 'nix flake check' nix flake check --accept-flake-config --no-update-lock-file \
  --max-jobs 6 --cores 4
ci_trace nix 'nix build' nix build --accept-flake-config --no-update-lock-file \
  --max-jobs 6 --cores 4 --json --out-link result \
  "${targets[@]}" > "$RUNNER_TEMP/cache-build-results.json"
nix shell --inputs-from . nixpkgs#jq -c jq -er \
  '[.[].outputs[]] | unique | .[]' "$RUNNER_TEMP/cache-build-results.json" \
  > "$RUNNER_TEMP/cache-paths"

test -s "$RUNNER_TEMP/cache-paths"
ci_trace nix 'nix print-dev-env' nix print-dev-env --accept-flake-config --no-update-lock-file \
  --max-jobs 6 --cores 4 --profile "$build_roots_dir/profile" \
  .#devShells.x86_64-linux.default >/dev/null
readlink -e -- "$build_roots_dir/profile" >> "$RUNNER_TEMP/cache-paths"
mapfile -t paths < "$RUNNER_TEMP/cache-paths"
ci_trace step 'Publish signed closures' /run/wrappers/bin/sudo -n /run/current-system/sw/bin/nix-cache-publish \
  --group nixos-config "${paths[@]}"
verify_nix_cache modules/system/nix/cache.pub "${paths[@]}"
