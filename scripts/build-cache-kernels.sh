# shellcheck shell=bash
build_cache_kernels() {
  local out_link=$1
  shift
  local drvs_file="${out_link}.drvs"
  local -a kernel_targets=() kernel_drvs=()
  local target
  for target in "$@"; do
    [[ $target == .#nixosConfigurations.*.config.system.build.toplevel ]] || continue
    kernel_targets+=("${target%.config.system.build.toplevel}.config.system.build.kernel")
  done

  if (( ${#kernel_targets[@]} > 0 )); then
    # Resolve .drv paths in a short-lived process so the ~5.5 GiB flake
    # evaluation heap is freed before compilation starts.
    ci_trace nix 'Build kernels' nix path-info --accept-flake-config --no-update-lock-file \
      --derivation "${kernel_targets[@]}" > "$drvs_file"
    mapfile -t kernel_drvs < "$drvs_file"
    rm -f -- "$drvs_file"
    if (( ${#kernel_drvs[@]} > 0 )); then
      ci_trace nix 'Build kernels' nix build --accept-flake-config --no-update-lock-file \
        --max-jobs 1 --cores 15 --out-link "$out_link" "${kernel_drvs[@]/%/^*}"
    fi
  fi
}

build_cache_targets() {
  local max_jobs=$1 cores=$2 drvs_file=$3 out_link=$4
  shift 4
  local -a target_drvs=()

  ci_trace nix 'nix build' nix path-info --accept-flake-config --no-update-lock-file \
    --derivation "$@" > "$drvs_file"
  mapfile -t target_drvs < "$drvs_file"
  rm -f -- "$drvs_file"
  if (( ${#target_drvs[@]} == 0 )); then
    echo "No derivations resolved for cache targets." >&2
    return 1
  fi

  ci_trace nix 'nix build' nix build --accept-flake-config --no-update-lock-file \
    --max-jobs "$max_jobs" --cores "$cores" --json --out-link "$out_link" \
    "${target_drvs[@]/%/^*}"
}

check_cache_flake() {
  local max_jobs=$1 cores=$2 out_link=$3
  local names_file="${out_link}.names" drvs_file="${out_link}.drvs"
  local system=${CACHE_CHECK_SYSTEM:-x86_64-linux}
  local -a check_names=() check_targets=() check_drvs=()

  # Pre-build check derivations via .drv paths so QEMU VM tests and builds do
  # not run alongside nix flake check's ~6.3 GiB evaluation heap.
  ci_trace nix 'nix flake check' nix eval --accept-flake-config --no-update-lock-file \
    --raw ".#checks.${system}" \
    --apply 'checks: let names = builtins.attrNames checks; in if names == [] then "" else builtins.concatStringsSep "\n" names + "\n"' \
    > "$names_file"
  if [[ -s $names_file ]]; then
    mapfile -t check_names < "$names_file"
  fi
  rm -f -- "$names_file"

  if (( ${#check_names[@]} > 0 )); then
    check_targets=("${check_names[@]/#/.#checks.${system}.}")
    ci_trace nix 'nix flake check' nix path-info --accept-flake-config --no-update-lock-file \
      --derivation "${check_targets[@]}" > "$drvs_file"
    mapfile -t check_drvs < "$drvs_file"
    rm -f -- "$drvs_file"
    if (( ${#check_drvs[@]} > 0 )); then
      ci_trace nix 'nix flake check' nix build --accept-flake-config --no-update-lock-file \
        --max-jobs "$max_jobs" --cores "$cores" --out-link "$out_link" \
        "${check_drvs[@]/%/^*}"
    fi
  fi

  ci_trace nix 'nix flake check' nix flake check --accept-flake-config --no-update-lock-file \
    --max-jobs "$max_jobs" --cores "$cores"
}
