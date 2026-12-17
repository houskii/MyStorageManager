#!/bin/bash
# Help must short-circuit parsing, initialization, configuration writes and actions.
set -euo pipefail
bin=${1:-.build/debug/msm}
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
export MSM_HOME="$dir/missing"
check_help() {
    "$bin" "$@" --help >"$dir/help"
    "$bin" "$@" -h | cmp - "$dir/help"
    "$bin" help "$@" | cmp - "$dir/help"
    grep -q -- '--help' "$dir/help"
    if [[ $# -gt 0 ]]; then
        grep -q "msm $*" "$dir/help"
        grep -q '示例' "$dir/help"
    fi
    [[ ! -e "$MSM_HOME" ]]
}
check_help
for cmd in scan ls diff sessions history habits advise ai autopilot report rules clean import-luma git; do
    check_help "$cmd"
done
check_help rules set
for action in preview run; do
    check_help git "$action"
    for op in prune remove delete slim; do check_help git "$action" "$op"; done
done
echo "CLI help OK"
