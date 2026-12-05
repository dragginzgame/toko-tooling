#!/usr/bin/env bash
# Shared companions: scripts/ci/prepare-cargo-failure-fixture.sh scripts/ci/fixture-lifecycle.sh scripts/ci/fixture-retention-probes.sh scripts/ci/extract-workflow-step.sh scripts/ci/prepare-script-fixture.sh
set -euo pipefail
ROOT="$0"
[[ "$ROOT" == /* ]] || ROOT="$PWD/$ROOT"
ROOT="$(cd -P "${ROOT%/*}/../.." && printf '%s/.' "$PWD")"
ROOT="${ROOT%/.}"
fixture="$(mktemp -d "${TMPDIR:-/tmp}/fixture-retention-test.XXXXXX")"
fixture="$(CDPATH="" cd -P -- "$fixture" && printf '%s/.' "$PWD")"
fixture="${fixture%/.}"
# shellcheck source=scripts/ci/fixture-lifecycle.sh
source "$ROOT/scripts/ci/fixture-lifecycle.sh"
# shellcheck source=scripts/ci/fixture-retention-probes.sh
source "$ROOT/scripts/ci/fixture-retention-probes.sh"
fixture_complete=false
trap 'fixture_finish "$?" "$fixture" "Retention fixtures retained"' EXIT
validation_directory_case() (
    cd "$fixture"
    mkdir repo temp
    cd repo
    printf 'broken:\n\t@echo diagnostic\n\t@exit 7\nlater:\n\t@touch should-not-run\n' > Makefile
    export RUNNER_TEMP="$fixture/temp" VALIDATION_REPOSITORY_ROOT="$PWD"
    export VALIDATION_LOG_DIR="$RUNNER_TEMP/validation" GITHUB_STEP_SUMMARY="$fixture/summary"
    if bash "$ROOT/scripts/ci/run-validation-targets.sh" --fail-fast broken later; then exit 1; fi
    [[ ! -e should-not-run ]]
    action="$ROOT/.github/actions/retain-failure-evidence"
    yq -o=json '.runs.steps' "$action/action.yml" > "$fixture/steps.json"
    bash "$ROOT/scripts/ci/extract-workflow-step.sh" "$fixture/steps.json" archive > "$fixture/archive.sh"
    export EVIDENCE_TEMP_ROOT="$RUNNER_TEMP" EVIDENCE_REPOSITORY_ROOT="$PWD" EVIDENCE_ACTION_ROOT="$action"
    export GITHUB_OUTPUT="$fixture/output"
    collect() { EVIDENCE_VALIDATION_DIRECTORY="$1" bash -eo pipefail "$fixture/archive.sh"; }
    collect validation
    archive="$(sed -n 's/^path=//p' "$GITHUB_OUTPUT")"
    mkdir "$fixture/unpacked"
    tar -xzf "$archive" -C "$fixture/unpacked"
    diff -r "$VALIDATION_LOG_DIR" "$fixture/unpacked/validation"
    runs=("$fixture/unpacked/validation"/validation.*)
    grep -q FAIL "${runs[0]}/timings.tsv"
    cmp "$GITHUB_STEP_SUMMARY" "${runs[0]}/github-summary.md"
    mkdir "$fixture/failing-bin"
    printf '#!/bin/sh\nexit 13\n' > "$fixture/failing-bin/tar"
    chmod +x "$fixture/failing-bin/tar"
    : > "$GITHUB_OUTPUT"
    if PATH="$fixture/failing-bin:$PATH" collect validation; then exit 1; fi
    [[ ! -s "$GITHUB_OUTPUT" ]]
    ln -s validation "$RUNNER_TEMP/redirect"
    mkdir "$RUNNER_TEMP/portable-fixtures"
    for invalid in missing redirect ../temp portable-fixtures; do
        : > "$GITHUB_OUTPUT"
        if collect "$invalid"; then exit 1; fi
        [[ ! -s "$GITHUB_OUTPUT" ]]
    done
)
portable_failure_case() (
    mkdir -p "$fixture/portable/bin"
    export RETENTION_REAL_BASH="$BASH"
    printf '#!%s\n' "$BASH" > "$fixture/portable/bin/bash"
    cat >> "$fixture/portable/bin/bash" <<'SCRIPT'
case "${1:-}" in
    */test-fixture-timing.sh) exit 24 ;;
esac
exec "$RETENTION_REAL_BASH" "$@"
SCRIPT
    chmod +x "$fixture/portable/bin/bash"
    status=0
    printf '#!/bin/sh\nexit 99\n' > "$fixture/portable/editor"
    chmod +x "$fixture/portable/editor"
    TMPDIR="$fixture/portable" PATH="$fixture/portable/bin:$PATH" \
        CARGO_RELEASE_METADATA_EDITOR="$fixture/portable/editor" CARGO_RELEASE_METADATA_MAX_BYTES=1 \
        "$BASH" "$ROOT/scripts/ci/test-portable-tools.sh" > "$fixture/portable.log" 2>&1 || status=$?
    [[ "$status" == 24 ]] || exit 1
    set -- "$fixture/portable"/toko-tooling-test.*
    [[ $# == 1 ]]
    awk -F '\t' 'END {exit !(NF == 3 && $1 == "test-fixture-timing.sh" && $3 == 24)}' "$1/timings.tsv"
)
if [[ $# == 1 && $1 == --portable-failure ]]; then
    portable_failure_case
    fixture_complete=true
    exit 0
fi
if [[ ${1:-} == --validation-directory || $# == 0 ]]; then
    validation_directory_case
    if [[ $# == 1 ]]; then fixture_complete=true; exit 0; fi
fi
if [[ $# != 0 && ! ( $# == 1 && "$1" == --vendor-only ) ]]; then
    echo 'usage: test-fixture-retention.sh [--vendor-only|--validation-directory|--portable-failure]' >&2; exit 2
fi
# Keep consumer identity distinct from the installed helper owner. Source the
# helper relatively, then change cwd before probing consumer-owned initialization.
(
    consumer="$fixture/vendor consumer"
    mkdir -p "$consumer/vendor/toko-tooling" "$fixture/vendor-probes"
    bash "$ROOT/scripts/ci/prepare-script-fixture.sh" "$ROOT" "$consumer/vendor/toko-tooling" \
        scripts/ci/fixture-retention-probes.sh
    printf 'consumer-owned\n' > "$consumer/identity"
    cat > "$consumer/owner.sh" <<'OWNER'
#!/usr/bin/env bash
set -euo pipefail
root=unused
[[ "$(cat "$root/identity")" == consumer-owned ]]
source "$root/vendor/toko-tooling/scripts/ci/fixture-lifecycle.sh"
fixture="$(fixture_create "$TMPDIR/consumer-owner.XXXXXX")"
fixture_complete=false
trap 'fixture_finish "$?" "$fixture" "Consumer owner retained"' EXIT
printf forbidden > "$root/body-ran"
OWNER
    cd "$consumer"
    # shellcheck source=scripts/ci/fixture-retention-probes.sh
    source vendor/toko-tooling/scripts/ci/fixture-retention-probes.sh
    cd "$fixture/vendor-probes"
    FIXTURE_PROBE_ROOT_VARIABLE=root fixture_probe_exits \
        "$consumer/owner.sh" "$fixture/vendor-probes" "$consumer" vendor || exit 1
    [[ ! -e "$consumer/scripts/ci/fixture-lifecycle.sh" && ! -e "$consumer/body-ran" ]]
)
# Subsequent producer probes own their own observation, outside that subshell.
fixture_probe_retained=''
if [[ "${1:-}" == --vendor-only ]]; then fixture_complete=true; exit 0; fi
"$BASH" "$ROOT/scripts/ci/test-fixture-assertion-probe.sh"
# Inject exits into disposable copies of actual fixtures immediately after their
# EXIT trap. No installer, release, or nested test body is dispatched. Exercise
# cleanup/status handling using this invocation's Bash (including 3.2).
mkdir -p "$fixture/exit-source/scripts/ci"
cp "$ROOT/scripts/ci/fixture-lifecycle.sh" "$fixture/exit-source/scripts/ci/"
cp "$ROOT/scripts/ci/fixture-retention-probes.sh" "$fixture/exit-source/scripts/ci/"
mkdir -p "$fixture/exit-input/src" "$fixture/exit-input/.githooks" "$fixture/exit-input/scripts/dev" "$fixture/exit-input/scripts/ci"
for input in src/lib.rs Cargo.toml Makefile README.md .githooks/pre-commit scripts/dev/install-git-hooks.sh scripts/ci/check-make-execution.sh; do
    printf 'retained input\n' > "$fixture/exit-input/$input"
done
printf '#!/bin/sh\nexit 99\n' > "$fixture/exit-input/prefix-checker"
chmod +x "$fixture/exit-input/prefix-checker"
export RETENTION_EXIT_PATH="$fixture/exit-path"
for name in format-tools tool-commands rust-tools release-runner host-tools ic-tools tool-downloads \
    fixture-retention snapshot-verifier runtime-panics prepare-common-tools \
    check-formatting-hooks installers evidence-download cargo-tool-versions \
    release-metadata cargo-release-metadata cargo-metadata rustsec-db \
    evidence-checksums crates-io-version release-commands release-delivery \
    snapshot-retirement make-format make-consumer checker-retention; do
    source="$ROOT/scripts/ci/test-$name.sh"
    probe_args=()
    if [[ "$name" == check-formatting-hooks ]]; then
        source="$ROOT/scripts/ci/$name.sh"
        probe_args=("$fixture/exit-input" src/lib.rs Cargo.toml --no-dependency-tables)
    fi
    FIXTURE_PROBE_DIRECTORY_VARIABLE=fixture
    probe_root_variable=ROOT
    [[ "$name" != release-runner ]] || FIXTURE_PROBE_DIRECTORY_VARIABLE=FIXTURE_ROOT
    [[ "$name" != installers ]] || FIXTURE_PROBE_DIRECTORY_VARIABLE=FIXTURE
    [[ "$name" != release-metadata ]] || FIXTURE_PROBE_DIRECTORY_VARIABLE=FIXTURE
    case "$name" in
        rustsec-db|crates-io-version|release-commands|release-delivery|make-format|make-consumer|checker-retention)
            probe_root_variable=root ;;
        evidence-checksums) FIXTURE_PROBE_DIRECTORY_VARIABLE=TEMPORARY ;;
        snapshot-retirement) FIXTURE_PROBE_DIRECTORY_VARIABLE=FIXTURE ;;
    esac
    if [[ "$name" == runtime-panics ]]; then
        FIXTURE_PROBE_DIRECTORY_VARIABLE=scratch
        probe_args=("$fixture/exit-input/prefix-checker")
    fi
    export FIXTURE_PROBE_DIRECTORY_VARIABLE
    FIXTURE_PROBE_ROOT_VARIABLE="$probe_root_variable" \
        fixture_probe_exits "$source" "$fixture" "$ROOT" "$name" ${probe_args[@]+"${probe_args[@]}"} || exit 1
    case "$name" in
        cargo-tool-versions|release-metadata|cargo-release-metadata|cargo-metadata|\
        rustsec-db|evidence-checksums|crates-io-version|release-commands|release-delivery|\
        snapshot-retirement|make-format|make-consumer|checker-retention)
            grep -F "$fixture_probe_retained" "$fixture/$name-cleanup-failure.log" > /dev/null ;;
    esac
    if [[ "$name" == ic-tools ]]; then
        grep -F 'IC fixture cleanup started:' "$fixture/$name-cleanup-failure.log" > /dev/null
        grep -E 'IC fixture cleanup finished: [0-9]+s, status 37' "$fixture/$name-cleanup-failure.log" > /dev/null
    fi
done

# Consumer fixtures use different local root names and can fail while reporting.
# Exercise the shared injector itself, preserving the original exit and evidence.
for root_name in TEST_ROOT scratch; do
    cat > "$fixture/consumer-root.sh" <<PROBE
#!/usr/bin/env bash
set -euo pipefail
$root_name="\$(mktemp -d "\${TMPDIR:-/tmp}/consumer-probe.XXXXXX")"
fixture_complete=false
source "$ROOT/scripts/ci/fixture-lifecycle.sh"
trap 'fixture_finish "\$?" "\$$root_name" "Consumer probe retained"' EXIT
PROBE
    FIXTURE_PROBE_DIRECTORY_VARIABLE="$root_name" TEST_ROOT="$fixture/unrelated-root" fixture_probe_exits "$fixture/consumer-root.sh" "$fixture" "$ROOT" "$root_name" || exit 1
    FIXTURE_PROBE_DIRECTORY_VARIABLE="$root_name" TEST_ROOT="$fixture/unrelated-root" fixture_probe_exit "$fixture/consumer-root.sh" "$fixture" "$ROOT" "$root_name" diagnostic || exit 1
    [[ ! -e "$fixture/unrelated-root" ]] || exit 1
done
# Consumer-owned initialization can use explicit lowercase root/directory names.
cat > "$fixture/consumer.sh" <<'PROBE'
#!/usr/bin/env bash
set -euo pipefail
repository_root="$(git rev-parse --show-toplevel)"
source "$repository_root/scripts/ci/fixture-lifecycle.sh"
temporary_root="$(mktemp -d "${TMPDIR:-/tmp}/consumer-retention.XXXXXX")"
fixture_complete=false
trap 'fixture_finish "$?" "$temporary_root" "Consumer retained"' EXIT
printf 'never execute the actual body\n' > "$RETENTION_SOURCE_ROOT/body-was-run"
PROBE
FIXTURE_PROBE_ROOT_VARIABLE=repository_root FIXTURE_PROBE_DIRECTORY_VARIABLE=temporary_root \
    fixture_probe_exits "$fixture/consumer.sh" "$fixture" "$ROOT" consumer || exit 1
[[ ! -e "$ROOT/body-was-run" ]] || exit 1
if fixture_probe_prefix "$fixture/consumer.sh" "$fixture/invalid.sh" ROOT 'bad;name' 'exit 0'; then exit 1; fi
[[ ! -e "$fixture/invalid.sh" ]] || exit 1
FIXTURE_PROBE_DIRECTORY_VARIABLE=fixture
export FIXTURE_PROBE_DIRECTORY_VARIABLE

# Unsupported layouts must refuse before executing even the initialization, and
# must not leave a partial (or previously successful) probe behind.
for layout in multiline absent trailing-comment; do
    cat > "$fixture/$layout.sh" <<'PROBE'
#!/usr/bin/env bash
printf forbidden > "$RETENTION_SHAPE_EFFECT"
PROBE
    case "$layout" in
        multiline)
            cat >> "$fixture/$layout.sh" <<'PROBE'
trap 'status=$?
exit "$status"' EXIT
PROBE
            ;;
        trailing-comment) printf "trap 'exit 0' EXIT # cleanup\n" >> "$fixture/$layout.sh" ;;
    esac
    printf 'stale generated probe\n' > "$fixture/rejected-prefix.sh"
    if fixture_probe_prefix "$fixture/$layout.sh" "$fixture/rejected-prefix.sh" \
        ROOT fixture 'exit 23' 2> "$fixture/$layout-render.log"; then exit 1; fi
    [[ ! -s "$fixture/rejected-prefix.sh" ]] || exit 1
    grep -F "$fixture/$layout.sh" "$fixture/$layout-render.log" > /dev/null
    grep -F 'single-line trap ACTION EXIT' "$fixture/$layout-render.log" > /dev/null
    if RETENTION_SHAPE_EFFECT="$fixture/unsupported-child-ran" fixture_probe_exit \
        "$fixture/$layout.sh" "$fixture" "$ROOT" "$layout" nonzero \
        2> "$fixture/$layout-exit.log"; then exit 1; fi
    [[ ! -e "$fixture/unsupported-child-ran" && ! -e "$fixture/$layout-nonzero.exit" ]] || exit 1
    [[ ! -s "$fixture/exit-source/scripts/ci/probe.sh" ]] || exit 1
done

# Consumer collectors may use another completion marker and a RUNNER_TEMP root.
# Exercise absolute, relative and aliased scratch paths without running bodies.
mkdir "$fixture/selected scratch"
ln -s "$fixture/selected scratch" "$fixture/scratch alias"
cat > "$fixture/collector.sh" <<'PROBE'
#!/usr/bin/env bash
set -euo pipefail
script_root=unused
source "$script_root/scripts/ci/fixture-lifecycle.sh"
metadata="$(fixture_create "$RUNNER_TEMP/collector.XXXXXX")"
collection_complete=false
trap 'status=$?; fixture_complete="$collection_complete"; fixture_finish "$status" "$metadata" "Collector retained"' EXIT
printf forbidden > "$script_root/collector-body-ran"
PROBE
relative_scratch="$(perl -MFile::Spec -e 'print File::Spec->abs2rel($ARGV[0], $ARGV[1])' "$fixture/selected scratch" "$ROOT")"
for scratch in "$fixture/selected scratch" "$relative_scratch" "$fixture/scratch alias"; do
    (cd "$ROOT" && CDPATH="$fixture" RUNNER_TEMP="$scratch" \
        FIXTURE_PROBE_ROOT_VARIABLE=script_root FIXTURE_PROBE_DIRECTORY_VARIABLE=metadata \
        FIXTURE_PROBE_COMPLETION_VARIABLE=collection_complete FIXTURE_PROBE_TEMPORARY_ROOT="$scratch" \
        fixture_probe_exits "$fixture/collector.sh" "$fixture" "$ROOT" collector) || exit 1
done
[[ ! -e "$ROOT/collector-body-ran" ]] || exit 1
# Reject injected completion-variable source before allocating or running a child.
if FIXTURE_PROBE_COMPLETION_VARIABLE='bad;name' fixture_probe_exit \
    "$fixture/collector.sh" "$fixture" "$ROOT" invalid-completion completed; then exit 1; fi
[[ ! -e "$fixture/invalid-completion-completed.exit" ]] || exit 1
# Temporary completion selections must not change the default caller contract.
FIXTURE_PROBE_ROOT_VARIABLE=repository_root FIXTURE_PROBE_DIRECTORY_VARIABLE=temporary_root \
    fixture_probe_exit "$fixture/consumer.sh" "$fixture" "$ROOT" default-after-custom completed || exit 1

# Repeated names must reject an early child exit even if an old receipt and its
# retained evidence (or successful cleanup) would otherwise match the outcome.
cat > "$fixture/reused-owner.sh" <<'PROBE'
#!/usr/bin/env bash
set -euo pipefail
ROOT=unused
source "$ROOT/scripts/ci/fixture-lifecycle.sh"
if [[ -n "${RETENTION_INIT_EXIT:-}" ]]; then exit "$RETENTION_INIT_EXIT"; fi
fixture="$(fixture_create "$TMPDIR/reused-owner.XXXXXX")"
fixture_complete=false
trap 'fixture_finish "$?" "$fixture" "Reused owner retained"' EXIT
PROBE
for outcome in nounset completed; do
    fixture_probe_exit "$fixture/reused-owner.sh" "$fixture" "$ROOT" reused "$outcome" || exit 1
    previous_retained="$fixture_probe_retained"
    early_status=1
    [[ "$outcome" != completed ]] || early_status=0
    status=0
    RETENTION_INIT_EXIT="$early_status" fixture_probe_exit \
        "$fixture/reused-owner.sh" "$fixture" "$ROOT" reused "$outcome" || status=$?
    [[ "$status" != 0 && -z "$fixture_probe_retained" && ! -e "$fixture/reused-$outcome.exit" ]] || exit 1
    if [[ "$outcome" == nounset ]]; then [[ -f "$previous_retained/exit-evidence" ]] || exit 1; fi
done

# A diagnostic fixture may intentionally keep its successful result.
cat > "$fixture/retained-owner.sh" <<'PROBE'
#!/usr/bin/env bash
set -euo pipefail
fixture="$(mktemp -d "${TMPDIR:-/tmp}/retained-owner.XXXXXX")"
fixture_complete=false
finish() {
    local status=$?
    [[ "$fixture_complete" == true || "$status" != 0 ]] || status=1
    exit "$status"
}
trap finish EXIT
PROBE
for outcome in nounset premature retained-completed failed-completion; do
    fixture_probe_exit "$fixture/retained-owner.sh" "$fixture" "$ROOT" retained "$outcome" || exit 1
done
# Retention is a caller assertion; a deleting owner cannot qualify this case.
if FIXTURE_PROBE_ROOT_VARIABLE=repository_root FIXTURE_PROBE_DIRECTORY_VARIABLE=temporary_root fixture_probe_exit "$fixture/consumer.sh" "$fixture" "$ROOT" wrong-retention retained-completed; then exit 1; fi

# Conditional callers must not mask a mismatch or continue to later cases.
cat > "$fixture/wrong-owner.sh" <<'PROBE'
#!/usr/bin/env bash
set -euo pipefail
fixture="$(mktemp -d "${TMPDIR:-/tmp}/contradicted-owner.XXXXXX")"
printf 'called\n' >> "$RETENTION_ASSERTION_EVENTS"
trap 'exit 23' EXIT
PROBE
status=0
RETENTION_ASSERTION_EVENTS="$fixture/probe-events" fixture_probe_exits \
    "$fixture/wrong-owner.sh" "$fixture" "$ROOT" contradicted > "$fixture/contradicted.log" 2>&1 || status=$?
[[ "$status" == 1 && "$(cat "$fixture/probe-events")" == called ]] || exit 1
printf '#!/usr/bin/env bash\nexit 0\n' > "$fixture/no-trap.sh"
status=0
fixture_probe_exit "$fixture/no-trap.sh" "$fixture" "$ROOT" no-trap completed \
    > "$fixture/no-trap.log" 2>&1 || status=$?
[[ "$status" != 0 ]] || exit 1

# Qualify cleanup independently of errexit: a caller can invoke its EXIT helper
# from a conditional, and diagnostics can fail after the original operation.
cat > "$fixture/cleanup-probe.sh" <<'PROBE'
#!/usr/bin/env bash
set -euo pipefail
source "$1"
directory="$2"
mode="$3"
fixture_complete=true
trap 'fixture_finish "$?" "$directory" "Cleanup probe retained" || exit 99' EXIT
case "$mode" in
    cleanup-failure) rm() { return 37; } ;;
    false-cleanup) rm() { return 0; } ;;
    reporting-failure) printf() { return 41; }; exit 23 ;;
    both-failures) rm() { return 37; }; printf() { return 41; } ;;
    relative) ;;
esac
PROBE
for mode in cleanup-failure false-cleanup reporting-failure both-failures relative; do
    directory="$fixture/cleanup-$mode"
    mkdir "$directory"
    printf 'payload\n' > "$directory/payload"
    selected="$directory"
    case "$mode" in
        cleanup-failure|both-failures) expected=37 ;;
        reporting-failure) expected=23 ;;
        false-cleanup) expected=1 ;;
        relative) expected=1; selected="cleanup-$mode" ;;
    esac
    status=0
    (cd "$fixture" && "$BASH" "$fixture/cleanup-probe.sh" \
        "$ROOT/scripts/ci/fixture-lifecycle.sh" "$selected" "$mode") \
        > "$fixture/cleanup-$mode.log" 2>&1 || status=$?
    [[ "$status" == "$expected" && "$(cat "$directory/payload")" == payload ]] || exit 1
done
# Exercise actual caller setup through its trap, then change cwd and retarget a
# TMPDIR alias. Cleanup must still address only the directory that was created.
mkdir "$fixture/physical parent" "$fixture/decoy" "$fixture/changed-cwd"
printf 'unrelated evidence\n' > "$fixture/decoy/payload"
export RETENTION_ALIAS="$fixture/tmp-alias" RETENTION_DECOY="$fixture/decoy"
export RETENTION_CHANGED_CWD="$fixture/changed-cwd"
for name in format-tools release-runner fixture-retention runtime-panics; do
    awk '
        { print }
        /^trap .* EXIT$/ { found=1; exit }
        END { if (!found) exit 1 }
    ' "$ROOT/scripts/ci/test-$name.sh" > "$fixture/exit-source/scripts/ci/anchor-probe.sh"
    cat >> "$fixture/exit-source/scripts/ci/anchor-probe.sh" <<'PROBE'
directory="${fixture:-${FIXTURE_ROOT:-${scratch:-}}}"
printf '%s\n' "$directory" > "$RETENTION_EXIT_PATH"
printf 'retained evidence\n' > "$directory/payload"
cd "$RETENTION_CHANGED_CWD"
rm "$RETENTION_ALIAS"
ln -s "$RETENTION_DECOY" "$RETENTION_ALIAS"
if [[ "$RETENTION_ANCHOR_OUTCOME" == failed ]]; then exit 23; fi
fixture_complete=true
PROBE
    for outcome in completed failed; do
        probe_args=("$outcome")
        [[ "$name" != runtime-panics ]] || probe_args=("$fixture/exit-input/prefix-checker")
        rm -f "$RETENTION_ALIAS"
        ln -s "$fixture/physical parent" "$RETENTION_ALIAS"
        status=0
        (cd "$fixture" && CDPATH="$fixture" TMPDIR=tmp-alias RETENTION_ANCHOR_OUTCOME="$outcome" "$BASH" \
            "$fixture/exit-source/scripts/ci/anchor-probe.sh" "${probe_args[@]}") \
            > "$fixture/anchor-$name-$outcome.log" 2>&1 || status=$?
        retained="$(cat "$RETENTION_EXIT_PATH")"
        [[ "$retained" == "$fixture/physical parent/"* ]] || exit 1
        if [[ "$outcome" == completed ]]; then
            [[ "$status" == 0 && ! -e "$retained" ]] || exit 1
        else
            [[ "$status" == 23 && "$(cat "$retained/payload")" == 'retained evidence' ]] || exit 1
        fi
        [[ "$(cat "$fixture/decoy/payload")" == 'unrelated evidence' ]] || exit 1
    done
done
# Exercise the Rust fixture's real Git guard and EXIT owner without dispatching
# its installer body. Expected-failure handling must not hide forbidden effects.
for operation in commit commit-tree tag push; do
    awk '
        { print }
        /^export PATH="\$fixture\/commands:\$PATH"$/ { found=1; exit }
        END { if (!found) exit 1 }
    ' "$ROOT/scripts/ci/test-rust-tools.sh" > "$fixture/exit-source/scripts/ci/git-guard.sh"
    cat >> "$fixture/exit-source/scripts/ci/git-guard.sh" <<'PROBE'
printf '%s\n' "$fixture" > "$RETENTION_EXIT_PATH"
if git -C "$fixture" -c user.name=Fixture "$RETENTION_GIT_OPERATION"; then exit 99; fi
fixture_complete=true
PROBE
    status=0
    RETENTION_GIT_OPERATION="$operation" TMPDIR="$fixture" "$BASH" "$fixture/exit-source/scripts/ci/git-guard.sh" \
        > "$fixture/git-guard-$operation.log" 2>&1 || status=$?
    [[ "$status" == 1 ]] || exit 1
    retained="$(cat "$RETENTION_EXIT_PATH")"
    [[ "$(cat "$retained/forbidden-git")" == "forbidden fixture Git command: $operation" ]] || exit 1
done
# Contradict successful command results in actual fixtures. Bash 3.2 does not
# apply errexit to a standalone [[ ... ]]; a completion flag alone cannot catch
# a failed assertion followed by successful commands and normal cleanup.
assertion_root="$fixture/assertion-source"
mkdir -p "$assertion_root/scripts/ci" "$fixture/assertion-digests" "$fixture/assertion-disk"
cp "$ROOT/scripts/ci/test-file-digests.sh" "$ROOT/scripts/ci/test-runner-disk-space.sh" "$ROOT/scripts/ci/fixture-lifecycle.sh" "$assertion_root/scripts/ci/"
export ASSERTION_CALLS="$fixture/digest-calls"
cat > "$assertion_root/scripts/ci/verify-file-checksum.sh" <<'SCRIPT'
#!/usr/bin/env bash
printf '%s\n' "$1" >> "$ASSERTION_CALLS"
if [[ "$1" == --print ]]; then
    printf '%064d\n' 0
else
    # The mismatched printed digest must prevent reaching verification.
    exit 23
fi
SCRIPT
status=0
TMPDIR="$fixture/assertion-digests" "$BASH" "$assertion_root/scripts/ci/test-file-digests.sh" \
    > "$fixture/assertion-digests.log" 2>&1 || status=$?
[[ "$status" == 1 && "$(cat "$ASSERTION_CALLS")" == --print ]] || exit 1
set -- "$fixture/assertion-digests"/file-digests.*
[[ $# == 1 && "$(cat "$1/file with spaces")" == abc ]] || exit 1

export ASSERTION_DISK_CHECKER="$ROOT/scripts/ci/check-runner-disk-space.sh"
cat > "$assertion_root/scripts/ci/check-runner-disk-space.sh" <<'SCRIPT'
#!/usr/bin/env bash
set -euo pipefail
status=0
"$BASH" "$ASSERTION_DISK_CHECKER" "$@" || status=$?
if [[ "$status" == 0 && "${DISK_FIXTURE:-}" != '' && "$*" == *'before build'* ]]; then
    # Capacity and command status are valid, but the observed path is wrong.
    printf 'wrong workspace\n' > "$DISK_FIXTURE/df-path"
fi
exit "$status"
SCRIPT
status=0
TMPDIR="$fixture/assertion-disk" "$BASH" "$assertion_root/scripts/ci/test-runner-disk-space.sh" \
    > "$fixture/assertion-disk.log" 2>&1 || status=$?
[[ "$status" == 1 ]] || exit 1
set -- "$fixture/assertion-disk"/runner-disk-test.*
[[ $# == 1 && "$(cat "$1/df-path")" == 'wrong workspace' &&
    "$(cat "$1/workspace [one]/artifact")" == 'retained build/evidence input' ]] || exit 1
grep -F 'before build: 4 MiB available; 4 MiB required' "$1/output.log" > /dev/null

mkdir "$fixture/bin" "$fixture/cloc"
printf '#!/bin/sh\nexit 23\n' > "$fixture/bin/cloc"
chmod +x "$fixture/bin/cloc"
# Isolate the report from this checkout's prepared host set so the failing
# cloc substitute exercises retention even when local tools take precedence.
mkdir -p "$fixture/source"
"$BASH" "$ROOT/scripts/ci/prepare-script-fixture.sh" "$ROOT" "$fixture/source" scripts/ci/test-cloc.sh
status=0
TMPDIR="$fixture/cloc" PATH="$fixture/bin:$PATH" RUSTUP_AUTO_INSTALL=0 \
    "$BASH" "$fixture/source/scripts/ci/test-cloc.sh" --scopes-only > "$fixture/cloc.log" 2>&1 || status=$?
[[ "$status" == 23 ]] || exit 1
set -- "$fixture/cloc"/shared-cloc-test.*
[[ $# == 1 && -f "$1/scopes/Cargo.toml" && -f "$1/scopes/src/lib.rs" ]] || exit 1

portable_failure_case

# Timing and child-stop behavior are qualified independently by
# test-fixture-timing.sh; no suite ordering is assumed here.

# Exercise the actual workflow's native qualification commands with a failed
# installer substitute, then check the final collector selects its evidence.
# This checks local ordering/paths; GitHub's upload service is qualified by CI.
yq -o json '.' "$ROOT/.github/workflows/ci.yml" > "$fixture/workflow.json"
yq -o json '.' "$ROOT/.github/actions/retain-failure-evidence/action.yml" > "$fixture/collector.json"
yq -o json '.' "$ROOT/.github/actions/prepare-common-tools/action.yml" > "$fixture/setup.json"
# Cache transport is optional; native setup/admission and the complete gate are
# mandatory unless the classifier admitted a reviewed documentation-only change.
# A main-only save follows native reuse, and carries the exact restore selection.
# shellcheck disable=SC2016 # GitHub expressions are literal workflow inputs.
jq -e --arg save_condition "\${{ needs.change-scope.outputs.scope != 'docs' && (github.event_name == 'push' && github.ref == 'refs/heads/main' && steps.tool-cache.outputs.cache-hit != 'true') }}" \
  --arg native_condition "needs.change-scope.outputs.scope != 'docs'" '
  .jobs["portable-regression"].steps | to_entries |
  map(select(.value.uses? | strings | startswith("actions/cache/restore@"))) as $restore |
  map(select(.value.uses? | strings | startswith("actions/cache/save@"))) as $save |
  map(select(.value.run == "bash scripts/ci/prepare-common-tools.sh")) as $setup |
  map(select(.value.id == "native-tool-reuse")) as $reuse |
  map(select(.value.id == "portable-tests")) as $gate |
  ($restore | length) == 1 and ($save | length) == 1 and
  ($setup | length) == 1 and ($reuse | length) == 1 and ($gate | length) == 1 and
  $restore[0].key < $setup[0].key and $setup[0].key < $reuse[0].key and
  $reuse[0].key < $save[0].key and $save[0].key < $gate[0].key and
  $save[0].value.if == $save_condition and
  $restore[0].value.with.key == $save[0].value.with.key and
  $restore[0].value.with.path == $save[0].value.with.path and
  $restore[0].value.with.path == "${{ steps.tool-cache-key.outputs.root }}/cargo-cache\n${{ steps.tool-cache-key.outputs.root }}/rust-*\n" and
  $restore[0].value.with["restore-keys"] == null and
  $restore[0].value["timeout-minutes"] <= 3 and $save[0].value["timeout-minutes"] <= 3 and
  all($setup[], $reuse[], $gate[]; .value.if == $native_condition and .value["continue-on-error"] != true)
' "$fixture/workflow.json" > /dev/null
# A failed regression gate must still fail the job and reach failure collection.
jq -e '
  .jobs["portable-regression"] as $job |
  [$job.steps[] | select(.id == "portable-tests")] as $gate |
  ($gate | length) == 1 and
  $gate[0]["continue-on-error"] != true
' "$fixture/workflow.json" > /dev/null
# shellcheck disable=SC2016 # GitHub expressions are literal workflow inputs.
jq -e --arg failure_condition "\${{ needs.change-scope.outputs.scope != 'docs' && (failure()) }}" '
  .jobs["portable-regression"].steps | to_entries |
  map(select(.value.run == "bash scripts/ci/prepare-common-tools.sh")) as $native |
  map(select(.value.uses == "./.github/actions/retain-failure-evidence" and .value.if == $failure_condition)) as $uploads |
  ($native | length) == 1 and ($uploads | length) == 1 and
  $uploads[0].key > $native[0].key and $uploads[0].key == length - 1 and
  $uploads[0].value.with["temp-root"] == "${{ runner.temp }}" and
  $uploads[0].value.with["repository-root"] == "${{ github.workspace }}"
' "$fixture/workflow.json" > /dev/null
jq -e '.runs.steps | map(select(.uses? | strings | startswith("actions/upload-artifact@"))) |
  length == 1 and .[0].with["if-no-files-found"] == "error"' "$fixture/collector.json" > /dev/null
jq -e '.runs.steps' "$fixture/setup.json" > "$fixture/setup-steps.json"
jq -e '.runs.steps' "$fixture/collector.json" > "$fixture/collector-steps.json"
bash "$ROOT/scripts/ci/extract-workflow-step.sh" "$fixture/setup-steps.json" prepare-tools > "$fixture/native-step.sh"
bash "$ROOT/scripts/ci/extract-workflow-step.sh" "$fixture/collector-steps.json" archive > "$fixture/collect.sh"
for phase in install check; do
    native="$fixture/native-$phase"
    mkdir -p "$native/scripts/dev" "$native/temp"
    bash "$ROOT/scripts/ci/prepare-script-fixture.sh" "$ROOT" "$native" make/tools.mk
    printf 'LOCAL_TOOL_INSTALL_TARGETS += install-ic-tools\nLOCAL_TOOL_CHECK_TARGETS += ic-tools-check\ninclude make/tools.mk\n' > "$native/Makefile"
    for tool in host rust; do
        printf '#!/usr/bin/env bash\nexit 0\n' > "$native/scripts/dev/install-$tool-tools.sh"
    done
    cat > "$native/scripts/dev/install-ic-tools.sh" <<'SCRIPT'
#!/usr/bin/env bash
set -euo pipefail
[[ "${!#}" != --preflight ]] || exit 0
mkdir -p .tools/ic-set.fixture
printf 'retained installed input\n' > .tools/ic-set.fixture/payload
selected=install
for arg in "$@"; do
    [[ "$arg" != --check ]] || selected=check
done
echo "native fixture: $selected"
[[ "$selected" != "$RETENTION_FAIL_IC_PHASE" ]] || exit 23
SCRIPT
    status=0
    (cd "$native"; RUNNER_TEMP="$native/temp" RETENTION_FAIL_IC_PHASE="$phase" \
        ACTION_ROOT="$ROOT/.github/actions/prepare-common-tools" \
        GITHUB_WORKSPACE="$native" GITHUB_PATH="$native/github-path" \
        "$BASH" --noprofile --norc -e -o pipefail "$fixture/native-step.sh") \
        > "$native/command.log" 2>&1 || status=$?
    # GNU Make reports a failed recipe as status 2; the installer evidence stays.
    [[ "$status" == 2 && -f "$native/.tools/ic-set.fixture/payload" ]] || exit 1
    printf 'retained formatter diff\n' > "$native/temp/formatting.fixture"
    EVIDENCE_TEMP_ROOT="$native/temp" EVIDENCE_REPOSITORY_ROOT="$native" \
        EVIDENCE_ACTION_ROOT="$ROOT/.github/actions/retain-failure-evidence" \
        RUNNER_TEMP="$native/temp" GITHUB_OUTPUT="$native/archive-output" \
        "$BASH" --noprofile --norc -e -o pipefail "$fixture/collect.sh"
    archive="$(sed -n 's/^path=//p' "$native/archive-output")"
    mkdir "$native/unpacked"
    tar -xzf "$archive" -C "$native/unpacked"
    cmp "$native/.tools/ic-set.fixture/payload" "$native/unpacked/.tools/ic-set.fixture/payload"
    cmp "$native/temp/tools-$phase.log" "$native/unpacked/tools-$phase.log"
    cmp "$native/temp/formatting.fixture" "$native/unpacked/formatting.fixture"
    grep -Fx "native fixture: $phase" "$native/unpacked/tools-$phase.log" > /dev/null
done
# Exercise the real Rust installer through the complete common setup route.
# Cargo alone is substituted, failing after it has produced build evidence.
native="$fixture/native-rust"
mkdir -p "$native/temp" "$native/bin"
bash "$ROOT/scripts/ci/prepare-script-fixture.sh" "$ROOT" "$native" make/tools.mk
cat > "$native/Makefile" <<'MAKE'
include make/tools.mk
# Host/IC effects are substituted; the Rust installer and collector are real.
install-host-tools install-ic-tools:
	@:
MAKE
bash "$ROOT/scripts/ci/prepare-cargo-failure-fixture.sh" "$native/cargo-fixture"
export TOKO_TOOLING_STORE="$native/store"
for phase in install check; do
    target=install-tools
    [[ "$phase" != check ]] || target=rust-tools-check
    status=0
    PATH="$native/cargo-fixture/bin:$PATH" make --no-print-directory -C "$native" TOKO_TOOLING_ROOT="$ROOT" \
        IC_TOOL_PINS="$ROOT/ci/ic-tools.tsv" RUST_TOOL_VERSIONS="$ROOT/ci/tool-versions.env" "$target" \
        2>&1 | tee "$native/temp/rust-tools-$phase.log" > "$native/$phase.log" || status=$?
    set -- "$TOKO_TOOLING_STORE"/rust-*/set.*
    [[ "$status" == 2 && $# == 1 && -f "$1/build/failed-build.txt" ]] || exit 1
    attempt="$1"
    archived_attempt="${attempt#"$TOKO_TOOLING_STORE/"}"
    mkdir -p "$native/.tools/rust/fixture-1.0.0-bin-fixture-release/installed/build"
    printf 'retained admitted-slot evidence\n' > "$native/.tools/rust/fixture-1.0.0-bin-fixture-release/installed/build/evidence"
    for compact in false true; do
        EVIDENCE_TEMP_ROOT="$native/temp" EVIDENCE_REPOSITORY_ROOT="$native" EVIDENCE_COMPACT="$compact" \
            EVIDENCE_ACTION_ROOT="$ROOT/.github/actions/retain-failure-evidence" \
            RUNNER_TEMP="$native/temp" GITHUB_OUTPUT="$native/archive-$phase-$compact" \
            "$BASH" --noprofile --norc -e -o pipefail "$fixture/collect.sh"
        archive="$(sed -n 's/^path=//p' "$native/archive-$phase-$compact")"
        unpacked="$native/unpacked-$phase-$compact"
        mkdir "$unpacked"
        tar -xzf "$archive" -C "$unpacked"
        cmp "$attempt/build/failed-build.txt" "$unpacked/$archived_attempt/build/failed-build.txt"
        cmp "$native/.tools/rust/fixture-1.0.0-bin-fixture-release/installed/build/evidence" "$unpacked/.tools/rust/fixture-1.0.0-bin-fixture-release/installed/build/evidence"
        cmp "$native/temp/rust-tools-$phase.log" "$unpacked/rust-tools-$phase.log"
    done
done
grep -F 'injected Cargo installation failure' "$native/temp/rust-tools-install.log" >/dev/null
grep -F 'missing or invalid shared Cargo tool' "$native/temp/rust-tools-check.log" >/dev/null
# Final links are preserved without their targets. Redirected parents must
# neither leak external files nor prevent collection of the original setup log.
for route in .tools .tools/rust .tools/rust/build; do
    linked="$fixture/linked-${route//\//-}"
    mkdir -p "$linked/temp" "$linked/$(dirname "$route")" "$linked/outside/build"
    printf 'not selected\n' > "$linked/outside/build/private-input"
    ln -s "$linked/outside" "$linked/$route"
    printf 'Rust setup refused a link\n' > "$linked/temp/rust-tools-check.log"
    EVIDENCE_TEMP_ROOT="$linked/temp" EVIDENCE_REPOSITORY_ROOT="$linked" \
        EVIDENCE_ACTION_ROOT="$ROOT/.github/actions/retain-failure-evidence" \
        RUNNER_TEMP="$linked/temp" GITHUB_OUTPUT="$linked/archive-output" \
        "$BASH" --noprofile --norc -e -o pipefail "$fixture/collect.sh"
    mkdir "$linked/unpacked"
    tar -xzf "$(sed -n 's/^path=//p' "$linked/archive-output")" -C "$linked/unpacked"
    cmp "$linked/temp/rust-tools-check.log" "$linked/unpacked/rust-tools-check.log"
    if [[ "$route" == .tools/rust/build ]]; then
        [[ -L "$linked/unpacked/$route" && "$(readlink "$linked/unpacked/$route")" == "$linked/outside" ]] || exit 1
    else
        [[ ! -e "$linked/unpacked/.tools" ]] || exit 1
    fi
    [[ ! -e "$linked/unpacked/outside" ]] || exit 1
done
# Execute the actual compact download verifier against a payload with the four
# current producer logs. Installer/selector checks above own tool qualification;
# this boundary owns byte comparisons after transport, including corrupt logs.
jq -e '.jobs["portable-regression"].steps' "$fixture/workflow.json" > "$fixture/portable-steps.json"
bash "$ROOT/scripts/ci/extract-workflow-step.sh" "$fixture/portable-steps.json" verify-compact-tools \
    > "$fixture/verify-compact.sh"
compact="$fixture/compact"
mkdir -p "$compact/ci" "$compact/.tools/ic" "$compact/.tools/ic-set.candidate/bin" \
    "$compact/temp/portable-fixtures/native-retention/temp" \
    "$compact/temp/compact-tools-downloaded" "$compact/data/tool-evidence.fixture/host" \
    "$compact/data/tool-evidence.fixture/ic" "$compact/data/.tools/ic-set.candidate/bin"
cp "$ROOT/ci/tool-versions.env" "$ROOT/ci/ic-tools.tsv" "$compact/ci/"
cp "$compact/ci/tool-versions.env" "$compact/data/tool-evidence.fixture/host/caller-pins"
cp "$compact/ci/ic-tools.tsv" "$compact/data/tool-evidence.fixture/ic/caller-pins"
for kind in host ic; do
    printf '%s\n' "$compact/.tools/$kind-set.verified" > "$compact/data/tool-evidence.fixture/$kind/selection.txt"
    printf 'verified fixture\n' > "$compact/data/tool-evidence.fixture/$kind/check.log"
done
for receipt in pins.tsv tools host files.sha256; do
    printf 'receipt %s\n' "$receipt" > "$compact/.tools/ic/$receipt"
    cp "$compact/.tools/ic/$receipt" "$compact/data/tool-evidence.fixture/ic/$receipt"
done
printf '#!/bin/sh\nexit 1\n' > "$compact/.tools/ic-set.candidate/bin/quill"
chmod +x "$compact/.tools/ic-set.candidate/bin/quill"
cp -p "$compact/.tools/ic-set.candidate/bin/quill" "$compact/data/.tools/ic-set.candidate/bin/quill"
for log in ic-tools-install ic-tools-check rust-tools-install rust-tools-check; do
    printf 'original %s failure\n' "$log" > "$compact/temp/portable-fixtures/native-retention/temp/$log.log"
    cp "$compact/temp/portable-fixtures/native-retention/temp/$log.log" "$compact/data/$log.log"
done
for damaged in none ic-tools-install ic-tools-check rust-tools-install rust-tools-check; do
    if [[ "$damaged" != none ]]; then printf 'corrupt log\n' > "$compact/data/$damaged.log"; fi
    tar -czf "$compact/temp/compact-tools-downloaded/evidence.tar.gz" -C "$compact/data" .
    status=0
    (cd "$compact"; RUNNER_TEMP="$compact/temp" EVIDENCE_CANDIDATE=ic-set.candidate \
        "$BASH" --noprofile --norc -e -o pipefail "$fixture/verify-compact.sh") \
        > "$compact/verify-$damaged.log" 2>&1 || status=$?
    if [[ "$damaged" == none ]]; then [[ "$status" == 0 ]] || exit 1; else [[ "$status" != 0 ]] || exit 1; fi
    rm -rf "$compact/temp/compact-tools-downloaded/payload"
    if [[ "$damaged" != none ]]; then cp "$compact/temp/portable-fixtures/native-retention/temp/$damaged.log" "$compact/data/$damaged.log"; fi
done
echo 'Failed fixture status and input retention checks passed'
fixture_complete=true
