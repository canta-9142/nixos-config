set +x
set -euo pipefail

# shellcheck source=/dev/null
source "${CACHE_UPDATE_TRACE_HELPER:-$(dirname "${BASH_SOURCE[0]}")/ci-trace.sh}"
# shellcheck source=/dev/null
source "${CACHE_UPDATE_KERNEL_HELPER:-$(dirname "${BASH_SOURCE[0]}")/build-cache-kernels.sh}"
# shellcheck source=/dev/null
source "${CACHE_UPDATE_VERIFY_HELPER:-$(dirname "${BASH_SOURCE[0]}")/verify-nix-cache.sh}"

: "${CACHE_UPDATE_TOKEN:?Run from the scheduled Actions job}"
: "${CACHE_UPDATE_RUN_URL:?Missing workflow run URL}"
repository=${CACHE_UPDATE_REPOSITORY:-jinji/nixos-config}
public_key_file=${CACHE_UPDATE_PUBLIC_KEY_FILE:-modules/system/nix/cache.pub}
max_jobs=${CACHE_UPDATE_MAX_JOBS:-4}
cores=${CACHE_UPDATE_CORES:-4}
if [[ ! $max_jobs =~ ^[1-9][0-9]*$ ]]; then
  echo "Invalid CACHE_UPDATE_MAX_JOBS; expected a positive integer." >&2
  exit 1
fi
if [[ ! $cores =~ ^[0-9]+$ ]]; then
  echo "Invalid CACHE_UPDATE_CORES; expected a non-negative integer." >&2
  exit 1
fi
if [[ ! $repository =~ ^[A-Za-z0-9][A-Za-z0-9._-]*/[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
  echo "Invalid CACHE_UPDATE_REPOSITORY; expected owner/repository." >&2
  exit 1
fi
group=${repository##*/}
if (( $# == 0 )); then
  targets_file=${CACHE_UPDATE_TARGETS_FILE:-"$(dirname "${BASH_SOURCE[0]}")/nix-cache-targets"}
  mapfile -t targets < "$targets_file"
  if (( ${#targets[@]} == 0 )); then
    echo "The cache target list is empty." >&2
    exit 1
  fi
  set -- "${targets[@]}"
fi
# Only discard changes produced by this job, never pre-existing tracked changes.
git diff --quiet
git diff --cached --quiet
build_roots_dir=$(mktemp -d)
trap 'find "$build_roots_dir" -maxdepth 1 -type l -delete; rmdir -- "$build_roots_dir"' EXIT

for attempt in 1 2 3; do
  echo "Preparing lock update (attempt $attempt/3)"
  git fetch --no-tags origin main
  base=$(git rev-parse FETCH_HEAD)
  git checkout --detach --force "$base"
  declare -A before=()
  for target in "$@"; do
    [[ $target == .#nixosConfigurations.*.config.system.build.toplevel ]] || continue
    if path=$(nix eval --accept-flake-config --no-update-lock-file \
      --raw "${target}.outPath"); then
      before["$target"]=$path
    fi
  done
  ci_trace nix 'nix flake update' nix flake update --accept-flake-config
  if ! git diff --quiet -- flake.lock; then
    git -c user.name=nix-cache-updater \
      -c user.email=nix-cache-updater@floating-gate.com \
      commit -m 'chore: update flake.lock [skip ci]' -- flake.lock
  fi
  candidate=$(git rev-parse HEAD)

  build_cache_kernels "$build_roots_dir/kernel" "$@"
  ci_trace nix 'nix flake check' nix flake check --accept-flake-config --no-update-lock-file \
    --max-jobs "$max_jobs" --cores "$cores"
  ci_trace nix 'nix build' nix build --accept-flake-config --no-update-lock-file \
    --max-jobs "$max_jobs" --cores "$cores" --json --out-link result "$@" > build-results.json
  jq -er '[.[].outputs[]] | unique | .[]' build-results.json > build-paths.txt
  ci_trace nix 'nix print-dev-env' nix print-dev-env --accept-flake-config --no-update-lock-file \
    --max-jobs "$max_jobs" --cores "$cores" --profile "$build_roots_dir/profile" \
    .#devShells.x86_64-linux.default >/dev/null
  readlink -e -- "$build_roots_dir/profile" >> build-paths.txt
  mapfile -t store_paths < build-paths.txt
  ci_trace step 'Publish signed closures' sudo -n /run/current-system/sw/bin/nix-cache-publish --group "$group" "${store_paths[@]}"
  verify_nix_cache "$public_key_file" "${store_paths[@]}"

  if [[ $candidate == "$base" ]]; then
    # Even without a lock change, do not report verification for an outdated tip.
    git fetch --no-tags origin main
    if [[ $(git rev-parse FETCH_HEAD) != "$base" ]]; then
      continue
    fi
  elif ! git push origin "$candidate:refs/heads/main"; then
    git fetch --no-tags origin main
    latest=$(git rev-parse FETCH_HEAD)
    if git merge-base --is-ancestor "$candidate" "$latest"; then
      # The push reached Forgejo but its acknowledgement may have been lost.
      echo "Verified update is already present on origin/main"
    elif [[ $latest != "$base" ]]; then
      echo "main advanced; updating and rebuilding its latest configuration"
      continue
    else
      echo "Push failed without a competing update; leaving main unchanged" >&2
      exit 1
    fi
  fi

  if [[ $candidate == "$base" ]]; then
    echo "flake.lock did not change"
  else
    for target in "$@"; do
      [[ $target == .#nixosConfigurations.*.config.system.build.toplevel ]] || continue
      host=${target#.#nixosConfigurations.}
      printf '\n=== Package changes for %s ===\n' "${host%%.*}"

      if [[ -z ${before[$target]:-} ]]; then
        echo "Package diff unavailable: could not evaluate the previous system output" >&2
      elif ! after=$(nix eval --accept-flake-config --no-update-lock-file \
        --raw "${target}.outPath"); then
        echo "Package diff unavailable: could not evaluate the updated system output" >&2
      elif [[ ${before[$target]} == "$after" ]]; then
        echo "System output did not change"
      elif ! nix store diff-closures --store https://cache.floating-gate.com \
        "${before[$target]}" "$after"; then
        echo "Package diff unavailable: could not compare the closures in the binary cache" >&2
      fi
    done
  fi

  # The scheduled run is attached to its starting SHA. Record success on the
  # actual verified commit too, because [skip ci] suppresses a duplicate build.
  status=$(jq -n --arg url "$CACHE_UPDATE_RUN_URL" \
    '{state: "success", context: "Nix cache / lock update", description: "Closures built, published and verified", target_url: $url}')
  if ! curl --fail --silent --show-error --retry 3 --retry-all-errors \
    --header "Authorization: token $CACHE_UPDATE_TOKEN" \
    --header 'Content-Type: application/json' --data "$status" \
    "https://git.floating-gate.com/api/v1/repos/$repository/statuses/$candidate" \
    --output /dev/null; then
    echo "Cache verified, but commit status reporting failed; check the workflow log" >&2
    exit 1
  fi
  echo "Verified commit: $candidate; outputs: ${store_paths[*]}"
  exit 0
done

echo "main advanced during all three attempts; no update was pushed by this job" >&2
exit 1
