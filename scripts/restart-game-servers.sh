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
kubectl -n "$namespace" wait \
  --for="jsonpath={.status.readyReplicas}=${desired}" \
  "fleet/${fleet}" \
  --timeout=180s
