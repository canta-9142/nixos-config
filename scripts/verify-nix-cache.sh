# shellcheck shell=bash

cache_has_roots() {
  local endpoint=$1 path hash
  shift
  for path in "$@"; do
    hash=${path##*/}
    hash=${hash%%-*}
    curl --fail --silent --head --max-time 5 --output /dev/null \
      "$endpoint/$hash.narinfo" || return 1
  done
}

verify_nix_cache() {
  local public_key=$1
  local public_cache=https://cache.floating-gate.com
  local cubie_cache=http://192.168.11.103:8081
  local deadline=$((SECONDS + 300))
  shift

  test -s "$public_key" || return 1
  if ! cache_has_roots "$public_cache" "$@"; then
    echo "Waiting for the published roots on the public Nix cache."
    until cache_has_roots "$public_cache" "$@"; do
      if (( SECONDS >= deadline )); then
        echo "The public Nix cache did not serve all published roots within five minutes." >&2
        return 1
      fi
      sleep 5
    done
  fi

  ci_trace nix 'nix store verify' nix store verify --no-contents --recursive --sigs-needed 1 \
    --store "$public_cache" \
    --option narinfo-cache-negative-ttl 0 \
    --option trusted-public-keys "$(cat "$public_key")" "$@" || return

  if cache_has_roots "$cubie_cache" "$@"; then
    echo "Cubie is serving the published roots."
  else
    echo "Public cache verified; Cubie mirror replication is pending or Cubie is unreachable."
  fi
}
