# On-prem storage end-to-end tests

Run these tests directly on disposable EC2 instances. No CI, SSH target settings,
or test-control machine is required. The runner sources the existing `bldr.env`
in this checkout and calls the real local install/uninstall scripts. It uses sudo
for privileged actions.

## Local checks without a Builder installation

```bash
bash scripts/tests/storage.sh
bash scripts/tests/installer.sh
```

`storage.sh` checks configuration and command ordering with Habitat commands
mocked. `installer.sh` checks the real install wrapper's failure propagation,
local dispatch, standard `HAB_*` context separation, storage readiness, and rejection of corrupt or
failed downloads.
Neither installs packages or changes services. These checks do not replace the
live tests below.

## Prepare the instance

Check out the version under test and prepare `bldr.env` with OAuth, networking,
and package-registry credentials. Its package channel must contain the updated
Builder API and SeaweedFS packages. Install `jq`, `curl`, and coreutils on the
instance. The installer installs Habitat during the fresh-install phase.

Use two different signed `.hart` releases in a dedicated test origin, with the
same signing key and no package dependencies. Place the artifacts and public
signing key on the single-node instance or the backend instance for a split
setup. The first release is uploaded before an upgrade; the second tests uploads
afterward. Use releases not already present in the test Builder.

Use two existing signed releases and their matching public key, or build them
using your normal Habitat workflow. The examples below assume artifacts in
`results/` and the public key in the default user cache (`~/.hab/cache/keys`);
other existing paths work too. Plan creation and package builds are outside the
test runner's scope.

### Set the test shell context

The existing `bldr.env` is reused. Extra fixture settings can be exported in your
shell; a separate `storage-test.env` is optional:

```bash
export TEST_LAYOUT=single-node
export STATE_DIR="$HOME/storage-results/single-upgrade"
export HAB_BLDR_URL=http://localhost
export HAB_ORIGIN=storage-validation
# Replace these filenames with the two actual signed releases in results/.
export TEST_ARTIFACT="$PWD/results/storage-validation-example-1.0.0-RELEASE-x86_64-linux.hart"
export POST_UPGRADE_ARTIFACT="$PWD/results/storage-validation-example-1.0.1-RELEASE-x86_64-linux.hart"
artifact_key_name=$(hab pkg info --json "$TEST_ARTIFACT" | jq -er '.key_name')
export ORIGIN_PUBLIC_KEY="$HOME/.hab/cache/keys/$artifact_key_name.pub"
read -r -s -p 'On-prem test account token: ' HAB_AUTH_TOKEN
printf '\n'
export HAB_AUTH_TOKEN
```

Use Habitat's normal environment variables in the test shell:

- `HAB_ORIGIN`: origin owning the signed artifacts.
- `HAB_BLDR_URL`: the on-prem instance being tested.
- `HAB_AUTH_TOKEN`: a token issued by that on-prem instance, with permission to
  create the test origin and upload packages.

Keep the public registry URL/token in `bldr.env` unchanged. The runner reads its
installer defaults in a subshell, preserving the caller's `HAB_*` test settings.
The real installer separately sources `bldr.env` for package downloads. Tests
refuse to use that registry URL or public Builder as the artifact-upload target.
After sourcing `bldr.env` to build fixtures, re-export the on-prem `HAB_BLDR_URL`
and `HAB_AUTH_TOKEN` before running live tests.

`TEST_LAYOUT` defaults to `single-node`. `HAB_BLDR_URL` defaults to `APP_URL` from
`bldr.env`. Test state defaults to `$HOME/on-prem-storage-test-results/$TEST_LAYOUT`.
Use a new `STATE_DIR` for every installation/scenario. To test multiple existing
artifacts, define an `ARTIFACTS=(...)` array in the optional test config instead
of exporting `TEST_ARTIFACT`.

A private optional config can hold these settings if preferred:

```bash
bash scripts/tests/storage-e2e.sh seed /home/ubuntu/storage-test.env
```

Keep normal clients offline during upgrades and use disposable instances: upgrade
tests invoke `uninstall.sh`, which removes service specs and Habitat-origin
packages while retaining data. Reinstall the legacy MinIO-backed Builder, restore its snapshot, or use another
instance between the successful-upgrade and failure/recovery scenarios. A fresh
SeaweedFS installation cannot serve as the MinIO starting point.

## Single-node tests

Run from the on-prem-builder checkout on the instance.

### Fresh install

On a clean instance with no Builder service directories:

```bash
bash scripts/tests/storage-e2e.sh install-fresh
```

Log into the new Builder, create a test-account token, and export it as
`HAB_AUTH_TOKEN`. Then run:

```bash
bash scripts/tests/storage-e2e.sh verify-fresh
```

The install phase alone does not validate artifact upload/download.

### Upgrade

Start with a working MinIO-backed Builder and the updated installer checkout.
Keep its legacy `bldr.env` if testing the `MINIO_*` compatibility fallback:

```bash
bash scripts/tests/storage-e2e.sh seed
bash scripts/tests/storage-e2e.sh upgrade
```

`seed` proves upload/download through MinIO and saves the artifact hashes and an
inventory hash of source files and MinIO user configuration. `upgrade` runs the
normal uninstall/install flow, checks migration completion and the saved source
manifest, compares retained MinIO files, downloads the original artifacts, and
uploads/downloads the other release. Downloaded bytes are compared using SHA-256.
Every download uses a unique User-Agent to bypass the on-prem proxy's cache, so
cached pre-upgrade artifacts cannot conceal a failed storage migration.

Upgrade and recovery verification wait for the real artifact download path, not
just an API health response or an `up` service state. Each artifact gets at most
30 attempts with two seconds between attempts and a 120-second readiness budget;
each request is limited to the remaining budget. Retryable conditions are HTTP
404/429/500/502/503/504 and temporary DNS, connection, timeout, or interrupted-
transfer errors. Persistent failures still fail the test and retain diagnostics.

A successful HTTP 200 response with a mismatching SHA-256 fails immediately,
without retrying or changing the expected hash. Other HTTP failures (including
401/403) and certificate errors also fail immediately. `seed`, `verify-fresh`, and
standalone `verify` keep their single-attempt download checks. No extra fixed
startup sleep or manual installer rerun is required for a temporary download race.

### Failure and recovery

Reinstall the legacy MinIO-backed Builder, use another MinIO-backed installation,
or restore its snapshot, and set a new
`STATE_DIR`:

```bash
bash scripts/tests/storage-e2e.sh seed
bash scripts/tests/storage-e2e.sh failure
bash scripts/tests/storage-e2e.sh recover
```

`failure` temporarily occupies the migration reader's loopback port (19001) with
an unrelated MinIO server and temporary data. The real migration must fail with
a nonzero installer exit, a failure marker, no completion marker, stopped local
frontend services, and unchanged original MinIO files. The obstruction is then
removed. `recover` retries the normal installer and repeats artifact preservation
and new upload/download checks. This covers source-unavailable recovery; it does
not claim every failure mode or an interruption partway through copying.

## Separate backend/frontend tests

Use two instances and run commands **locally on each**. PostgreSQL and SeaweedFS
share the backend instance. Configure peer discovery, PostgreSQL access, and S3
access between the instances in their respective `bldr.env` files. The frontend's
`POSTGRES_HOST` and artifact endpoint must use reachable backend addresses.

Export the following on both instances, in addition to the relevant test settings:

```bash
export TEST_LAYOUT=separate-backend
export HAB_BLDR_URL=http://frontend-private-address
export STORAGE_ENDPOINT=http://backend-private-address:9000
```

Each instance uses its own `STATE_DIR`. Artifact files and test-account
credentials are only needed on the backend, where the artifact checks run.
Frontend phases check that the local API and proxy are running, use the remote
endpoint, and have no local MinIO, SeaweedFS, or datastore service directories.
Backend phases reject a machine with a running local API or proxy. Both endpoint
URLs must use reachable instance addresses rather than loopback addresses.

Run the sequences below in order. `install-frontend` runs the normal frontend-only
installer; it does not install a local datastore or storage service.

| Scenario | Instance and command sequence |
| --- | --- |
| Fresh | **Backend:** `install-fresh`; **Frontend:** `install-frontend`; create the test-account token; **Backend:** `verify-fresh`; **Frontend:** `verify-frontend` |
| Upgrade | **Backend:** `seed`; **Frontend:** `stop-frontend`; **Backend:** `upgrade`; **Frontend:** `install-frontend`; **Backend:** `verify-upgrade`; **Frontend:** `verify-frontend` |
| Failure/recovery | **Backend:** `seed`; **Frontend:** `stop-frontend`; **Backend:** `failure`, then `recover`; **Frontend:** `install-frontend`; **Backend:** `verify-recovery`; **Frontend:** `verify-frontend` |

Prefix each phase with `bash scripts/tests/storage-e2e.sh`. Keep the frontend
stopped until the backend installation or recovery finishes. For split deployments,
`upgrade` and `recover` only install the backend; the corresponding `verify-*`
phase validates migration and artifacts after the frontend has been installed.

## Completion

The `verify` phase rechecks stored artifacts and backend service state without
installing or uninstalling anything. It can be run after restarting services to
check persistence. Use `verify-frontend` for frontend-only checks on a split setup.

## GitHub Actions single-node tests

The `Single-node storage tests` workflow runs on relevant same-repository pull
requests, pushes to `main`, and manual dispatch. Fork pull requests are skipped
because the package registry requires a secret. Configure the repository secret
`HAB_AUTH_TOKEN` with a public Builder token authorized to download the required
packages. This is separate from the local test token.

Each matrix job has a clean Ubuntu 24.04 runner:

| Scenario | Checks |
| --- | --- |
| `fresh` | Real installation, all five services, package upload/download and SHA-256 verification. |
| `upgrade` | Working MinIO baseline, artifact seeding, normal upgrade, migration completion, retained source data, existing artifact download and new upload/download. |
| `recovery` | Working MinIO baseline and seeding, deliberately blocked migration, reported failure and retained source data, removal of the obstruction, normal installer retry and artifact verification. |

The target Builder channel defaults to `unstable`; manual runs can select another
channel containing the updated packages. Migration jobs check out the MinIO
installer at commit `22339f95ff2d5a3c98233dc79c01ef6c4b78e343` (a verified MinIO-backed `main` revision)
into `.storage-baseline` and install baseline packages from `on-prem-base`.
The baseline channel must continue to contain MinIO-backed API/storage packages;
the helper rejects a SeaweedFS baseline and requires all baseline services healthy.
The current bootstrap installs the CLI before the baseline installer runs. The current checkout stays unchanged and is
used for the actual upgrade and retry.

For fresh installations the helper enables `[provision]` on the disposable API
installation. The legacy API binary supports provisioning but its Habitat template
doesn't render that section. Migration jobs stop the normal API, run its existing
binary as `hab` with a private copy of the rendered config plus `[provision]`, wait
for the generated token, stop that temporary process, and restart the normal
service. No legacy package or customer installer is modified. The account/token
persists in the database across the upgrade; no OAuth login is needed.

The helper builds signed fixtures locally, so no signing-key secret is required.
`scripts/tests/storage-ci.sh [fresh|upgrade|recovery]` is the root-only entry point
(default: `fresh`). It creates local configuration and services; don't run it on
an existing Builder deployment. The GitHub workflow prepares the baseline checkout
for migration jobs. Separate-backend scenarios remain manual tests.
