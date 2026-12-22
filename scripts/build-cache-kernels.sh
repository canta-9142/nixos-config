# shellcheck shell=bash
build_cache_kernels() {
  local out_link=$1
  shift
  local -a kernel_targets=()
  local target
  for target in "$@"; do
    [[ $target == .#nixosConfigurations.*.config.system.build.toplevel ]] || continue
    kernel_targets+=("${target%.config.system.build.toplevel}.config.system.build.kernel^*")
  done

  if (( ${#kernel_targets[@]} > 0 )); then
    ci_trace nix 'Build kernels' nix build --accept-flake-config --no-update-lock-file \
      --max-jobs 1 --cores 15 --out-link "$out_link" "${kernel_targets[@]}"
  fi
}
