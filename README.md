# Portmaster settings migration

Keeps Portmaster firewall configuration (global settings and per-app rules) in
step across machines. Bundles are exported and imported through Portmaster's
own local API, the same mechanism its UI uses for Settings → Export/Import,
and shared through a bucket on the RustFS store at `storage.neillans.co.uk`.

## Scripts

| Script | Does |
| --- | --- |
| `portmaster-export.sh` | Exports this machine's settings to a JSON bundle; `--push` uploads it |
| `portmaster-import.sh` | Applies a bundle, from a file or with `--from-s3` from the store |
| `portmaster-sync.sh` | Pushes, pulls and lists bundles in the store |
| `portmaster-list-profiles.py` | Lists every app profile; the export calls it |

Requirements: bash, curl (7.75 or later, for `--aws-sigv4`), jq, sha256sum and
python3 (standard library only).

## Setting up a machine

1. **Let the API trust the scripts.** Portmaster's local API
   (`127.0.0.1:817`) rejects callers that aren't Portmaster itself, unless you
   either:
   - enable **Development Mode** (Portmaster Settings → search "Development
     Mode"), or
   - create an **API key** (Portmaster Settings → API) and pass
     `--api-key KEY` to the export and import scripts.
2. **Copy the store credentials** to `~/.config/portmaster-migrate/s3.env`
   (mode 600, directory mode 700). Take the file from a machine that already
   syncs. It holds the restricted `portmaster-sync` RustFS user, which can
   only list, read and write objects in the `portmaster` bucket:

   ```sh
   PM_S3_ENDPOINT=https://storage.neillans.co.uk   # default
   PM_S3_BUCKET=portmaster                         # default
   PM_S3_PREFIX=bundles                            # default
   PM_S3_ACCESS_KEY=...
   PM_S3_SECRET_KEY=...
   ```

   The same variables in the environment override the file. Don't use the
   RustFS root key here.
3. **Log into SPN** in Portmaster's UI if you use it. The login doesn't
   transfer (see "SPN" below).

## Workflow

The store holds one shared bundle, `bundles/latest.json`. To change settings
on any machine without losing other machines' rules:

```sh
./portmaster-import.sh --from-s3 --dry-run   # 1. check what latest.json would do
./portmaster-import.sh --from-s3             # 2. bring this machine up to date
#                                              3. make your changes in Portmaster
./portmaster-export.sh --push                # 4. export and publish
```

Importing first matters. The export only contains what exists on this machine,
and the push replaces `latest.json`. After step 2 this machine has every
profile from the bundle as well as its own, so its export keeps both.

Restart Portmaster after an import when the output shows
`"restartRequired":true`.

### Store layout

Every push writes two objects:

- `bundles/history/<UTC timestamp>-<host>.json`, kept as history
- `bundles/latest.json`, overwritten, and read by `--from-s3` by default

```sh
./portmaster-sync.sh list                                   # what's stored
./portmaster-sync.sh pull -o bundle.json                    # fetch latest.json
./portmaster-sync.sh pull -o old.json history/<file>.json   # fetch an older one
./portmaster-sync.sh push bundle.json                       # publish a bundle file
./portmaster-import.sh --from-s3 history/<file>.json        # import an older one
```

To roll back, push the old bundle again: pull it, then `push` it.

### Combining bundles by hand

If two machines pushed without importing first, the later push dropped the
earlier machine's machine-only profiles from `latest.json`. They're still in
`history/`. Combine the two bundles (profiles from both, newer wins on the
same ID), check the result, and push it:

```sh
./portmaster-sync.sh pull -o a.json history/<older>.json
./portmaster-sync.sh pull -o b.json history/<newer>.json
jq -n --slurpfile a a.json --slurpfile b b.json '
  $a[0] as $a | $b[0] as $b | $b
  | .profiles = ($b.profiles + [$a.profiles[] | select(.id as $i | $b.profiles | map(.id) | index($i) | not)])
  | .internal_settings = ($b.internal_settings + [$a.internal_settings[] | select(.id as $i | $b.internal_settings | map(.id) | index($i) | not)])
' > combined.json
./portmaster-import.sh combined.json --dry-run
./portmaster-sync.sh push combined.json
```

The global settings come from the newer bundle. If you edit any part of a
bundle by hand, delete its `_jess-checksum` field, or Portmaster rejects it
for a checksum mismatch. A missing checksum is accepted.

### Without the store

Bundles are plain files, so copying them works too:

```sh
./portmaster-export.sh -o portmaster-settings.json   # source machine
./portmaster-import.sh portmaster-settings.json      # target machine
```

## What the import does

- **Global settings are replaced in full.** Portmaster's import replaces the
  whole global config. Anything set only on the target is lost, including
  its SPN rules, so get those into the bundle first.
- **Built-in profile overrides** (Portmaster Core Service, Portmaster User
  Interface, System DNS Client) are merged into the existing profile.
- **App profiles** are created when the target doesn't have them yet. When it
  does, the bundle's rules are merged into the existing profile. Rules the
  target has that the bundle doesn't are kept.

The output says what happened to each profile: `created`, `merged into
existing profile` or `replaced existing profile`.

Import flags (see `--help` for all of them):

- `--dry-run` validates without changing anything.
- `--from-s3 [KEY]` fetches the bundle from the store (default `latest.json`);
  `--save FILE` keeps the downloaded copy.
- `--reset` wipes an existing app profile's settings before applying the
  bundle's, instead of merging.
- `--allow-replace` replaces existing app profiles outright: name, icon,
  fingerprints and settings.
- `--allow-unknown` accepts settings keys this Portmaster version doesn't
  know, for imports across differing versions.
- `--skip-profiles` imports only the global settings; `--only SRC/ID` imports
  only the named profiles.

## What the export does

The bundle contains:

- `global`: machine-wide settings (DNS, filtering defaults, SPN policy and
  rules, and so on).
- `profiles`: full app profiles (fingerprints, name, icon, rules), so the
  target can create a profile for a binary it has never seen.
- `internal_settings`: settings-only overrides for Portmaster's built-in
  profiles, which exist by fixed ID on every install and carry no
  fingerprints.
- `spn_account_info`: the SPN username, plan and subscription end date, for
  information only.

The export lists every app profile from Portmaster's database through
`portmaster-list-profiles.py`, which uses the same websocket API as the
Portmaster UI. Only profiles with customized settings go into the bundle;
`--include-defaults` adds the rest. Without python3 the export warns and falls
back to apps with recent connections, which misses customized apps that
haven't run lately. `--profile SRC/ID` adds a profile by hand.

Export flags: `-o FILE` (default `portmaster-settings-<timestamp>.json`),
`--push`, `--profile SRC/ID`, `--include-defaults`, `--api-url URL`,
`--api-key KEY`.

If the export contains `core.devMode`, the script flags it. That's usually the
toggle you switched on to authorize the export, and importing it turns
Development Mode on on the target too. Remove it from the bundle if you don't
want that, and delete the global block's `_jess-checksum` after editing.

## SPN: what transfers and what doesn't

SPN *settings* are ordinary config keys in `global` and transfer with
everything else: on/off, routing algorithm, node policies and SPN rules
(`spn.usagePolicy`). Per-app `spn.use` overrides travel with the app profiles.

The SPN account **login** doesn't transfer. It's device state, not a setting,
and Portmaster has no export for it. Log into the same Safing account in
Portmaster's UI on each machine; each one registers as another device on the
subscription. Both scripts remind you of this when the source was logged in.

## Why the API, not the raw files

Portmaster's state lives in `/var/lib/portmaster/config.json` and a key/value
store under `/var/lib/portmaster/databases/`, both root-only, and the store is
a custom binary format. The sync API exists for exactly this job and validates
what it imports.

## Portmaster API quirks these scripts work around

- The sync API reads `validate`, `reset`, `allowUnknown` and `allowReplace`
  by presence, not value: `validate=false` still means validate-only. The
  import script sends only the flags that are on.
- The profile import endpoint reads its flags from the query string only when
  there is one; otherwise it expects a JSON request wrapper. The import script
  always sends the wrapper.
- Profile import never merges. It refuses an existing profile, or replaces it
  with `allowReplace`. The import script merges into existing profiles
  through the settings import instead.
- There's no HTTP endpoint that lists profiles, which is why the export
  queries the database websocket.
