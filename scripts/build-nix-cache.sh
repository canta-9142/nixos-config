set -euo pipefail

# shellcheck source=scripts/ci-trace.sh
source "$(dirname "${BASH_SOURCE[0]}")/ci-trace.sh"
# shellcheck source=scripts/verify-nix-cache.sh
source "$(dirname "${BASH_SOURCE[0]}")/verify-nix-cache.sh"

test "$(git rev-parse HEAD)" = "$EXPECTED_COMMIT"
ci_trace nix 'nix flake check' nix flake check --accept-flake-config --no-update-lock-file \
  --max-jobs 1 --cores 15
mapfile -t targets < scripts/nix-cache-targets
ci_trace nix 'nix build' nix build --accept-flake-config --no-update-lock-file \
  --max-jobs 1 --cores 15 --json --out-link result \
  "${targets[@]}" > "$RUNNER_TEMP/cache-build-results.json"
nix shell --inputs-from . nixpkgs#jq -c jq -er \
  '[.[].outputs[]] | unique | .[]' "$RUNNER_TEMP/cache-build-results.json" \
  > "$RUNNER_TEMP/cache-paths"

test -s "$RUNNER_TEMP/cache-paths"
devshell_dir=$(mktemp -d "$RUNNER_TEMP/laptop-devshell.XXXXXX")
trap 'find "$devshell_dir" -maxdepth 1 -type l -delete; rmdir -- "$devshell_dir"' EXIT
ci_trace nix 'nix print-dev-env' nix print-dev-env --accept-flake-config --no-update-lock-file \
  --max-jobs 1 --cores 15 --profile "$devshell_dir/profile" \
  .#devShells.x86_64-linux.default >/dev/null
readlink -e -- "$devshell_dir/profile" >> "$RUNNER_TEMP/cache-paths"
mapfile -t paths < "$RUNNER_TEMP/cache-paths"
ci_trace step 'Publish signed closures' /run/wrappers/bin/sudo -n /run/current-system/sw/bin/nix-cache-publish \
  --group nixos-config "${paths[@]}"
verify_nix_cache modules/system/nix/cache.pub "${paths[@]}"
