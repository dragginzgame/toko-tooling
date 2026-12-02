#!/usr/bin/env bash
# Shared companions: make/consumer.mk scripts/ci/fixture-lifecycle.sh
set -euo pipefail
unset MAKEFLAGS MFLAGS MAKEOVERRIDES GNUMAKEFLAGS MAKEFILES
root="${BASH_SOURCE[0]}"
[[ "$root" == /* ]] || root="$PWD/$root"
root="$(cd -P "${root%/*}/../../../.." && printf '%s/.' "$PWD")"
root="${root%/.}"
# shellcheck source=scripts/ci/fixture-lifecycle.sh
source "$root/scripts/ci/fixture-lifecycle.sh"
fixture="$(fixture_create "${TMPDIR:-/tmp}/publication-adapter.XXXXXX")"
fixture_complete=false
trap 'fixture_finish "$?" "$fixture" "Publication adapter fixture retained"' EXIT
mkdir -p "$fixture/bin" "$fixture/workspace with spaces"
export PUBLICATION_FIXTURE="$fixture"
cat > "$fixture/bin/git" <<'GIT'
#!/usr/bin/env bash
case "$1" in
    rev-parse)
        if [[ "$2" == --show-toplevel ]]; then printf '%s\n' "$PUBLICATION_FIXTURE/workspace with spaces";
        elif [[ "${PUB_DRIFT:-0}" == 1 && -e "$PUBLICATION_FIXTURE/verified" ]]; then printf '%040d\n' 2;
        else printf '%040d\n' 1; fi ;;
    status) [[ "${PUB_DIRTY:-0}" != 1 ]] || echo ' M Cargo.toml' ;;
    *) exit 99 ;;
esac
exit 0
GIT
cat > "$fixture/bin/cargo" <<'CARGO'
#!/usr/bin/env bash
set -euo pipefail
case "$1" in
    metadata)
        printf '%s\0' "$@" > "$PUBLICATION_FIXTURE/metadata-arguments"
        printf 'metadata\n' >> "$PUBLICATION_FIXTURE/events"
        cat "$PUBLICATION_FIXTURE/metadata.json"
        if [[ "${PUB_METADATA_FAILURE:-0}" == 1 ]]; then echo metadata-error >&2; exit 43; fi ;;
    publish)
        printf '%s\0' "$@" > "$PUBLICATION_FIXTURE/arguments"
        printf 'publish\n' >> "$PUBLICATION_FIXTURE/events"
        echo publication-output
        if [[ "${PUB_INTERRUPT:-0}" == 1 ]]; then kill -TERM "$PPID"; fi
        exit "${PUB_UPLOAD_STATUS:-0}" ;;
    *) exit 99 ;;
esac
CARGO
chmod +x "$fixture/bin/git" "$fixture/bin/cargo"
export PATH="$fixture/bin:$PATH"
cd "$fixture/workspace with spaces"
printf 'TOKO_TOOLING_ROOT := %s\n' "$root" > Makefile
cat >> Makefile <<'MAKE'
.DEFAULT_GOAL := help
TOKO_TOOLING_RUST := 0
PACKAGE := library
CARGO_PUBLISH_PACKAGES := library cli
CARGO_PUBLISH_REGISTRY := crates-io
CARGO_PUBLISH_VERIFY_TARGETS := prepare verify
include $(TOKO_TOOLING_ROOT)/make/consumer.mk
help:
	@echo help
prepare:
	@if [ "$${PUB_WAIT_PREPARE:-0}" = 1 ]; then sleep 1; fi
	@echo prepare >> "$$PUBLICATION_FIXTURE/events"
	@touch "$$PUBLICATION_FIXTURE/prepared"
	@if [ -n "$$HOOK_CASE" ]; then printf '%s\n' "$$CARGO_PUBLISH_SELECTION_DIR" > "$$PUBLICATION_FIXTURE/$$HOOK_CASE.selection"; fi
verify:
	@test -f "$$PUBLICATION_FIXTURE/prepared"
	@echo verify >> "$$PUBLICATION_FIXTURE/events"
	@touch "$$PUBLICATION_FIXTURE/verified"
	@if [ -n "$$HOOK_CASE" ]; then \
	    test "$$(cat "$$PUBLICATION_FIXTURE/$$HOOK_CASE.selection")" = "$$CARGO_PUBLISH_SELECTION_DIR" && \
	    test ! -e "$$CARGO_PUBLISH_ATTEMPT_DIR" && \
	    printf '%s\n' "$$CARGO_PUBLISH_MODE" "$$CARGO_PUBLISH_ATTEMPT_DIR" > "$$CARGO_PUBLISH_SELECTION_DIR/hook.receipt"; \
	fi
	@if [ "$$HOOK_CASE" = overlapping ]; then HOOK_CASE=successful PUB_VERIFY_STATUS=0 $(MAKE) --no-print-directory publish; fi
	@exit $${PUB_VERIFY_STATUS:-0}
MAKE
cat > "$fixture/metadata-original.json" <<'JSON'
{"version":1,"workspace_members":["library-id","cli-id"],"packages":[{"id":"library-id","name":"library","version":"1.2.3","source":null,"publish":null},{"id":"cli-id","name":"cli","version":"2.0.0","source":null,"publish":["crates-io"]}]}
JSON
reset_case() {
    rm -f "$fixture/arguments" "$fixture/metadata-arguments" "$fixture/prepared" "$fixture/verified"
    : > "$fixture/events"
    cp "$fixture/metadata-original.json" "$fixture/metadata.json"
    unset PUB_DRIFT PUB_DIRTY PUB_METADATA_FAILURE PUB_VERIFY_STATUS PUB_UPLOAD_STATUS PUB_WAIT_PREPARE
}
run() { make --no-print-directory "$@" > "$fixture/result.log" 2>&1; }
refuse() {
    local status=0
    run "$@" || status=$?
    [[ "$status" != 0 && ! -e "$fixture/arguments" ]] || { cat "$fixture/result.log"; exit 1; }
}
for goal in publish-check publish; do
    for selection in default library cli; do
        reset_case
        package_args=()
        selectors=(--package library@1.2.3 --package cli@2.0.0)
        if [[ "$selection" != default ]]; then
            package_args=("PACKAGE=$selection")
            if [[ "$selection" == library ]]; then selectors=(--package library@1.2.3); else selectors=(--package cli@2.0.0); fi
        fi
        run "$goal" ${package_args[@]+"${package_args[@]}"}
        printf '%s\n' metadata prepare verify publish > "$fixture/expected-events"
        cmp "$fixture/expected-events" "$fixture/events"
        printf '%s\0' publish --locked --registry crates-io "${selectors[@]}" > "$fixture/expected-arguments"
        [[ "$goal" != publish-check ]] || printf '%s\0' --dry-run >> "$fixture/expected-arguments"
        cmp "$fixture/expected-arguments" "$fixture/arguments"
    done
done
reset_case
CDPATH=. PUB_WAIT_PREPARE=1 run -j2 publish-check CARGO_PUBLISH_EVIDENCE_ROOT='relative evidence'
attempts=('relative evidence'/check.selection.*/arguments)
[[ ${#attempts[@]} == 1 && -f "${attempts[0]}" ]]
printf '%s\0' cargo publish --locked --registry crates-io --package library@1.2.3 --package cli@2.0.0 --dry-run > "$fixture/expected-arguments"
cmp "$fixture/expected-arguments" "${attempts[0]}"
printf '%s\n' metadata prepare verify publish > "$fixture/expected-events"
cmp "$fixture/expected-events" "$fixture/events"

# Structured fields retain exact argument bytes without evaluating shell text.
mkdir -p "selected project's" 'cache ; touch injected'
printf '[workspace]\n' > "selected project's/Cargo.toml"
manifest="$PWD/selected project's/Cargo.toml"
target_dir="$PWD/cache ; touch injected"
for feature in all named; do
    reset_case
    if [[ "$feature" == all ]]; then
        selected_features=(CARGO_PUBLISH_ALL_FEATURES=1)
        feature_arguments=(--all-features)
    else
        selected_features=('CARGO_PUBLISH_FEATURES=library/one cli/two;touch injected' CARGO_PUBLISH_NO_DEFAULT_FEATURES=1)
        feature_arguments=(--no-default-features --features 'library/one cli/two;touch injected')
    fi
    PUB_DIRTY=1 run publish-check "CARGO_PUBLISH_MANIFEST_PATH=$manifest" \
        "CARGO_PUBLISH_TARGET_DIR=$target_dir" CARGO_PUBLISH_CHECK_ALLOW_DIRTY=1 "${selected_features[@]}"
    printf '%s\0' publish --locked --registry crates-io --package library@1.2.3 --package cli@2.0.0 \
        --manifest-path "$manifest" --target-dir "$target_dir" "${feature_arguments[@]}" --allow-dirty --dry-run > "$fixture/expected-arguments"
    cmp "$fixture/expected-arguments" "$fixture/arguments"
    printf '%s\0' metadata --no-deps --locked --format-version 1 --manifest-path "$manifest" > "$fixture/expected-metadata"
    cmp "$fixture/expected-metadata" "$fixture/metadata-arguments"
    [[ ! -e injected ]]
done
reset_case
PUB_DIRTY=1 refuse publish CARGO_PUBLISH_CHECK_ALLOW_DIRTY=1
reset_case
run publish CARGO_PUBLISH_CHECK_ALLOW_DIRTY=1
if tr '\0' '\n' < "$fixture/arguments" | grep -Fx -- --allow-dirty; then exit 1; fi
for option in 'CARGO_PUBLISH_ALL_FEATURES=invalid' 'CARGO_PUBLISH_NO_DEFAULT_FEATURES=invalid' \
    'CARGO_PUBLISH_CHECK_ALLOW_DIRTY=invalid' 'CARGO_PUBLISH_FEATURES=--all' \
    'CARGO_PUBLISH_TARGET_DIR=missing directory' "CARGO_PUBLISH_MANIFEST_PATH=$fixture/metadata.json"; do
    reset_case
    refuse publish-check "$option"
    [[ ! -s "$fixture/events" ]]
done
reset_case
refuse publish-check CARGO_PUBLISH_ALL_FEATURES=1 CARGO_PUBLISH_FEATURES=one
[[ ! -s "$fixture/events" ]]
reset_case
refuse publish-check $'CARGO_PUBLISH_FEATURES=one\ntwo'
[[ ! -s "$fixture/events" ]]
ln -s "$manifest" "linked.toml"
reset_case
refuse publish-check "CARGO_PUBLISH_MANIFEST_PATH=$PWD/linked.toml"
[[ ! -s "$fixture/events" ]]

for selection in '' unknown 'library library' '--workspace' 'library;touch injected'; do
    reset_case
    refuse publish "PACKAGE=$selection"
    [[ ! -e "$fixture/verified" && ! -e injected ]]
done
for scenario in private registry version membership metadata malformed verify upload dirty drift locked; do
    reset_case
    case "$scenario" in
        private) sed 's/"publish":null/"publish":[]/' "$fixture/metadata-original.json" > "$fixture/metadata.json" ;;
        registry) sed 's/"crates-io"/"other"/' "$fixture/metadata-original.json" > "$fixture/metadata.json" ;;
        version) sed 's/1.2.3/1.2.3-beta/' "$fixture/metadata-original.json" > "$fixture/metadata.json" ;;
        membership) sed 's/"workspace_members":\["library-id","cli-id"\]/"workspace_members":["library-id"]/' "$fixture/metadata-original.json" > "$fixture/metadata.json" ;;
        metadata) export PUB_METADATA_FAILURE=1 ;;
        malformed) echo invalid > "$fixture/metadata.json" ;;
        verify) export PUB_VERIFY_STATUS=17 ;;
        upload) export PUB_UPLOAD_STATUS=37 ;;
        dirty) export PUB_DIRTY=1 ;;
        drift) export PUB_DRIFT=1 ;;
        locked) mkdir -p target/publication/.cargo-publication.lock; echo retained > target/publication/.cargo-publication.lock/owner ;;
    esac
    if [[ "$scenario" == upload ]]; then
        if run publish; then exit 1; fi
        [[ -s "$fixture/arguments" ]]
    else
        refuse publish
        if [[ "$scenario" == private || "$scenario" == registry || "$scenario" == version || "$scenario" == membership || "$scenario" == metadata || "$scenario" == malformed ]]; then
            [[ ! -e "$fixture/verified" ]]
        fi
    fi
done
[[ "$(cat target/publication/.cargo-publication.lock/owner)" == retained ]]
for selection in 'CARGO_PUBLISH_PACKAGES=' 'CARGO_PUBLISH_REGISTRY=--invalid' 'CARGO_PUBLISH_VERIFY_TARGETS=publish' 'CARGO_PUBLISH_VERIFY_TARGETS=--help'; do
    reset_case
    refuse publish "$selection"
    [[ ! -s "$fixture/events" ]]
done
for mode in -i -n -t -q; do
    reset_case
    refuse "$mode" publish
    [[ ! -s "$fixture/events" ]]
done

# Run a second upload during the first invocation's validation. Both resolve
# the same source and packages. Only the nested invocation reaches dispatch.
reset_case
context_parent="$PWD/hook evidence \$literal"
mkdir "$context_parent"
ln -s "$context_parent" hook-evidence
context_args=(CARGO_PUBLISH_EVIDENCE_ROOT=hook-evidence CARGO_PUBLISH_SELECTION_DIR=caller \
    CARGO_PUBLISH_ATTEMPT_DIR=caller CARGO_PUBLISH_MODE=caller)
if HOOK_CASE=overlapping PUB_VERIFY_STATUS=19 run publish "${context_args[@]}"; then exit 1; fi
HOOK_CASE=dry RELEASE_TIMING_JOURNAL="$fixture/hook-timing.jsonl" RELEASE_TIMING_ATTEMPT=dry \
    run publish-check "${context_args[@]}"
if HOOK_CASE=failed PUB_UPLOAD_STATUS=37 run publish "${context_args[@]}"; then exit 1; fi
if HOOK_CASE=interrupted PUB_INTERRUPT=1 run publish "${context_args[@]}"; then exit 1; fi

for receipt_case in overlapping successful dry failed interrupted; do
    selection_dir="$(cat "$fixture/$receipt_case.selection")"
    [[ "${selection_dir%/*}" == "$context_parent" ]]
    receipt="$selection_dir/hook.receipt"
    mode="$(sed -n '1p' "$receipt")"
    attempt="$(sed -n '2p' "$receipt")"
    expected_mode=publish
    [[ "$receipt_case" != dry ]] || expected_mode=check
    [[ "$mode" == "$expected_mode" && "$attempt" == "$context_parent/$mode.${selection_dir##*/}" ]]
    if [[ "$receipt_case" == overlapping ]]; then
        [[ ! -e "$attempt" ]]
        continue
    fi
    {
        printf '%s\n' "$mode"
        cat "$selection_dir/source"
        printf '%s\n' crates-io
        tr '\0' '\n' < "$selection_dir/packages.nul"
    } > "$fixture/expected-intent"
    cmp "$fixture/expected-intent" "$attempt/intent"
    case "$receipt_case" in
        successful|dry) [[ "$(cat "$attempt/status")" == 0 ]] ;;
        failed) [[ "$(cat "$attempt/status")" == 37 ]] ;;
        interrupted) [[ -f "$attempt/dispatch" && ! -e "$attempt/status" && -f "$context_parent/.cargo-publication.lock/owner" ]] ;;
    esac
done
echo 'Publication Make selection, metadata admission, validation ordering and retained dispatch passed (effects substituted)'
fixture_complete=true
