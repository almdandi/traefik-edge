# Build, test and release

Everything runs in GitHub: Actions on GitHub-hosted runners, images in
`ghcr.io/<owner>/traefik-edge`.

```
Renovate PR --> CI: build, scan, profile test --> merge --> candidate-<sha>
                                                               |
                          Go release as in "latest"?  yes -----+--> latest, vX.Y.Z
                                                      no: workflow "Release" by hand
node: update/traefik-edge-update --> pull latest --> trial start --> switch
```

A node only ever sees `latest`, and `latest` only moves in a workflow run in
which the profile test passed.

## Tags in the registry

| Tag | Meaning |
|---|---|
| `candidate-<short sha>` | image of a commit on `master` that passed the CI. The newest 10 are kept. |
| `latest` | the release. Nodes pull this. |
| `vX.Y.Z` | the release with this Traefik version. Moves when the same version is released again, for example after a configuration change. |

Labels on every image: `org.opencontainers.image.version` (Traefik),
`org.opencontainers.image.revision` (commit), `traefik-edge.go-version`, and
`traefik-edge.profiles-sha256`, the checksum (`update/profile-checksum`) of
the seccomp and AppArmor profiles of both containers it was tested with.
These profiles are inside the image, in `/usr/share/traefik-edge/profiles/`;
the nodes install them from there.

## Renovate (`renovate.json`)

The hosted Mend Renovate app opens pull requests for

- Traefik (`TRAEFIK_VERSION` and `TRAEFIK_DIGEST` in `image/Dockerfile`, both
  in one pull request),
- the Smokescreen image in `compose.yml`,
- the actions in the workflows, pinned by commit SHA,
- the tools of the tests (Trivy, govulncheck, Pebble, whoami, the HTTP/3
  client).

A release must be seven days old before it is proposed. An update whose
release date Renovate cannot read (possible for images outside Docker Hub) is
held back as pending; it can be approved in the Dependency Dashboard issue
that Renovate keeps in the repository.

**Traefik is different.** Renovate measures the age of an image by the last
push of its tag, and Docker Hub pushes the official Traefik image again under
the same tag whenever it is rebuilt: v3.8.2, released on 2026-12-10, looked
one day old to Renovate on 2026-12-17. So Renovate opens a Traefik pull
request at once, and the commit status **Traefik release age**
(`.github/scripts/release-age.sh`) measures the age against the release on
GitHub instead:

- pending until the release is seven days old, with the date in its
  description,
- success afterwards, or when the pull request does not change the version,
- failure if GitHub has no such release.

CI sets it when the pull request is opened or updated, the nightly workflow
again every day. Renovate merges only when every status is green, so the
pull request waits for it. A Traefik release with an urgent fix can be merged
by hand earlier.

Only Traefik pull requests (minor, patch, digest) are merged by Renovate
itself, and only when every check is green. Everything else waits for you.
Do not enable Dependabot version updates as well; Dependabot alerts are fine.

## CI (`.github/workflows/ci.yml`)

Runs for pull requests and for pushes to `master`, unless only documentation
changed.

| Job | What it does | Red when |
|---|---|---|
| Build, scan, profile test | builds the image with the profiles inside; `govulncheck -mode=binary` and Trivy; `tests/smoke/run.sh`; `tests/update/run.sh` | see below |
| Go release unchanged | pull requests only: compares the Go version of the Traefik binary with the one of the base branch | the Go release changed (go1.27 → go1.28). The pull request also gets the label `profiltest-noetig`. |
| Candidate and release | `master` only, after the first job passed: pushes `candidate-<sha>`, releases it if the Go release is the one of `latest`, removes old candidates | - |

**Go version.** A patch release of Go (go1.27.4 → go1.27.5) is treated like
any other change: the profile test decides, and the summary of the job names
both versions. Go security fixes arrive this way, so they are not held up.
Only a new Go release needs you, because that is where the runtime starts to
use other system calls.

**Vulnerabilities.** The summary of the run lists every finding.

- Trivy: red for HIGH or CRITICAL with an available fix. To accept one for a
  while, add a line to `.trivyignore` in the repository root, with a reason
  and an end date: `CVE-2026-12345 exp:2027-03-01`.
- govulncheck: red in a pull request only for a finding that the image of the
  base branch does not have. Findings that are already released do not block
  a pull request, because the fix can only come with a newer Traefik; the
  nightly scan tracks them as issues.

**Profile test** (`tests/smoke/run.sh`). Loads both AppArmor profiles and
starts the stack with `compose.yml` itself, so with its hardening options,
plus a backend and an ACME test CA (Pebble). It checks start, healthcheck,
redirect, a certificate requested through the forward proxy, requests over
HTTP/2 and HTTP/3, a new service file, a restart and a clean stop. Then it
reads the kernel log and fails on

- any AppArmor denial for `traefik-edge` or `smokescreen-edge`,
- any system call refused by seccomp that is not listed in
  `tests/smoke/seccomp-expected`.

seccomp refuses silently. For the test the profiles get the flag
`SECCOMP_FILTER_FLAG_LOG`, which logs refusals and changes nothing else. Two
control runs with deliberately broken profiles prove that denials are visible
in the kernel log of the runner.

This is a quick test on the kernel and the Docker of the GitHub runner. It
does not replace a check on a real node when the Go release changes.

**Update script test** (`tests/update/run.sh`). Runs
`update/traefik-edge-update` the way a node does: first installation with the
profiles from the image, the same image again, an image with changed
profiles (installed under a new name, the old ones kept), an image that does
not start (refused by the trial start), an image whose profiles do not match
its label (refused), `--rollback`, and an image with new files for the node
while one of them was changed on the node (kept, new version as `.release`),
followed by a second `--rollback`. The node is set up from the files in the
image, as the README describes.

## Release (`.github/workflows/release.yml`)

Started by hand (Actions → Release → Run workflow). Needed for the first
release and whenever the Go release changed.

| Input | Meaning |
|---|---|
| `candidate` | commit SHA of the candidate |
| `profiltest_lokal_ok` | you checked this candidate with the profiles on a node |

If the Go release of the candidate differs from the one of `latest`, or
there is no `latest` yet, the workflow stops unless `profiltest_lokal_ok` is
set.
It sets `latest` and `vX.Y.Z` on the image of the candidate with
`docker buildx imagetools create`; nothing is built again. To go back to an
older release, run it with the SHA of an older candidate.

Images are not signed.

## Nightly scan (`.github/workflows/nightly.yml`)

Runs govulncheck and Trivy on `latest` every night. Each vulnerability with
an available fix gets one issue with the label `vulnerability`, assigned to
the repository owner. The issue is closed when a later release no longer has
the vulnerability. Closing it by hand silences the finding.

## On the node (`update/traefik-edge-update`)

`compose.yml` runs the local tag `traefik-edge:current` and never pulls. Its
seccomp and AppArmor profiles are named by `EDGE_PROFILE_ID` and
`EDGE_PROFILE_DIR` in `.env`. The script sets all three:

1. pull `EDGE_IMAGE` from `.env`,
2. copy the profiles out of the image and check them against the label
   `traefik-edge.profiles-sha256`; copy the files of the node out of the
   image (`/usr/share/traefik-edge/node`, put together by
   `update/make-bundle`) and compare them with the node: files the node
   changed itself are kept, see the README, "Files of the node",
3. install them under names of their own: `traefik-edge-<id>`,
   `smokescreen-edge-<id>` in `/etc/apparmor.d` (loaded again at boot) and
   `/var/lib/traefik-edge/profiles/<id>/` for seccomp. The running
   containers keep their profiles,
4. trial start of both containers with the new image, profiles and files of
   the node, without published ports, with the real service files,
5. install the new files of the node (the replaced ones are kept in
   `/var/lib/traefik-edge/node-previous`), set the profile variables in
   `.env`, tag the image as `traefik-edge:current`, recreate the containers,
6. if Traefik does not become healthy, start the previous image with its
   profiles and files again and do not try this image a second time,
7. remove profiles that neither the current nor the previous image uses.

`--rollback` swaps the current and the previous image with their profiles
and files.
`sudo update/install.sh` installs a nightly timer for the script.

Inside an LXC container the node cannot read the kernel log, so the trial
start sees a failing Traefik, but not a denial that Traefik survives.

## Label `profiltest-noetig`

The pull request brings a Traefik that is built with a new Go release. The
check "Go release unchanged" is red on purpose; the summary of that job shows
the old and the new version and links the Go release notes.

1. Look at the job "Build, scan, profile test". If the profile test is red,
   its kernel log group names the denied file or system call. Change the
   profile in the same pull request (and `tests/smoke/seccomp-expected` if a
   refused call is harmless) until it is green. The changed profile goes into
   the image; nothing has to be copied to the nodes.
2. Merge the pull request by hand. The CI on `master` pushes
   `candidate-<sha>` and does not release it. Nodes are not affected.
3. Check the candidate on a test node. The update script installs the
   profiles of the candidate with it.

   ```sh
   sudo update/traefik-edge-update --image ghcr.io/<owner>/traefik-edge:candidate-<sha>
   ```

   Then the full check: the container is healthy, a request through a service
   works, a certificate is issued with `leHTTP01Staging`, and the kernel log
   has no `apparmor="DENIED"` for `traefik-edge-<id>` (for an LXC container, look
   on the Proxmox host).
4. Run the workflow **Release** with the SHA of the commit and
   `profiltest_lokal_ok` set.
5. The other nodes pick the release up with their next run of the update
   script, profiles included.

## Settings in GitHub

- Repository variable `ACME_EMAIL` (Settings → Secrets and variables →
  Actions → Variables): contact address for the ACME accounts, built into
  the image. Without it Traefik registers a new ACME account at every start
  of a node whose cert-store has none yet.
- No secrets are needed. The workflows use the `GITHUB_TOKEN` of the run.
