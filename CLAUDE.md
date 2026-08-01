# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this repository is

QwixBox is an installer for a full VoIP PBX stack on Debian 13: Kamailio (public SIP edge) in front of FreeSWITCH (media/PBX core), with rtpengine, PostgreSQL, Redis and a Bun/Hono API. There is no test suite — it is bash plus the assets it deploys.

- `install.sh` — master installer. Runs `steps/*.sh` in order. Idempotent: each step's marker in `/var/lib/qwixbox/` holds the SHA-256 of the script that satisfied it, so a step re-runs automatically when its script changes. Flags: `--list`, `--only`, `--from`, `--force`, `--dry-run`. Logs to `/var/log/qwixbox/`.
- `lib/common.sh` — shared helpers, sourced by every step. `apt_install` only installs what is missing; `write_file` writes from stdin and returns 1 when the content was already correct (so callers can skip a reload); `config_ensure_secret` generates a secret once and persists it. It also sources `lib/detect.sh`, `lib/tui.sh`, `lib/wizard.sh` and the three DNS files, so every step gets them from its single `. lib/common.sh` line.
- `config.env.example` → `/etc/qwixbox/config.env` (0600). Site config plus generated secrets. **Never rotate a secret on re-run** — every service already holds the old value.
- `versions.env` — every upstream pin, sourced by `load_config` *before* `config.env` so a host can override one. See "Pinning and updates" below. It is tracked despite `.gitignore`'s `*.env` rule, via an explicit negation — check that the negation survives if you touch `.gitignore`.
- `steps/` — the numbered step scripts. The number encodes ordering; dependencies flow downwards.
- `resources/freeswitch.service` — systemd unit template. `${PREFIX}` is substituted by sed at deploy time (systemd does not expand shell variables), so keep the placeholder intact.
- `resources/conf/` — every configuration file the steps deploy, one directory per step (`kamailio/`, `nginx/`, `freeswitch/`, …). These were inline heredocs until they got long enough that the shell quoting was doing more harm than the co-location was worth; the reasoning comments moved into the file they describe. See "Config templates" below.
- `resources/lua/` — the call-time scripts, deployed by `31-freeswitch-config.sh`. This is the code that runs while a call is being set up; see "Call-time resolution" below.
- `portal/api/` — Bun/Hono API. Owns every write: Postgres, the Redis cache, and Kamailio's `subscriber`/`domain` tables. Also holds the operator CLIs in `src/cli/`.
- `portal/web/` — React admin portal (Vite, TanStack Router, React Query, Mantine). Built and published by `43-portal-web.sh`.
- `bootstrap.sh` — the one-line installer (`curl -fsSL https://get.qwixbox.com | sudo bash`). Checks the OS and architecture, clones or fast-forwards this repo into `/usr/src/qwixbox`, then `exec`s `install.sh` with the same arguments.
- `site/` — the marketing site and docs at qwixbox.com: Astro built to static assets, served by one Cloudflare Worker that also answers `get.qwixbox.com` with `bootstrap.sh`. See "The site" below. Nothing here runs on a PBX.

Steps read their configuration from `/etc/qwixbox/config.env` via `load_config`, and reference repo files through `$REPO_DIR` (set by `lib/common.sh`). Earlier versions cloned this repo onto the target to find `resources/`, which meant a local edit did nothing until pushed — that is gone; the local checkout is used directly.

**`docs/mvp.md` is the current state of play** — what is proven by having been run, what is merely deployed, and what blocks a shippable product. Read it before assuming a feature works: several areas have complete, deployed code that has never been executed once.

**`docs/design/` describes features that do not exist.** It is salvaged design work from the archived v1 repo (see `docs/v1-retrospective.md`), kept so those features are cheap to start — not a description of the system. Do not read a table sketch there as something that is in `schema.ts`, and do not treat those documents as a contract: they are notes, and the code wins. `docs/roadmap.md` marks what is actually built.

The operator-facing material lives in `README.md`: per-provider provisioning (GCP, EC2, Vultr), the port list, the feature-code table, the post-install checklist, and a step table mirroring `install.sh`'s `STEPS` array — keep that table in sync when adding a step, and do not restate any of it here.

### Topology this assumes

Kamailio owns the public SIP ports (5060/5061) and does registration, auth and flood control. FreeSWITCH listens only on `127.0.0.1:5080` and trusts what Kamailio forwards (`auth-calls=false` paired with a loopback-only ACL — the pairing is what makes it safe, so do not change one without the other). rtpengine relays all media; FreeSWITCH NAT handling is deliberately off so the two do not both rewrite SDP.

## The recurring failure mode here — read this before adding a check

The same bug has been found in this codebase five separate times: **elaborate, well-commented configuration wired to nothing.** The RBAC role model guarded 2 of ~30 routes; role resolution read a session field that does not exist, so every user was a `member` and a `viewer` could delete extensions; the `apiKey` plugin was unused, broken and live on an internet-facing path; `sendInvitationEmail` was an empty function whose comment described a link that did not exist; a `pg_query_one` helper made a Lua fallback tier look present when nothing called it.

Detailed comments are what makes this hard to see — the prose describes intent so convincingly that the absent enforcement reads as present. So:

- **Make the check structural, not remembered.** `permission` is a *required* option on `crudRoutes` (`portal/api/src/lib/crud.ts`) precisely so a new resource cannot be added without one. Prefer that shape over "remember to add the middleware".
- **Prove a control works by trying to break it.** Every one of the above passed typecheck, lint and build. Sign in as the low-privilege role and attempt the thing it must not do; then re-run the identical sequence after the fix.
- Sub-path routes (`/:id/members`, `/:id/options`, `/:id/password`) are separate Hono apps mounted onto the parent, so they do **not** inherit its `crudRoutes` gate. Each mounts its own `requireTenant` + `requirePermission` — check for both when touching them.
- A `validate` hook on `crudRoutes` gets `existing`, the pre-update row, and a paired-field check **must** use it. A PATCH carries only the fields being changed, so validating `body` alone sees half a pair as absent and skips the check entirely — that is how a cross-tenant id gets written, by sending it without its type.

## The portal (portal/api, portal/web)

- **A tenant IS a better-auth organization.** `session.activeOrganizationId` is the scope for every request. `requireTenant` (`portal/api/src/middleware/tenant.ts`) refuses to proceed without one rather than defaulting to "all" — an unscoped query here is a data breach, not a bug. This is the isolation boundary; the plan chose API-layer enforcement over Postgres RLS because the API is the only writer.
- **The role comes from the `member` row, re-read on every request** — not from the session. Two reasons, both bugs that happened: `session.activeOrganizationRole` does not exist (so the `?? "member"` fallback fired every time), and `activeOrganizationId` is copied into the session at set-active time, so a removed member kept full access for up to eight hours. One indexed lookup on `(user_id, organization_id)`.
- Roles are defined once in `portal/api/src/auth.ts` via `createAccessControl`, exported as `ROLES`, and enforced by `requirePermission` calling `.authorize()`. Add a permission to the statement, not to a hard-coded role list. An unknown role is refused, never defaulted.
- **No self-service registration**, by design — a portal account administers telephony, so a compromise is toll fraud on a customer's bill. Three layers: nginx 404s `^/api/auth/sign-up`, a `databaseHooks.user.create.before` hook throws unless an in-process flag is set, and `src/cli/create-user.ts` sets that flag. `emailAndPassword.disableSignUp` is **not** usable here — better-auth enforces it in the same handler `auth.api.signUpEmail()` calls, so it would block the CLI too.
- There is **no default credential.** `44-admin-account.sh` creates the first account and its tenant when `ADMIN_EMAIL` is set, with a password generated per install — written to fd 3 and `/etc/qwixbox/first-login` (0600) so it never reaches `/var/log/qwixbox/`. Without `ADMIN_EMAIL` the step is a no-op and the operator runs `create-user.ts` then `provision-tenant.ts` by hand. A second user needs `add-tenant-user.ts`, not `provision-tenant.ts` — the latter stops once the organization has any member.
- The `organization` plugin's `sendInvitationEmail` only logs the link: there is no accept-invitation route in the SPA, so the invite path does not work end to end even though password reset (also `lib/mail.ts`) does.
- `42-nginx.sh` gates the SPA with `auth_request` against `GET /internal/session` (200/401, fails closed). Two things there are load-bearing: **`location = /` must exist as an exact match** or the site root falls into the gated prefix and an anonymous visitor 404s at `/` with no way to reach the login page; and `/assets/` must stay public or the login page cannot load its own bundle. The second is an accepted limitation, documented in the README — route names stay readable.
- better-auth reads the client address from **`x-real-ip`, not `x-forwarded-for`**. nginx builds XFF with `$proxy_add_x_forwarded_for`, which appends to whatever the client sent, so a client can prepend a fake address and be rate-limited as that. Without a usable header better-auth falls back to one shared bucket per path, which is worse than no limiter: one attacker locks out every user.
- **The schema reaches Postgres through `drizzle-kit push --force`, not through the migration files.** `41-api-deploy.sh` diffs `src/db/schema.ts` against the live database; `drizzle-kit migrate` is never run, so `drizzle/0000_init.sql` and its journal are `db:generate` output that nothing applies. `schema.ts` is the only source of truth — hand-editing the SQL does nothing. Two consequences: `--force` skips confirmation, so a rename or a narrowed column applies destructively to an existing install; and `drizzle.config.ts` must keep listing `schema.ts` *and* `auth-schema.ts` explicitly, because drizzle-kit parses files rather than following re-exports and would otherwise emit a schema with no auth tables.
- **Plaintext SIP secrets never leave the API.** The `*Enc` columns (SIP passwords, voicemail PINs, trunk credentials) are AES-256-GCM in `src/lib/crypto.ts`, stored as `iv:tag:ciphertext` base64; `services/kamailio-sync.ts` decrypts, computes HA1/HA1b and writes only the digest into Kamailio's `subscriber` table. That projection is **one-way** on purpose — our schema wins on disagreement and a rebuild fixes it — which is why it uses its own pool and its own credentials.
- Postgres has both databases: `kamailio` and `qwixbox` (that is the API's, despite the repo name). The systemd unit is `qwixbox-api`, the service account `qwixbox`, the deploy directory `/opt/qwixbox-api`. CLIs must be run from there, not the git checkout — the checkout has neither `.env` nor dependencies.
- React Query v5 tracks which result properties a component reads, so **passing a whole `useQuery` result down to a child breaks the subscription.** Destructure at the call site and pass the fields (`QueryState` in `components/Resource.tsx` takes them separately, with a comment saying why). Also check `isEmpty` against `isSuccess`, not just an empty array — a failed fetch otherwise renders "No trunks yet".
- `bun install` fails for an unprivileged user against a root-owned bun cache. Use `bun_as` from `lib/common.sh`.

## Call-time resolution (resources/lua)

`31-freeswitch-config.sh` binds `mod_lua` as the primary XML handler and `mod_xml_curl` second; bindings fall through, so declining in Lua is how a request reaches the API. Two tiers on purpose:

1. `xml_handler.lua` answers from Redis, reached through `mod_hiredis`. The API writes those keys; Lua only ever reads them. Key shapes are contractual — they are listed in `portal/api/src/services/redis.ts`, and changing one means changing both sides.
2. `mod_xml_curl` → the API → Postgres, for anything the cache does not hold.

- **Bind xml_curl only to sections the API actually serves — `directory|dialplan`.** `configuration` was bound as well, with a comment claiming the API served it; `routes/fs-xml.ts` answers every configuration request with "not found", so it only ever cost an HTTP round trip per section at module load and on `reloadxml`. During an install it produced exactly 12 `[ERR] mod_xml_curl.c:319 Received HTTP error 0` lines, because FreeSWITCH starts at step 30 and the API does not exist until step 41. Reproduced both ways in the container: 12 errors with the binding, 0 without, API stopped in both cases.
- Related, and the reason it went unnoticed: **99-postflight scopes its `[ERR]`/`[CRIT]` count to the current FreeSWITCH run**, because the log appends across restarts and an unscoped count reports errors from a life that has already been restarted away. Compare `substr($0,1,19)` lexicographically against `systemctl show freeswitch -p ActiveEnterTimestamp` rendered as `%Y-%m-%d %H:%M:%S` — mawk is Debian's awk and has no `mktime()`. Require the timestamp prefix in the same pattern: untimestamped console output would otherwise land inside every window, since letters sort above digits.
- **Every polymorphic destination resolves in one place: `qwixbox.go` (`resources/lua/qwixbox.lua`).** An inbound route, an IVR option, a ring-group failover and both branches of a time condition all point at "an extension, or a ring group, or an IVR, or…", so a new destination type is added there and nowhere else. `qwixbox.go` also increments and enforces `depth` against routing loops (an IVR option pointing at a time condition pointing back); every call-time script therefore takes `[depth]` as `argv[3]` and forwards it. A script that drops it re-opens the loop `MAX_DEPTH` exists to close.
- **There is deliberately no Postgres tier in Lua.** It was planned, half-written (`pg_query_one`), never called, and has been removed. Do not reintroduce it: it would mean reimplementing DID, feature-number and outbound-route resolution in a second language, and the case it was for (cold cache) is now handled by the API's warm watchdog.
- Redis is a **pure cache** (`save ""`, `appendonly no`), so a restart empties it — and `unattended-upgrades` will do that at night. `index.ts` polls a `qwixbox:warm` sentinel every 60s and rebuilds when it is gone; `claimWarm()` uses `SET NX` so multiple API instances produce one rebuild. Without this, every call setup took the HTTP path indefinitely and the tier meant to survive an API outage was silently off.
- `rebuildTenant` purges before repopulating, using the **enumerated** patterns in `keys.tenantPatterns` rather than `qwixbox:*:<domain>*` — the trailing wildcard would also match a tenant whose domain merely starts with this one. A new key shape must be added there or it survives a rebuild as a ghost.
- **mod_hiredis is patched at build time and must stay patched.** Upstream passes the Redis reply straight into `stream->write_function(stream, response)`, which is printf-style — so the reply *is* the format string. Any cached value containing `%` comes back corrupted: an outbound route pattern `^1%d%d…` was returned with the `%d` sequences expanded into garbage numbers (248 bytes in Redis, 316 out of `hiredis_raw`), so it never matched and every outbound call died as `UNALLOCATED_NUMBER`. It is also a format-string vulnerability reachable from tenant-controlled data, since patterns, extension names and caller IDs all flow through this cache. `30-freeswitch.sh` rewrites it to `write_function(stream, "%s", response)` behind a grep guard. If that guard ever warns, check upstream before assuming it is fixed.
- **Outbound carrier selection happens in FreeSWITCH, not Kamailio.** The Lua matches `outboundRoute.pattern` (a regex) against the number as dialled, applies strip/prepend, and passes the chosen carrier in `X-Trunk-Target`; `route[TOTRUNK]` rebuilds the R-URI around it. There is no `drouting` module and the `dr_*` tables are not created. An earlier design had `do_routing()` reading `dr_gateways`/`dr_rules` with nothing populating them, so every outbound call answered 404 — and the schema comments described the projection as if it existed. Do not reintroduce drouting without removing the Lua path: `dr_rules` matches prefixes and cannot express the regex, and by the egress pass the original dialled number is gone.
- **Endpoints register to Kamailio, so FreeSWITCH holds no registrations.** `route[REGISTRAR]` calls `save("location")` and exits — the REGISTER never reaches FreeSWITCH. The stock directory dial-string `${sofia_contact(...)}` therefore resolves to nothing, and every call to an extension failed with `USER_NOT_REGISTERED`: colleague-to-colleague and every inbound DID once it reached its destination. The dial-string now sends the call back out to Kamailio (`sip_route_uri`, R-URI left as `user@domain`) and `route[TOSUBSCRIBER]` does the `lookup("location")`. **The dial-string exists in two places** — `resources/lua/xml_handler.lua` and `portal/api/src/routes/fs-xml.ts` (the xml_curl fallback tier) — and they must stay identical, which is why both read the egress address from configuration rather than hard-coding it.
- `is_domain_local()` is what separates an internal call from a carrier-bound one on the egress pass, so the `domain` module's in-memory cache must be reloaded when a tenant is added. It has **no `db_mode`**; `reloadKamailio()` issues `domain.reload` for exactly this reason.
- **`kamcmd` exits 0 even when it cannot open the control socket.** The API's service account was not in the `kamailio` group and the socket was `0600`, so every `permissions.addressReload`, `dispatcher.reload` and `domain.reload` failed silently — a trunk or tenant change did not take effect until Kamailio was restarted. Fixed with `modparam("ctl", "mode", 0660)` plus group membership in `41-api-deploy.sh`; `reloadKamailio()` now inspects stderr rather than the exit status. If you add a reload, check its output.
- Rebuild the R-URI as `$rU + "@" + target`, not just `$du`. Setting only the destination URI sends the packet to the carrier while leaving the R-URI pointing at our own egress port, and carriers reject an R-URI whose host is not theirs.
- **Module load order decides which XML tier answers, and it is not the order in `FS_AUTOLOAD_ADD`.** `mod_lua` and `mod_xml_curl` each bind an XML search handler when they load; FreeSWITCH consults bindings in registration order and the first non-empty answer wins. The autoload sed inserted each module directly after the `<!-- Codec Interfaces -->` marker, which *reverses* the list — so `mod_xml_curl` ended up above `mod_lua` and the API answered every lookup. `extension.lua` never ran (no DND, no forwarding, no call waiting, no voicemail treatment) and the Redis tier was bypassed on every call. `31-freeswitch-config.sh` now inserts the block once, in declared order, and **asserts** `mod_lua` precedes `mod_xml_curl`.
- **`mod_curl`'s `curl` API is not the curl command line.** Its grammar is `curl <url> (content-type <t>|timeout <s>|append_headers <name:value>|…) (get|post|… <data>)`. Flags like `-X`, `-H`, `-u`, `-d` are parsed as part of the URL and silently ignored — so requests went out as unauthenticated GETs and every feature code (`*72`, `*90`, DND) and fax notification failed with "unauthorized". Use `qwixbox.api_post()` in `resources/lua/qwixbox.lua`; nothing else should build a curl string. `append_headers` also splits on whitespace, so it cannot carry `Authorization: Basic <b64>` — the secret travels in `X-Gateway-Secret`, which both `/fs/feature` and `/fs/fax` accept alongside Basic (mod_xml_curl sends real Basic natively).
- **A destination of type `extension` must be cached as the extension NUMBER, not its id.** `extension.lua` is keyed by number throughout — `qwixbox:call:<domain>:<number>`, `bridge user/<number>@<domain>`, and the voicemail mailbox. `resolveDestinationId()` in `services/cache.ts` does that translation for all five places a destination pair is cached; every other type is addressed by its own id. The bug hid because `routes/fs-xml.ts` does the same resolution in SQL, so an inbound DID worked while the identical destination behind an IVR option or ring-group failover did not.
- **An `external` destination is an outbound call and must re-enter the dialplan.** `qwixbox.go` transfers rather than bridging to the egress port: bridging skipped outbound route matching entirely, so no trunk was selected, no `X-Trunk-Target` was set, and Kamailio 404'd every forwarded call. The hop count rides across the transfer in the `qwixbox_depth` channel variable, because a transfer restarts the dialplan and `argv` does not survive it — without it a forwarding loop never reaches `MAX_DEPTH`.
- The minimal config ships **no `lang/` tree and no `languages` section**, and neither `mod_say_en` nor `mod_tone_stream` is autoloaded by default. Without them every prompt fails (`Open of languages and phrases failed`) and `silence_stream://` / `tone_stream://` return `Invalid file format` — which is voicemail, IVR and every feature-code tone. `31-freeswitch-config.sh` installs `lang/en` from the vanilla tree and adds the section.
- **When testing anything the XML handler produces, run `fs_cli -x xml_flush_cache` between phases.** FreeSWITCH's own directory cache will serve the previous answer and turn a real failure into a passing test — this produced a false positive during the cache-resilience work.
- `strftime_tz`'s format string must not contain `|` — it is parsed as an epoch delimiter. `time_condition.lua` uses commas.
- A time-condition rule with `invert` must **break** the loop when it matches. Continuing lets a later matching rule overwrite the exclusion, which silently re-opens a holiday.
- The `limit` *application* hangs up on exceed, so it cannot be used to detect call waiting — an answered call is a billed call. Read the count with the `limit_usage` API, decide, then increment with a bare `limit`.
- Feature codes are matched **before** the directory so a tenant cannot shadow one with an extension, and the subject is the authenticated user from `X-Auth-User`, never `From:`. Escape codes before using them as patterns — `^*97$` is invalid PCRE (`regex_escape` in `xml_handler.lua`).
- Internally dialled feature numbers (600 for a ring group, 700 for the attendant) need the `qwixbox:num:` index, checked after the directory. Without it a dialled 600 is neither an extension nor a DID and dies as `UNALLOCATED_NUMBER`.

## Validating changes

Static checks first — but do not stop there. `bash -n` and `shellcheck` both pass clean on scripts that fail several different ways at runtime:

```sh
bash -n install.sh
shellcheck install.sh

# Portal, when it was touched. TanStack's route tree is generated, so typecheck regenerates it
# (`bun run routes` regenerates it alone, for when it is stale mid-edit).
cd portal/api && bunx tsc -p tsconfig.json --noEmit   # see below; `bun run typecheck` exits 127
cd portal/api && bun run format                       # prettier; there is no lint here
cd portal/web && bun run typecheck && bun run lint && bun run build
```

**`portal/api`'s `typecheck` script is broken and has never run:** `typescript` is not among its dependencies (nothing in `bun.lock`, no `node_modules/typescript`), so `tsc --noEmit` exits 127 with `command not found` unless the machine happens to have a global `tsc`. Use `bunx tsc -p tsconfig.json --noEmit`, which fetches it and passes clean, or add the devDependency. `portal/web` pins `typescript` properly, so its script works.

Two other portal commands need setting up before they work. Any `drizzle-kit` command (`db:generate`, `db:push`, `db:studio`) reads `DATABASE_URL` and `drizzle.config.ts` throws without it — the installer writes one into `/opt/qwixbox-api/.env`, so local work needs a `portal/api/.env`. `typecheck` does not, which is why the failure only shows up when you reach for drizzle. And `src/db/auth-schema.ts` is **committed, not generated at deploy**: change a better-auth plugin or field and re-run `bun run auth:generate` by hand.

Real verification is an end-to-end run in a Debian 13 systemd container (~2 min on 12 cores). This is the only thing that catches missing dev libraries, modules that fail to load at boot, and service start-up problems.

```sh
# Image: debian:13 + systemd systemd-sysv sudo ca-certificates git procps, CMD ["/sbin/init"]
docker run -d --name fs-test --privileged --cgroupns=host \
  -v /sys/fs/cgroup:/sys/fs/cgroup:rw --tmpfs /run --tmpfs /run/lock <image>

# Seed the clone so the run tests LOCAL changes: clone from GitHub into
# /usr/src/qwixbox, copy the working tree over it, then commit. Being one commit
# ahead makes the script's `git pull --ff-only` a no-op ("Already up to date") instead of
# reverting the changes under test.

docker exec -d fs-test bash -c '/root/install.sh >/var/log/fs.log 2>&1; echo $? >/var/log/fs.exit'
```

Assertions worth making afterwards — each of these has caught a real bug:

- exit code is 0 and `$PREFIX/bin/freeswitch` exists
- every `FS_ENABLE_MODULES` entry is present in `$PREFIX/mod/`, every `FS_DISABLE_MODULES` entry is absent
- `systemctl is-active freeswitch`, and `$PREFIX/run/freeswitch.pid` matches `systemctl show freeswitch -p MainPID`
- `fs_cli -x status` responds, and `fs_cli -x "show codec"` lists Opus
- **zero `[ERR]`/`[CRIT]` in `$PREFIX/log/freeswitch.log`** — a successful build does not imply a clean boot
- re-running the script over the finished install exits 0 again (it is meant to be idempotent)

For portal changes, in the same container:

- anonymous: `/` is the login page, the app routes 404, `/api/*` 401, `/health` returns **JSON not HTML**, `POST /api/auth/sign-up/email` 404
- signed in: a deep-link refresh on `/trunks` returns the app rather than 404 — the whole `auth_request` design exists to make that hold
- **a low-privilege role is refused what it must not do.** Sign in as `viewer` and attempt a trunk create; a `400` for a missing field means the gate passed and validation ran, a `200` means it did not
- CLIs run from the deployed directory: `cd /opt/qwixbox-api && sudo -u qwixbox bun run src/cli/create-user.ts ...`

Copying the working tree into the container with `tar` **does not delete files that moved** — a stale route file left behind by a rename will keep being served and looks like a product bug. Remove the target directory first when route files have moved.

**Architecture caveat — this has already caused a production failure.** On Apple Silicon the container is arm64; the servers are x86_64 (Google Cloud C4). An arm64 pass is not a general pass. The concrete case: libvpx needs an external assembler (yasm/nasm) for its SSE/AVX paths on x86_64, but uses NEON intrinsics via gcc on arm64 and never asks — so a missing assembler is *completely invisible* on arm64 and fails the build on a real server. Any change touching apt dependencies or `./configure` flags should be re-run on amd64:

```sh
docker run -d --platform linux/amd64 ... # same recipe, ~5x slower under emulation
```

Known limitation of the emulated amd64 container: **its systemd is broken** — journald, sysusers, sysctl and tmp.mount all fail, and `systemd-run /bin/sleep 300` fails too. So an amd64 run verifies the *build* (dependencies, configure flags, modules) but cannot verify the service. Start FreeSWITCH manually there (`sudo -u freeswitch $PREFIX/bin/freeswitch -ncwait -nonat`) to check runtime behaviour, and rely on the arm64 container for the systemd unit. Kill leftover instances between manual runs or the log fills with spurious `Could not listen` / `Error Creating SIP UA` port conflicts.

## The interactive layer (wizard, menu, progress)

- **Everything interactive is gated on `tui_available`** (`lib/tui.sh`), which is false without a TTY or without whiptail. That gate is what keeps every automated run — all of the container verification — on the existing `needs_config`/exit-78 path. A wizard that prompts in CI hangs the run forever, so never call a widget without checking it first.
- **`install.sh` redirects stdout into a `tee` pipe** (`exec > >(tee -a "$LOG_FILE")`). Anything written to stdout after that lands in the log file as well as the screen. `exec 3>&1` saves the real stdout beforehand — interactive output belongs on fd 3. This is why there is no spinner: step output scrolls to the same terminal and would fight an in-place progress line, so progress is a `[7/27 26%]` prefix on the step line instead, which is useful in the log too.
- `[ -t 1 ]` is evaluated at the top of `install.sh`, *before* the tee redirect, and cached in `IS_TTY`. Testing it after the redirect always says "not a terminal".
- **The menu (`--menu`) re-executes `install.sh` with the flag each choice maps to.** It has no step-running code of its own on purpose — a second execution path would drift from the CLI, and the CLI is what every automated run uses. Its step list is built from the same `STEPS` array.
- `config_set` rewrites the file line by line rather than with `sed -i "s|^KEY=.*|...|"`. The old form interpolated the value into the replacement, so a `|`, an `&` or a backslash corrupted the file — harmless for generated secrets (alphabet `A-Za-z0-9`), not harmless once the wizard feeds it an SMTP password. It also escapes `\`, `"`, `$` and backtick for the double-quoted context, because the file is read with `set -a; . config.env`.
- **A function whose stdout is its return value must send diagnostics to stderr.** `cf_zone_for_name` prints the zone id on stdout and is captured with `$( )`; an `info` line on stdout was concatenated into the id and every subsequent API path was built from the result.
- `valid_timezone` checks `timedatectl list-timezones` *and* falls back to `/usr/share/zoneinfo`. The list is empty without a system bus (containers, minimal installs), and an earlier version treated "empty list" as "accept anything".

## Pinning and updates (versions.env)

- **An unpinned dependency is the bug this file exists to prevent, in slow motion.** `libks`, `spandsp` and `sofia-sip` were plain `git clone` (default branch HEAD), Bun was `curl bun.sh/install | bash`, and rtpengine was unpinned apt — so a rebuild silently took whatever upstream had done that week, and no component could be patched without carrying the rest.
- A step declares the keys it consumes with **`# step-versions: KEY KEY`**, alongside `# step-inputs:`. `script_hash` folds *only those keys' resolved values* into the marker, so bumping `KAMAILIO_SERIES` re-runs `32-kamailio.sh` and nothing else. Hashing the whole file would re-run FreeSWITCH for a Kamailio bump, which is the opposite of the point. A key that is not in `versions.env` aborts the run rather than hashing as empty — same rule as a missing `step-inputs` path.
- `version_peek` reads `config.env` first and falls back to `versions.env`, **mirroring `load_config`'s source order**. If those two ever disagree, a host override stops changing the marker and the step silently does not re-run on a bump.
- **`git_at_ref` exists because `[ -d "$dir" ] || git clone` is not idempotent across a version bump** — it leaves an existing checkout on whatever it was last built at, so bumping the pin on a machine that has already built does nothing. It returns 1 when the checkout was already on the ref, and leaves untracked build artifacts alone (no `clean -fdx`).
- `apt_install` **cannot upgrade** — it skips anything already installed. `apt_at_version` is the pinned path: it writes `/etc/apt/preferences.d/qwixbox-<name>` at priority 1001 (which is what permits a downgrade) and installs `pkg=version` explicitly. The pin file is *removed* when the version is emptied, so unsetting a pin actually unsets it. Without the pin file, `unattended-upgrades` moves a pinned package on the first night.
- **`--update <component>` has no step-running code of its own**, for the same reason `--menu` does not: it re-executes `install.sh --only … --force` per step and then postflight. The component table is in `install.sh` next to `STEPS`; adding a component is a line there.
- The component map is deliberately **coarser than the version map**: `--update kamailio` re-runs 32 *and* 34, because a Debian package upgrade can overwrite files under `/etc/kamailio` and the config must be re-applied. A `KAMAILIO_SERIES` bump on its own only re-hashes 32.
- `drizzle-kit` is pinned even though it is a devDependency: `41-api-deploy.sh` installs with `--production`, so `bunx` fetches it from npm at deploy time and an unpinned version would be doing `push --force` against a live customer database.

## The site (site/)

- **`run_worker_first` in `wrangler.jsonc` is load-bearing.** Without it Cloudflare serves the static assets before the Worker ever runs, the hostname branch in `worker.ts` becomes dead code, and `get.qwixbox.com` returns the landing page instead of the install script.
- The install script is an **asset built into the deploy**, not fetched from GitHub at request time, so what gets piped into a root shell is exactly what was reviewed and deployed. `npm run prebuild` copies `../bootstrap.sh` into `public/`; the copy is gitignored so there is only ever one source.
- It is served as `text/plain`, not `x-shellscript`, on purpose: anyone about to `| sudo bash` it should be able to read it in one click rather than have it download.
- **The docs pages read `../docs/*.md` directly** (`content.config.ts`, `base: "../docs"`). A second copy of `mvp.md` would be wrong within a week. These files have no frontmatter, so titles and blurbs live in `src/lib/docs.ts` — a new doc needs an entry there or it publishes with a generic blurb.
- The three hostnames are `custom_domain` routes, which **create and own their DNS records**. The zone must not already carry a manually managed A or CNAME for those names or Cloudflare fails with error 100117.

## DNS (lib/dns.sh, steps/02-dns.sh)

- `lib/dns.sh` is the provider-independent surface: steps call `dns_publish` then `dns_commit` and never touch a provider directly. `dns_mode` resolves `DNS_PROVIDER` to one of `domainconnect`, `cloudflare` or `none`; `auto` prefers Domain Connect (no credential to hold) and falls back to a Cloudflare token. A third provider is a sibling `lib/dns-<name>.sh` plus one `case` arm in each of `dns_mode`, `dns_publish` and `dns_commit`.
- **Domain Connect cannot renew anything** — the flow ends at a human approving in their provider's UI — so `13-tls-certs.sh`'s dns-01 path requires the Cloudflare tier. A Domain Connect install that needs a wildcard has to switch tiers, not wait longer.
- `dns_publish` queues for the `domainconnect` and `none` tiers and writes immediately for `cloudflare`, so **nothing has landed until `dns_commit` returns.** The queue is parallel arrays because a DKIM TXT value contains any separator worth using.
- `dc_discover` walks upward from the full host name looking for a `_domainconnect` TXT record, and a non-participating provider just falls through in about a second. `DC_PROVIDER_ID` must match what was onboarded with each DNS provider — changing it invalidates every agreement.
- **Cloudflare returns HTTP 200 with `"success": false`** for many errors, including an out-of-scope token. `cf_api` checks the body, not the status; checking the status alone reports a failed change as a successful one.
- `cf_zone_for_name` walks the name's parent domains until one is a zone the token can see. That walk *is* the ownership check: a token that cannot see any parent does not control the name, and the step stops rather than guessing. Walking rather than assuming the last two labels, because `acme.co.uk` is a three-label zone.
- `02-dns.sh` must stay ordered before `13-tls-certs.sh` — Let's Encrypt validates against whatever the name resolves to.
- The A record is written with `proxied=false` and must stay that way. Cloudflare's proxy only handles HTTP; an orange-cloud record would advertise Cloudflare's address to endpoints that need to reach this host for SIP and RTP.

## Mail (steps/15-mail.sh)

- Postfix is **loopback-only** (`inet_interfaces = loopback-only`). That preserves the property the earlier msmtp-only design was protecting — a SIP edge must not be able to become an open relay — while providing a milter, which msmtp cannot support at all. `99-postflight.sh` asserts it rather than trusting it.
- **`non_smtpd_milters` is the load-bearing setting.** Mail submitted with `sendmail(1)` — which is how both FreeSWITCH's `switch_simple_email()` and the API's fax delivery send — never passes through `smtpd`. A config with only `smtpd_milters` signs nothing this host actually sends, and nothing reveals it until a receiver checks the signature.
- **Debian's Postfix is chrooted**, so the OpenDKIM socket must live at `/var/spool/postfix/opendkim/opendkim.sock` and be referenced from `main.cf` as `local:/opendkim/opendkim.sock`. `postfix` must be in the `opendkim` group, and `/etc/default/opendkim` must not put `SOCKET` back outside the chroot — it overrides `opendkim.conf`.
- The DKIM key is generated **once and never rotated**, same rule as `config_ensure_secret`: the public half is in DNS, and replacing the key breaks every signature until that record propagates.
- **SPF is not auto-published when relaying.** The relay provider's servers send the mail, and only they know which addresses those are; a guess would authorise the wrong senders. The step prints instructions instead. Direct delivery does get an `ip4:` record.
- MX is behind `DNS_PUBLISH_MX`, default 0. Nothing here accepts inbound mail, so an MX pointing at this host makes every message to the domain bounce.
- **Port 25 egress is blocked on GCP permanently** and gated on AWS/Vultr, so the relay path (`SMTP_HOST` set, port 587) is the one that works in production. Direct-to-MX is the fallback, not the default assumption.

## Config templates (resources/conf)

A step deploys a config with `deploy_template "$TPL/<file>" <dst> [mode] [owner]`, which renders the template and hands it to `write_file` — so it keeps the same idempotence, backup and 0-changed/1-unchanged return, and callers still need the `|| true`.

- **A step that reads anything under `resources/` must declare it in a `# step-inputs:` comment** (space-separated paths, relative to the repo root). `install.sh`'s `script_hash` folds those files into the step's marker checksum. Without the line, editing a template leaves the script byte-identical, the marker still matches, and the installer skips the very step that deploys the file you just changed. A declared path that does not exist aborts the run rather than being ignored.
- **The placeholder is `@NAME@`, not `${NAME}`.** These files are full of FreeSWITCH's own `${channel_var}` and `$${global_var}`, and Kamailio's `$rU`/`$fU`, all of which must reach the deployed file untouched. Any `$`-based syntax would mean escaping every one of them — which is exactly what made the heredocs this replaced so easy to get wrong.
- **An unset placeholder aborts the step, on purpose.** A literal `@FS_ESL_PASSWORD@` in a live SIP profile fails later, somewhere else, and looks like anything except a typo. So an optional setting has to be defaulted in the step *before* the `deploy_template` call — `FAX_SPOOL="${FAX_SPOOL:-/var/spool/qwixbox-fax}"`. This is the one thing the extraction got wrong, in `41-api-deploy.sh`, and it will recur: the old inline `${X:-default}` disappears silently when the heredoc moves out.
- Anything the old heredoc computed inline — a command substitution, a conditional block — becomes a named variable assigned in the step (`WEBRTC_RULE`, `TABLE_LINE`, `SIGNING_KEY_PARAM`). These read as unused to shellcheck, hence the `# shellcheck disable=SC2034  # read by name from the template` above each.
- `resources/freeswitch.service` is *not* one of these: systemd does not expand shell variables, so `${PREFIX}` is substituted by sed in `30-freeswitch.sh`. Keep the placeholder intact.

## Things to know when editing the step scripts

- Adding a step means adding it to the `STEPS` array in `install.sh` *and* creating `steps/<name>`. A step listed with no file warns and is skipped rather than failing the run, so the installer stays usable while the set is incomplete.
- Steps must be safe to re-run. Use the `lib/common.sh` helpers rather than raw `apt-get` / `cat >` — that is what makes a second run quiet instead of noisy and destructive.
- **Do not lock "other" out of `/usr/local/freeswitch`.** Anyone with sudo can read it anyway, so `o-rwx` adds no protection and only breaks routine inspection (this was a real bug: admins got permission denied everywhere). Writes are restricted through the `freeswitch` group; config dirs are setgid so admin-created files stay group-readable by the service.
- `31-freeswitch-config.sh` binds ESL to `127.0.0.1` with a generated password. The stock config listens on `::`, which fails outright on IPv6-less hosts and is far too open where it does work.
- `34-kamailio-config.sh` (33 is STIR/SHAKEN) writes a deliberately conservative routing config — register, authenticate, protect, relay. Number translation, outbound trunking and billing are business logic and are intentionally absent.
- Kamailio needs a per-listener `advertise` on any host behind 1:1 NAT (GCP, EC2), or SIP breaks entirely — the interface holds a 10.x address while endpoints must be told the public one. Global `advertised_address` is not enough. `acc`/`missed_calls` `db_extra` columns need explicit ALTERs, outside the schema-creation guard, or accounting fails on every call.
- Do not `git add -A` in this repo: it sweeps `.claude/` and local MCP config into the commit. Stage paths explicitly.

## Modules and dependencies (30-freeswitch.sh)

- The module selection (`FS_ENABLE_MODULES` / `FS_DISABLE_MODULES`) is the intent-carrying part of the script: it enables mod_callcenter, mod_cidlookup, mod_hiredis, mod_curl, mod_shout, mod_pgsql, mod_easyroute, mod_nibblebill, mod_fail2ban, mod_xml_curl and disables mod_skinny, mod_verto, mod_say_es, mod_say_fr, mod_av, mod_xml_rpc, mod_signalwire. Preserve this set unless asked to change it. Do not re-enable mod_v8 — it needs libv8-6.1-dev, gone from modern Ubuntu/Debian.
- Caching is Redis, via mod_hiredis. mod_memcache was deliberately removed (2026-07-29) — do not reintroduce it or `libmemcached-dev`.
- **This is a voice-only switch: video is off via `--disable-libvpx`.** FreeSWITCH otherwise builds `libs/libvpx` unconditionally (`enable_libvpx="yes"`), and on x86_64 that needs yasm/nasm. Disabling it is preferred over adding those assemblers — VP8/VP9 are dead weight here. It is safe: the core gates video on `SWITCH_HAVE_VPX`, mod_av is disabled, and mod_video_filter is off by default. If you ever re-enable video you must add `nasm yasm` to the apt list or x86_64 builds fail.
- Every enabled module needs its dev library in the apt list or the build dies mid-`make` (mod_hiredis → libhiredis-dev, mod_shout → libshout3-dev/libmpg123-dev/libmp3lame-dev). The module-path guard does **not** catch a missing dev lib — only a real build does. That is how the mod_memcache/libmemcached-dev mismatch surfaced.
- v1.11.1's `configure.ac` needs PCRE2 only (`PKG_CHECK_MODULES([PCRE2], [libpcre2-8 >= 10.00])`). `libpcre3-dev` is not required and was dropped deliberately — it is also gone from Debian 13, where it would fail the whole apt transaction.
- Module paths must match `build/modules.conf.in` exactly or the `sed` silently no-ops and the module keeps its default state. The non-obvious ones: `databases/mod_pgsql` (not formats/) and `say/mod_say_es` + `say/mod_say_fr` (not applications/). The script greps each entry first and aborts if a path moved upstream — keep that guard.

## The minimal config

- `make install` only lays down a config if `$PREFIX/conf` is absent, and it installs **vanilla** (`install-data-local` → `samples-conf` → `config-vanilla`). There is no `$PREFIX/conf/minimal` to copy from. Use `rm -rf $PREFIX/conf` then `make config-minimal` — the `config-%` rule skips files that already exist, so the old tree must go first.
- Disabling a module in `modules.conf` is only half the job: the minimal config's `autoload_configs/modules.conf.xml` still lists it (e.g. `mod_xml_rpc`), so FreeSWITCH logs `[CRIT] Error Loading module` on every start. The script comments out any autoloaded module that was not built — keep the two lists in sync.
- The "Codec Interfaces" section is **empty**, so only the core G.711 (PCMU/PCMA) codecs exist at runtime. `mod_opus` is enabled in stock `modules.conf` and builds fine but is never loaded unless explicitly added — that is what `FS_AUTOLOAD_ADD` does. Opus matters here because calls run over WiFi.
- A module autoloaded into the minimal config also needs its `<mod>.conf.xml`, which only ships in the vanilla tree. Without `opus.conf.xml`, mod_opus logs `Opening of opus.conf failed` and falls back to built-in defaults — losing `keep-fec-enabled`, the thing that makes Opus tolerate WiFi packet loss. The script copies the vanilla config for each autoloaded module.
- The stock event_socket config listens on `::`; on IPv6-less hosts (some Docker setups) mod_event_socket fails to bind until listen-ip is changed to 127.0.0.1.

## Service and permissions

- The unit runs as `User=freeswitch`, which needs write access to `$PREFIX/{db,log,run,recordings}` — so `chown -R freeswitch:freeswitch $PREFIX` is required, not a chown of some copy under `/etc`. FreeSWITCH reads `$PREFIX/conf`, never `/etc/freeswitch`, unless passed `-conf`; `/etc/freeswitch` is only a convenience symlink.
- `Type=forking` (FreeSWITCH daemonises under `-ncwait`) needs `PIDFile=${PREFIX}/run/freeswitch.pid` or systemd guesses the main PID.
- `ExecStop=${PREFIX}/bin/freeswitch -stop` (with `TimeoutStopSec`) lets FreeSWITCH tear down channels and flush CDRs instead of being SIGTERMed.

## Sounds

- Never use the `hd-`/`uhd-`/`cd-` targets. They chain downwards (`cd-sounds-install` → `uhd-` → `hd-` → 8k), so asking for 48k silently downloads all four rates (~383MB). Use the per-rate targets (`sounds-en-us-callie-48000-install`), which the Makefile's `.DEFAULT` rule resolves to a single tarball.
- `FS_SOUND_RATES` controls the set. 8000 (G.711/PSTN legs) + 48000 (Opus) is ~202MB; 8k-only prompts get upsampled for Opus callers and sound muffled.

## Build ordering and environment

- spandsp, libks and sofia-sip must be built and installed (plus `ldconfig`) before FreeSWITCH's `./configure`. The script uses `set -euo pipefail`, and the clone/user-creation steps are guarded so re-running after a failure resumes cleanly.
- The `adduser` flags are chosen for Ubuntu 22.04's older adduser: use `--gecos` (not `--comment`) and keep the username last.
- Last verified 2026-07-29 on Debian 13.6 / systemd 257, tag v1.11.1, both architectures:
  - **arm64 (native)** — exits 0 in ~120s, intended modules built and excluded ones absent, only the 8000/48000 sound rates present, mod_opus loaded and listed by `show codec`, `make` never enters `libs/libvpx`, service active with MainPID matching the pidfile, zero `[ERR]`/`[CRIT]`, clean stop/start, and a second run over the finished install exits 0 (~30s).
  - **x86_64 (emulated)** — full build succeeds in ~670s with no yasm/nasm error and libvpx never entered; started manually, FreeSWITCH reports ready with Opus present and no VP8/VP9/H264. The service could not be verified here (broken systemd in the emulated container, see above).
  - Not verified on Ubuntu 22.04 since these changes.
- Portal auth verified 2026-07-30 in the arm64 container: anonymous 404s on app routes with the login page at `/`, deep-link refresh works signed in, a `viewer` is refused trunk writes, and a hand-inserted `admin` member row grants them. `15-mail.sh` added `msmtp`/`msmtp-mta` to the apt set **after** the last amd64 pass, so that run is still owed.
- The xml_curl binding and the scoped postflight count were verified 2026-07-30 in the arm64 container, reproduced both ways with the API stopped: 12 `mod_xml_curl.c:319 Received HTTP error 0` lines with `configuration` bound, 0 after narrowing the binding to `directory|dialplan`.
