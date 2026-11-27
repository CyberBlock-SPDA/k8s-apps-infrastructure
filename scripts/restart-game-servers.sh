#!/usr/bin/env bash
set -euo pipefail

namespace=team-1
fleet=doom-fleet
selector="agones.dev/fleet=${fleet}"

desired="$(kubectl -n "$namespace" get fleet "$fleet" -o jsonpath='{.spec.replicas}')"
if [[ ! "$desired" =~ ^[1-9][0-9]*$ ]]; then
  printf 'Invalid Fleet replica count: %s\n' "$desired" >&2
  exit 1
fi

printf 'GameServers selected for restart:\n'
kubectl -n "$namespace" get gameservers -l "$selector" \
  -o custom-columns=NAME:.metadata.name,STATE:.status.state,ADDRESS:.status.address
printf '\nThis will disconnect every active player. Type RESTART to continue: '
read -r confirmation
if [[ "$confirmation" != RESTART ]]; then
  printf 'Restart cancelled.\n'
  exit 0
fi

kubectl -n "$namespace" delete gameservers -l "$selector" --wait=false

deadline=$((SECONDS + 180))
saw_unready=0
while (( SECONDS < deadline )); do
  ready="$(kubectl -n "$namespace" get fleet "$fleet" -o jsonpath='{.status.readyReplicas}')"
  ready="${ready:-0}"
  if [[ ! "$ready" =~ ^[0-9]+$ ]]; then
    printf 'Invalid Fleet ready replica count: %s\n' "$ready" >&2
    exit 1
  fi

  if (( ready < desired )); then
    saw_unready=1
  elif (( saw_unready && ready == desired )); then
    printf 'Fleet %s is back to %s Ready GameServers.\n' "$fleet" "$desired"
    exit 0
  fi

  terminating="$(kubectl -n "$namespace" get pods \
    -l app.kubernetes.io/name=game-streamer \
    -o jsonpath='{range .items[*]}{.metadata.deletionTimestamp}{"\n"}{end}')"
  if [[ -z "$terminating" ]]; then
    failed="$(kubectl -n "$namespace" get gameservers -l "$selector" \
      -o jsonpath='{range .items[?(@.status.state=="Error")]}{.metadata.name}{"\n"}{end}')"
    if [[ -n "$failed" ]]; then
      while IFS= read -r name; do
        [[ -z "$name" ]] || kubectl -n "$namespace" delete gameserver "$name" --wait=false
      done <<< "$failed"
    fi
  fi
  sleep 5
done

printf 'Timed out waiting for Fleet %s to restore %s Ready GameServers.\n' \
  "$fleet" "$desired" >&2
kubectl -n "$namespace" get gameservers -l "$selector" -o wide >&2
exit 1
