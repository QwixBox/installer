#!/usr/bin/env bash
# Bun runtime.
# step-inputs: resources/conf/bun
# step-versions: BUN_VERSION
set -euo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../lib/common.sh"

require_root
load_config

TPL="$REPO_DIR/resources/conf/bun"

BUN_INSTALL="/usr/local/lib/bun"
BUN_BIN="/usr/local/bin/bun"

if [ -x "$BUN_BIN" ] && [ "$("$BUN_BIN" --version 2>/dev/null)" = "$BUN_VERSION" ]; then
  ok "Bun already installed: $BUN_VERSION"
else
  apt_install unzip curl
  info "Installing Bun $BUN_VERSION"
  install -d -m 0755 "$BUN_INSTALL"
  # The install script takes the tag, not the bare version.
  BUN_INSTALL="$BUN_INSTALL" bash -c "$(curl -fsSL https://bun.sh/install)" -- "bun-v$BUN_VERSION" \
    >/dev/null || die "Bun installation failed."
  ln -sf "$BUN_INSTALL/bin/bun" "$BUN_BIN"
  ln -sf "$BUN_INSTALL/bin/bun" /usr/local/bin/bunx
  ok "Bun $("$BUN_BIN" --version) installed to $BUN_INSTALL"
fi

deploy_template "$TPL/bun.sh" /etc/profile.d/bun.sh 0644 || true

got="$("$BUN_BIN" --version)" || die "Bun is installed but not runnable."
[ "$got" = "$BUN_VERSION" ] || die "Bun is $got, expected $BUN_VERSION (BUN_VERSION in versions.env)."
ok "Bun $got ready"
