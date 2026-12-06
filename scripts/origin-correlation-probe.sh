#!/bin/bash
set -o pipefail
command -v timeout > /dev/null 2>&1 || { echo "requires GNU timeout: brew install coreutils"; exit 2; }
log_dir=$(mktemp -d "${TMPDIR:-/tmp}/sendspin-origin-correlated.XXXXXX") || exit 2
printf 'logs=%s\n' "${log_dir}"
runner=
cleanup() {
    if [ -n "${runner}" ]; then
        kill -TERM -- "-${runner}" 2>/dev/null
        kill -KILL -- "-${runner}" 2>/dev/null
        kill -KILL "${runner}" 2>/dev/null
        wait "${runner}" 2>/dev/null
        runner=
    fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
for iteration in {1..10}; do
    log="${log_dir}/strict-${iteration}.log"
    LIBDISPATCH_COOPERATIVE_POOL_STRICT=1 timeout -k 3 12 swift test --skip-build --filter ClientAdvertiserOriginProbeTests > "${log}" 2>&1 &
    runner=$!
    wait "${runner}"
    result=$?
    cleanup
    printf 'iteration=%s exit=%s log=%s\n' "${iteration}" "${result}" "${log}"
    if [ "${result}" -ne 0 ]; then
        exit "${result}"
    fi
done
