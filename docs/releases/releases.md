# Common release commands
<!-- Shared companions: docs/releases/release-adapters.md docs/releases/cargo-publication.md docs/releases/release-batches.md docs/releases/release-group-validation.md docs/releases/release-validation-reuse.md rules/contributions.md rules/rust-workspaces.md scripts/ci/check-release-source.sh rules/engineering-details.md -->

An unqualified deploy pushes the prepared version to GitHub first. Then publish
the same version of each selected crate eligible for crates.io. Read the effective
package setting, including workspace inheritance: an unrestricted versioned
package or a registry list containing `crates-io` permits publication;
`publish = false` or a list excluding crates.io gives Git-only delivery.
Start the next version with the next batch once delivery is verified.

## Required workflow

1. Identify the selected repository, release group, delivery branch, publishable
   packages and release kind. Use the repository's adapters and approved
   validation gate. Check the [delivery scope](../../rules/contributions.md#delegated-delivery)
   and [supplier selections](../../TOKO-TOOLING.md#current-dependencies-and-upstream-independence)
   before freezing the candidate.
2. Commit the reviewed work and pending changelog. For a fresh attempt run one
   of `make release-patch`, `make release-minor` or `make release-major`.
   Pass `RELEASE_GROUP` for a selected group. For deploy, check that the runner will deliver the prepared
   version. A command that would advance past it is a workflow mismatch. For coordinated
   releases use the [batch workflow](release-batches.md).
3. Let the runner perform preflight, validate, prepare metadata, commit and
   deliver the tag and branch. Respect branch protections and required reviews.
   Toko Tooling validates its source bundle with `make release-basic` through
   the runner. Consumers use their own qualified gate.
4. Verify the remote branch and tag. For a delivery request, finish publication
   of each affected eligible package and verify registry availability.
   Apply the [post-push review](../../TOKO-TOOLING.md#post-push-review).

## Decide whether publication is needed

Use the [package impact criteria](release-adapters.md#publication-impact-assessment).
Inspect what changed in the published archive, including bundled scripts,
documentation and metadata. Use the owning group's publication policy and
[Cargo publication workflow](cargo-publication.md). Private source-only groups
finish with Git delivery. Verify an existing registry version before retrying
an interrupted upload.

## PR delivery

Captured batches require direct delivery. For a standard release, use the
repository's configured delivery mode. With `RELEASE_DELIVERY=pr`, the
runner prepares the release PR. After the authorized merge, resume the same
version and mode so the merged commit receives fresh validation and its exact
tag. See [PR adapter requirements](release-adapters.md#pr-adapters-and-retained-state).

## Authority and recovery

Inspect the failed phase, retained logs and remote refs before choosing a retry.

| Original attempt | Recovery |
| --- | --- |
| Standard runner with a saved preparation intent | Run `make release-resume VERSION=X.Y.Z` with the original delivery mode. If only a separate publication step failed, verify registry state and recover publication against the delivered tag. |
| Captured batch, including a single group selected by `RELEASE_GROUP` | From the original checkout run `make release-batch-status BATCH=batch-XXXXXXXX` with the recorded batch ID. Follow the [batch recovery procedure](release-batches.md) and use `make release-batch-resume BATCH=batch-XXXXXXXX`. An uncertain upload requires registry reconciliation before resuming. |

See the [journal query](release-adapters.md#read-only-release-journal-query),
[stage-specific recovery](release-validation-reuse.md#failure-specific-recovery)
and [release adapter reference](release-adapters.md) when diagnosing or
changing the underlying workflow.
