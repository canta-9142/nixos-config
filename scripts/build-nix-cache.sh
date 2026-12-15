set -euo pipefail

# shellcheck source=scripts/ci-trace.sh
source "$(dirname "${BASH_SOURCE[0]}")/ci-trace.sh"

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
mapfile -t paths < "$RUNNER_TEMP/cache-paths"
ci_trace step 'Publish signed closures' /run/wrappers/bin/sudo -n /run/current-system/sw/bin/nix-cache-publish \
  --group nixos-config "${paths[@]}"
test -s modules/system/nix/cache.pub
ci_trace nix 'nix store verify' nix store verify --no-contents --recursive --sigs-needed 1 \
  --store https://cache.floating-gate.com \
  --option trusted-public-keys "$(cat modules/system/nix/cache.pub)" \
  "${paths[@]}"
