#!/usr/bin/env bash
# Hono API build, Drizzle push, systemd unit, secrets.
# step-inputs: resources/conf/api resources/lua
# step-versions: DRIZZLE_KIT_VERSION PORTAL_VERSION PORTAL_CONTRACT_VERSION
set -euo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../lib/common.sh"

require_root
load_config

TPL="$REPO_DIR/resources/conf/api"

command -v bun >/dev/null || die "Bun is not installed - run 40-bun.sh first."

PORTAL_ROOT="$(portal_fetch)"
portal_check_contract "$PORTAL_ROOT"
SRC="$PORTAL_ROOT/api"

if ! id -u "$API_USER" >/dev/null 2>&1; then
  adduser --system --group --home "$API_DIR" --shell /usr/sbin/nologin \
    --gecos "QwixBox API" "$API_USER"
  info "Created service account: $API_USER"
fi

if getent group kamailio >/dev/null 2>&1; then
  if ! id -nG "$API_USER" 2>/dev/null | tr ' ' '\n' | grep -qx kamailio; then
    usermod -a -G kamailio "$API_USER"
    info "Added $API_USER to the kamailio group (for kamcmd reloads)"
  fi
fi

install -d -m 0750 -o "$API_USER" -g "$API_USER" "$API_DIR"

rsync -a --delete \
  --exclude 'node_modules' --exclude '.env' --exclude '.git' \
  "$SRC/" "$API_DIR/"
chown -R "$API_USER:$API_USER" "$API_DIR"
ok "Source synced to $API_DIR"

config_ensure_secret ENCRYPTION_KEY 48
config_ensure_secret AUTH_SECRET 48
config_ensure_secret FS_XML_GATEWAY_SECRET 32

deploy_template "$TPL/env" "$API_DIR/.env" 0640 "root:$API_USER" || true

info "Installing dependencies"
bun_as "$API_USER" "$API_DIR" bun install --frozen-lockfile --production \
  || bun_as "$API_USER" "$API_DIR" bun install \
  || die "bun install failed."

if grep -q '"drizzle-kit"' "$API_DIR/package.json" 2>/dev/null && [ -f "$API_DIR/drizzle.config.ts" ]; then
  # Pinned: --production skips devDependencies, so bunx fetches this from npm at deploy time and
  # unpinned would mean an arbitrary version doing `push --force` against a live database.
  info "Applying database migrations (drizzle-kit $DRIZZLE_KIT_VERSION)"
  bun_as "$API_USER" "$API_DIR" "bunx drizzle-kit@$DRIZZLE_KIT_VERSION push --force" \
    || die "Database migration failed - not starting the API against a mismatched schema."
  ok "Migrations applied"
fi

if has_role db; then
  api_after="network-online.target postgresql.service redis-server.service"
  api_requires="Requires=postgresql.service"
else
  # shellcheck disable=SC2034  # read by name from the template
  api_after="network-online.target"
  # shellcheck disable=SC2034  # read by name from the template
  api_requires="# database is remote - no local ordering dependency"
fi

# shellcheck disable=SC2034  # read by name from the template
FAX_SPOOL="${FAX_SPOOL:-/var/spool/qwixbox-fax}"

ENTRY="server.ts"
for candidate in server.ts src/index.ts index.ts; do
  [ -f "$API_DIR/$candidate" ] && ENTRY="$candidate" && break
done
info "Entrypoint: $ENTRY"

deploy_template "$TPL/qwixbox-api.service" /etc/systemd/system/qwixbox-api.service 0644 || true

systemctl daemon-reload
enable_service qwixbox-api
restart_service qwixbox-api

sleep 3
if ss -ltn 2>/dev/null | grep -q ":${API_PORT}"; then
  ok "API listening on 127.0.0.1:${API_PORT}"
else
  warn "Nothing listening on ${API_PORT} yet - check: journalctl -u qwixbox-api -n 50"
fi

ok "API deployed"
