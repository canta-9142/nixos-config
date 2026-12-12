# Keep the workflow usable before the runner configuration has been deployed.
ci_trace() {
  if command -v nix-ci-trace >/dev/null; then
    nix-ci-trace "$@"
  else
    shift 2
    "$@"
  fi
}
