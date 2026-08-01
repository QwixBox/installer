#!/usr/bin/env bash
# Kamailio from deb.kamailio.org with postgres/tls/lua modules.
# step-versions: KAMAILIO_SERIES KAMAILIO_PKG_VERSION
set -euo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../lib/common.sh"

require_root
load_config

codename="$(. /etc/os-release && echo "$VERSION_CODENAME")"

apt_add_repo "kamailio" \
  "http://deb.kamailio.org/kamailiodebkey.gpg" \
  "http://deb.kamailio.org/${KAMAILIO_SERIES} ${codename} main"

# websocket-modules is websocket.so + xhttp.so, required for SIP over WSS (WebRTC).
apt_at_version kamailio "$KAMAILIO_PKG_VERSION" \
  kamailio \
  kamailio-postgres-modules \
  kamailio-tls-modules \
  kamailio-lua-modules \
  kamailio-utils-modules \
  kamailio-presence-modules \
  kamailio-json-modules \
  kamailio-extra-modules \
  kamailio-websocket-modules

systemctl stop kamailio 2>/dev/null || true
systemctl disable kamailio >/dev/null 2>&1 || true

installed="$(dpkg-query -W -f='${Version}' kamailio 2>/dev/null || echo unknown)"
ok "Kamailio ${installed} installed (left stopped - 33-kamailio-config.sh configures and starts it)"
