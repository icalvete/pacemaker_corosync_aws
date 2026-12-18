#!/bin/bash
#
# Tests for the vip agent, with fake aws, curl, ip and ocf-shellfuncs (no AWS,
# no root, no cluster needed). Run: ./tests/test_vip.sh

HERE=$(cd "$(dirname "$0")" && pwd)
AGENT="${HERE}/../vip"
MY_ENI=eni-0000000000000aaaa
OTHER_ENI=eni-0000000000000bbbb
PASS=0
FAIL=0

setup() {
    STATE=$(mktemp -d)
    export STATE
    mkdir -p "${STATE}/rt"
    echo "${MY_ENI}" >"${STATE}/eni"
    touch "${STATE}/addrs"
}

run() {
    PATH="${HERE}/stubs:${PATH}" \
    OCF_FUNCTIONS_DIR="${HERE}/stubs" \
    OCF_RESKEY_ip="${IP-10.1.1.10}" \
    OCF_RESKEY_routing_table="${TABLES:-rtb-000000000000000a1,rtb-000000000000000a2}" \
    OCF_RESKEY_interface="${IFACE:-ens5}" \
    __OCF_ACTION="$1" \
    bash "${AGENT}" >/dev/null 2>&1
}

check() {
    local name=$1 got=$2 want=$3
    if [ "${got}" = "${want}" ]; then
        PASS=$((PASS + 1))
        echo "ok    ${name}"
    else
        FAIL=$((FAIL + 1))
        echo "FAIL  ${name}: got '${got}', want '${want}'"
    fi
}

route() { cat "${STATE}/rt/$1" 2>/dev/null || echo none; }

# meta-data
setup
out=$(PATH="${HERE}/stubs:${PATH}" OCF_FUNCTIONS_DIR="${HERE}/stubs" __OCF_ACTION=meta-data bash "${AGENT}")
check "meta-data exits 0" $? 0
if command -v xmllint >/dev/null 2>&1; then
    echo "${out}" | xmllint --noout - 2>/dev/null
    check "meta-data is well-formed XML" $? 0
fi
# <version> is the OCF standard version (pcs only accepts 1.0 or 1.1); the
# agent's own version goes in the version attribute of <resource-agent>.
echo "${out}" | grep -qE '^  <version>1\.[01]</version>$'
check "meta-data declares OCF 1.0 or 1.1" $? 0

# validate-all
setup
IP="" run validate-all
check "validate: missing ip" $? 6
IP="10.1.1" run validate-all
check "validate: bad ip" $? 6
TABLES="rtb-000000000000000a1,subnet-1" run validate-all
check "validate: bad route table id" $? 6
IFACE="eth9" run validate-all
check "validate: missing interface" $? 6
run validate-all
check "validate: good parameters" $? 0

# start: one table points at the other node, the other table has no route
setup
echo "${OTHER_ENI}" >"${STATE}/rt/rtb-000000000000000a1"
run start
check "start exits 0" $? 0
check "start: table 1 replaced to this node" "$(route rtb-000000000000000a1)" "${MY_ENI}"
check "start: table 2 created for this node" "$(route rtb-000000000000000a2)" "${MY_ENI}"
check "start: ip on the interface" "$(cat "${STATE}/addrs")" "10.1.1.10/32"
run start
check "start again is idempotent" $? 0
check "start again: ip added once" "$(wc -l <"${STATE}/addrs" | tr -d ' ')" 1
run monitor
check "monitor after start: running" $? 0

# stop: table 1 still ours, table 2 already moved to the other node
echo "${OTHER_ENI}" >"${STATE}/rt/rtb-000000000000000a2"
run stop
check "stop exits 0" $? 0
check "stop: our route deleted" "$(route rtb-000000000000000a1)" none
check "stop: other node's route left alone" "$(route rtb-000000000000000a2)" "${OTHER_ENI}"
check "stop: ip removed" "$(cat "${STATE}/addrs")" ""
run monitor
check "monitor after stop: not running" $? 7
run stop
check "stop again is idempotent" $? 0

# stop when the AWS API fails: still removes the ip and succeeds
setup
echo "${MY_ENI}" >"${STATE}/rt/rtb-000000000000000a1"
echo "10.1.1.10/32" >"${STATE}/addrs"
echo "Could not connect to the endpoint URL" >"${STATE}/aws_fail"
run stop
check "stop with AWS down exits 0" $? 0
check "stop with AWS down: ip removed" "$(cat "${STATE}/addrs")" ""
check "stop with AWS down: route left" "$(route rtb-000000000000000a1)" "${MY_ENI}"

# start when the AWS API refuses: fails
setup
echo "An error occurred (UnauthorizedOperation)" >"${STATE}/aws_fail"
run start
check "start with AccessDenied exits 1" $? 1
grep -q "UnauthorizedOperation" "${STATE}/log"
check "start with AccessDenied: reason logged" $? 0

# monitor matches the exact ip, not a longer one
setup
echo "10.1.1.100/32" >"${STATE}/addrs"
run monitor
check "monitor: 10.1.1.100 is not 10.1.1.10" $? 7

echo
echo "${PASS} passed, ${FAIL} failed"
[ "${FAIL}" -eq 0 ]
