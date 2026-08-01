#!/usr/bin/env bash
# RTP relay and WebRTC media bridging (DTLS-SRTP <-> RTP).
# step-inputs: resources/conf/rtpengine
# step-versions: RTPENGINE_PKG_VERSION
set -euo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../lib/common.sh"

require_root
load_config

TPL="$REPO_DIR/resources/conf/rtpengine"

apt_at_version rtpengine "$RTPENGINE_PKG_VERSION" rtpengine-daemon rtpengine-utils

KERNEL_TABLE=0
if apt_install rtpengine-kernel-dkms 2>/dev/null && modprobe xt_RTPENGINE 2>/dev/null; then
  KERNEL_TABLE=1
  ok "Kernel forwarding module loaded"
  deploy_template "$TPL/modules-load.conf" /etc/modules-load.d/rtpengine.conf 0644 || true
else
  warn "xt_RTPENGINE unavailable - falling back to userspace forwarding."
  warn "That is functionally correct but uses noticeably more CPU per call."
fi

local_ip="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{print $7; exit}')"
[ -n "$local_ip" ] || die "Could not determine this host's primary IPv4 address."

public_ip="$(curl -fsS --max-time 5 https://api.ipify.org 2>/dev/null || echo "")"
# shellcheck disable=SC2034  # read by name from the template
if [ -n "$public_ip" ] && [ "$public_ip" != "$local_ip" ]; then
  interface_spec="${local_ip}!${public_ip}"
  info "NAT detected: advertising ${public_ip}, bound to ${local_ip}"
else
  interface_spec="${local_ip}"
fi

# shellcheck disable=SC2034  # read by name from the template
if [ "$KERNEL_TABLE" = "1" ]; then TABLE_LINE="table = 0"; else TABLE_LINE="table = -1"; fi
# shellcheck disable=SC2034  # read by name from the template
if [ "${ENABLE_WEBRTC:-1}" = "1" ]; then HTTP_LISTEN="listen-http = 127.0.0.1:8080"; else HTTP_LISTEN=""; fi
# shellcheck disable=SC2034  # read by name from the template
NUM_THREADS="$(nproc)"

deploy_template "$TPL/rtpengine.conf" /etc/rtpengine/rtpengine.conf 0644 || true

ensure_directive /etc/default/rtpengine "RUN_RTPENGINE" "yes" "="

enable_service rtpengine-daemon
restart_service rtpengine-daemon

sleep 2
if ss -lun 2>/dev/null | grep -q ":${RTPENGINE_NG_PORT}"; then
  ok "rtpengine control socket listening on 127.0.0.1:${RTPENGINE_NG_PORT}"
else
  warn "rtpengine does not appear to be listening on ${RTPENGINE_NG_PORT} - check: journalctl -u rtpengine"
fi

ok "rtpengine ready (media ${RTP_PORT_MIN}-${RTP_PORT_MAX}, $( [ "$KERNEL_TABLE" = "1" ] && echo "kernel" || echo "userspace" ) forwarding)"
