#!/usr/bin/env bash
# Pre-flight reachability probe for the router SSH hop. Every workload
# ssh is threaded through the router via the per-host ProxyCommand at
# <router-ip>:<port>; when that hop is broken - a stale netsh portproxy
# relay, a half-booted router, a dropped packet - Ansible only surfaces
# it as an opaque "Connection timed out during banner exchange"
# UNREACHABLE, and only after exhausting its per-host connect-retry
# budget (~136s). Probing the same hop here localises the failure to a
# segment - TCP reachability vs SSH banner - in seconds and lets the
# caller abort before the playbook pays that cost. Run from WSL, it also
# crosses the host's Windows Firewall, which no host-side probe can.
#
# Boundary: nc + ssh, the same tools the ProxyCommand uses, so the probe
# traverses the exact path. Auth is deliberately NOT exercised - a
# BatchMode ssh that reaches the banner (even "Permission denied")
# proves the relay and the router sshd are alive. Only a timed-out /
# banner-exchange / refused result is a failure.
#
# Usage: _assert-router-reachable.sh <router-ip> [port] [route]
#   route   relay   the address is a host netsh portproxy in front of the router
#           direct  the address is the router itself (the default)
#   exit 0  reachable (TCP + SSH banner)
#   exit 1  unreachable - the message on stderr names the failed segment
#   exit 2  the route argument is neither relay nor direct
#
# The route decides what a failure means, so the caller, which knows whether
# it went through the portproxy, says which one this is. The advice printed
# is then for that route alone.

set -euo pipefail

# shellcheck source=ops/imports/_log.sh
source "${BASH_SOURCE[0]%/*}/../imports/_log.sh"

router_ip="${1:?_assert-router-reachable.sh: router IP required}"
probe_port="${2:-22}"
route="${3:-direct}"

case "${route}" in
    relay | direct) ;;
    *)
        log_err "route must be 'relay' or 'direct', got '${route}'."
        exit 2
        ;;
esac

log_info "probing router reachability at ${router_ip}:${probe_port} (${route} route) ..."

# Segment 1: TCP. Through a portproxy, the host's IP Helper accepts the
# connection BEFORE it connects onward to the router, so a down router or a
# stale onward hop passes this stage and fails at the banner instead. A
# failure here is then the controller -> host listener hop: the host firewall
# dropping it, or no portproxy on the port. On a direct route it is the
# router itself.
if ! nc -z -w5 "${router_ip}" "${probe_port}" 2>/dev/null; then
    log_err "ROUTER UNREACHABLE - TCP connect to ${router_ip}:${probe_port} failed."
    if [[ "${route}" == "relay" ]]; then
        echo "  The host's portproxy refused or dropped the connection, before any" >&2
        echo "  hop to the router. Check first the host's Windows Firewall inbound" >&2
        echo "  allow for TCP/${probe_port}, then that the portproxy rule exists." >&2
        echo "  Set-RouterSshRelay lays both." >&2
    else
        echo "  The router is down or not routable from here." >&2
    fi
    echo "  Not an Ansible fault." >&2
    exit 1
fi

# Segment 2: SSH banner. TCP opened, so something accepted the connection.
# Through a portproxy that is the host, and no banner means its onward hop
# to the router is not delivering. grep matches only the failure phrases; a
# "Permission denied" (auth stage reached) is a healthy banner.
banner="$(ssh -o BatchMode=yes -o ConnectTimeout=5 \
    -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
    -p "${probe_port}" "sshprobe@${router_ip}" true 2>&1 || true)"
if printf '%s' "${banner}" \
    | grep -qiE 'timed out|banner exchange|connection refused|no route to host'; then
    log_err "ROUTER SSH BANNER FAILED at ${router_ip}:${probe_port}:"
    printf '  %s\n' "${banner}" >&2
    if [[ "${route}" == "relay" ]]; then
        echo "  The host's portproxy accepted the connection, but its onward hop to" >&2
        echo "  the router returned no SSH banner. Either the forwarding went stale" >&2
        echo "  or the router is down. Re-lay the relay (Set-RouterSshRelay), then" >&2
        echo "  check the router VM." >&2
    else
        echo "  TCP opened but the router's sshd returned no SSH banner." >&2
    fi
    echo "  Not an Ansible fault." >&2
    exit 1
fi

log_info "router reachable (TCP + SSH banner OK at ${router_ip}:${probe_port})."
