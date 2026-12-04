# Postgres Slim Image Report

## Summary

`supabase/postgres` is a Nix-based image: the entire runtime comes from the
repo-owned portable artifact for the selected line (PostgreSQL 15, PostgreSQL
17, or OrioleDB 17), including the extension set shipped by that line's
upstream Dockerfile.

## Build Contract

- Backend: `nix` — `Dockerfile.artifact` evaluates the pinned source tree with
  the repo-owned package overlay and exports the selected
  `psql_15_cli_portable`, `psql_17_cli_portable`, or
  `psql_orioledb-17_cli_portable` rootfs.
- The artifact is built from the exact source commit resolved from the
  requested Docker Hub tag; no upstream portable package is consumed.
- PG15 keeps the full `ourExtensions` set (including TimescaleDB and plv8).
  PG17 uses the matching filtered set because those two extensions are not
  compatible with that major. OrioleDB 17 uses that filtered set plus
  `orioledb`, drops PostGIS and pgRouting from the supautils allowlist, preloads
  `orioledb`, and sets `default_table_access_method = orioledb`. Preload
  behavior follows the matching upstream image configuration, including
  OrioleDB's preload position and `output_plugin_libraries` from the selected
  tag's `Dockerfile-orioledb-17`.
- Hub tags `17.x.x.NNN-orioledb` are a separate release line from stock 15 and
  17. The derived image's UID/GID follow that tag's docker.io image. The
  recipe's default identity pin stays on stock PostgreSQL 17 for local builds.
- Portable packaging uses latest-only extension outputs and bundles the
  minimal glibc locale archive on Linux; copied libraries are patched to
  relative paths so the rootfs remains relocatable.
- Local-dev settings from `nix/packages/local-dev.conf` are appended to the
  bundled `postgresql.conf.template`; all values remain overridable via
  `postgres -c`:
  `shared_buffers=32MB`, `effective_cache_size=128MB`,
  `maintenance_work_mem=32MB`, `max_connections=100`, `max_wal_size=128MB`,
  `jit=off`, `autovacuum_naptime=60s`, `bgwriter_delay=2000ms`,
  `wal_writer_delay=2000ms`. `wal_level=logical` is left untouched (realtime
  requires it).
- The derived image provides a small busybox/bash tools stage, the bundle at
  `/opt/postgres`, and repo-owned entrypoints. `docker-entrypoint.sh` preserves
  Docker argv and user setup, while `supabase-postgres-start` owns initdb,
  migrations, pending-witness handling, and the final server exec using the UID/GID
  generated from the digest-pinned upstream identity.

## What still works (smoke-verified)

- initdb + supabase init scripts + migrations on first boot.
- `CREATE EXTENSION` for the supported set including the heavy families:
  pgcrypto, pgjwt, uuid-ossp, pg_trgm, hstore, pg_stat_statements, pg_graphql,
  pg_net, pg_cron, vector, hypopg, index_advisor, pg_jsonschema, pg_hashids,
  http, pgaudit, pg_tle, rum, pgsodium, supabase_vault, pgtap, pgmq,
  pg_partman, pg_repack, plpgsql_check, postgis, postgis_topology,
  address_standardizer, pgrouting, pgroonga, wrappers. PG15 additionally
  exercises TimescaleDB and plv8; those extensions are omitted from the PG17
  package because they are incompatible with that major. OrioleDB 17 adds
  `orioledb` and omits TimescaleDB and plv8. PostGIS and pgRouting stay
  installed, as upstream ships them, but are not on the supautils allowlist.

## What is intentionally dropped

Only non-runtime content: Nix tooling and build derivations, store paths not
reachable from the runtime roots, alternate switchable extension versions
(defaults stay), kernel firmware/apk leftovers under `/lib`. No extension is
removed from the selected major's upstream extension set.

## Measurements (17.9.0.028-orioledb, linux/arm64, 2026-09)

Results-table method: Docker Hub arm64 compressed layers versus the published
image `gzip_mib`. Stock `17.6.1.175` on that method is `348.9 → 115.6 MiB`
(`66.9%`).

| Metric | Upstream | Slim | Reduction |
|---|---:|---:|---:|
| Compressed image | `349.5 MiB` | `116.1 MiB` | `66.8%` / `233.4 MiB` |
| Portable archive | — | `82.5 MiB` | — |
| Idle RSS | — | `124.7 MiB` | — |

Idle RSS is higher than stock `17.6.1.175` (`79.6 MiB`). The older table below
uses `docker save | gzip -9`, so its slim size is not comparable to `116.1 MiB`.

## Measurements (17.6.1.143, linux/arm64, full extension set, 2026-07)

| Metric | Upstream | Slim | Reduction |
|---|---:|---:|---:|
| Compressed image | `349.8 MiB` (Docker Hub arm64 layers) | `293.9 MiB` (`docker save \| gzip -9`) | `15.8%` |
| Uncompressed rootfs | ~`1300 MiB` | `1129 MiB` | `13.2%` |

| Runtime metric | Value |
|---|---:|
| Steady-state RSS (settled) | `67.5 MiB` |
| RSS right after initdb + migrations + 31 CREATE EXTENSION | `110.9 MiB` |
| Idle CPU (settled) | `0.01 %` |

The disk reduction is intentionally modest: every extension the upstream image
ships stays available (`supabase/postgres` flavour contract), so only Nix
tooling, build derivations, unreferenced store paths, and alternate switchable
extension versions are dropped. The per-stack win at 25 parallel stacks comes
from the runtime profile: `shared_buffers=32MB`, `jit=off`, slowed idle ticks
(all smoke-verified via the conf.d overlay, `wal_level=logical` untouched).

An earlier pass that additionally deny-listed PostGIS/pgroonga/wrappers/perl
measured `99.0 MiB` compressed / `431 MiB` rootfs — rejected because the local
image must support every extension a user may enable. If a "core" variant is
ever wanted alongside the full flavour, that deny list is in git history
(`b54916b`).

## Host-Native darwin-arm64 Artifact (2026-07)

Reversal of the plan's original non-goal (user directive): this repo now owns
the self-contained postgres too. `sources/postgres` is pinned to the same tag
as the Docker image, and the artifact is our relocatable package —
`psql_15_cli_portable` or `psql_17_cli_portable` from
`nix/packages/postgres-portable.nix` — with a repo-owned overlay
(`services/postgres/nix/packages/`) keeping each major's upstream extension
set and portable layout in sync:

- **pgvector added to the CLI extension set** (the documented parity gap in
  the CLI's postgres distribution).
- Stale `/nix/store` LC_RPATH entries scrubbed from the copied ICU dylibs
  (upstream rewrites install names but not rpaths; our portable audit
  rejects them).

Two upstream packaging bugs surfaced and are guarded against in shared
tooling now:

- `lib/libiconv.dylib` (a reexport stub) ships with an **invalid code
  signature** — macOS SIGKILLs any process loading it via
  `DYLD_LIBRARY_PATH`. `build-artifact-from-nix.sh` repairs invalid
  signatures with the host `codesign` after the rootfs copy, and
  `audit-portable-artifact.sh --darwin` now verifies every Mach-O signature,
  failing the build otherwise. The CLI's shipped artifact should be checked
  for the same class of issue.

Smoke (host process, no Docker anywhere): initdb → pg_ctl with the preload
set (`pg_stat_statements,pg_cron,pg_net`, plus TimescaleDB on PG15) →
`CREATE EXTENSION` for the selected major's compatible set → a pgvector
nearest-neighbour round-trip. Re-run from an untarred archive in a scratch
directory (relocatable). pgsodium/supabase_vault ship in the artifact but
need the CLI's getkey config to exercise; that belongs to the CLI's smoke.

Local verification note: everything above was verified locally except
compiling pg_graphql (a pgrx build whose crates.io vendoring is blocked by
UA filtering on this network — same extension the CLI already ships, and the
committed recipe includes it; CI builds it via upstream's binary cache).

| Metric | Value |
|---|---:|
| Archive (PG17 example, `postgres-17.6.1.143-darwin-arm64.tar.zst`) | `30.4 MiB` |
| rootfs | `110.2 MiB` |
| Steady-state RSS (host process, idle, 60s settle) | `34.0 MiB` |
| Idle CPU | `0.0 %` |

### Native-first, no exceptions (2026-07, user directive)

The portable artifact is now the basis for the Docker image too, on every
target — an accepted divergence from upstream supabase/postgres bundling:

- The artifact and image ship the **full extension set for the selected major**
  — everything the matching upstream image supports. PG15 includes
  TimescaleDB/plv8; PG17 omits them because they are incompatible. Extensions
  are installed, and the bundle follows the matching upstream image's
  `shared_preload_libraries` configuration. Disk grows accordingly (~30 ->
  ~250-300 MiB archive expected).
- `Dockerfile.artifact` is a nixos/nix flake builder producing the same
  portable rootfs as darwin (upstream's binary cache is enabled by explicit
  `--extra-substituters`/`--extra-trusted-public-keys` flags, mirroring
  `recipe.env` — the pinned flake has no `nixConfig`, so
  `--accept-flake-config` alone never enabled it); the old docker-image
  prune (`prune.sh`, `slim-entrypoint.sh`) is gone.
- `Dockerfile.slim` derives the image: distroless `base-debian13` (root,
  empty Config.User) + busybox/bash tools stage + the bundle at
  `/opt/postgres` + repo-owned `entry.sh` / `docker-entrypoint.sh`. Start
  user and drop-to uid are generated from the digest-pinned docker.io
  image (IMAGE_CONTRACT.md). `docker-entrypoint.sh` preserves Docker's
  command and drop-to-user behavior; `entry.sh` supplies image paths while
  `supabase-postgres-start` runs the shared first-boot and migration lifecycle.
- The image smoke checks the broad preload-free set (29 creates including
  postgis/pgroonga/wrappers and, on PG15, TimescaleDB/plv8; PG17 omits those
  incompatible extensions to match its upstream image), a pgsodium/vault round-trip through the
  getkey wiring, and a pgvector nearest-neighbour query; the host smoke
  creates the same subset minus the getkey-dependent pair.

Verification happens in CI (`service-artifacts.yml`) per the directive —
no local build for this step; the portable artifact underneath is the one
already verified above.

First CI run findings (run 28898115404): darwin passed with the full set
(including the pgrx extensions — the platform worry didn't materialize);
Linux failed twice-over and both fixes live in the packaging: the image
tools stage was missing the `od` busybox applet that
`pgsodium_getkey.sh` needs (server died with "invalid secret key"), and the
default upstream build ships EVERY historical version of every extension
(16x wrappers, 17x pg_graphql — mostly large pgrx cdylibs), inflating the
rootfs to ~5.3 GiB. The overlay now passes upstream's `latestOnly = true`,
which ships only the latest of each extension and additionally bundles
glibcLocalesMinimal on Linux.

### Supautils allowlist parity with the docker.io image (2026-08)

Upstream's CLI config template (`nix/packages/cli-config/postgresql.conf.template`)
preloads supautils but never sets `supautils.privileged_extensions`, so the
non-superuser `postgres` role could not `CREATE EXTENSION pg_net` on a fresh
database — breaking the CLI's shadow-database flows (`db diff`, `db pull`,
declarative sync) whenever webhooks are enabled. The docker.io image gets
these settings from `ansible/files/postgresql_config/supautils.conf.j2`; the
overlay's `configBundle` now appends that same file (from the exact source
checkout being built, so the lists cannot drift) to the bundled template,
fixing both the derived image and native host use of the artifact. For PG17,
the incompatible timescaledb/plv8 entries are stripped the same
way upstream's Dockerfile-17 strips them; PG15 retains both values. The build
refuses the append if the `.j2` ever grows real Jinja templating. Smokes:
the host smoke asserts the shipped template carries the allowlist; the image
smoke creates `pg_net` live as the demoted `postgres` role (the CLI
shadow-db path). Everything the appended block references exists on slim
first boot (`supabase_privileged_role` is created by the bundled
migrations); the missing `/etc/postgresql-custom/extension-custom-scripts`
path is tolerated by supautils. Drop the append once the upstream template
carries the block itself.

### Shared config recipe with the docker.io image (2026-08)

The supautils-allowlist fix above closed one drift gap; a follow-up parity
audit against the docker.io image (now built from `Dockerfile-supabase`, not
the legacy `Dockerfile-17`) found the rest: missing extension custom scripts
(no after-create grants for pg_cron/vault/pgmq…), no `conf.d`
(`pg_net.username`), a stricter pg_hba, `max_wal_senders = 0`, a fraction of
the `shared_preload_libraries` set (pgaudit/pg_tle uncreatable), and libc-C
initdb instead of ICU en_US.UTF-8. The root cause was architectural: the
bundle's config was hand-written in `nix/packages/cli-config/` while the
docker.io image copies `ansible/files/` verbatim.

The overlay's `configBundle` now consumes the SAME files the docker.io image
is built from: `postgresql.conf.j2`, `pg_hba.conf.j2`, `pg_ident.conf.j2`,
`supautils.conf.j2`, `conf.d/`, `postgresql-stdout-log.conf`,
`custom_walg.conf`, `custom_read_replica.conf`, and
`postgresql_extension_custom_scripts/`, with (a) the exact edits
`Dockerfile-supabase` applies (enable supautils/wal-g includes,
session-preload supautils, PG17 timescaledb/plv8/db_user_namespace strips)
and (b) mechanical relocation only — absolute `/etc` include targets become
PGDATA-relative names staged at first boot by `stage-shared-config.sh`
(sourced from the init script, patched at build with anchored,
asserted seds), and the file-location GUCs are commented out to follow
`postgres -D $PGDATA`. initdb runs with the docker.io image's exact flags
(`--allow-group-access --locale-provider=icu --encoding=UTF-8
--icu-locale=en_US.UTF-8`). PostgreSQL enters the pinned bundled glibc through
its launcher, which points `LOCALE_ARCHIVE` at the bundled en_US.UTF-8 archive
and pins `LANG`/`LANGUAGE`/`LC_ALL` to the image values. Image tooling
(busybox/bash) uses the separate system locale archive generated with the base
image's Debian `localedef`; `stage-shared-config.sh` probes with the real
`postgres -C` binary and appends an `lc_* = 'C'` fallback only when the
selected runtime cannot resolve the locale (database collation stays
ICU-provider either way).

`nix/packages/local-dev.conf` is the single, complete list of deliberate
divergences (loopback/54322 native contract, `/tmp` socket, low-footprint
profile). The image config selects its Docker network settings, while
`entry.sh` only supplies image paths to the shared lifecycle launcher.
pg_hba carries one adaptation: `peer map=supabase_map` becomes `trust` —
the map assumes the docker.io image's OS users, and it resolves them to
full role access anyway, so single-OS-user environments get the same
effective posture. Trade-offs accepted for parity: the full docker.io
preload set replaces the minimal one (a few MB RSS), and fresh databases are
ICU en_US.UTF-8 like production instead of libc C. The image smoke verifies
the recipe live (conf.d, replication slots, loopback trust, ICU provider,
custom-script grants via non-superuser creates of pg_cron/vault, pgaudit +
pg_tle creates); the host smoke asserts the shipped files.

## CLI Image-Gap Closure (2026-08)

Dogfooding the slim stack in supabase/cli surfaced gaps vs the docker.io
image (supabase/slim-services#280):

- `pg_dumpall` joins the portable artifact's binary set and `uniq` the
  image's busybox applets: `db dump --role-only` pipes
  `pg_dumpall | ... | uniq` inside the container and was broken on slim.
  Both smokes now exercise the role-only path (the image smoke runs the
  pipeline in-container).
- Local-dev `max_connections` raised 50 → 100 (docker.io parity):
  supavisor's default meta pool alone is 25, and the halved budget forced
  the CLI to carry a slim-only `DB_POOL_SIZE=5`. Unused slots cost a few KB
  of shared memory each; the low-footprint profile keeps every other value.
  The image smoke asserts the new value.

## Differential docker.io parity smoke (2026-08)

The image smoke previously pinned individual recipe expectations
(`pg_net.username`, `max_wal_senders`, locale, …). Those pins encode the
recipe of ONE upstream version and break on force-rebuilds of older tags:
17.6.1.106 has no `conf.d/pg_net.conf` upstream, so its docker.io image
does not set `pg_net.username` either and the hardcoded check could never
pass there — despite the slim image being in perfect parity with its own
upstream version.

The smoke now boots the digest-pinned docker.io image (no ECR-first
fallback) next to the slim container and requires the
two servers to be identical: full `pg_settings`, `pg_dumpall --globals-only`
(roles and attributes), the schema of `postgres` and `template1`,
`pg_available_extensions`, database encodings/locales, and the host
`pg_hba_file_rules`. Both sides are captured with the slim image's own
client binaries so client-version skew cannot leak into the diff, and the
phase runs before any mutating check.

Intentional divergences are one explicit allowlist in the smoke: the
local-dev profile GUCs (`local-dev.conf`), bundle/layout paths, and buffers
postgres derives from `shared_buffers`. Socket-local pg_hba rules are also
excluded (distroless has no OS user database for peer auth; host rules must
match). Everything else must equal the upstream image of the same version,
so version-specific recipe content (conf.d, supautils allowlist, hba, ICU
initdb, migrations) is compared against the right baseline automatically.
The subsumed hardcoded checks are gone; behavioral contracts (role-only
dump pipeline, non-superuser CREATE EXTENSION, replication slot,
passwordless loopback) stay.

## Repo-owned CLI server build and entrypoint scripts (2026-12)

supabase/postgres#2757 removes the CLI variant this artifact used to borrow
from: the `portable` argument of `nix/postgresql/generic.nix` and
`nix/packages/cli-config/`. Both now live here, so new upstream tags keep
building:

- `makePortablePostgresql` in `nix/packages/postgres.nix` applies the three
  edits `portable = true` made, as an `overrideAttrs` on the stock server:
  drop `--with-system-tzdata` (PostgreSQL installs its own timezone
  database), drop `locale-binary-path.patch`, and drop the glibc initdb
  `PATH` wrapper. Upstream's `withPackages` closes over the package as first
  called and cannot see an `overrideAttrs` result, so `withPortablePackages`
  mirrors upstream's `postgresqlWithPackages` for the CLI server
  environment. On sources that still carry the argument, the resulting
  server and environment derivations are identical to the old
  `override { portable = true; }` ones. Extensions keep building against
  the stock server, as before.
- `nix/packages/cli/` holds `pgsodium_getkey.sh` and
  `supabase-postgres-init.sh`. They were byte-identical in every backlog tag
  from 15.14.1.177 to develop, and are vendored with the edits the bundle
  previously applied at build time (pwfile bootstrap, `stage-shared-config.sh`
  hook, `#!/usr/bin/env bash`). Only the Dockerfile-derived initdb locale
  arguments (`@INITDB_ARGS@`) are still substituted per source.
- #2757 also drops pg_net's darwin-only `curlAppleIconv`, so pg_net's curl
  now reaches GNU libiconv through libidn2/libpsl on darwin. The bundle
  already ships GNU libiconv as `libgnuiconv.2.dylib` and routes every
  `_libiconv` importer to it, so no extra handling is needed.

