#!/usr/bin/env bats
# Tests for ops/virtual-machines/_assert-router-reachable.sh - the router reachability
# pre-flight probe. Scope: the helper's nc/ssh boundary. nc and ssh are
# replaced with stubs whose exit code (nc) and stdout banner (ssh) are
# driven per test, so the segment classification (TCP vs banner vs OK)
# is asserted without a real router.
# Run with: bats Tests/ops/_assert-router-reachable.bats

REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
PROBE="${REPO_ROOT}/ops/virtual-machines/_assert-router-reachable.sh"

# shellcheck source=Tests/ops/_bats-helpers.sh
source "${BATS_TEST_DIRNAME}/_bats-helpers.sh"

setup() {
    _bats_init_temp assertRouterReachable
    mkdir -p "${TEST_TMP}/stubs"

    # nc stub: exit code is the only signal the probe reads (-z scan).
    # Default reachable; override per test with NC_STUB_EXIT.
    cat >"${TEST_TMP}/stubs/nc" <<'STUB'
#!/usr/bin/env bash
exit "${NC_STUB_EXIT:-0}"
STUB

    # ssh stub: prints the banner the probe classifies. Default is a
    # healthy "Permission denied" (auth stage reached); override with
    # SSH_STUB_BANNER to simulate a banner-exchange failure.
    cat >"${TEST_TMP}/stubs/ssh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "${SSH_STUB_BANNER:-sshprobe@router: Permission denied (publickey,password).}"
exit 0
STUB

    chmod +x "${TEST_TMP}/stubs/nc" "${TEST_TMP}/stubs/ssh"
    export PATH="${TEST_TMP}/stubs:${PATH}"
}

teardown() {
    _bats_cleanup_temp
}

@test "exits non-zero when the router IP argument is missing" {

    # ARRANGE
    expectedError="router IP required"

    # ACT
    run "${BASH_BIN}" "${PROBE}"

    # ASSERT
    [ "${status}" -ne 0 ]
    [[ "${output}" == *"${expectedError}"* ]]
}

@test "reachable: TCP open and a healthy banner exits 0" {

    # ARRANGE
    expectedLine="router reachable (TCP + SSH banner OK at 192.168.1.5:2222)."

    # ACT
    run "${BASH_BIN}" "${PROBE}" 192.168.1.5 2222

    # ASSERT
    [ "${status}" -eq 0 ]
    [[ "${output}" == *"${expectedLine}"* ]]
}

@test "a Permission-denied banner counts as reachable (auth is not exercised)" {

    # ARRANGE
    expectedLine="router reachable"
    stubBanner="sshprobe@router: Permission denied (publickey)."

    # ACT
    SSH_STUB_BANNER="${stubBanner}" run "${BASH_BIN}" "${PROBE}" 192.168.1.5 2222

    # ASSERT
    [ "${status}" -eq 0 ]
    [[ "${output}" == *"${expectedLine}"* ]]
}

@test "TCP connect failure is reported as ROUTER UNREACHABLE and exits 1" {

    # ARRANGE
    expectedLine="ROUTER UNREACHABLE - TCP connect to 192.168.1.5:2222 failed."

    # ACT
    NC_STUB_EXIT=1 run "${BASH_BIN}" "${PROBE}" 192.168.1.5 2222

    # ASSERT
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"${expectedLine}"* ]]
}

# A portproxy accepts before it connects onward, so a failed connect through
# one never implicates the router. The firewall allow is the first suspect.
@test "relay route: TCP connect failure names the host firewall allow for the port first" {

    # ARRANGE
    expectedAdvice="Windows Firewall inbound"
    expectedPortAdvice="allow for TCP/2222"

    # ACT
    NC_STUB_EXIT=1 run "${BASH_BIN}" "${PROBE}" 192.168.1.5 2222 relay

    # ASSERT
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"${expectedAdvice}"* ]]
    [[ "${output}" == *"${expectedPortAdvice}"* ]]
}

# Advice for the other route would send an operator to the wrong machine.
@test "relay route: TCP connect failure does not blame the router" {

    # ARRANGE
    unexpectedAdvice="The router is down or not routable from here."

    # ACT
    NC_STUB_EXIT=1 run "${BASH_BIN}" "${PROBE}" 192.168.1.5 2222 relay

    # ASSERT
    [ "${status}" -eq 1 ]
    [[ "${output}" != *"${unexpectedAdvice}"* ]]
}

# The same probe gates direct routes, where a failed connect does mean the
# router.
@test "direct route: TCP connect failure names the router" {

    # ARRANGE
    expectedAdvice="The router is down or not routable from here."

    # ACT
    NC_STUB_EXIT=1 run "${BASH_BIN}" "${PROBE}" 192.168.1.5 22 direct

    # ASSERT
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"${expectedAdvice}"* ]]
}

@test "direct route: TCP connect failure does not mention the portproxy or the firewall" {

    # ARRANGE
    unexpectedAdvice="Windows Firewall"
    unexpectedSubject="portproxy"

    # ACT
    NC_STUB_EXIT=1 run "${BASH_BIN}" "${PROBE}" 192.168.1.5 22 direct

    # ASSERT
    [ "${status}" -eq 1 ]
    [[ "${output}" != *"${unexpectedAdvice}"* ]]
    [[ "${output}" != *"${unexpectedSubject}"* ]]
}

# A caller from before the argument existed reaches the router directly.
@test "the route defaults to direct when no route argument is given" {

    # ARRANGE
    expectedAdvice="The router is down or not routable from here."

    # ACT
    NC_STUB_EXIT=1 run "${BASH_BIN}" "${PROBE}" 192.168.1.5 22

    # ASSERT
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"${expectedAdvice}"* ]]
}

# The portproxy accepted, so the fault is past it: its onward hop.
@test "relay route: a banner failure points at the onward hop and the re-lay" {

    # ARRANGE
    expectedAdvice="its onward hop to"
    expectedRepair="Re-lay the relay (Set-RouterSshRelay)"
    stubBanner="ssh: connect to host 192.168.1.5 port 2222: Connection timed out during banner exchange"

    # ACT
    SSH_STUB_BANNER="${stubBanner}" run "${BASH_BIN}" "${PROBE}" 192.168.1.5 2222 relay

    # ASSERT
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"${expectedAdvice}"* ]]
    [[ "${output}" == *"${expectedRepair}"* ]]
}

@test "direct route: a banner failure names the router's sshd" {

    # ARRANGE
    expectedAdvice="TCP opened but the router's sshd returned no SSH banner."
    stubBanner="ssh: connect to host 192.168.1.5 port 22: Connection timed out during banner exchange"

    # ACT
    SSH_STUB_BANNER="${stubBanner}" run "${BASH_BIN}" "${PROBE}" 192.168.1.5 22 direct

    # ASSERT
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"${expectedAdvice}"* ]]
}

# A typo must not silently pick one route's advice.
@test "exits 2 when the route is neither relay nor direct" {

    # ARRANGE
    expectedError="route must be 'relay' or 'direct', got 'portproxy'."

    # ACT
    run "${BASH_BIN}" "${PROBE}" 192.168.1.5 2222 portproxy

    # ASSERT
    [ "${status}" -eq 2 ]
    [[ "${output}" == *"${expectedError}"* ]]
}

@test "TCP open but a banner-exchange timeout is reported as SSH BANNER FAILED and exits 1" {

    # ARRANGE
    expectedLine="ROUTER SSH BANNER FAILED at 192.168.1.5:2222"
    stubBanner="ssh: connect to host 192.168.1.5 port 2222: Connection timed out during banner exchange"

    # ACT
    SSH_STUB_BANNER="${stubBanner}" run "${BASH_BIN}" "${PROBE}" 192.168.1.5 2222

    # ASSERT
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"${expectedLine}"* ]]
}

@test "defaults to port 22 when no port argument is given" {

    # ARRANGE
    expectedEndpoint="192.168.1.5:22"

    # ACT
    run "${BASH_BIN}" "${PROBE}" 192.168.1.5

    # ASSERT
    [ "${status}" -eq 0 ]
    [[ "${output}" == *"${expectedEndpoint}"* ]]
}
