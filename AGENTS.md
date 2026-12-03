# AGENTS.md

## Purpose and scope

This repository builds and publishes a custom, hardened Qdrant container image
from the upstream Qdrant source release corresponding to
`qdrant/qdrant:latest`. Its final runtime base is the Ubuntu LTS release pinned
as `UBUNTU_SERIES` in `tools/lib/build_inputs.sh`, and it is
published to GitHub Container Registry (GHCR) for `linux/amd64`.

The primary purpose is to reduce the exposure window when the official Qdrant
image contains fixable operating-system vulnerabilities that have not yet been
addressed upstream. Daily GitHub Actions workflows build a candidate with
current operating-system packages, scan it, and publish it only when it meets
the configured security policy.

This is **not** a fork of the Qdrant source repository. Source is fetched at
the version and immutable revision resolved by CI; do not introduce a tracked
Qdrant source checkout, upstream-alignment branch, or source-fork assumption.

## Language policy

- Chat and discussion with the user: Italian.
- Repository content: English only, including code, comments, documentation,
  configuration, workflow summaries, operator-facing errors, test names, and
  suggested commit messages.

Translate Italian requirements before writing repository content. Before
finalizing a change, check that no Italian text was introduced outside fixtures
or test data where it is the subject of the test.

## Image and downstream compatibility contract

The image replaces the Qdrant image used by
`../ragtime-rag-orch/docker/services/docker-compose.yml`. Compatibility with
that deployment is mandatory.

Unless a coordinated downstream change has been requested and validated, keep
the upstream Qdrant runtime contract unchanged:

- `WORKDIR /qdrant`
- `CMD ["./entrypoint.sh"]`
- no replacement `ENTRYPOINT`
- runtime user `0:0`
- ports `6333` (HTTP) and `6334` (gRPC)
- writable paths `/qdrant/storage` and `/qdrant/snapshots`
- configuration through the `QDRANT__...` environment variables

Ragtime runs Qdrant with a read-only root filesystem, `cap_drop: ALL`, a
temporary `/tmp`, named volumes for storage and snapshots, and an optional TLS
guard. The TLS tooling relies on the runtime user and command above. Do not
switch to a non-root user, replace the command, change working directories, or
move writable paths without changing and validating Ragtime's Compose, TLS,
and AppArmor integration in the same coordinated work.

Do not add runtime packages merely to implement a health check. The downstream
Compose health check intentionally uses Bash TCP probing because the official
image does not contain `curl` or `openssl`.

## Security and update policy

- Resolve the official Qdrant version and manifest digest during CI, then
  resolve and verify the matching upstream source tag and commit. Record all
  immutable identifiers in OCI labels and workflow output.
- Use the Ubuntu LTS release pinned as `UBUNTU_SERIES` in
  `tools/lib/build_inputs.sh` as the final runtime base. Derive every
  reference, check and label from it, keep the Dockerfile default equal to it
  under test, and treat a move to a new LTS release as an explicit,
  reviewed change with its own tests. Resolve the runtime-base manifest digest
  during CI. Keep the Dockerfile small, avoid unnecessary runtime packages,
  clean package metadata, and do not embed credentials.
- A source rebuild can remediate fixable Ubuntu CVEs and upstream Qdrant
  dependencies only when their respective upstream releases contain a fix. It
  does not remediate findings without an available fix. Never conceal such
  findings or publish a candidate that violates the security policy.
- Scan image vulnerabilities with Trivy. Fixable HIGH and CRITICAL findings
  block publication. Findings without a listed fixed version are retained and
  produce explanatory GitHub warnings without blocking publication.
- Produce and retain JSON scan reports as GitHub Actions artifacts. A report
  is evidence, not a reason to weaken the gate.
- Use immutable release tags in the form
  `<qdrant-version>-custom.<N>` and update the mutable `latest` tag only after
  the candidate has passed build, scan, and runtime checks.
- The daily workflow succeeds after a successful rebuild and clean final scan.
  Operators remain responsible for pulling and redeploying the new `latest`
  image; do not introduce intentional failures as update notifications.
- Serialize scan/publish runs with a shared GitHub Actions concurrency group.
  This prevents competing runs from racing on `latest` or the custom sequence
  number.

## CI expectations

Use the workflow structure in `../unoserver-docker` as a reference, adapting
it to the Qdrant image workflow rather than copying its Unoserver-specific
preflight logic.

The expected checks are:

1. Resolve the official Qdrant version, source tag and commit, upstream image
   digest, and Ubuntu runtime-base digest.
2. Scan the active GHCR `latest` image and retain the report, unless a
   build-input signal in item 3 (or a manual request) already requires a
   rebuild; the candidate and the republished `latest` are scanned anyway.
   Only the registry's answer that `latest` does not exist is a bootstrap; an
   active image that cannot be read (GHCR unavailable) fails the run after
   retries instead of starting a rebuild.
3. Build a custom candidate when the Qdrant source revision or Ubuntu runtime
   digest has changed, the active image lacks an Ubuntu package upgrade the
   build would install (simulated with `apt-get -s upgrade` inside it), a file
   the build can read changed since the commit of this repository the
   active image was built from (anything but documentation, agent
   instructions, editor settings and the Renovate configuration; checked
   daily and after every push to `master`), the active image has findings, or
   a manual workflow explicitly requests a rebuild.
4. Build and scan the `linux/amd64` candidate with Trivy.
5. Start the `linux/amd64` candidate using constraints equivalent to the
   Ragtime Compose service, then verify `/healthz`, `/readyz`, collection CRUD,
   and persistence across a restart using the storage volume.
6. Publish the versioned tag and `latest` only after every required check
   passes; inspect the published manifest to confirm `linux/amd64`.
7. Re-scan the published mutable `latest` tag and fail if fixable HIGH or CRITICAL
   vulnerabilities remain. Findings without a listed fix produce warnings; a
   clean rebuild completes successfully without a vulnerability warning.

Local developer tooling may provide filesystem, Dockerfile configuration, and
image scans. Keep generated reports out of image build contexts and version
control unless the user explicitly requests otherwise.

Use `hadolint` for Dockerfiles and `shellcheck` for shell scripts when those
files are introduced or changed. Consider SBOM generation, provenance, and
keyless signing when their operational ownership is defined; do not add signing
requirements that would prevent emergency vulnerability remediation.

## Downstream delivery and operations

The GHCR package must either be public or the Ragtime hosts must receive and
manage pull credentials. Do not silently turn a public Docker Hub dependency
into an inaccessible private GHCR dependency.

The downstream update procedure is:

```bash
docker compose pull qdrant
docker compose up -d qdrant
```

The existing named volumes must be retained. Do not recommend `docker compose
down -v` for an image update because it deletes Qdrant data.

For development, `latest` is acceptable. For controlled production rollouts,
prefer an explicit immutable `-custom.N` tag so rollback and provenance are
unambiguous.

GHCR retention must keep every tag a deployment may still pull, and keep it
pullable:

- the newest rebuild of each of the last four minor series, because Qdrant
  upgrades one minor version at a time; the three-node Ragtime suite selects
  at most one minor past the installed one;
- the platform and attestation manifests of every kept tag, which GHCR lists
  as untagged versions;
- every page of the package listing, since the oldest versions are on the
  last pages.

## Working principles

- Prefer small, additive, clearly documented changes.
- Explain security, runtime, and downstream operational impact whenever a
  change affects them.
- Do not disable, suppress, or downgrade security checks to make a workflow
  pass. State the root cause and whether a finding is fixable.
- Do not add services, change the Qdrant API surface, or alter the Ragtime
  deployment as a side effect of image hardening.
- Before commits or remote changes, inspect the working tree and current
  branch. Use a dedicated feature branch and obtain explicit user authorization
  before committing, pushing, merging, or changing remote state.

## Deliverables

For each meaningful change, report:

1. What changed.
2. Why it supports the image's security and update goal.
3. How to validate it locally or in GitHub Actions.
4. Downstream compatibility and rollout implications.
5. Any remaining vulnerabilities, limitations, or required operator action.

## CI Vulnerability Publication Policy

1. A clean security-triggered rebuild completes successfully without an intentional
   notification failure or a residual-vulnerability warning.
2. HIGH/CRITICAL OS and library findings with a fixed version listed by Trivy block
   publication and fail the workflow, including when pins or compatibility prevent
   adopting that fix automatically.
3. Findings without a listed fixed version do not block publication. Emit explicit
   GitHub warning annotations with CVE, package, installed version, and target;
   preserve the details in the job summary and retained scan evidence.
4. Apply the same decision to candidates, all published architectures, and final
   scans. Do not emit initial-scan warnings that can survive a successful remediation.
5. Scanner failures and missing, malformed, or incomplete reports remain errors.
   Never use ignored failures or discard unfixed findings to make the gate pass.
6. Keep build, runtime, unit-test, provenance, and publication checks active. Manual
   workflow entrypoints must use the same security gate.
