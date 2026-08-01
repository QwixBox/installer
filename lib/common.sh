#!/usr/bin/env bash
# Shared helpers, sourced by every step. Also sources detect/tui/wizard/dns so a step's single
# `. lib/common.sh` line gets them all.
# shellcheck shell=bash

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONFIG_DIR="/etc/qwixbox"
CONFIG_FILE="$CONFIG_DIR/config.env"

if [ -t 1 ]; then
  _C_RESET=$'\033[0m'; _C_RED=$'\033[31m'; _C_GREEN=$'\033[32m'
  _C_YELLOW=$'\033[33m'; _C_BLUE=$'\033[34m'
else
  _C_RESET=""; _C_RED=""; _C_GREEN=""; _C_YELLOW=""; _C_BLUE=""
fi

info() { printf '  %s->%s %s\n'  "$_C_BLUE"   "$_C_RESET" "$*"; }
ok()   { printf '  %s ok%s %s\n' "$_C_GREEN"  "$_C_RESET" "$*"; }
warn() { printf '  %s !!%s %s\n' "$_C_YELLOW" "$_C_RESET" "$*"; }
fail() { printf '  %s XX%s %s\n' "$_C_RED"    "$_C_RESET" "$*" >&2; }
die()  { fail "$*"; exit 1; }

EXIT_NEEDS_CONFIG=78
needs_config() { printf '  %s>>%s %s\n' "$_C_YELLOW" "$_C_RESET" "$*"; exit "$EXIT_NEEDS_CONFIG"; }

require_root() {
  [ "$(id -u)" -eq 0 ] || die "This must run as root (use sudo)."
}

require_debian() {
  [ -f /etc/os-release ] || die "Cannot identify the OS - /etc/os-release is missing."
  # shellcheck disable=SC1091
  . /etc/os-release
  case "${ID:-}" in
    debian|ubuntu) : ;;
    *) die "Unsupported OS '${ID:-unknown}'. This installer targets Debian/Ubuntu." ;;
  esac
}

# Clone if absent, then put the checkout on $ref. Returns 1 when it was already there, so a
# caller can skip a rebuild. A plain `[ -d ] || git clone` leaves an existing tree on whatever
# it was last built at, which makes bumping a pin in versions.env do nothing on that machine.
git_at_ref() {
  local dir="$1" url="$2" ref="$3" want
  [ -d "$dir/.git" ] || git clone --quiet "$url" "$dir" || die "git clone failed: $url"

  want="$(git -C "$dir" rev-parse --verify --quiet "${ref}^{commit}" || true)"
  if [ -z "$want" ]; then
    git -C "$dir" fetch --quiet --tags --force origin || die "git fetch failed: $url"
    want="$(git -C "$dir" rev-parse --verify --quiet "${ref}^{commit}")" \
      || die "$url has no ref '$ref'"
  fi

  [ "$(git -C "$dir" rev-parse HEAD)" = "$want" ] && return 1
  git -C "$dir" checkout --detach --force --quiet "$want" \
    || die "could not check out $ref in $dir"
  info "$(basename "$dir") now at $ref"
  return 0
}

# ---------------------------------------------------------------------------------------------
# The portal ships as a release tarball from its own repository. Steps 41, 43 and 44 all need it,
# so fetching and validating happen once here.

PORTAL_CACHE="/var/lib/qwixbox/portal"

# Prints the unpacked directory on stdout, so diagnostics go to stderr - a stray info line here
# is concatenated into the path by the caller's $( ).
portal_fetch() {
  local name="qwixbox-portal-$PORTAL_VERSION"
  local root="$PORTAL_CACHE/$name" tarball="$PORTAL_CACHE/$name.tar.gz"

  if [ -f "$root/contract.json" ]; then
    printf '%s' "$root"; return 0
  fi

  install -d -m 0755 "$PORTAL_CACHE"

  if [ -n "${PORTAL_TARBALL:-}" ]; then
    # Air-gapped path. Same verification below, so there is no untested branch.
    [ -f "$PORTAL_TARBALL" ] || die "PORTAL_TARBALL is set but $PORTAL_TARBALL does not exist."
    cp -f "$PORTAL_TARBALL" "$tarball"
    [ -f "$PORTAL_TARBALL.sha256" ] && cp -f "$PORTAL_TARBALL.sha256" "$tarball.sha256"
    info "Using the portal tarball at $PORTAL_TARBALL" >&2
  else
    local base="$PORTAL_REPO_URL/releases/download/$PORTAL_VERSION"
    info "Fetching portal $PORTAL_VERSION" >&2
    curl -fsSL --retry 3 -o "$tarball" "$base/$name.tar.gz" \
      || die "Could not download $base/$name.tar.gz - is PORTAL_VERSION a published release?"
    curl -fsSL --retry 3 -o "$tarball.sha256" "$base/$name.tar.gz.sha256" \
      || die "Could not download the checksum for $name.tar.gz."
  fi

  # Never unpacked before verifying: this is code that will run as root's chosen service account.
  [ -f "$tarball.sha256" ] || die "No checksum alongside $tarball - refusing to install it."
  ( cd "$PORTAL_CACHE" && sha256sum -c --status "$(basename "$tarball.sha256")" ) \
    || die "Checksum mismatch on $name.tar.gz - refusing to install it."

  rm -rf "$root"
  tar -xzf "$tarball" -C "$PORTAL_CACHE" || die "Could not unpack $tarball."
  [ -d "$root/api" ] && [ -d "$root/web-dist" ] && [ -f "$root/contract.json" ] \
    || die "$name.tar.gz does not look like a portal release (api/, web-dist/, contract.json)."

  ok "Portal $PORTAL_VERSION verified and unpacked" >&2
  printf '%s' "$root"
}

# The installer's half of the cross-repo contract. These used to be single files that had to stay
# identical by memory; the portal now declares what it assumes and this refuses a mismatch.
portal_check_contract() {
  local root="$1" c="$1/contract.json" got want key
  command -v jq >/dev/null || apt_install jq

  got="$(jq -r '.contractVersion' "$c")"
  [ "$got" = "$PORTAL_CONTRACT_VERSION" ] || die \
    "Portal contract mismatch: this installer speaks version $PORTAL_CONTRACT_VERSION, portal $PORTAL_VERSION speaks $got. Update the installer, or pin an older PORTAL_VERSION."

  # A newly required .env key that resources/conf/api/env does not set means the API exits at
  # start-up with a message nobody reads until the service is already down.
  while read -r key; do
    grep -q "^$key=" "$REPO_DIR/resources/conf/api/env" \
      || die "Portal $PORTAL_VERSION requires $key, which resources/conf/api/env does not set."
  done < <(jq -r '.requiredEnvKeys[]' "$c")

  # A rename on the portal side is a cache miss on every call: the tier is silently off and
  # everything still "works", slowly. Two spellings to match, because qwixbox.fetch() builds
  # "qwixbox:%s:..." from a kind fragment, so the literal key never appears for those.
  local kind
  while read -r key; do
    kind="${key#qwixbox:}"
    grep -qr -e "$key" -e "fetch(\"$kind\"" "$REPO_DIR/resources/lua/" \
      || die "Portal $PORTAL_VERSION writes the Redis key '$key', which no script in resources/lua reads."
  done < <(jq -r '.redisKeyPrefixes[] | select(. != "qwixbox:warm")' "$c")

  while read -r key; do
    [ -f "$root/api/src/cli/$key" ] || die "Portal $PORTAL_VERSION is missing the CLI $key."
  done < <(jq -r '.cliEntrypoints[]' "$c")

  # Endpoints register to Kamailio, so a FreeSWITCH-local dial-string resolves to nothing and
  # every call to an extension fails. The two tiers serve the same directory and cannot disagree.
  want="$(jq -r '.dialString' "$c")"
  # The Lua literal is split across lines with `..`, so this joins the quoted pieces rather than
  # matching a single line, and normalises the egress placeholder to the API's spelling.
  got="$(awk '/local dial_string = string.format\(/,/egress\)/' \
           "$REPO_DIR/resources/lua/xml_handler.lua" \
         | grep -oE '"[^"]*"' | tr -d '"' | tr -d '\n' | sed 's|sip:%s|sip:@KAM_EGRESS@|')"
  [ -n "$got" ] || die "Could not read the dial-string out of resources/lua/xml_handler.lua."
  [ "$got" = "$want" ] || die \
    "Dial-string mismatch between the portal and resources/lua/xml_handler.lua.
     portal: $want
     lua:    $got"

  ok "Portal contract v$PORTAL_CONTRACT_VERSION satisfied"
}

random_secret() {
  local len="${1:-32}" out=""
  while [ "${#out}" -lt "$len" ]; do
    out="${out}$(LC_ALL=C head -c "$((len * 8))" /dev/urandom | LC_ALL=C tr -dc 'A-Za-z0-9')"
  done
  printf '%s' "${out:0:len}"
}

config_set() {
  local key="$1" value="$2" tmp line found=0 esc

  case "$value" in
    *$'\n'*) die "config_set: $key value contains a newline, which config.env cannot represent." ;;
  esac

  esc="${value//\\/\\\\}"   # backslash first, or it re-escapes the escapes added below
  esc="${esc//\"/\\\"}"
  esc="${esc//\$/\\\$}"
  esc="${esc//\`/\\\`}"

  touch "$CONFIG_FILE"
  tmp="$(mktemp)"
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      "$key"=*)
        if [ "$found" -eq 0 ]; then
          printf '%s="%s"\n' "$key" "$esc"
          found=1
        fi
        ;;
      *) printf '%s\n' "$line" ;;
    esac
  done < "$CONFIG_FILE" > "$tmp"

  [ "$found" -eq 1 ] || printf '%s="%s"\n' "$key" "$esc" >> "$tmp"

  cat "$tmp" > "$CONFIG_FILE"
  rm -f "$tmp"
}

config_ensure_secret() {
  local key="$1" len="${2:-32}" current=""
  current="$(eval "printf '%s' \"\${$key:-}\"")"
  if [ -z "$current" ]; then
    current="$(random_secret "$len")"
    config_set "$key" "$current"
    export "$key=$current"
    info "Generated $key"
  fi
}

load_config() {
  if [ ! -d "$CONFIG_DIR" ]; then
    install -d -m 0755 "$CONFIG_DIR"
  else
    chmod 0755 "$CONFIG_DIR"
  fi

  if tui_available; then
    if [ ! -f "$CONFIG_FILE" ] || grep -q '^PBX_FQDN="pbx.example.com"' "$CONFIG_FILE" 2>/dev/null; then
      run_wizard || true
    fi
  fi

  if [ ! -f "$CONFIG_FILE" ]; then
    install -m 0600 "$REPO_DIR/config.env.example" "$CONFIG_FILE"
    printf '\n'
    ok "Created $CONFIG_FILE from the template."
    printf '\n'
    printf '  This is the expected first run. Nothing is wrong - the installer needs your\n'
    printf '  site details before it can do anything useful.\n\n'
    printf '  1. Run the wizard:     sudo ./install.sh --configure\n'
    printf '     or edit the file:   sudo editor %s\n' "$CONFIG_FILE"
    printf '  2. Set at least:       PBX_FQDN, PBX_SIP_DOMAIN, LETSENCRYPT_EMAIL,\n'
    printf '                         ADMIN_ALLOW_CIDR, TIMEZONE\n'
    printf '  3. Run again:          sudo ./install.sh\n\n'
    printf '  PBX_FQDN must already resolve to this server: Let'"'"'s Encrypt validates over HTTP.\n'
    needs_config "Waiting for configuration."
  fi
  chmod 0600 "$CONFIG_FILE"
  set -a
  # Pins first, site config second: a later assignment wins, so config.env can override any pin.
  # shellcheck source=../versions.env
  . "$REPO_DIR/versions.env"
  # shellcheck disable=SC1090
  . "$CONFIG_FILE"
  set +a

  if [ -z "${PBX_FQDN:-}" ] || [ "${PBX_FQDN:-}" = "pbx.example.com" ]; then
    printf '\n'
    printf '  PBX_FQDN is still the placeholder in %s.\n\n' "$CONFIG_FILE"
    printf '  Set it to this server'"'"'s public hostname, then run again.\n\n'
    needs_config "Waiting for configuration."
  fi
}

# shellcheck source=./detect.sh
. "$REPO_DIR/lib/detect.sh"
# shellcheck source=./tui.sh
. "$REPO_DIR/lib/tui.sh"
# shellcheck source=./wizard.sh
. "$REPO_DIR/lib/wizard.sh"
# shellcheck source=./dns-cloudflare.sh
. "$REPO_DIR/lib/dns-cloudflare.sh"
# shellcheck source=./dns-domainconnect.sh
. "$REPO_DIR/lib/dns-domainconnect.sh"
# shellcheck source=./dns.sh
. "$REPO_DIR/lib/dns.sh"

has_role() {
  local want="$1" r
  case " ${ROLES:-all} " in *" all "*) return 0 ;; esac
  for r in ${ROLES:-all}; do
    [ "$r" = "$want" ] && return 0
  done
  return 1
}

is_all_in_one() {
  case " ${ROLES:-all} " in *" all "*) return 0 ;; esac
  return 1
}

internal_bind_addr() {
  if is_all_in_one; then
    printf '127.0.0.1'
  else
    ip -4 route get 1.1.1.1 2>/dev/null | awk '{print $7; exit}' || printf '0.0.0.0'
  fi
}

APT_UPDATED=0

apt_update_once() {
  if [ "$APT_UPDATED" -eq 0 ]; then
    DEBIAN_FRONTEND=noninteractive apt-get update -qq
    APT_UPDATED=1
  fi
}

# Install packages at an exact version and hold them there, or at whatever the repo offers when
# version is empty. Priority 1001 is what allows a downgrade; without the pin file
# unattended-upgrades would move a pinned package on the first night.
apt_at_version() {
  local name="$1" version="$2"; shift 2
  local file="/etc/apt/preferences.d/qwixbox-$name" p pinned=()

  if [ -z "$version" ]; then
    [ -f "$file" ] && { rm -f "$file"; info "Removed the apt pin for $name"; }
    apt_install "$@"
    return
  fi

  write_file "$file" 0644 <<EOF
# Written by the QwixBox installer from ${name^^}_PKG_VERSION in versions.env.
Package: $*
Pin: version $version
Pin-Priority: 1001
EOF

  for p in "$@"; do pinned+=("$p=$version"); done
  apt_update_once
  info "Installing at $version: $*"
  DEBIAN_FRONTEND=noninteractive apt-get install -y --allow-downgrades \
    -o Dpkg::Options::=--force-confold "${pinned[@]}" \
    || die "No such version '$version' for $name - check what the repo offers with apt-cache policy."
}

apt_install() {
  local missing=()
  local p
  for p in "$@"; do
    dpkg-query -W -f='${Status}' "$p" 2>/dev/null | grep -q "install ok installed" || missing+=("$p")
  done
  if [ ${#missing[@]} -eq 0 ]; then
    ok "Packages already present: $*"
    return 0
  fi
  apt_update_once
  info "Installing: ${missing[*]}"
  DEBIAN_FRONTEND=noninteractive apt-get install -y -o Dpkg::Options::=--force-confold "${missing[@]}"
}

apt_add_repo() {
  local name="$1" key_url="$2" repo_line="$3"
  local keyring="/usr/share/keyrings/${name}.gpg"
  local list="/etc/apt/sources.list.d/${name}.list"

  apt_install curl gnupg ca-certificates

  if [ ! -s "$keyring" ]; then
    info "Fetching signing key for $name"
    curl -fsSL "$key_url" | gpg --dearmor -o "$keyring"
    chmod 0644 "$keyring"
    APT_UPDATED=0
  fi

  local desired="deb [signed-by=${keyring}] ${repo_line}"
  if [ ! -f "$list" ] || [ "$(cat "$list")" != "$desired" ]; then
    printf '%s\n' "$desired" > "$list"
    APT_UPDATED=0
    info "Configured apt repository: $name"
  else
    ok "apt repository already configured: $name"
  fi
}

write_file() {
  local path="$1" mode="${2:-0644}" owner="${3:-root:root}"
  local tmp
  tmp="$(mktemp)"
  cat > "$tmp"

  install -d -m 0755 "$(dirname "$path")"

  if [ -f "$path" ] && cmp -s "$tmp" "$path"; then
    rm -f "$tmp"
    chmod "$mode" "$path"; chown "$owner" "$path"
    ok "Already current: $path"
    return 1
  fi

  if [ -f "$path" ]; then
    cp -a "$path" "${path}.bak-$(date +%Y%m%d%H%M%S)"
  fi

  install -m "$mode" -o "${owner%%:*}" -g "${owner##*:}" "$tmp" "$path"
  rm -f "$tmp"
  info "Wrote $path"
  return 0
}

render_template() {
  local src="$1" body name value had_patsub=0
  [ -f "$src" ] || die "Template not found: $src"
  body="$(cat "$src")"

  if shopt -q patsub_replacement 2>/dev/null; then
    had_patsub=1
    shopt -u patsub_replacement
  fi

  while IFS= read -r name; do
    [ -n "$name" ] || continue
    eval "[ \"\${${name}+set}\" = set ]" \
      || die "$(basename "$src"): @${name}@ has no value in the environment"
    eval "value=\"\${${name}}\""
    body="${body//@${name}@/$value}"
  done < <(grep -o '@[A-Za-z_][A-Za-z0-9_]*@' "$src" | tr -d '@' | sort -u)

  [ "$had_patsub" -eq 1 ] && shopt -s patsub_replacement

  printf '%s\n' "$body"
}

deploy_template() {
  local src="$1" dst="$2" mode="${3:-0644}" owner="${4:-root:root}" tmp rc=0
  tmp="$(mktemp)"
  render_template "$src" > "$tmp"
  write_file "$dst" "$mode" "$owner" < "$tmp" || rc=$?
  rm -f "$tmp"
  return "$rc"
}

ensure_directive() {
  local file="$1" key="$2" value="$3" sep="${4:- }"
  touch "$file"
  if grep -qE "^[#[:space:]]*${key}${sep}" "$file"; then
    sed -i -E "s|^[#[:space:]]*${key}${sep}.*|${key}${sep}${value}|" "$file"
  else
    printf '%s%s%s\n' "$key" "$sep" "$value" >> "$file"
  fi
}

enable_service() {
  local unit="$1"
  systemctl enable --now "$unit" >/dev/null 2>&1 || systemctl enable --now "$unit"
  if systemctl is-active --quiet "$unit"; then
    ok "$unit is active"
  else
    systemctl status "$unit" --no-pager -l | head -20 >&2 || true
    die "$unit failed to start"
  fi
}

restart_service() {
  local unit="$1"
  info "Restarting $unit"
  systemctl restart "$unit"
  sleep 1
  systemctl is-active --quiet "$unit" || {
    systemctl status "$unit" --no-pager -l | head -20 >&2 || true
    die "$unit failed to restart"
  }
  ok "$unit restarted"
}

bun_as() {
  local user="$1" dir="$2"
  shift 2
  local home cache
  home="$(getent passwd "$user" | cut -d: -f6)"
  [ -n "$home" ] && [ -d "$home" ] || home="$dir"
  cache="$home/.bun-cache"

  install -d -m 0755 -o "$user" -g "$user" "$cache" "$cache/tmp" 2>/dev/null || true

  su -s /bin/bash -c \
    "cd '$dir' && BUN_INSTALL_CACHE_DIR='$cache' BUN_TMPDIR='$cache/tmp' TMPDIR='$cache/tmp' $*" \
    "$user"
}

pg_role_exists() {
  su - postgres -c "psql -tAc \"SELECT 1 FROM pg_roles WHERE rolname='$1'\"" | grep -q 1
}

pg_db_exists() {
  su - postgres -c "psql -tAc \"SELECT 1 FROM pg_database WHERE datname='$1'\"" | grep -q 1
}
