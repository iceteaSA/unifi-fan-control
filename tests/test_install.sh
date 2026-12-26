#!/bin/bash
###############################################################################
# Verified installer behavior tests.
###############################################################################
set -euo pipefail

# shellcheck source=tests/lib/harness.sh
source "$(dirname "$0")/lib/harness.sh"

setup_sandbox
trap teardown_sandbox EXIT

INSTALLER="$REPO_ROOT/install.sh"
PAYLOAD_FILES=(fan-control.sh uninstall.sh fan-control.service VERSION)

cat >"$SANDBOX/bin/id" <<'STUB'
#!/usr/bin/env bash
if [[ "$1" == "-u" ]]; then
    echo 0
    exit 0
fi
exec /usr/bin/id "$@"
STUB
chmod +x "$SANDBOX/bin/id"

cat >"$SANDBOX/bin/systemctl" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$SYSTEMCTL_LOG"
if [[ "$1" == "is-active" ]]; then
    if [[ "${MOCK_SYSTEMCTL_ACTIVE:-0}" == 1 ]]; then
        exit 0
    fi
    if [[ "${MOCK_SYSTEMCTL_ACTIVE:-}" == after-manage ]] && \
        grep -Eq '^(enable|restart)' "$SYSTEMCTL_LOG"; then
        exit 0
    fi
    exit 1
fi
if [[ "${MOCK_SYSTEMCTL_FAIL:-}" == "$1" ]]; then
    exit 1
fi
# Only the first restart starts the new version. The second one is the rollback.
if [[ "$1" == restart && -n "${MOCK_SYSTEMCTL_BREAK_VERSION:-}" ]] && \
    (($(grep -c '^restart' "$SYSTEMCTL_LOG") == 1)); then
    echo broken >"$MOCK_SYSTEMCTL_BREAK_VERSION"
fi
STUB
chmod +x "$SANDBOX/bin/systemctl"

cat >"$SANDBOX/bin/curl" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail

printf '%s\n' "$*" >>"$CURL_LOG"
output_file=""
write_format=""
url=""
while (($# > 0)); do
    case "$1" in
        -o)
            output_file="$2"
            shift 2
            ;;
        -w)
            write_format="$2"
            shift 2
            ;;
        --max-filesize)
            shift 2
            ;;
        -*)
            shift
            ;;
        *)
            url="$1"
            shift
            ;;
    esac
done

    case "${MOCK_CURL_FAIL:-}" in
        1)
            exit 22
            ;;
        asset-dns)
            if [[ "$url" == *.tar.gz ]]; then
                echo "curl: (6) Could not resolve host: release-assets.githubusercontent.com" >&2
                exit 6
            fi
            ;;
        fallback-timeout)
            if [[ "$url" == *raw.githubusercontent.com/* ]]; then
                echo "curl: (28) Connection timed out after 10001 milliseconds" >&2
                exit 28
            fi
            if [[ "$url" == *.tar.gz ]]; then
                echo "curl: (6) Could not resolve host: release-assets.githubusercontent.com" >&2
                exit 6
            fi
            ;;
        archive-http)
            if [[ "$url" == *.tar.gz ]]; then
                echo "curl: (22) The requested URL returned error: 404" >&2
                exit 22
            fi
            ;;
    esac

if [[ -n "$write_format" ]]; then
    printf '%s' "${MOCK_LATEST_URL:?missing latest redirect URL}"
    exit 0
fi

case "$url" in
    */SHA256SUMS)
        cp "${MOCK_SUMS:?missing checksum fixture}" "$output_file"
        ;;
    *.tar.gz)
        cp "${MOCK_ARCHIVE:?missing archive fixture}" "$output_file"
        ;;
    */fan-control.sh|*/uninstall.sh|*/fan-control.service|*/VERSION)
        cp "${MOCK_BRANCH_DIR:?missing branch fixture}/${url##*/}" "$output_file"
        ;;
    *)
        echo "unexpected curl URL: $url" >&2
        exit 2
        ;;
esac
STUB
chmod +x "$SANDBOX/bin/curl"

make_payload_dir() {
    local directory="$1"
    local version="$2"

    mkdir -p "$directory"
    cp "$REPO_ROOT/fan-control.sh" "$directory/fan-control.sh"
    cp "$REPO_ROOT/uninstall.sh" "$directory/uninstall.sh"
    cp "$REPO_ROOT/fan-control.service" "$directory/fan-control.service"
    printf '%s\n' "$version" >"$directory/VERSION"
}

make_release_fixture() {
    local case_dir="$1"
    local version="$2"
    local payload_dir="$case_dir/payload"
    local archive_name="unifi-fan-control-v${version}.tar.gz"
    local archive="$case_dir/$archive_name"
    local checksum

    make_payload_dir "$payload_dir" "$version"
    tar -czf "$archive" -C "$payload_dir" "${PAYLOAD_FILES[@]}"
    checksum=$(sha256sum "$archive" | awk '{print $1}')
    {
        printf '%s  unrelated.tar.gz\n' "$(printf '0%.0s' {1..64})"
        printf '%s  %s\n' "$checksum" "$archive_name"
    } >"$case_dir/SHA256SUMS"
}

rebuild_release_fixture() {
    local archive_name="unifi-fan-control-v${MOCK_VERSION}.tar.gz"
    local archive="$CASE_DIR/$archive_name"
    local checksum

    tar -czf "$archive" -C "$CASE_DIR/payload" "${PAYLOAD_FILES[@]}"
    checksum=$(sha256sum "$archive" | awk '{print $1}')
    printf '%s  %s\n' "$checksum" "$archive_name" >"$CASE_DIR/SHA256SUMS"
}

write_comment_payload() {
    local destination="$1"
    local bytes="$2"

    dd if=/dev/zero bs=1 count="$bytes" status=none | tr '\000' '#' >"$destination"
    printf '\n' >>"$destination"
}

append_tar_entry() {
    local archive="$1"
    local name="$2"
    local type="$3"
    local header="$archive.header"
    local body="${4-payload}"
    local size_mode="${5:-normal}"
    local checksum
    local padding

    if [[ "$type" != 0 ]]; then
        body=""
    fi
    dd if=/dev/zero of="$header" bs=512 count=1 status=none
    printf '%s' "$name" | dd of="$header" bs=1 seek=0 conv=notrunc status=none
    printf '0000644\0' | dd of="$header" bs=1 seek=100 conv=notrunc status=none
    printf '0000000\0' | dd of="$header" bs=1 seek=108 conv=notrunc status=none
    printf '0000000\0' | dd of="$header" bs=1 seek=116 conv=notrunc status=none
    if [[ "$size_mode" == empty ]]; then
        dd if=/dev/zero of="$header" bs=1 seek=124 count=12 conv=notrunc status=none
    else
        printf '%011o\0' "${#body}" | dd of="$header" bs=1 seek=124 conv=notrunc status=none
    fi
    printf '%011o\0' 0 | dd of="$header" bs=1 seek=136 conv=notrunc status=none
    printf '        ' | dd of="$header" bs=1 seek=148 conv=notrunc status=none
    printf '%s' "$type" | dd of="$header" bs=1 seek=156 conv=notrunc status=none
    if [[ "$type" == 1 || "$type" == 2 ]]; then
        printf 'uninstall.sh' | dd of="$header" bs=1 seek=157 conv=notrunc status=none
    fi
    if [[ "$type" == 3 ]]; then
        printf '0000000\0' | dd of="$header" bs=1 seek=329 conv=notrunc status=none
        printf '0000000\0' | dd of="$header" bs=1 seek=337 conv=notrunc status=none
    fi
    printf 'ustar\0' | dd of="$header" bs=1 seek=257 conv=notrunc status=none
    printf '00' | dd of="$header" bs=1 seek=263 conv=notrunc status=none
    checksum=$(od -An -v -tu1 "$header" | awk '{ for (i = 1; i <= NF; i++) sum += $i } END { print sum }')
    printf '%06o\0 ' "$checksum" | dd of="$header" bs=1 seek=148 conv=notrunc status=none
    padding=$(((512 - (${#body} % 512)) % 512))
    {
        cat "$header"
        printf '%s' "$body"
        dd if=/dev/zero bs=1 count="$padding" status=none
    } >>"$archive"
    rm -f "$header"
}

write_archive_checksum() {
    local archive="$1"
    local checksum

    checksum=$(sha256sum "$archive" | awk '{print $1}')
    printf '%s  unifi-fan-control-v%s.tar.gz\n' "$checksum" "$MOCK_VERSION" >"$CASE_DIR/SHA256SUMS"
}

compress_raw_archive() {
    local raw_archive="$1"
    local archive="$2"

    gzip -c "$raw_archive" >"$archive"
    rm -f "$raw_archive"
    write_archive_checksum "$archive"
}

make_handbuilt_release_archive() {
    local archive="$1"
    local raw_archive="$archive.raw"

    : >"$raw_archive"
    append_tar_entry "$raw_archive" fan-control.sh 0 $'#!/bin/bash\n'
    append_tar_entry "$raw_archive" uninstall.sh 0 $'#!/bin/bash\n'
    append_tar_entry "$raw_archive" fan-control.service 0 $'[Unit]\n'
    append_tar_entry "$raw_archive" VERSION 0 "$MOCK_VERSION"
    dd if=/dev/zero bs=512 count=2 status=none >>"$raw_archive"
    compress_raw_archive "$raw_archive" "$archive"
}

make_lone_zero_block_archive() {
    local archive="$1"
    local raw_archive="$archive.raw"

    : >"$raw_archive"
    append_tar_entry "$raw_archive" uninstall.sh 0 $'#!/bin/bash\n'
    dd if=/dev/zero bs=512 count=1 status=none >>"$raw_archive"
    append_tar_entry "$raw_archive" fan-control.sh 2
    append_tar_entry "$raw_archive" fan-control.service 0 $'[Unit]\n'
    append_tar_entry "$raw_archive" VERSION 0 "$MOCK_VERSION"
    dd if=/dev/zero bs=512 count=2 status=none >>"$raw_archive"
    compress_raw_archive "$raw_archive" "$archive"
}

make_empty_size_archive() {
    local archive="$1"
    local raw_archive="$archive.raw"

    : >"$raw_archive"
    append_tar_entry "$raw_archive" fan-control.sh 0 "" empty
    append_tar_entry "$raw_archive" ignored 0 ""
    append_tar_entry "$raw_archive" uninstall.sh 0 $'#!/bin/bash\n'
    append_tar_entry "$raw_archive" fan-control.service 0 $'[Unit]\n'
    append_tar_entry "$raw_archive" VERSION 0 "$MOCK_VERSION"
    dd if=/dev/zero bs=512 count=2 status=none >>"$raw_archive"
    compress_raw_archive "$raw_archive" "$archive"
}

stub_tar_for_header_walk() {
    local real_tar

    real_tar=$(command -v tar)
    cat >"$SANDBOX/bin/tar" <<STUB
#!/usr/bin/env bash
if [[ "\$1" == "-tzf" ]]; then
    printf '%s\n' fan-control.sh uninstall.sh fan-control.service VERSION
    exit 0
fi
if [[ "\$1" == "-xzf" ]]; then
    while (( \$# > 0 )); do
        case "\$1" in
            -C)
                payload_dir="\$2"
                shift 2
                ;;
            *)
                shift
                ;;
        esac
    done
    mkdir -p "\$payload_dir"
    printf '#!/bin/bash\n' >"\$payload_dir/fan-control.sh"
    printf '#!/bin/bash\n' >"\$payload_dir/uninstall.sh"
    printf '[Unit]\n' >"\$payload_dir/fan-control.service"
    printf '%s\n' "$MOCK_VERSION" >"\$payload_dir/VERSION"
    exit 0
fi
exec "$real_tar" "\$@"
STUB
    chmod +x "$SANDBOX/bin/tar"
}

make_hostile_archive() {
    local archive="$1"
    local name="$2"
    local type="$3"
    local raw_archive="$archive.raw"

    : >"$raw_archive"
    if [[ "$name" == fan-control.sh && "$type" != 0 ]]; then
        append_tar_entry "$raw_archive" "$name" "$type"
    else
        append_tar_entry "$raw_archive" fan-control.sh 0 $'#!/bin/bash\n'
    fi
    append_tar_entry "$raw_archive" uninstall.sh 0 $'#!/bin/bash\n'
    append_tar_entry "$raw_archive" fan-control.service 0 $'[Unit]\n'
    append_tar_entry "$raw_archive" VERSION 0 "$MOCK_VERSION"
    if [[ "$name" != fan-control.sh || "$type" == 0 ]]; then
        append_tar_entry "$raw_archive" "$name" "$type"
    fi
    dd if=/dev/zero bs=512 count=2 status=none >>"$raw_archive"
    gzip -c "$raw_archive" >"$archive"
    rm -f "$raw_archive"
}

prepare_case() {
    local name="$1"
    CASE_DIR="$SANDBOX/$name"
    INSTALLER_DIR="$CASE_DIR/installer"
    INSTALL_DIR="$CASE_DIR/data/fan-control"
    SERVICE_FILE="$CASE_DIR/etc/systemd/system/fan-control.service"
    CURL_LOG="$CASE_DIR/curl.log"
    SYSTEMCTL_LOG="$CASE_DIR/systemctl.log"

    mkdir -p "$INSTALLER_DIR" "$INSTALL_DIR" "$(dirname "$SERVICE_FILE")"
    cp "$INSTALLER" "$INSTALLER_DIR/install.sh"
    : >"$CURL_LOG"
    : >"$SYSTEMCTL_LOG"
    export CURL_LOG SYSTEMCTL_LOG
}

install_environment() {
    env \
        FAN_CONTROL_INSTALL_DIR="$INSTALL_DIR" \
        FAN_CONTROL_SERVICE_FILE="$SERVICE_FILE" \
        FAN_CONTROL_ALLOW_CHOWN_FAILURE=1 \
        FAN_CONTROL_SYSTEMCTL=systemctl \
        FAN_CONTROL_RELEASE_BASE_URL="https://releases.example.invalid/project/releases" \
        CURL_LOG="$CURL_LOG" \
        SYSTEMCTL_LOG="$SYSTEMCTL_LOG" \
        MOCK_ARCHIVE="$CASE_DIR/unifi-fan-control-v${MOCK_VERSION}.tar.gz" \
        MOCK_SUMS="$CASE_DIR/SHA256SUMS" \
        MOCK_BRANCH_DIR="$CASE_DIR/branch" \
        MOCK_LATEST_URL="https://releases.example.invalid/project/releases/tag/v${MOCK_VERSION}" \
        MOCK_SYSTEMCTL_ACTIVE="${MOCK_SYSTEMCTL_ACTIVE:-after-manage}" \
        "$@" \
        bash "$INSTALLER_DIR/install.sh"
}

install_piped_environment() {
    (
        cd "$INSTALLER_DIR"
        # The cat is deliberate: it makes stdin a PIPE, reproducing the documented
        # `curl -fsSL ... | sudo bash` install. `bash < install.sh` would make stdin a
        # regular file instead -- a scenario no user hits -- so the linter's suggested
        # rewrite would silently weaken what this test covers.
        # shellcheck disable=SC2002
        cat install.sh | env \
            FAN_CONTROL_INSTALL_DIR="$INSTALL_DIR" \
            FAN_CONTROL_SERVICE_FILE="$SERVICE_FILE" \
            FAN_CONTROL_ALLOW_CHOWN_FAILURE=1 \
            FAN_CONTROL_SYSTEMCTL=systemctl \
            FAN_CONTROL_RELEASE_BASE_URL="https://releases.example.invalid/project/releases" \
            CURL_LOG="$CURL_LOG" \
            SYSTEMCTL_LOG="$SYSTEMCTL_LOG" \
            MOCK_ARCHIVE="$CASE_DIR/unifi-fan-control-v${MOCK_VERSION}.tar.gz" \
            MOCK_SUMS="$CASE_DIR/SHA256SUMS" \
            MOCK_BRANCH_DIR="$CASE_DIR/branch" \
            MOCK_LATEST_URL="https://releases.example.invalid/project/releases/tag/v${MOCK_VERSION}" \
            MOCK_SYSTEMCTL_ACTIVE="${MOCK_SYSTEMCTL_ACTIVE:-after-manage}" \
            "$@" \
            bash
    )
}

seed_old_install() {
    printf 'old daemon\n' >"$INSTALL_DIR/fan-control.sh"
    printf 'old uninstall\n' >"$INSTALL_DIR/uninstall.sh"
    printf 'old version\n' >"$INSTALL_DIR/VERSION"
    printf 'old service\n' >"$SERVICE_FILE"
}

assert_old_files() {
    assert_eq "$(cat "$INSTALL_DIR/fan-control.sh")" "old daemon" "daemon changed before validation: "
    assert_eq "$(cat "$INSTALL_DIR/uninstall.sh")" "old uninstall" "uninstall changed before validation: "
    assert_eq "$(cat "$INSTALL_DIR/VERSION")" "old version" "version changed before validation: "
    assert_eq "$(cat "$SERVICE_FILE")" "old service" "service changed before validation: "
}

assert_old_install() {
    assert_old_files
    assert_eq "$(cat "$SYSTEMCTL_LOG")" "" "systemctl ran before validation: "
}

assert_failed_install_keeps_destination() {
    if install_environment "$@"; then
        fail "installer accepted invalid input"
    fi
    assert_old_install
}

assert_failed_install_output() {
    local output

    if output=$(install_environment "$@" 2>&1); then
        fail "installer accepted invalid input"
    fi
    assert_old_install
    printf '%s\n' "$output"
}

assert_file_set() {
    local file

    for file in "${PAYLOAD_FILES[@]}"; do
        if [[ "$file" == fan-control.service ]]; then
            if [[ ! -f "$SERVICE_FILE" ]]; then
                fail "missing installed payload file: $file"
            fi
        elif [[ ! -f "$INSTALL_DIR/$file" ]]; then
            fail "missing installed payload file: $file"
        fi
    done
}

# Replace a tool with a stub that runs the real tool and does one action at one call.
# TOOL_FAIL_MATCH selects the call by its arguments. TOOL_ACTION is "fail" (the tool
# does nothing), or a signal for the installer that comes after the tool did its work.
# Each stub also records each moment at which an installed file is missing.
stub_file_tools() {
    local tool
    local real_tool

    for tool in cp mv chmod; do
        real_tool=$(command -v "$tool")
        cat >"$SANDBOX/bin/$tool" <<STUB
#!/usr/bin/env bash
arguments="$tool \$*"
status=0
if [[ "\${TOOL_ACTION:-}" == fail && "\$arguments" == \$TOOL_FAIL_MATCH ]]; then
    echo "\$arguments" >>"\$TOOL_LOG"
    exit 1
fi
"$real_tool" "\$@" || status=\$?
for file in \${EXPECTED_FILES:-}; do
    [[ -e "\$file" ]] || echo "\$file missing after: \$arguments" >>"\$TOOL_LOG.missing"
done
if [[ "\${TOOL_ACTION:-fail}" != fail && "\$arguments" == \$TOOL_FAIL_MATCH ]]; then
    echo "\$arguments" >>"\$TOOL_LOG"
    for signal in \$TOOL_ACTION; do
        kill -s "\$signal" "\$PPID"
    done
fi
exit "\$status"
STUB
        chmod +x "$SANDBOX/bin/$tool"
    done
}

remove_file_tool_stubs() {
    rm -f "$SANDBOX/bin/cp" "$SANDBOX/bin/mv" "$SANDBOX/bin/chmod"
}

installed_files() {
    printf '%s\n' "$INSTALL_DIR/fan-control.sh" "$INSTALL_DIR/uninstall.sh" "$SERVICE_FILE" "$INSTALL_DIR/VERSION"
}

# Content, mode and name of each file, so that a left temporary file also counts.
snapshot_files() {
    local file

    find "$INSTALL_DIR" "$(dirname "$SERVICE_FILE")" -type f | LC_ALL=C sort | while read -r file; do
        printf '%s %s %s\n' "$file" "$(stat -c%a "$file")" "$(sha256sum <"$file")"
    done
}

prepare_update_case() {
    prepare_case "$1"
    MOCK_VERSION=1.2.3
    make_payload_dir "$INSTALLER_DIR" "$MOCK_VERSION"
    seed_old_install
    printf 'MIN_TEMP=48\n' >"$INSTALL_DIR/config"
    chmod 0750 "$INSTALL_DIR/fan-control.sh"
    chmod 0775 "$INSTALL_DIR/uninstall.sh" # The umask would change this mode in a new file
    chmod 0640 "$SERVICE_FILE"
    chmod 0604 "$INSTALL_DIR/VERSION"
    chmod 0600 "$INSTALL_DIR/config"
    BEFORE=$(snapshot_files)
    EXPECTED_FILES=$(installed_files)
    TOOL_LOG="$CASE_DIR/tool.log"
    : >"$TOOL_LOG"
    export TOOL_LOG
}

# Run an update of an active service that must not succeed.
assert_update_rolls_back() {
    local step="$1"
    local expected_status="$2"
    local status=0
    shift 2

    stub_file_tools
    install_environment MOCK_SYSTEMCTL_ACTIVE=1 EXPECTED_FILES="$EXPECTED_FILES" "$@" >"$CASE_DIR/output" 2>&1 || status=$?
    remove_file_tool_stubs

    assert_eq "$status" "$expected_status" "$step, exit status: "
    assert_eq "$(snapshot_files)" "$BEFORE" "$step, files after the rollback: "
    if [[ -e "$TOOL_LOG.missing" ]]; then
        fail "$step: $(cat "$TOOL_LOG.missing")"
    fi
}

test_failure_at_each_step_restores_the_old_files() {
    local file
    local message

    for file in fan-control.sh uninstall.sh fan-control.service VERSION; do
        prepare_update_case "stage-$file"
        assert_update_rolls_back "copy of the new $file" 1 TOOL_ACTION=fail TOOL_FAIL_MATCH="cp *$file.new.*"
        assert_contains "$(cat "$CASE_DIR/output")" "Failed to stage installation files"

        prepare_update_case "backup-$file"
        assert_update_rolls_back "backup of $file" 1 TOOL_ACTION=fail TOOL_FAIL_MATCH="cp *$file.rollback.*"
        assert_contains "$(cat "$CASE_DIR/output")" "Failed to back up the installed files"
        assert_eq "$(cat "$SYSTEMCTL_LOG")" "is-active --quiet fan-control.service" "a failed backup changed the service: "

        prepare_update_case "replace-$file"
        assert_update_rolls_back "replacement of $file" 1 TOOL_ACTION=fail TOOL_FAIL_MATCH="mv *$file.new.*"
        assert_contains "$(cat "$CASE_DIR/output")" "Failed to replace installation files"
        assert_eq "$(tail -n 1 "$SYSTEMCTL_LOG")" "restart fan-control.service" "service after a failed replacement of $file: "
    done

    prepare_update_case permissions
    assert_update_rolls_back "permissions" 1 TOOL_ACTION=fail TOOL_FAIL_MATCH="chmod 0700 $INSTALL_DIR"
    assert_contains "$(cat "$CASE_DIR/output")" "Failed to enforce installation permissions"
    assert_eq "$(tail -n 1 "$SYSTEMCTL_LOG")" "restart fan-control.service" "service after failed permissions: "

    for file in daemon-reload restart; do
        message="Failed to reload systemd configuration"
        [[ "$file" == daemon-reload ]] || message="Failed to restart service"
        prepare_update_case "systemctl-$file"
        assert_update_rolls_back "systemctl $file" 1 MOCK_SYSTEMCTL_FAIL="$file"
        assert_contains "$(cat "$CASE_DIR/output")" "$message"
        assert_eq "$(tail -n 1 "$SYSTEMCTL_LOG")" "restart fan-control.service" "service after failed $file: "
    done

    prepare_update_case version-check
    assert_update_rolls_back "version check" 1 MOCK_SYSTEMCTL_BREAK_VERSION="$INSTALL_DIR/VERSION"
    assert_contains "$(cat "$CASE_DIR/output")" "Installed VERSION readback failed"
    assert_eq "$(grep -c '^restart' "$SYSTEMCTL_LOG")" "2" "the old version starts again after the version check: "
}

test_failed_first_installation_leaves_no_files() {
    local file
    local match

    for file in fan-control.sh uninstall.sh fan-control.service VERSION; do
        for match in "cp *$file.new.*" "mv *$file.new.*"; do
            prepare_case "first-${match%% *}-$file"
            MOCK_VERSION=1.2.3
            make_payload_dir "$INSTALLER_DIR" "$MOCK_VERSION"
            BEFORE=""
            EXPECTED_FILES=""
            export TOOL_LOG="$CASE_DIR/tool.log"
            assert_update_rolls_back "first installation, $match" 1 MOCK_SYSTEMCTL_ACTIVE=0 TOOL_ACTION=fail TOOL_FAIL_MATCH="$match"
        done
    done

    prepare_case first-start
    MOCK_VERSION=1.2.3
    make_payload_dir "$INSTALLER_DIR" "$MOCK_VERSION"
    BEFORE=""
    export TOOL_LOG="$CASE_DIR/tool.log"
    assert_update_rolls_back "first installation, start" 1 MOCK_SYSTEMCTL_ACTIVE=0
    assert_contains "$(cat "$CASE_DIR/output")" "Service did not become active"
    assert_contains "$(cat "$SYSTEMCTL_LOG")" "disable --now fan-control.service" "the new service stays enabled: "
}

test_signal_during_replacement_rolls_back() {
    local file
    local signal
    local status

    for signal in HUP INT TERM; do
        # A shell cannot trap a signal that its parent ignores, as a job runner can do
        if [[ -n "$(trap -p "$signal")" ]]; then
            echo "NOTE: this shell ignores $signal, so its rollback is not tested"
            continue
        fi
        case "$signal" in
            HUP) status=129 ;;
            INT) status=130 ;;
            TERM) status=143 ;;
        esac
        for file in fan-control.sh uninstall.sh fan-control.service VERSION; do
            prepare_update_case "signal-$signal-$file"
            assert_update_rolls_back "$signal after $file" "$status" TOOL_ACTION="$signal" TOOL_FAIL_MATCH="mv *$file.new.*"
            assert_eq "$(wc -l <"$TOOL_LOG")" "1" "number of signals: "
            assert_eq "$(tail -n 1 "$SYSTEMCTL_LOG")" "restart fan-control.service" "service after $signal: "
        done
        prepare_update_case "signal-$signal-backup"
        assert_update_rolls_back "$signal after the first backup" "$status" TOOL_ACTION="$signal" TOOL_FAIL_MATCH="cp *fan-control.sh.rollback.*"
    done
}

# The match also selects the restore of the file, so that a signal comes in the rollback.
test_second_signal_does_not_stop_the_rollback() {
    prepare_update_case second-signal
    assert_update_rolls_back "signals in the rollback" 129 TOOL_ACTION="HUP TERM" TOOL_FAIL_MATCH="mv *VERSION*"
    assert_eq "$(wc -l <"$TOOL_LOG")" "2" "number of calls with signals: "
}

test_signal_after_success_keeps_the_new_version() {
    local status=0

    prepare_update_case signal-after-success
    # The first rm of the installer is the cleanup after the last check.
    cat >"$SANDBOX/bin/rm" <<STUB
#!/usr/bin/env bash
if [[ ! -e "$CASE_DIR/signal-sent" ]]; then
    : >"$CASE_DIR/signal-sent"
    kill -s TERM "\$PPID"
fi
exec $(command -v rm) "\$@"
STUB
    chmod +x "$SANDBOX/bin/rm"
    install_environment MOCK_SYSTEMCTL_ACTIVE=1 >"$CASE_DIR/output" 2>&1 || status=$?
    "$(PATH="${PATH#"$SANDBOX/bin:"}" command -v rm)" -f "$SANDBOX/bin/rm"

    [[ -e "$CASE_DIR/signal-sent" ]] || fail "no signal was sent"
    assert_eq "$status" "0" "exit status after the installation: "
    assert_eq "$(cat "$INSTALL_DIR/VERSION")" "$MOCK_VERSION" "version after a late signal: "
    assert_eq "$(find "$CASE_DIR/data" "$CASE_DIR/etc" -name '*.new.*' -o -name '*.rollback.*')" "" "temporary files: "
    assert_eq "$(grep -c '^restart' "$SYSTEMCTL_LOG")" "1" "a late signal restarted the service: "
}

test_failed_restore_keeps_the_backup() {
    local backup

    prepare_update_case failed-restore
    stub_file_tools
    if install_environment MOCK_SYSTEMCTL_ACTIVE=1 MOCK_SYSTEMCTL_FAIL=daemon-reload \
        TOOL_ACTION=fail TOOL_FAIL_MATCH="mv *VERSION.rollback.*" >"$CASE_DIR/output" 2>&1; then
        fail "installer accepted a failed daemon-reload"
    fi
    remove_file_tool_stubs
    backup=$(find "$INSTALL_DIR" -name 'VERSION.rollback.*')
    assert_eq "$(cat "$backup")" "old version" "the only copy of the old file: "
    assert_contains "$(cat "$CASE_DIR/output")" "Could not restore .*VERSION"
}

test_missing_service_file_does_not_stop_a_running_service() {
    prepare_update_case missing-service-file
    rm "$SERVICE_FILE"
    BEFORE=$(snapshot_files)
    EXPECTED_FILES=""
    assert_update_rolls_back "missing service file" 1 TOOL_ACTION=fail TOOL_FAIL_MATCH="mv *VERSION.new.*"
    if grep -Eq '^(restart|stop|disable)' "$SYSTEMCTL_LOG"; then
        fail "the rollback stopped a service that it cannot start"
    fi
}

test_local_payload_wins_without_curl() {
    prepare_case local
    MOCK_VERSION=1.2.3
    make_payload_dir "$INSTALLER_DIR" "$MOCK_VERSION"

    install_environment

    assert_file_set
    assert_eq "$(cat "$INSTALL_DIR/VERSION")" "$MOCK_VERSION" "local version: "
    assert_eq "$(cat "$CURL_LOG")" "" "local payload made a network call: "
}

test_exact_version_uses_verified_release_urls() {
    prepare_case version
    MOCK_VERSION=1.2.3
    make_release_fixture "$CASE_DIR" "$MOCK_VERSION"

    install_environment FAN_CONTROL_VERSION="$MOCK_VERSION"

    assert_file_set
    assert_contains "$(cat "$CURL_LOG")" "/download/v1.2.3/unifi-fan-control-v1.2.3.tar.gz" "version archive URL: "
    assert_contains "$(cat "$CURL_LOG")" "/download/v1.2.3/SHA256SUMS" "version checksum URL: "
    assert_contains "$(cat "$CURL_LOG")" "max-filesize 2097152" "archive size cap: "
}

test_piped_installer_ignores_cwd_payload() {
    prepare_case piped
    MOCK_VERSION=1.2.3
    make_payload_dir "$INSTALLER_DIR" 9.9.9
    make_release_fixture "$CASE_DIR" "$MOCK_VERSION"

    install_piped_environment FAN_CONTROL_VERSION="$MOCK_VERSION"

    assert_eq "$(cat "$INSTALL_DIR/VERSION")" "$MOCK_VERSION" "piped installer version: "
    assert_contains "$(cat "$CURL_LOG")" "/download/v1.2.3/unifi-fan-control-v1.2.3.tar.gz" "piped release URL: "
}

test_latest_resolves_a_concrete_verified_release() {
    prepare_case latest
    MOCK_VERSION=1.2.3
    make_release_fixture "$CASE_DIR" "$MOCK_VERSION"

    install_environment

    assert_file_set
    assert_contains "$(cat "$CURL_LOG")" "/latest" "latest resolver URL: "
    assert_contains "$(cat "$CURL_LOG")" "/download/v1.2.3/SHA256SUMS" "latest checksum URL: "
}

test_branch_install_is_unverified() {
    prepare_case branch
    MOCK_VERSION=0.0.0
    make_payload_dir "$CASE_DIR/branch" "$MOCK_VERSION"

    branch_output=$(install_environment FAN_CONTROL_BRANCH=feature/test)

    assert_file_set
    assert_contains "$branch_output" "WARNING: branch install is unverified: feature/test" "branch warning: "
    if [[ "$(cat "$CURL_LOG")" != *"-fsSL"* ]]; then
        fail "branch install did not use curl -fsSL"
    fi
}

test_version_and_branch_fail_before_network() {
    prepare_case conflict
    MOCK_VERSION=1.2.3
    seed_old_install

    assert_failed_install_keeps_destination FAN_CONTROL_VERSION=1.2.3 FAN_CONTROL_BRANCH=feature/test
    assert_eq "$(cat "$CURL_LOG")" "" "version/branch conflict made a network call: "
}

test_curl_failure_keeps_destination() {
    prepare_case curl-failure
    MOCK_VERSION=1.2.3
    seed_old_install

    assert_failed_install_keeps_destination FAN_CONTROL_VERSION=1.2.3 MOCK_CURL_FAIL=1
}

test_asset_host_dns_failure_explains_the_redirect() {
    prepare_case asset-host-dns
    MOCK_VERSION=1.2.3
    make_payload_dir "$CASE_DIR/branch" "$MOCK_VERSION"
    seed_old_install

    output=$(assert_failed_install_output FAN_CONTROL_VERSION=1.2.3 MOCK_CURL_FAIL=asset-dns)

    assert_contains "$output" "DNS lookup failed for release-assets.githubusercontent.com" "DNS host diagnosis: "
    assert_contains "$output" "GitHub redirects release downloads to release-assets.githubusercontent.com" "redirect diagnosis: "
    assert_contains "$output" "resolver problem, not a fault in the installer or release" "resolver diagnosis: "
    assert_contains "$output" "Unverified fallback host raw.githubusercontent.com is reachable for v1.2.3" "fallback reachability: "
    assert_contains "$output" "curl -fsSL https://raw.githubusercontent.com/iceteaSA/unifi-fan-control/v1.2.3/install.sh | sudo FAN_CONTROL_ALLOW_UNVERIFIED=v1.2.3 bash" "consent command: "
}

test_http_release_failure_does_not_blame_dns() {
    prepare_case archive-http
    MOCK_VERSION=1.2.3
    make_payload_dir "$CASE_DIR/branch" "$MOCK_VERSION"
    seed_old_install

    output=$(assert_failed_install_output FAN_CONTROL_VERSION=1.2.3 MOCK_CURL_FAIL=archive-http)

    assert_contains "$output" "HTTP error 404 while downloading release v1.2.3" "HTTP diagnosis: "
    assert_contains "$output" "This is not a DNS resolution failure" "non-DNS diagnosis: "
    if [[ "$output" == *"resolver problem"* ]]; then
        fail "HTTP failure was blamed on the resolver: $output"
    fi
}

test_unverified_consent_installs_the_failed_release() {
    prepare_case unverified-consent
    MOCK_VERSION=1.2.3
    make_payload_dir "$CASE_DIR/branch" "$MOCK_VERSION"

    output=$(install_environment FAN_CONTROL_VERSION=1.2.3 FAN_CONTROL_ALLOW_UNVERIFIED=v1.2.3 MOCK_CURL_FAIL=asset-dns 2>&1)

    assert_file_set
    assert_eq "$(cat "$INSTALL_DIR/VERSION")" "$MOCK_VERSION" "unverified release version: "
    assert_contains "$output" "WARNING: SHA256 verification will be skipped for release v1.2.3" "pre-install warning: "
    assert_contains "$output" "WARNING: Installed v1.2.3 without SHA256 verification" "post-install warning: "
    assert_contains "$(cat "$CURL_LOG")" "raw.githubusercontent.com/iceteaSA/unifi-fan-control/v1.2.3/fan-control.sh" "unverified release URL: "
}

test_unverified_consent_still_validates_the_payload() {
    prepare_case unverified-validation
    MOCK_VERSION=1.2.3
    make_payload_dir "$CASE_DIR/branch" "$MOCK_VERSION"
    printf 'if then\n' >"$CASE_DIR/branch/fan-control.sh"
    seed_old_install

    output=$(assert_failed_install_output FAN_CONTROL_VERSION=1.2.3 FAN_CONTROL_ALLOW_UNVERIFIED=v1.2.3 MOCK_CURL_FAIL=asset-dns)

    assert_contains "$output" "Payload scripts failed syntax validation" "unverified payload validation: "
}

test_unverified_consent_must_match_the_release_tag() {
    prepare_case unverified-wrong-tag
    MOCK_VERSION=1.2.3
    seed_old_install

    output=$(assert_failed_install_output FAN_CONTROL_VERSION=1.2.3 FAN_CONTROL_ALLOW_UNVERIFIED=v1.2.4)

    assert_contains "$output" "FAN_CONTROL_ALLOW_UNVERIFIED must match requested release tag: v1.2.3" "tag mismatch: "
    assert_eq "$(cat "$CURL_LOG")" "" "tag mismatch made a network call: "
}

test_unverified_consent_must_name_a_release_tag() {
    prepare_case unverified-invalid-tag
    MOCK_VERSION=1.2.3
    seed_old_install

    output=$(assert_failed_install_output FAN_CONTROL_VERSION=1.2.3 FAN_CONTROL_ALLOW_UNVERIFIED=1)

    assert_contains "$output" "FAN_CONTROL_ALLOW_UNVERIFIED must name a release tag" "tag format: "
    assert_eq "$(cat "$CURL_LOG")" "" "invalid tag made a network call: "
}

test_unverified_fallback_reports_when_the_host_is_unreachable() {
    prepare_case fallback-timeout
    MOCK_VERSION=1.2.3
    make_payload_dir "$CASE_DIR/branch" "$MOCK_VERSION"
    seed_old_install

    output=$(assert_failed_install_output FAN_CONTROL_VERSION=1.2.3 MOCK_CURL_FAIL=fallback-timeout)

    assert_contains "$output" "Unverified fallback host raw.githubusercontent.com is not reachable for v1.2.3 (curl exit 28)" "fallback timeout: "
}

test_unverified_fallback_separates_http_failure_from_reachability() {
    prepare_case fallback-http
    MOCK_VERSION=1.2.3
    seed_old_install

    output=$(assert_failed_install_output FAN_CONTROL_VERSION=1.2.3 MOCK_CURL_FAIL=1)

    assert_contains "$output" "Unverified fallback host raw.githubusercontent.com responded, but the VERSION request failed (curl exit 22)" "fallback HTTP response: "
}

test_checksum_mismatch_keeps_destination() {
    prepare_case checksum-mismatch
    MOCK_VERSION=1.2.3
    make_release_fixture "$CASE_DIR" "$MOCK_VERSION"
    printf '%s  unifi-fan-control-v1.2.3.tar.gz\n' "$(printf 'f%.0s' {1..64})" >"$CASE_DIR/SHA256SUMS"
    seed_old_install

    assert_failed_install_keeps_destination FAN_CONTROL_VERSION=1.2.3
}

test_unrelated_checksum_cannot_pass_vacuously() {
    prepare_case checksum-unrelated
    MOCK_VERSION=1.2.3
    make_release_fixture "$CASE_DIR" "$MOCK_VERSION"
    printf '%s  another-asset.tar.gz\n' "$(printf '0%.0s' {1..64})" >"$CASE_DIR/SHA256SUMS"
    seed_old_install

    assert_failed_install_keeps_destination FAN_CONTROL_VERSION=1.2.3
}

test_hostile_archives_keep_destination() {
    local shape
    local name
    local type

    for shape in absolute traversal symlink hardlink device directory extra; do
        prepare_case "hostile-$shape"
        MOCK_VERSION=1.2.3
        case "$shape" in
            absolute)
                name=/fan-control.sh
                type=0
                ;;
            traversal)
                name=../fan-control.sh
                type=0
                ;;
            symlink)
                name=fan-control.sh
                type=2
                ;;
            hardlink)
                name=fan-control.sh
                type=1
                ;;
            device)
                name=fan-control.sh
                type=3
                ;;
            directory)
                name=fan-control.sh
                type=5
                ;;
            extra)
                name=surprise.sh
                type=0
                ;;
        esac
        make_hostile_archive "$CASE_DIR/unifi-fan-control-v${MOCK_VERSION}.tar.gz" "$name" "$type"
        checksum=$(sha256sum "$CASE_DIR/unifi-fan-control-v${MOCK_VERSION}.tar.gz" | awk '{print $1}')
        printf '%s  unifi-fan-control-v%s.tar.gz\n' "$checksum" "$MOCK_VERSION" >"$CASE_DIR/SHA256SUMS"
        seed_old_install

        assert_failed_install_keeps_destination FAN_CONTROL_VERSION=1.2.3
    done
}

test_lone_zero_block_is_rejected_by_header_walk() {
    local output

    prepare_case lone-zero-block
    MOCK_VERSION=1.2.3
    make_lone_zero_block_archive "$CASE_DIR/unifi-fan-control-v${MOCK_VERSION}.tar.gz"
    seed_old_install

    stub_tar_for_header_walk
    output=$(assert_failed_install_output FAN_CONTROL_VERSION=1.2.3)
    rm -f "$SANDBOX/bin/tar"
    assert_contains "$output" "Release archive has a malformed end marker" "lone zero block rejection: "
}

test_empty_size_field_is_rejected_by_header_walk() {
    local output

    prepare_case empty-size-field
    MOCK_VERSION=1.2.3
    make_empty_size_archive "$CASE_DIR/unifi-fan-control-v${MOCK_VERSION}.tar.gz"
    seed_old_install

    stub_tar_for_header_walk
    output=$(assert_failed_install_output FAN_CONTROL_VERSION=1.2.3)
    rm -f "$SANDBOX/bin/tar"
    assert_contains "$output" "Release archive has an invalid entry size" "empty size field rejection: "
}

test_handbuilt_well_formed_archive_installs() {
    prepare_case handbuilt-archive
    MOCK_VERSION=1.2.3
    make_handbuilt_release_archive "$CASE_DIR/unifi-fan-control-v${MOCK_VERSION}.tar.gz"

    install_environment FAN_CONTROL_VERSION=1.2.3 >/dev/null

    assert_file_set
    assert_eq "$(cat "$INSTALL_DIR/VERSION")" "$MOCK_VERSION" "handbuilt archive version: "
}

test_syntax_failure_keeps_destination() {
    prepare_case syntax-failure
    MOCK_VERSION=1.2.3
    make_release_fixture "$CASE_DIR" "$MOCK_VERSION"
    printf 'if then\n' >"$CASE_DIR/payload/fan-control.sh"
    tar -czf "$CASE_DIR/unifi-fan-control-v${MOCK_VERSION}.tar.gz" -C "$CASE_DIR/payload" "${PAYLOAD_FILES[@]}"
    checksum=$(sha256sum "$CASE_DIR/unifi-fan-control-v${MOCK_VERSION}.tar.gz" | awk '{print $1}')
    printf '%s  unifi-fan-control-v%s.tar.gz\n' "$checksum" "$MOCK_VERSION" >"$CASE_DIR/SHA256SUMS"
    seed_old_install

    assert_failed_install_keeps_destination FAN_CONTROL_VERSION=1.2.3
}

test_oversized_payload_keeps_destination() {
    prepare_case oversized-payload
    MOCK_VERSION=1.2.3
    make_release_fixture "$CASE_DIR" "$MOCK_VERSION"
    write_comment_payload "$CASE_DIR/payload/fan-control.sh" $((512 * 1024 + 1))
    rebuild_release_fixture
    seed_old_install

    assert_failed_install_keeps_destination FAN_CONTROL_VERSION=1.2.3
}

test_oversized_expansion_keeps_destination() {
    prepare_case oversized-expansion
    MOCK_VERSION=1.2.3
    make_release_fixture "$CASE_DIR" "$MOCK_VERSION"
    write_comment_payload "$CASE_DIR/payload/fan-control.sh" $((4 * 1024 * 1024 + 1))
    rebuild_release_fixture
    seed_old_install

    assert_failed_install_keeps_destination FAN_CONTROL_VERSION=1.2.3
}

test_verified_release_installs_and_preserves_config() {
    prepare_case success
    MOCK_VERSION=1.2.3
    make_release_fixture "$CASE_DIR" "$MOCK_VERSION"
    printf 'MIN_TEMP=48\n' >"$INSTALL_DIR/config"

    output=$(install_environment FAN_CONTROL_VERSION=1.2.3)

    assert_file_set
    assert_eq "$(stat -c%a "$INSTALL_DIR")" "700" "install directory mode: "
    assert_eq "$(cat "$INSTALL_DIR/VERSION")" "$MOCK_VERSION" "installed release version: "
    assert_eq "$(cat "$INSTALL_DIR/config")" "MIN_TEMP=48" "config preservation: "
    assert_eq "$(stat -c%a "$INSTALL_DIR/config")" "600" "installed config mode: "
    assert_eq "$(cat "$SYSTEMCTL_LOG")" $'is-active --quiet fan-control.service\ndaemon-reload\nenable --now fan-control.service\nis-active --quiet fan-control.service' "systemctl order: "
    assert_eq "$output" $'Installing fan-control v1.2.3 from verified release v1.2.3\nPerforming fresh installation\nInstallation successful!\nConfiguration: nano '"$INSTALL_DIR"$'/config\nStatus check: journalctl -u fan-control.service -f' "verified release output: "
}

test_restart_failure_restores_prior_payload() {
    prepare_case restart-failure
    MOCK_VERSION=1.2.3
    make_release_fixture "$CASE_DIR" "$MOCK_VERSION"
    seed_old_install
    printf 'MIN_TEMP=48\n' >"$INSTALL_DIR/config"

    if install_environment FAN_CONTROL_VERSION=1.2.3 MOCK_SYSTEMCTL_ACTIVE=1 MOCK_SYSTEMCTL_FAIL=restart; then
        fail "installer accepted a failed service restart"
    fi

    assert_old_files
    assert_eq "$(cat "$INSTALL_DIR/config")" "MIN_TEMP=48" "config changed during rollback: "
}

test_failure_at_each_step_restores_the_old_files
test_failed_first_installation_leaves_no_files
test_signal_during_replacement_rolls_back
test_second_signal_does_not_stop_the_rollback
test_signal_after_success_keeps_the_new_version
test_failed_restore_keeps_the_backup
test_missing_service_file_does_not_stop_a_running_service
test_local_payload_wins_without_curl
test_exact_version_uses_verified_release_urls
test_piped_installer_ignores_cwd_payload
test_latest_resolves_a_concrete_verified_release
test_branch_install_is_unverified
test_version_and_branch_fail_before_network
test_curl_failure_keeps_destination
test_asset_host_dns_failure_explains_the_redirect
test_http_release_failure_does_not_blame_dns
test_unverified_consent_installs_the_failed_release
test_unverified_consent_still_validates_the_payload
test_unverified_consent_must_match_the_release_tag
test_unverified_consent_must_name_a_release_tag
test_unverified_fallback_reports_when_the_host_is_unreachable
test_unverified_fallback_separates_http_failure_from_reachability
test_checksum_mismatch_keeps_destination
test_unrelated_checksum_cannot_pass_vacuously
test_hostile_archives_keep_destination
test_lone_zero_block_is_rejected_by_header_walk
test_empty_size_field_is_rejected_by_header_walk
test_handbuilt_well_formed_archive_installs
test_syntax_failure_keeps_destination
test_oversized_payload_keeps_destination
test_oversized_expansion_keeps_destination
test_verified_release_installs_and_preserves_config
test_restart_failure_restores_prior_payload

echo "PASS: verified installer behavior"
