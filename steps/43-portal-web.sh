#!/usr/bin/env bash
# Publish the React admin portal from the release tarball for nginx to serve.
# step-versions: PORTAL_VERSION
set -euo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../lib/common.sh"

require_root
load_config

WEB_ROOT="${WEB_ROOT:-/var/www/qwixbox-portal}"

# Built in the portal repo's CI, not here: the SPA has no build-time configuration left, so a CI
# build and an on-server build are byte-identical and the server needs none of the toolchain.
PORTAL_ROOT="$(portal_fetch)"
DIST="$PORTAL_ROOT/web-dist"
[ -d "$DIST" ] || die "No web-dist/ in the portal tarball - was it built by the release workflow?"

install -d -m 0755 "$(dirname "$WEB_ROOT")"
rm -rf "${WEB_ROOT}.new"
cp -a "$DIST" "${WEB_ROOT}.new"
chown -R root:www-data "${WEB_ROOT}.new"
chmod -R u=rwX,g=rX,o= "${WEB_ROOT}.new"

if [ -d "$WEB_ROOT" ]; then
  rm -rf "${WEB_ROOT}.old"
  mv "$WEB_ROOT" "${WEB_ROOT}.old"
fi
mv "${WEB_ROOT}.new" "$WEB_ROOT"
rm -rf "${WEB_ROOT}.old"

files="$(find "$WEB_ROOT" -type f | wc -l)"
size="$(du -sh "$WEB_ROOT" | cut -f1)"
ok "Portal $PORTAL_VERSION published to $WEB_ROOT ($files files, $size)"

if systemctl is-active --quiet nginx; then
  systemctl reload nginx
  ok "nginx reloaded"
else
  warn "nginx is not running - run 42-nginx.sh to serve the portal."
fi
