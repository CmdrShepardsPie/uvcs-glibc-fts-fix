#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Comprehensive acceptance test suite for uvcs-fts-fix (Criteria C1-C15).

set -uo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
UVCS_DIR="$(cd -- "${SCRIPT_DIR}/.." && pwd)"
ORIG_HOME="${HOME:-}"

TMPDIR_WORK="$(mktemp -d -t uvcs-fts-tests.XXXXXX)"
BUILT_SHIM_BY_TEST=0

# shellcheck disable=SC2329  # Invoked via EXIT trap below.
cleanup() {
    chmod -R u+rwX -- "${TMPDIR_WORK}" 2>/dev/null || true
    rm -rf -- "${TMPDIR_WORK}"
    if [[ "${BUILT_SHIM_BY_TEST}" -eq 1 ]]; then
        rm -f -- "${UVCS_DIR}/libuvcs_fts_fix.so"
    fi
}
trap cleanup EXIT

for req_cmd in gcc make shellcheck od tr awk cmp find; do
    if ! command -v "${req_cmd}" >/dev/null 2>&1; then
        echo "ERROR: required command '${req_cmd}' not found" >&2
        exit 2
    fi
done

SHIM="${UVCS_DIR}/libuvcs_fts_fix.so"
if [[ ! -f "${SHIM}" ]]; then
    echo "INFO: ${SHIM} not found; building via make -C ${UVCS_DIR}"
    if ! make -C "${UVCS_DIR}" all >/dev/null; then
        echo "ERROR: make -C ${UVCS_DIR} failed" >&2
        exit 2
    fi
    BUILT_SHIM_BY_TEST=1
fi

TEST_BIN="${TMPDIR_WORK}/test_fts_shim"
DUMMY_A="${TMPDIR_WORK}/libdummy_a.so"
DUMMY_B="${TMPDIR_WORK}/libdummy_b.so"
FIXTURE="${TMPDIR_WORK}/fixture"

compile_helpers() {
    if ! gcc -O2 -Wall -Wextra -Werror -Wpedantic -pthread \
        -o "${TEST_BIN}" "${SCRIPT_DIR}/test_fts_shim.c" -ldl -pthread; then
        echo "ERROR: failed to compile test_fts_shim.c" >&2
        exit 2
    fi

    printf 'void uvcs_test_dummy_a_marker(void) {}\n' >"${TMPDIR_WORK}/dummy_a.c"
    printf 'void uvcs_test_dummy_b_marker(void) {}\n' >"${TMPDIR_WORK}/dummy_b.c"
    if ! gcc -shared -fPIC -O2 -Wall -Wextra -Werror -Wpedantic \
        -o "${DUMMY_A}" "${TMPDIR_WORK}/dummy_a.c"; then
        echo "ERROR: failed to compile libdummy_a.so" >&2
        exit 2
    fi
    if ! gcc -shared -fPIC -O2 -Wall -Wextra -Werror -Wpedantic \
        -o "${DUMMY_B}" "${TMPDIR_WORK}/dummy_b.c"; then
        echo "ERROR: failed to compile libdummy_b.so" >&2
        exit 2
    fi
}

create_fixture() {
    mkdir -p "${FIXTURE}"
    chmod 0755 "${FIXTURE}"
    printf '%123s' '' | tr ' ' 'A' >"${FIXTURE}/reg.txt"
    chmod 0644 "${FIXTURE}/reg.txt"
    mkdir -p "${FIXTURE}/subdir"
    chmod 0755 "${FIXTURE}/subdir"
    printf '%57s' '' | tr ' ' 'B' >"${FIXTURE}/subdir/nested.txt"
    chmod 0644 "${FIXTURE}/subdir/nested.txt"
    ln -s "reg.txt" "${FIXTURE}/link_to_file"
    ln -s "subdir" "${FIXTURE}/link_to_dir"
    ln -s "nonexistent_target_xyz" "${FIXTURE}/dangling_link"
}

hex_encode() {
    printf '%s' "$1" | od -An -tx1 -v | tr -d ' \t\n'
}

kv_get() {
    local file="$1"
    local key="$2"
    local line
    while IFS= read -r line; do
        if [[ "${line}" == "${key}="* ]]; then
            printf '%s' "${line#"${key}="}"
            return 0
        fi
    done <"${file}"
    return 1
}

has_colon_token() {
    local list="$1"
    local tok="$2"
    [[ ":${list}:" == *":${tok}:"* ]]
}

flatten_file() {
    local file="$1"
    local text
    if [[ -f "${file}" ]]; then
        text="$(tr '\n' ' ' <"${file}")"
        printf '%s' "${text% }"
    fi
}

copy_install_source() {
    local dest="$1"
    local entry base
    mkdir -p "${dest}"
    for entry in "${UVCS_DIR}"/*; do
        base="$(basename -- "${entry}")"
        if [[ "${base}" == "tests" || "${base}" == "libuvcs_fts_fix.so" ]]; then
            continue
        fi
        cp -a "${entry}" "${dest}/"
    done
}

verify_desktop_glib() {
    local desktop_path="$1"
    local expected_bin="$2"
    local base_name out rc
    base_name="$(basename -- "${desktop_path}")"

    if [[ ! -s "${desktop_path}" ]]; then
        printf '%s: missing or empty\n' "${base_name}"
        return 1
    fi

    if command -v desktop-file-validate >/dev/null 2>&1; then
        rc=0
        out="$(desktop-file-validate "${desktop_path}" 2>&1)" || rc=$?
        if [[ "${rc}" -ne 0 ]]; then
            printf '%s: desktop-file-validate failed (exit=%d): %s\n' "${base_name}" "${rc}" "${out}"
            return 1
        fi
    fi

    if python3 -c "import gi; gi.require_version('GLib', '2.0'); from gi.repository import GLib" 2>/dev/null; then
        rc=0
        out="$(python3 - "${desktop_path}" "${expected_bin}" 2>&1 <<'PYEOF'
import sys, gi
gi.require_version("GLib", "2.0")
from gi.repository import GLib
kf = GLib.KeyFile()
kf.load_from_file(sys.argv[1], GLib.KeyFileFlags.NONE)
exec_val = kf.get_string("Desktop Entry", "Exec")
ok, argv = GLib.shell_parse_argv(exec_val)
expanded = argv[0].replace("%%", "%")
assert ok and expanded == sys.argv[2], f"mismatch: {expanded!r} != {sys.argv[2]!r} (exec={exec_val!r})"
PYEOF
        )" || rc=$?
        if [[ "${rc}" -ne 0 ]]; then
            printf '%s: GLib parse failed: %s\n' "${base_name}" "${out}"
            return 1
        fi
    fi

    return 0
}

PASS_COUNT=0
FAIL_COUNT=0
FAILED_LIST=()

record_pass() {
    local id="$1"
    local desc="$2"
    PASS_COUNT=$((PASS_COUNT + 1))
    printf '[PASS] %s: %s\n' "${id}" "${desc}"
}

record_fail() {
    local id="$1"
    local desc="$2"
    local detail="$3"
    FAIL_COUNT=$((FAIL_COUNT + 1))
    FAILED_LIST+=("${id}")
    printf '[FAIL] %s: %s\n' "${id}" "${desc}"
    if [[ -n "${detail}" ]]; then
        while IFS= read -r line; do
            printf '       %s\n' "${line}"
        done <<<"${detail}"
    fi
}

run_c_criterion() {
    local id="$1"
    local desc="$2"
    local flag="$3"
    local out rc=0
    out="$(LD_PRELOAD="${SHIM}" "${TEST_BIN}" "${flag}" "${FIXTURE}" 2>&1)" || rc=$?
    if [[ "${rc}" -eq 0 ]]; then
        record_pass "${id}" "${desc}"
    else
        record_fail "${id}" "${desc}" "exit=${rc}${out:+$'\n'${out}}"
    fi
}

run_c8() {
    local failures=""
    local out rc

    run_c8_case() {
        local label="$1"
        local preload_val="$2"
        local expected="$3"
        local exp_a="$4"
        local exp_b="$5"
        local alt="${6:-}"
        rc=0
        if [[ -n "${alt}" ]]; then
            out="$(LD_PRELOAD="${preload_val}" "${TEST_BIN}" --c8-spawn "${TEST_BIN}" "${expected}" "${exp_a}" "${exp_b}" "${alt}" 2>&1)" || rc=$?
        else
            out="$(LD_PRELOAD="${preload_val}" "${TEST_BIN}" --c8-spawn "${TEST_BIN}" "${expected}" "${exp_a}" "${exp_b}" 2>&1)" || rc=$?
        fi
        if [[ "${rc}" -ne 0 ]]; then
            failures+="${label} (exit=${rc}): ${out}"$'\n'
        fi
    }

    run_c8_case "C8a(shim alone)" "${SHIM}" "<UNSET>" 0 0
    run_c8_case "C8b(shim:dummy_a)" "${SHIM}:${DUMMY_A}" "${DUMMY_A}" 1 0
    run_c8_case "C8c(dummy_a:shim)" "${DUMMY_A}:${SHIM}" "${DUMMY_A}" 1 0
    run_c8_case "C8d(dummy_a:shim:dummy_b)" "${DUMMY_A}:${SHIM}:${DUMMY_B}" "${DUMMY_A}:${DUMMY_B}" 1 1
    run_c8_case "C8e(space-separated)" "${DUMMY_A} ${SHIM} ${DUMMY_B}" "${DUMMY_A}:${DUMMY_B}" 1 1 "${DUMMY_A} ${DUMMY_B}"
    run_c8_case "C8f(duplicate shim)" "${SHIM}:${DUMMY_A}:${SHIM}" "${DUMMY_A}" 1 0

    if [[ -z "${failures}" ]]; then
        record_pass "C8" "Child-process LD_PRELOAD isolation (colon, space, duplicate, alone)"
    else
        record_fail "C8" "Child-process LD_PRELOAD isolation (colon, space, duplicate, alone)" "${failures%$'\n'}"
    fi
}

verify_wrapper_invocation() {
    local wrapper_path="$1"
    local label="$2"
    local check_default_home="${3:-}"
    local real_bin="${4:-${TEST_BIN}}"
    local report="${TMPDIR_WORK}/report_${label}.txt"
    local err_file="${TMPDIR_WORK}/err_${label}.txt"
    local err_flat rc=0

    local -a test_args=(
        "Assets/Models/Example Character v1.fbx"
        "arg with  two spaces"
        "special !@#\$%^&*() 'single' \"double\" * ? [a]"
        ""
        "-n"
    )

    rm -f -- "${report}" "${err_file}"
    if [[ -n "${check_default_home}" ]]; then
        env -u LD_PRELOAD -u UVCS_FTS_FIX_LIB \
            HOME="${check_default_home}" \
            UVCS_REAL_BIN="${real_bin}" \
            UVCS_FAKE_BIN_OUT="${report}" \
            UVCS_FAKE_FIXTURE="${FIXTURE}" \
            "${wrapper_path}" "${test_args[@]}" 2>"${err_file}" || rc=$?
    else
        env -u LD_PRELOAD \
            UVCS_FTS_FIX_LIB="${SHIM}" \
            UVCS_REAL_BIN="${real_bin}" \
            UVCS_FAKE_BIN_OUT="${report}" \
            UVCS_FAKE_FIXTURE="${FIXTURE}" \
            "${wrapper_path}" "${test_args[@]}" 2>"${err_file}" || rc=$?
    fi

    if [[ "${rc}" -ne 0 ]]; then
        err_flat="$(flatten_file "${err_file}")"
        printf '%s: wrapper exited %d (stderr: %s)\n' "${label}" "${rc}" "${err_flat}"
        return 1
    fi
    if [[ ! -f "${report}" ]]; then
        printf '%s: fake target did not run (no report file)\n' "${label}"
        return 1
    fi

    local shim_loaded fts_fixed argc_got
    shim_loaded="$(kv_get "${report}" SHIM_LOADED || true)"
    fts_fixed="$(kv_get "${report}" FTS_FIXED || true)"
    argc_got="$(kv_get "${report}" ARGC || true)"

    if [[ "${shim_loaded}" != "1" ]]; then
        printf '%s: libuvcs_fts_fix.so was NOT loaded in target process\n' "${label}"
        return 1
    fi
    if [[ "${fts_fixed}" != "1" ]]; then
        printf '%s: fts_open inside wrapped target still failed (FTS_FIXED=%s)\n' "${label}" "${fts_fixed}"
        return 1
    fi
    if [[ "${argc_got}" != "${#test_args[@]}" ]]; then
        printf '%s: arg count mismatch (got %s, expected %d)\n' "${label}" "${argc_got}" "${#test_args[@]}"
        return 1
    fi

    local i exp_hex got_hex
    for ((i = 0; i < ${#test_args[@]}; i++)); do
        exp_hex="$(hex_encode "${test_args[${i}]}")"
        got_hex="$(kv_get "${report}" "ARG_HEX_$((i + 1))" || true)"
        if [[ "${got_hex}" != "${exp_hex}" ]]; then
            printf '%s: arg %d corrupted (expected hex=%s, got hex=%s)\n' "${label}" "$((i + 1))" "${exp_hex}" "${got_hex}"
            return 1
        fi
    done

    return 0
}

run_c9() {
    local failures=""
    local sc_out rc w wrapper_path expected_bin report err_file err_flat sentinel

    # C9a: strict shellcheck on all wrappers
    rc=0
    sc_out="$(shellcheck --norc -o all -S style -x "${UVCS_DIR}/wrappers/cm" "${UVCS_DIR}/wrappers/plasticgui" "${UVCS_DIR}/wrappers/gluon" 2>&1)" || rc=$?
    if [[ "${rc}" -ne 0 ]]; then
        failures+="C9a(shellcheck): exit=${rc}"$'\n'"${sc_out}"$'\n'
    fi

    # Prepare default-HOME copy of shim for default UVCS_FTS_FIX_LIB resolution check
    local def_home="${TMPDIR_WORK}/c9_default_home"
    mkdir -p "${def_home}/.local/lib"
    cp "${SHIM}" "${def_home}/.local/lib/libuvcs_fts_fix.so"

    for w in cm plasticgui gluon; do
        wrapper_path="${UVCS_DIR}/wrappers/${w}"
        case "${w}" in
            cm) expected_bin="/opt/plasticscm5/client/cm" ;;
            plasticgui) expected_bin="/opt/plasticscm5/client/linplasticx" ;;
            gluon) expected_bin="/opt/plasticscm5/client/lingluonx" ;;
            *)
                failures+="C9(${w}): unexpected wrapper name"$'\n'
                continue
                ;;
        esac

        if [[ ! -x "${wrapper_path}" ]]; then
            failures+="C9(${w}): wrapper is not executable"$'\n'
            continue
        fi

        # C9b: default target binary reference
        if ! grep -Fq "${expected_bin}" "${wrapper_path}"; then
            failures+="C9b(${w}): default target '${expected_bin}' not found in wrapper"$'\n'
        fi

        # C9c: loads shim, fixes fts_open, preserves args verbatim
        local inv_err=""
        inv_err="$(verify_wrapper_invocation "${wrapper_path}" "c9c_${w}")" || failures+="${inv_err}"$'\n'

        # C9d: preserves existing LD_PRELOAD alongside real shim
        report="${TMPDIR_WORK}/report_c9d_${w}.txt"
        err_file="${TMPDIR_WORK}/err_c9d_${w}.txt"
        rm -f -- "${report}" "${err_file}"
        rc=0
        env LD_PRELOAD="${DUMMY_A}" \
            UVCS_FTS_FIX_LIB="${SHIM}" \
            UVCS_REAL_BIN="${TEST_BIN}" \
            UVCS_FAKE_BIN_OUT="${report}" \
            UVCS_FAKE_FIXTURE="${FIXTURE}" \
            "${wrapper_path}" "probe" 2>"${err_file}" || rc=$?
        if [[ "${rc}" -ne 0 || ! -f "${report}" ]]; then
            err_flat="$(flatten_file "${err_file}")"
            failures+="C9d(${w}, existing LD_PRELOAD with real shim): exit=${rc} stderr=${err_flat}"$'\n'
        else
            local sl da lp ff
            sl="$(kv_get "${report}" SHIM_LOADED || true)"
            da="$(kv_get "${report}" DUMMY_A_LOADED || true)"
            lp="$(kv_get "${report}" LD_PRELOAD_VAL || true)"
            ff="$(kv_get "${report}" FTS_FIXED || true)"
            if [[ "${sl}" != "1" || "${da}" != "1" || "${lp}" != "${DUMMY_A}" || "${ff}" != "1" ]]; then
                failures+="C9d(${w}): expected SHIM=1 DUMMY_A=1 LD_PRELOAD=${DUMMY_A} FTS_FIXED=1, got SHIM=${sl} DUMMY_A=${da} LD_PRELOAD='${lp}' FTS_FIXED=${ff}"$'\n'
            fi
        fi

        # C9e: exact LD_PRELOAD prepending format using constructor-free libdummy_b.so
        for mode in unset empty with_dummy_a; do
            report="${TMPDIR_WORK}/report_c9e_${w}_${mode}.txt"
            err_file="${TMPDIR_WORK}/err_c9e_${w}_${mode}.txt"
            rm -f -- "${report}" "${err_file}"
            rc=0
            case "${mode}" in
                unset)
                    env -u LD_PRELOAD \
                        UVCS_FTS_FIX_LIB="${DUMMY_B}" \
                        UVCS_REAL_BIN="${TEST_BIN}" \
                        UVCS_FAKE_BIN_OUT="${report}" \
                        "${wrapper_path}" 2>"${err_file}" || rc=$?
                    ;;
                empty)
                    env LD_PRELOAD="" \
                        UVCS_FTS_FIX_LIB="${DUMMY_B}" \
                        UVCS_REAL_BIN="${TEST_BIN}" \
                        UVCS_FAKE_BIN_OUT="${report}" \
                        "${wrapper_path}" 2>"${err_file}" || rc=$?
                    ;;
                with_dummy_a)
                    env LD_PRELOAD="${DUMMY_A}" \
                        UVCS_FTS_FIX_LIB="${DUMMY_B}" \
                        UVCS_REAL_BIN="${TEST_BIN}" \
                        UVCS_FAKE_BIN_OUT="${report}" \
                        "${wrapper_path}" 2>"${err_file}" || rc=$?
                    ;;
                *)
                    failures+="C9e(${w},${mode}): unexpected mode"$'\n'
                    continue
                    ;;
            esac
            if [[ "${rc}" -ne 0 || ! -f "${report}" ]]; then
                err_flat="$(flatten_file "${err_file}")"
                failures+="C9e(${w},${mode}): exit=${rc} stderr=${err_flat}"$'\n'
            else
                local db lp_val exp_lp
                db="$(kv_get "${report}" DUMMY_B_LOADED || true)"
                lp_val="$(kv_get "${report}" LD_PRELOAD_VAL || true)"
                if [[ "${mode}" == "with_dummy_a" ]]; then
                    exp_lp="${DUMMY_B}:${DUMMY_A}"
                else
                    exp_lp="${DUMMY_B}"
                fi
                if [[ "${db}" != "1" || "${lp_val}" != "${exp_lp}" ]]; then
                    failures+="C9e(${w},${mode}): expected DUMMY_B=1 LD_PRELOAD='${exp_lp}', got DUMMY_B=${db} LD_PRELOAD='${lp_val}'"$'\n'
                fi
            fi
        done

        # C9f: default UVCS_FTS_FIX_LIB resolves to $HOME/.local/lib/libuvcs_fts_fix.so
        inv_err=""
        inv_err="$(verify_wrapper_invocation "${wrapper_path}" "c9f_${w}_defhome" "${def_home}")" || failures+="${inv_err}"$'\n'

        # C9g: missing shim library fails cleanly without executing target
        local missing_lib="${TMPDIR_WORK}/missing_libuvcs_fts_fix.so"
        sentinel="${TMPDIR_WORK}/sentinel_c9g_${w}"
        report="${TMPDIR_WORK}/report_c9g_${w}.txt"
        err_file="${TMPDIR_WORK}/err_c9g_${w}.txt"
        rm -f -- "${sentinel}" "${report}" "${err_file}"
        rc=0
        env -u LD_PRELOAD \
            UVCS_FTS_FIX_LIB="${missing_lib}" \
            UVCS_REAL_BIN="${TEST_BIN}" \
            UVCS_FAKE_BIN_OUT="${report}" \
            UVCS_TEST_SENTINEL="${sentinel}" \
            "${wrapper_path}" 2>"${err_file}" || rc=$?
        local err_text
        err_text="$(cat "${err_file}" 2>/dev/null || true)"
        if [[ "${rc}" -eq 0 ]]; then
            failures+="C9g(${w},missing-lib): wrapper exited 0 instead of failing"$'\n'
        elif [[ -e "${sentinel}" || -e "${report}" ]]; then
            failures+="C9g(${w},missing-lib): wrapper executed target binary despite missing shim"$'\n'
        elif [[ -z "${err_text}" ]] || grep -Fqi "not implemented" "${err_file}" || ! grep -Fq "libuvcs_fts_fix" "${err_file}"; then
            err_flat="$(flatten_file "${err_file}")"
            failures+="C9g(${w},missing-lib): stderr did not report missing libuvcs_fts_fix (got: ${err_flat})"$'\n'
        fi
    done

    if [[ -z "${failures}" ]]; then
        record_pass "C9" "Wrappers (shellcheck, LD_PRELOAD, arg forwarding, default paths, missing-lib error)"
    else
        record_fail "C9" "Wrappers (shellcheck, LD_PRELOAD, arg forwarding, default paths, missing-lib error)" "${failures%$'\n'}"
    fi
}

check_desktop_file() {
    local desktop_path="$1"
    local expected_bin="$2"
    local fake_home="$3"
    local base_name errs=""
    base_name="$(basename -- "${desktop_path}")"

    if [[ ! -s "${desktop_path}" ]]; then
        printf '%s: missing or empty\n' "${desktop_path}"
        return 1
    fi
    if ! grep -Fq "[Desktop Entry]" "${desktop_path}"; then
        errs+="${base_name}: missing [Desktop Entry]"$'\n'
    fi
    if ! grep -Fq "Type=Application" "${desktop_path}"; then
        errs+="${base_name}: missing Type=Application"$'\n'
    fi

    local exec_count=0 line exec_val
    while IFS= read -r line; do
        if [[ "${line}" == Exec=* ]]; then
            exec_count=$((exec_count + 1))
            exec_val="${line#Exec=}"
            if [[ "${exec_val}" == *"/opt/plasticscm5/client/"* ]]; then
                errs+="${base_name}: Exec= still invokes raw /opt/plasticscm5/client/: ${line}"$'\n'
            elif [[ "${exec_val}" != "${expected_bin}" &&
                    "${exec_val}" != "${expected_bin}"[[:space:]]* &&
                    "${exec_val}" != "\"${expected_bin}\"" &&
                    "${exec_val}" != "\"${expected_bin}\""[[:space:]]* ]]; then
                errs+="${base_name}: Exec= does not invoke '${expected_bin}': ${line}"$'\n'
            fi
        fi
    done <"${desktop_path}"

    if [[ "${exec_count}" -eq 0 ]]; then
        errs+="${base_name}: no Exec= lines found"$'\n'
    fi

    if [[ -n "${ORIG_HOME}" && "${ORIG_HOME}" != "${fake_home}" ]] && grep -Fq "${ORIG_HOME}" "${desktop_path}"; then
        errs+="${base_name}: contains hardcoded original HOME path"$'\n'
    fi

    if command -v desktop-file-validate >/dev/null 2>&1; then
        local dfv_out dfv_rc=0
        dfv_out="$(desktop-file-validate "${desktop_path}" 2>&1)" || dfv_rc=$?
        if [[ "${dfv_rc}" -ne 0 ]]; then
            errs+="${base_name}: desktop-file-validate failed (exit=${dfv_rc}): ${dfv_out}"$'\n'
        fi
    fi

    if [[ -n "${errs}" ]]; then
        printf '%s' "${errs%$'\n'}"
        return 1
    fi
    return 0
}

run_c10() {
    local failures=""
    local sc_out rc

    # C10a: strict shellcheck on install.sh
    rc=0
    sc_out="$(shellcheck --norc -o all -S style -x "${UVCS_DIR}/install.sh" 2>&1)" || rc=$?
    if [[ "${rc}" -ne 0 ]]; then
        failures+="C10a(shellcheck install.sh): exit=${rc}"$'\n'"${sc_out}"$'\n'
    fi

    # C10b: no hardcoded /home/<user> path in install.sh or wrappers
    local src_file src_base
    for src_file in "${UVCS_DIR}/install.sh" "${UVCS_DIR}/wrappers/cm" "${UVCS_DIR}/wrappers/plasticgui" "${UVCS_DIR}/wrappers/gluon"; do
        src_base="$(basename -- "${src_file}")"
        if awk '!/^[[:space:]]*#/ && /\/home\/[A-Za-z0-9._-]+/ { found=1; exit 0 } END { exit !found }' "${src_file}"; then
            failures+="C10b(${src_base}): contains hardcoded /home/<user> path"$'\n'
        fi
        if [[ -n "${ORIG_HOME}" ]] && grep -Fq "${ORIG_HOME}" "${src_file}"; then
            failures+="C10b(${src_base}): contains hardcoded original HOME path"$'\n'
        fi
    done

    # C10c: copy source tree (without tests/ or prebuilt .so) and run install.sh with isolated HOME
    local install_src="${TMPDIR_WORK}/install_src"
    local fake_home="${TMPDIR_WORK}/fake_home"
    mkdir -p "${fake_home}"
    copy_install_source "${install_src}"

    local inst_out
    rc=0
    inst_out="$(
        cd "${install_src}" &&
            env -u XDG_DATA_HOME -u XDG_CONFIG_HOME -u XDG_CACHE_HOME \
                HOME="${fake_home}" bash install.sh 2>&1
    )" || rc=$?
    if [[ "${rc}" -ne 0 ]]; then
        failures+="C10c(install.sh run 1): exit=${rc}"$'\n'"${inst_out}"$'\n'
    else
        # Verify idempotent re-run
        rc=0
        inst_out="$(
            cd "${install_src}" &&
                env -u XDG_DATA_HOME -u XDG_CONFIG_HOME -u XDG_CACHE_HOME \
                    HOME="${fake_home}" bash install.sh 2>&1
        )" || rc=$?
        if [[ "${rc}" -ne 0 ]]; then
            failures+="C10c(install.sh idempotent run 2): exit=${rc}"$'\n'"${inst_out}"$'\n'
        fi

        # C10d: installed .so exists and actually fixes fts_open
        local inst_so="${fake_home}/.local/lib/libuvcs_fts_fix.so"
        if [[ ! -s "${inst_so}" ]]; then
            failures+="C10d: installed ${inst_so} missing or empty"$'\n'
        else
            local c1_out
            rc=0
            c1_out="$(LD_PRELOAD="${inst_so}" "${TEST_BIN}" --c1 "${FIXTURE}" 2>&1)" || rc=$?
            if [[ "${rc}" -ne 0 ]]; then
                failures+="C10d: installed .so failed C1 check (exit=${rc}): ${c1_out}"$'\n'
            fi
        fi

        # C10e: installed wrappers exist, are executable, and work end-to-end using $HOME default
        local w inst_w inv_err
        for w in cm plasticgui gluon; do
            inst_w="${fake_home}/.local/bin/${w}"
            if [[ ! -x "${inst_w}" ]]; then
                failures+="C10e: installed ${inst_w} missing or not executable"$'\n'
                continue
            fi
            if [[ -n "${ORIG_HOME}" && "${ORIG_HOME}" != "${fake_home}" ]] && grep -Fq "${ORIG_HOME}" "${inst_w}"; then
                failures+="C10e: installed ${inst_w} contains hardcoded original HOME"$'\n'
            fi
            inv_err=""
            inv_err="$(verify_wrapper_invocation "${inst_w}" "c10e_${w}" "${fake_home}")" || failures+="${inv_err}"$'\n'
        done

        # C10f: installed desktop overrides invoke installed user wrappers dynamically
        local df_err
        df_err="$(check_desktop_file "${fake_home}/.local/share/applications/unityvcs.desktop" "${fake_home}/.local/bin/plasticgui" "${fake_home}")" || failures+="${df_err}"$'\n'
        df_err="$(check_desktop_file "${fake_home}/.local/share/applications/plasticx.desktop" "${fake_home}/.local/bin/plasticgui" "${fake_home}")" || failures+="${df_err}"$'\n'
        df_err="$(check_desktop_file "${fake_home}/.local/share/applications/gluonx.desktop" "${fake_home}/.local/bin/gluon" "${fake_home}")" || failures+="${df_err}"$'\n'
    fi

    if [[ -z "${failures}" ]]; then
        record_pass "C10" "Installer & desktop overrides (shellcheck, build/install to temp HOME, Exec= checks, no hardcoded HOME)"
    else
        record_fail "C10" "Installer & desktop overrides (shellcheck, build/install to temp HOME, Exec= checks, no hardcoded HOME)" "${failures%$'\n'}"
    fi
}

run_c11() {
    local failures=""

    # C11a: RTLD_NEXT chaining across 4 preload/DT_NEEDED topologies (no recursion, no skipped libs)
    local rtld_dir="${TMPDIR_WORK}/c11_rtld"
    mkdir -p "${rtld_dir}"

    cat >"${rtld_dir}/chain_a.c" <<'EOF'
#define _GNU_SOURCE
#include <dlfcn.h>
#include <stdlib.h>
#include <unistd.h>
static _Thread_local int depth = 0;
pid_t getpid(void) {
    if (++depth > 2) _exit(42);
    pid_t (*next)(void) = dlsym(RTLD_NEXT, "getpid");
    pid_t r = next ? next() : -1;
    depth--;
    return r + 100000;
}
EOF

    cat >"${rtld_dir}/chain_b.c" <<'EOF'
#define _GNU_SOURCE
#include <dlfcn.h>
#include <stdlib.h>
#include <unistd.h>
static _Thread_local int depth = 0;
pid_t getpid(void) {
    if (++depth > 2) _exit(43);
    pid_t (*next)(void) = dlsym(RTLD_NEXT, "getpid");
    pid_t r = next ? next() : -1;
    depth--;
    return r + 200000;
}
EOF

    cat >"${rtld_dir}/prog.c" <<'EOF'
#include <stdio.h>
#include <sys/syscall.h>
#include <unistd.h>
int main(void) {
    long real_pid = syscall(SYS_getpid);
    long got_pid = (long)getpid();
    printf("%ld\n", got_pid - real_pid);
    return 0;
}
EOF

    gcc -shared -fPIC -O2 -Wall -Wextra -Werror "${rtld_dir}/chain_a.c" -o "${rtld_dir}/libchain_a.so" -ldl
    gcc -shared -fPIC -O2 -Wall -Wextra -Werror "${rtld_dir}/chain_b.c" -o "${rtld_dir}/libchain_b.so" -ldl
    gcc -O2 -Wall -Wextra -Werror "${rtld_dir}/prog.c" -o "${rtld_dir}/prog_dyn"
    gcc -O2 -Wall -Wextra -Werror "${rtld_dir}/prog.c" -L"${rtld_dir}" -Wl,-rpath,"${rtld_dir}" -lchain_a -o "${rtld_dir}/prog_needed"

    local out rc
    rc=0
    out="$(LD_PRELOAD="${SHIM}:${rtld_dir}/libchain_a.so" "${rtld_dir}/prog_dyn" 2>&1)" || rc=$?
    if [[ "${rc}" -ne 0 || "${out}" != "100000" ]]; then
        failures+="C11a(shim:libA): expected rc=0 delta=100000, got rc=${rc} out='${out}'"$'\n'
    fi
    rc=0
    out="$(LD_PRELOAD="${SHIM}" "${rtld_dir}/prog_needed" 2>&1)" || rc=$?
    if [[ "${rc}" -ne 0 || "${out}" != "100000" ]]; then
        failures+="C11a(shim+DT_NEEDED): expected rc=0 delta=100000, got rc=${rc} out='${out}'"$'\n'
    fi
    rc=0
    out="$(LD_PRELOAD="${rtld_dir}/libchain_a.so:${rtld_dir}/libchain_b.so:${SHIM}" "${rtld_dir}/prog_dyn" 2>&1)" || rc=$?
    if [[ "${rc}" -ne 0 || "${out}" != "300000" ]]; then
        failures+="C11a(libA:libB:shim): expected rc=0 delta=300000, got rc=${rc} out='${out}'"$'\n'
    fi
    rc=0
    out="$(LD_PRELOAD="${rtld_dir}/libchain_a.so:${SHIM}:${rtld_dir}/libchain_b.so" "${rtld_dir}/prog_dyn" 2>&1)" || rc=$?
    if [[ "${rc}" -ne 0 || "${out}" != "300000" ]]; then
        failures+="C11a(libA:shim:libB): expected rc=0 delta=300000, got rc=${rc} out='${out}'"$'\n'
    fi

    # C11b: Wrappers reject directories, unreadable shims, missing/non-executable targets, and unset HOME
    local w sentinel unreadable_lib_c11 nonexec_bin_c11 missing_bin_c11
    sentinel="${TMPDIR_WORK}/c11b_sentinel"
    unreadable_lib_c11="${TMPDIR_WORK}/c11b_unreadable.so"
    nonexec_bin_c11="${TMPDIR_WORK}/c11b_nonexec"
    missing_bin_c11="${TMPDIR_WORK}/c11b_missing_bin"
    cp "${SHIM}" "${unreadable_lib_c11}"
    chmod 0000 "${unreadable_lib_c11}"
    printf '#!/usr/bin/env bash\nexit 0\n' >"${nonexec_bin_c11}"
    chmod 0644 "${nonexec_bin_c11}"
    for w in cm plasticgui gluon; do
        rm -f "${sentinel}"
        rc=0
        out="$(env -u LD_PRELOAD UVCS_FTS_FIX_LIB="${TMPDIR_WORK}" UVCS_REAL_BIN="${TEST_BIN}" \
            UVCS_FAKE_BIN_OUT="${sentinel}" "${UVCS_DIR}/wrappers/${w}" 2>&1)" || rc=$?
        if [[ "${rc}" -eq 0 || -e "${sentinel}" ]]; then
            failures+="C11b(${w} dir lib): wrapper failed to reject directory UVCS_FTS_FIX_LIB (rc=${rc})"$'\n'
        fi
        rm -f "${sentinel}"
        rc=0
        out="$(env -u LD_PRELOAD UVCS_FTS_FIX_LIB="${unreadable_lib_c11}" UVCS_REAL_BIN="${TEST_BIN}" \
            UVCS_FAKE_BIN_OUT="${sentinel}" "${UVCS_DIR}/wrappers/${w}" 2>&1)" || rc=$?
        if [[ "${rc}" -eq 0 || -e "${sentinel}" ]]; then
            failures+="C11b(${w} unreadable lib): wrapper failed to reject unreadable UVCS_FTS_FIX_LIB (rc=${rc})"$'\n'
        fi
        rc=0
        out="$(env -u LD_PRELOAD UVCS_FTS_FIX_LIB="${SHIM}" UVCS_REAL_BIN="${TMPDIR_WORK}" \
            "${UVCS_DIR}/wrappers/${w}" 2>&1)" || rc=$?
        if [[ "${rc}" -eq 0 ]]; then
            failures+="C11b(${w} dir bin): wrapper failed to reject directory UVCS_REAL_BIN"$'\n'
        fi
        rc=0
        out="$(env -u LD_PRELOAD UVCS_FTS_FIX_LIB="${SHIM}" UVCS_REAL_BIN="${missing_bin_c11}" \
            "${UVCS_DIR}/wrappers/${w}" 2>&1)" || rc=$?
        if [[ "${rc}" -eq 0 ]]; then
            failures+="C11b(${w} missing bin): wrapper failed to reject missing UVCS_REAL_BIN"$'\n'
        fi
        rc=0
        out="$(env -u LD_PRELOAD UVCS_FTS_FIX_LIB="${SHIM}" UVCS_REAL_BIN="${nonexec_bin_c11}" \
            "${UVCS_DIR}/wrappers/${w}" 2>&1)" || rc=$?
        if [[ "${rc}" -eq 0 ]]; then
            failures+="C11b(${w} nonexec bin): wrapper failed to reject non-executable UVCS_REAL_BIN"$'\n'
        fi
        rm -f "${sentinel}"
        rc=0
        out="$(env -u LD_PRELOAD -u HOME -u UVCS_FTS_FIX_LIB UVCS_REAL_BIN="${TEST_BIN}" \
            UVCS_FAKE_BIN_OUT="${sentinel}" "${UVCS_DIR}/wrappers/${w}" 2>&1)" || rc=$?
        if [[ "${rc}" -eq 0 || -e "${sentinel}" || "${out}" != *"libuvcs_fts_fix"* ]]; then
            failures+="C11b(${w} unset HOME): expected clean libuvcs_fts_fix error (rc=${rc} out='${out}')"$'\n'
        fi
    done
    chmod 0644 "${unreadable_lib_c11}"

    # C11c: Desktop Entry Exec= escaping for reserved/special characters in $HOME
    local special_names=("home's" "home(1)" "home \$var" 'home "q' 'home \dir' 'home%20test' $'home\ttab')
    local name sp_home df glib_err
    for name in "${special_names[@]}"; do
        sp_home="${TMPDIR_WORK}/c11c/${name}"
        mkdir -p "${sp_home}"
        rc=0
        out="$(HOME="${sp_home}" bash "${UVCS_DIR}/install.sh" 2>&1)" || rc=$?
        if [[ "${rc}" -ne 0 ]]; then
            failures+="C11c(${name}): install.sh failed (rc=${rc}): ${out}"$'\n'
            continue
        fi
        df="${sp_home}/.local/share/applications/unityvcs.desktop"
        glib_err=""
        glib_err="$(verify_desktop_glib "${df}" "${sp_home}/.local/bin/plasticgui")" || failures+="C11c(${name}): ${glib_err}"$'\n'
    done

    if [[ -z "${failures}" ]]; then
        record_pass "C11" "RTLD_NEXT chaining, wrapper fail-closed guards, and special-char desktop Exec escaping"
    else
        record_fail "C11" "RTLD_NEXT chaining, wrapper fail-closed guards, and special-char desktop Exec escaping" "${failures%$'\n'}"
    fi
}

run_c12() {
    local failures=""
    local c12_bins="${TMPDIR_WORK}/c12_bins"
    local name out rc
    mkdir -p "${c12_bins}"

    for name in alcom unityhub unity Unity alcom2 myalcom grandchild; do
        cp "${TEST_BIN}" "${c12_bins}/${name}"
        chmod 0755 "${c12_bins}/${name}"
    done

    run_c12_cmd() {
        local label="$1"
        shift
        rc=0
        out="$("$@" 2>&1)" || rc=$?
        if [[ "${rc}" -ne 0 ]]; then
            failures+="${label} (exit=${rc}): ${out}"$'\n'
        fi
    }

    # C12a: default (UVCS_FTS_FIX_KEEP_FOR unset) strips shim and preserves other LD_PRELOAD
    run_c12_cmd "C12a(unset KEEP_FOR)" \
        env -u UVCS_FTS_FIX_KEEP_FOR LD_PRELOAD="${SHIM}:${DUMMY_A}" \
        "${c12_bins}/alcom" --c12-chain 1 0 - "${DUMMY_A}" "<UNSET>" 1 -- \
        "${c12_bins}/grandchild" --c12-chain 0 0 - "${DUMMY_A}" "<UNSET>" 1

    # C12b: default (UVCS_FTS_FIX_KEEP_FOR empty) strips shim and preserves other LD_PRELOAD
    run_c12_cmd "C12b(empty KEEP_FOR)" \
        env UVCS_FTS_FIX_KEEP_FOR="" LD_PRELOAD="${SHIM}:${DUMMY_A}" \
        "${c12_bins}/alcom" --c12-chain 1 0 - "${DUMMY_A}" "<UNSET_OR_EMPTY>" 1 -- \
        "${c12_bins}/grandchild" --c12-chain 0 0 - "${DUMMY_A}" "<UNSET_OR_EMPTY>" 1

    # C12c: matching launcher alcom -> non-matching child Unity (fts fixed) -> grandchild (isolated)
    run_c12_cmd "C12c(alcom->Unity->grandchild with dummy_a)" \
        env UVCS_FTS_FIX_KEEP_FOR="alcom" LD_PRELOAD="${SHIM}:${DUMMY_A}" \
        "${c12_bins}/alcom" --c12-chain 1 0 - "${SHIM}:${DUMMY_A}" "alcom" 1 -- \
        "${c12_bins}/Unity" --c12-chain 1 1 "${FIXTURE}" "${DUMMY_A}" "<UNSET>" 1 -- \
        "${c12_bins}/grandchild" --c12-chain 0 0 - "${DUMMY_A}" "<UNSET>" 1

    # C12d: matching launcher alcom -> Unity -> grandchild with shim alone in LD_PRELOAD
    run_c12_cmd "C12d(alcom->Unity->grandchild shim alone)" \
        env UVCS_FTS_FIX_KEEP_FOR="alcom" LD_PRELOAD="${SHIM}" \
        "${c12_bins}/alcom" --c12-chain 1 0 - "${SHIM}" "alcom" 0 -- \
        "${c12_bins}/Unity" --c12-chain 1 1 "${FIXTURE}" "<UNSET>" "<UNSET>" 0 -- \
        "${c12_bins}/grandchild" --c12-chain 0 0 - "<UNSET>" "<UNSET>" 0

    # C12e: multi-hop list unityhub:unity -> Unity (fts fixed, case-sensitive stop) -> grandchild
    run_c12_cmd "C12e(unityhub->unity->Unity->grandchild)" \
        env UVCS_FTS_FIX_KEEP_FOR="unityhub:unity" LD_PRELOAD="${DUMMY_A}:${SHIM}" \
        "${c12_bins}/unityhub" --c12-chain 1 0 - "${DUMMY_A}:${SHIM}" "unityhub:unity" 1 -- \
        "${c12_bins}/unity" --c12-chain 1 0 - "${DUMMY_A}:${SHIM}" "unityhub:unity" 1 -- \
        "${c12_bins}/Unity" --c12-chain 1 1 "${FIXTURE}" "${DUMMY_A}" "<UNSET>" 1 -- \
        "${c12_bins}/grandchild" --c12-chain 0 0 - "${DUMMY_A}" "<UNSET>" 1

    # C12f: bare argv[0] without slashes matches UVCS_FTS_FIX_KEEP_FOR
    run_c12_cmd "C12f(bare argv[0]=alcom)" \
        bash -c 'LD_PRELOAD="$1" UVCS_FTS_FIX_KEEP_FOR="alcom" exec -a alcom "$2" --c12-chain 1 0 - "$1" "alcom" 0 -- "$3" --c12-chain 1 1 "$4" "<UNSET>" "<UNSET>" 0 -- "$5" --c12-chain 0 0 - "<UNSET>" "<UNSET>" 0' \
        _ "${SHIM}" "${c12_bins}/alcom" "${c12_bins}/Unity" "${FIXTURE}" "${c12_bins}/grandchild"

    # C12g: empty token ":" never matches
    run_c12_cmd "C12g(colon-only KEEP_FOR=':')" \
        env UVCS_FTS_FIX_KEEP_FOR=":" LD_PRELOAD="${SHIM}:${DUMMY_A}" \
        "${c12_bins}/alcom" --c12-chain 1 0 - "${DUMMY_A}" "<UNSET>" 1 -- \
        "${c12_bins}/grandchild" --c12-chain 0 0 - "${DUMMY_A}" "<UNSET>" 1

    # C12h: ":alcom::" matches alcom and passes shim to Unity
    run_c12_cmd "C12h(empty tokens ':alcom::' matches alcom)" \
        env UVCS_FTS_FIX_KEEP_FOR=":alcom::" LD_PRELOAD="${SHIM}:${DUMMY_A}" \
        "${c12_bins}/alcom" --c12-chain 1 0 - "${SHIM}:${DUMMY_A}" ":alcom::" 1 -- \
        "${c12_bins}/Unity" --c12-chain 1 1 "${FIXTURE}" "${DUMMY_A}" "<UNSET>" 1 -- \
        "${c12_bins}/grandchild" --c12-chain 0 0 - "${DUMMY_A}" "<UNSET>" 1

    # C12i: ":alcom::" does NOT match non-matching Unity
    run_c12_cmd "C12i(empty tokens ':alcom::' non-match Unity)" \
        env UVCS_FTS_FIX_KEEP_FOR=":alcom::" LD_PRELOAD="${SHIM}:${DUMMY_A}" \
        "${c12_bins}/Unity" --c12-chain 1 1 "${FIXTURE}" "${DUMMY_A}" "<UNSET>" 1 -- \
        "${c12_bins}/grandchild" --c12-chain 0 0 - "${DUMMY_A}" "<UNSET>" 1

    # C12j: substring, prefix, suffix, and case-sensitivity non-matches
    run_c12_cmd "C12j(alcom must not match alcom2)" \
        env UVCS_FTS_FIX_KEEP_FOR="alcom" LD_PRELOAD="${SHIM}:${DUMMY_A}" \
        "${c12_bins}/alcom2" --c12-chain 1 0 - "${DUMMY_A}" "<UNSET>" 1 -- \
        "${c12_bins}/grandchild" --c12-chain 0 0 - "${DUMMY_A}" "<UNSET>" 1

    run_c12_cmd "C12j(alcom must not match myalcom)" \
        env UVCS_FTS_FIX_KEEP_FOR="alcom" LD_PRELOAD="${SHIM}:${DUMMY_A}" \
        "${c12_bins}/myalcom" --c12-chain 1 0 - "${DUMMY_A}" "<UNSET>" 1 -- \
        "${c12_bins}/grandchild" --c12-chain 0 0 - "${DUMMY_A}" "<UNSET>" 1

    run_c12_cmd "C12j(alcom2 must not match alcom)" \
        env UVCS_FTS_FIX_KEEP_FOR="alcom2" LD_PRELOAD="${SHIM}:${DUMMY_A}" \
        "${c12_bins}/alcom" --c12-chain 1 0 - "${DUMMY_A}" "<UNSET>" 1 -- \
        "${c12_bins}/grandchild" --c12-chain 0 0 - "${DUMMY_A}" "<UNSET>" 1

    run_c12_cmd "C12j(unity must not match Unity)" \
        env UVCS_FTS_FIX_KEEP_FOR="unity" LD_PRELOAD="${SHIM}:${DUMMY_A}" \
        "${c12_bins}/Unity" --c12-chain 1 1 "${FIXTURE}" "${DUMMY_A}" "<UNSET>" 1 -- \
        "${c12_bins}/grandchild" --c12-chain 0 0 - "${DUMMY_A}" "<UNSET>" 1

    # C12k: generic non-matching process strips shim AND unsets UVCS_FTS_FIX_KEEP_FOR
    run_c12_cmd "C12k(non-matching process unsets KEEP_FOR)" \
        env UVCS_FTS_FIX_KEEP_FOR="alcom" LD_PRELOAD="${SHIM}:${DUMMY_A}" \
        "${c12_bins}/grandchild" --c12-chain 1 0 - "${DUMMY_A}" "<UNSET>" 1 -- \
        "${c12_bins}/grandchild" --c12-chain 0 0 - "${DUMMY_A}" "<UNSET>" 1

    if [[ -z "${failures}" ]]; then
        record_pass "C12" "UVCS_FTS_FIX_KEEP_FOR process-aware pass-through, child fts fix, grandchild isolation, and edge cases"
    else
        record_fail "C12" "UVCS_FTS_FIX_KEEP_FOR process-aware pass-through, child fts fix, grandchild isolation, and edge cases" "${failures%$'\n'}"
    fi
}

run_c13() {
    local failures=""
    local sc_out rc w wrapper_path expected_bin report err_file err_flat sentinel

    # C13a: strict shellcheck on new launcher wrappers
    rc=0
    sc_out="$(shellcheck --norc -o all -S style -x "${UVCS_DIR}/wrappers/alcom" "${UVCS_DIR}/wrappers/unityhub" 2>&1)" || rc=$?
    if [[ "${rc}" -ne 0 ]]; then
        failures+="C13a(shellcheck): exit=${rc}"$'\n'"${sc_out}"$'\n'
    fi

    local c13_bins="${TMPDIR_WORK}/c13_bins"
    local def_home="${TMPDIR_WORK}/c13_default_home"
    local missing_lib="${TMPDIR_WORK}/c13_missing_libuvcs_fts_fix.so"
    local unreadable_lib="${TMPDIR_WORK}/c13_unreadable_libuvcs_fts_fix.so"
    local dir_lib="${TMPDIR_WORK}/c13_dir_libuvcs_fts_fix"
    local missing_bin="${TMPDIR_WORK}/c13_missing_target"
    local nonexec_bin="${TMPDIR_WORK}/c13_nonexec_target"
    local dir_bin="${TMPDIR_WORK}/c13_dir_target"

    mkdir -p "${c13_bins}" "${def_home}/.local/lib" "${dir_lib}" "${dir_bin}"
    cp "${SHIM}" "${def_home}/.local/lib/libuvcs_fts_fix.so"
    cp "${SHIM}" "${unreadable_lib}"
    chmod 0000 "${unreadable_lib}"
    printf '#!/usr/bin/env bash\nexit 0\n' >"${nonexec_bin}"
    chmod 0644 "${nonexec_bin}"

    for w in alcom unityhub; do
        cp "${TEST_BIN}" "${c13_bins}/${w}"
        chmod 0755 "${c13_bins}/${w}"
    done

    check_c13_reject() {
        local label="$1"
        local pattern="$2"
        local rej_rc="$3"
        local rej_sentinel="$4"
        local rej_report="$5"
        local rej_err="$6"
        local flat
        flat="$(flatten_file "${rej_err}")"
        if [[ "${rej_rc}" -eq 0 ]]; then
            failures+="${label}: exited 0 instead of failing"$'\n'
        elif [[ -n "${rej_sentinel}" && -e "${rej_sentinel}" ]] || [[ -n "${rej_report}" && -e "${rej_report}" ]]; then
            failures+="${label}: executed target binary despite invalid input"$'\n'
        elif [[ ! -s "${rej_err}" ]] || grep -Fqi "not implemented" "${rej_err}" || ! grep -Eqi "${pattern}" "${rej_err}"; then
            failures+="${label}: unexpected stderr (expected /${pattern}/, not 'not implemented'; got: '${flat}')"$'\n'
        fi
    }

    for w in alcom unityhub; do
        wrapper_path="${UVCS_DIR}/wrappers/${w}"
        case "${w}" in
            alcom) expected_bin="/usr/bin/alcom" ;;
            unityhub) expected_bin="/usr/bin/unityhub" ;;
            *)
                failures+="C13(${w}): unexpected wrapper name"$'\n'
                continue
                ;;
        esac

        if [[ ! -x "${wrapper_path}" ]]; then
            failures+="C13(${w}): wrapper is not executable"$'\n'
            continue
        fi

        # Marker comment, default target binary, and no hardcoded /home/<user>
        if ! grep -Fq "# uvcs-glibc-fts-fix wrapper" "${wrapper_path}"; then
            failures+="C13(${w}): missing marker comment '# uvcs-glibc-fts-fix wrapper'"$'\n'
        fi
        if ! grep -Fq "${expected_bin}" "${wrapper_path}"; then
            failures+="C13(${w}): default target '${expected_bin}' not found in wrapper"$'\n'
        fi
        if awk '!/^[[:space:]]*#/ && /\/home\/[A-Za-z0-9._-]+/ { found=1; exit 0 } END { exit !found }' "${wrapper_path}"; then
            failures+="C13(${w}): contains hardcoded /home/<user> path"$'\n'
        fi
        if [[ -n "${ORIG_HOME}" ]] && grep -Fq "${ORIG_HOME}" "${wrapper_path}"; then
            failures+="C13(${w}): contains hardcoded original HOME path"$'\n'
        fi

        # C13b: Fail-closed reject cases (7 per wrapper)
        sentinel="${TMPDIR_WORK}/c13_sentinel_${w}"
        report="${TMPDIR_WORK}/c13_rej_report_${w}.txt"
        err_file="${TMPDIR_WORK}/c13_rej_err_${w}.txt"

        rm -f -- "${sentinel}" "${report}" "${err_file}"
        rc=0
        env -u LD_PRELOAD UVCS_FTS_FIX_LIB="${missing_lib}" UVCS_REAL_BIN="${TEST_BIN}" \
            UVCS_FAKE_BIN_OUT="${report}" UVCS_TEST_SENTINEL="${sentinel}" \
            "${wrapper_path}" 2>"${err_file}" || rc=$?
        check_c13_reject "C13b(${w},missing-shim)" "libuvcs_fts_fix|missing" "${rc}" "${sentinel}" "${report}" "${err_file}"

        if [[ ! -r "${unreadable_lib}" ]]; then
            rm -f -- "${sentinel}" "${report}" "${err_file}"
            rc=0
            env -u LD_PRELOAD UVCS_FTS_FIX_LIB="${unreadable_lib}" UVCS_REAL_BIN="${TEST_BIN}" \
                UVCS_FAKE_BIN_OUT="${report}" UVCS_TEST_SENTINEL="${sentinel}" \
                "${wrapper_path}" 2>"${err_file}" || rc=$?
            check_c13_reject "C13b(${w},unreadable-shim)" "libuvcs_fts_fix|missing" "${rc}" "${sentinel}" "${report}" "${err_file}"
        fi

        rm -f -- "${sentinel}" "${report}" "${err_file}"
        rc=0
        env -u LD_PRELOAD UVCS_FTS_FIX_LIB="${dir_lib}" UVCS_REAL_BIN="${TEST_BIN}" \
            UVCS_FAKE_BIN_OUT="${report}" UVCS_TEST_SENTINEL="${sentinel}" \
            "${wrapper_path}" 2>"${err_file}" || rc=$?
        check_c13_reject "C13b(${w},dir-shim)" "libuvcs_fts_fix|missing" "${rc}" "${sentinel}" "${report}" "${err_file}"

        rm -f -- "${sentinel}" "${report}" "${err_file}"
        rc=0
        env -u LD_PRELOAD -u HOME -u UVCS_FTS_FIX_LIB UVCS_REAL_BIN="${TEST_BIN}" \
            UVCS_FAKE_BIN_OUT="${report}" UVCS_TEST_SENTINEL="${sentinel}" \
            "${wrapper_path}" 2>"${err_file}" || rc=$?
        check_c13_reject "C13b(${w},unset-HOME)" "libuvcs_fts_fix|missing" "${rc}" "${sentinel}" "${report}" "${err_file}"

        rm -f -- "${err_file}"
        rc=0
        env -u LD_PRELOAD UVCS_FTS_FIX_LIB="${SHIM}" UVCS_REAL_BIN="${missing_bin}" \
            "${wrapper_path}" 2>"${err_file}" || rc=$?
        check_c13_reject "C13b(${w},missing-bin)" "executable|missing" "${rc}" "" "" "${err_file}"

        rm -f -- "${err_file}"
        rc=0
        env -u LD_PRELOAD UVCS_FTS_FIX_LIB="${SHIM}" UVCS_REAL_BIN="${nonexec_bin}" \
            "${wrapper_path}" 2>"${err_file}" || rc=$?
        check_c13_reject "C13b(${w},nonexec-bin)" "executable|missing" "${rc}" "" "" "${err_file}"

        rm -f -- "${err_file}"
        rc=0
        env -u LD_PRELOAD UVCS_FTS_FIX_LIB="${SHIM}" UVCS_REAL_BIN="${dir_bin}" \
            "${wrapper_path}" 2>"${err_file}" || rc=$?
        check_c13_reject "C13b(${w},dir-bin)" "executable|missing" "${rc}" "" "" "${err_file}"

        # C13c: Happy path with constructor-free libdummy_b.so to verify exact LD_PRELOAD & UVCS_FTS_FIX_KEEP_FOR
        local lp_mode kf_mode
        for lp_mode in unset empty with_dummy_a; do
            for kf_mode in unset empty foo foo_bar; do
                report="${TMPDIR_WORK}/c13c_${w}_${lp_mode}_${kf_mode}.txt"
                err_file="${TMPDIR_WORK}/c13c_${w}_${lp_mode}_${kf_mode}.err"
                rm -f -- "${report}" "${err_file}"

                local -a env_cmd=(env)
                case "${lp_mode}" in
                    unset) env_cmd+=(-u LD_PRELOAD) ;;
                    empty|with_dummy_a) ;;
                    *)
                        failures+="C13c(${w}): unexpected lp_mode ${lp_mode}"$'\n'
                        continue
                        ;;
                esac
                case "${kf_mode}" in
                    unset) env_cmd+=(-u UVCS_FTS_FIX_KEEP_FOR) ;;
                    empty|foo|foo_bar) ;;
                    *)
                        failures+="C13c(${w}): unexpected kf_mode ${kf_mode}"$'\n'
                        continue
                        ;;
                esac
                env_cmd+=(UVCS_FTS_FIX_LIB="${DUMMY_B}" UVCS_REAL_BIN="${TEST_BIN}" UVCS_FAKE_BIN_OUT="${report}")
                case "${lp_mode}" in
                    unset) ;;
                    empty) env_cmd+=(LD_PRELOAD="") ;;
                    with_dummy_a) env_cmd+=(LD_PRELOAD="${DUMMY_A}") ;;
                    *) continue ;;
                esac
                case "${kf_mode}" in
                    unset) ;;
                    empty) env_cmd+=(UVCS_FTS_FIX_KEEP_FOR="") ;;
                    foo) env_cmd+=(UVCS_FTS_FIX_KEEP_FOR="foo") ;;
                    foo_bar) env_cmd+=(UVCS_FTS_FIX_KEEP_FOR="foo:bar") ;;
                    *) continue ;;
                esac

                rc=0
                "${env_cmd[@]}" "${wrapper_path}" 2>"${err_file}" || rc=$?
                if [[ "${rc}" -ne 0 || ! -f "${report}" ]]; then
                    err_flat="$(flatten_file "${err_file}")"
                    failures+="C13c(${w},${lp_mode},${kf_mode}): exit=${rc} stderr='${err_flat}'"$'\n'
                    continue
                fi

                local db da lp_val exp_lp kf_set kf_val
                db="$(kv_get "${report}" DUMMY_B_LOADED || true)"
                da="$(kv_get "${report}" DUMMY_A_LOADED || true)"
                lp_val="$(kv_get "${report}" LD_PRELOAD_VAL || true)"
                kf_set="$(kv_get "${report}" KEEP_FOR_SET || true)"
                kf_val="$(kv_get "${report}" KEEP_FOR_VAL || true)"

                if [[ "${lp_mode}" == "with_dummy_a" ]]; then
                    exp_lp="${DUMMY_B}:${DUMMY_A}"
                    if [[ "${da}" != "1" ]]; then
                        failures+="C13c(${w},${lp_mode},${kf_mode}): pre-existing libdummy_a.so not loaded"$'\n'
                    fi
                else
                    exp_lp="${DUMMY_B}"
                fi
                if [[ "${db}" != "1" || "${lp_val}" != "${exp_lp}" ]]; then
                    failures+="C13c(${w},${lp_mode},${kf_mode}): expected DUMMY_B=1 LD_PRELOAD='${exp_lp}', got DUMMY_B=${db} LD_PRELOAD='${lp_val}'"$'\n'
                fi
                if [[ "${kf_set}" != "1" ]]; then
                    failures+="C13c(${w},${lp_mode},${kf_mode}): UVCS_FTS_FIX_KEEP_FOR was not exported"$'\n'
                else
                    case "${w}" in
                        alcom)
                            if ! has_colon_token "${kf_val}" "alcom"; then
                                failures+="C13c(${w},${lp_mode},${kf_mode}): KEEP_FOR='${kf_val}' missing exact token 'alcom'"$'\n'
                            elif has_colon_token "${kf_val}" "unityhub"; then
                                failures+="C13c(${w},${lp_mode},${kf_mode}): alcom wrapper unexpectedly exported 'unityhub' in KEEP_FOR='${kf_val}'"$'\n'
                            fi
                            ;;
                        unityhub)
                            if ! has_colon_token "${kf_val}" "unityhub" || ! has_colon_token "${kf_val}" "unity"; then
                                failures+="C13c(${w},${lp_mode},${kf_mode}): KEEP_FOR='${kf_val}' missing exact tokens 'unityhub' and 'unity'"$'\n'
                            fi
                            ;;
                        *) ;;
                    esac
                    if [[ "${kf_mode}" == "foo" ]] && ! has_colon_token "${kf_val}" "foo"; then
                        failures+="C13c(${w},${lp_mode},${kf_mode}): KEEP_FOR='${kf_val}' dropped pre-existing token 'foo'"$'\n'
                    fi
                    if [[ "${kf_mode}" == "foo_bar" ]] && { ! has_colon_token "${kf_val}" "foo" || ! has_colon_token "${kf_val}" "bar"; }; then
                        failures+="C13c(${w},${lp_mode},${kf_mode}): KEEP_FOR='${kf_val}' dropped pre-existing tokens 'foo'/'bar'"$'\n'
                    fi
                fi
            done
        done

        # C13d: Happy path with real shim (explicit path, default HOME fallback, verbatim CLI args, existing LD_PRELOAD)
        local inv_err=""
        inv_err="$(verify_wrapper_invocation "${wrapper_path}" "c13d_${w}" "" "${c13_bins}/${w}")" || failures+="${inv_err}"$'\n'
        inv_err=""
        inv_err="$(verify_wrapper_invocation "${wrapper_path}" "c13d_${w}_defhome" "${def_home}" "${c13_bins}/${w}")" || failures+="${inv_err}"$'\n'

        report="${TMPDIR_WORK}/c13d_${w}_preload.txt"
        err_file="${TMPDIR_WORK}/c13d_${w}_preload.err"
        rm -f -- "${report}" "${err_file}"
        rc=0
        env LD_PRELOAD="${DUMMY_A}" \
            UVCS_FTS_FIX_LIB="${SHIM}" \
            UVCS_REAL_BIN="${c13_bins}/${w}" \
            UVCS_FAKE_BIN_OUT="${report}" \
            UVCS_FAKE_FIXTURE="${FIXTURE}" \
            "${wrapper_path}" "--flag" "hello world" "" 2>"${err_file}" || rc=$?
        if [[ "${rc}" -ne 0 || ! -f "${report}" ]]; then
            err_flat="$(flatten_file "${err_file}")"
            failures+="C13d(${w},real-shim+dummy_a): exit=${rc} stderr='${err_flat}'"$'\n'
        else
            local sl da ff
            sl="$(kv_get "${report}" SHIM_LOADED || true)"
            da="$(kv_get "${report}" DUMMY_A_LOADED || true)"
            ff="$(kv_get "${report}" FTS_FIXED || true)"
            if [[ "${sl}" != "1" || "${da}" != "1" || "${ff}" != "1" ]]; then
                failures+="C13d(${w},real-shim+dummy_a): expected SHIM=1 DUMMY_A=1 FTS_FIXED=1, got SHIM=${sl} DUMMY_A=${da} FTS_FIXED=${ff}"$'\n'
            fi
        fi
    done

    chmod 0644 "${unreadable_lib}" 2>/dev/null || true

    if [[ -z "${failures}" ]]; then
        record_pass "C13" "Launcher wrappers wrappers/alcom and wrappers/unityhub (markers, fail-closed guards, KEEP_FOR, LD_PRELOAD, args)"
    else
        record_fail "C13" "Launcher wrappers wrappers/alcom and wrappers/unityhub (markers, fail-closed guards, KEEP_FOR, LD_PRELOAD, args)" "${failures%$'\n'}"
    fi
}

run_c14() {
    local failures=""
    local c14_src="${TMPDIR_WORK}/c14_src"
    copy_install_source "${c14_src}"

    local fake_bins="${TMPDIR_WORK}/c14_fake_bins"
    mkdir -p "${fake_bins}/dir_not_bin"
    local fake_alcom="${fake_bins}/alcom"
    local fake_uh_real="${fake_bins}/unityhub_real"
    local fake_uh_link="${fake_bins}/unityhub"
    local fake_nonexec="${fake_bins}/nonexec_bin"
    local fake_missing="${fake_bins}/does_not_exist"
    local fake_dir="${fake_bins}/dir_not_bin"

    printf '#!/usr/bin/env bash\nexit 0\n' >"${fake_alcom}"
    printf '#!/usr/bin/env bash\nexit 0\n' >"${fake_uh_real}"
    printf '#!/usr/bin/env bash\nexit 0\n' >"${fake_nonexec}"
    chmod 0755 "${fake_alcom}" "${fake_uh_real}"
    chmod 0644 "${fake_nonexec}"
    ln -s "${fake_uh_real}" "${fake_uh_link}"

    local rc out w d df_err glib_err err_file err_flat

    # C14a: Default install.sh (no args) installs UVCS wrappers/desktops with markers and does NOT install alcom/unityhub
    local h_def="${TMPDIR_WORK}/c14_home_default"
    mkdir -p "${h_def}"
    rc=0
    out="$(
        cd "${c14_src}" &&
            env -u XDG_DATA_HOME -u XDG_CONFIG_HOME -u XDG_CACHE_HOME \
                HOME="${h_def}" \
                UVCS_ALCOM_BIN="${fake_alcom}" \
                UVCS_UNITYHUB_BIN="${fake_uh_link}" \
                bash install.sh 2>&1
    )" || rc=$?
    if [[ "${rc}" -ne 0 ]]; then
        failures+="C14a(default install.sh): exit=${rc}: ${out}"$'\n'
    else
        if [[ ! -s "${h_def}/.local/lib/libuvcs_fts_fix.so" ]]; then
            failures+="C14a: libuvcs_fts_fix.so not installed"$'\n'
        fi
        for w in cm plasticgui gluon; do
            if [[ ! -x "${h_def}/.local/bin/${w}" ]]; then
                failures+="C14a: wrapper ${w} missing or not executable"$'\n'
            elif ! grep -Fq "# uvcs-glibc-fts-fix wrapper" "${h_def}/.local/bin/${w}"; then
                failures+="C14a: wrapper ${w} missing marker '# uvcs-glibc-fts-fix wrapper'"$'\n'
            fi
        done
        for d in unityvcs plasticx gluonx; do
            if [[ ! -s "${h_def}/.local/share/applications/${d}.desktop" ]]; then
                failures+="C14a: ${d}.desktop missing"$'\n'
            elif ! grep -Fq "# Generated by uvcs-glibc-fts-fix" "${h_def}/.local/share/applications/${d}.desktop"; then
                failures+="C14a: ${d}.desktop missing marker '# Generated by uvcs-glibc-fts-fix'"$'\n'
            fi
        done
        for w in alcom unityhub; do
            if [[ -e "${h_def}/.local/bin/${w}" ]]; then
                failures+="C14a: default install.sh unexpectedly installed bin/${w}"$'\n'
            fi
            if [[ -e "${h_def}/.local/share/applications/${w}.desktop" ]]; then
                failures+="C14a: default install.sh unexpectedly installed ${w}.desktop"$'\n'
            fi
        done
    fi

    # C14b: install.sh --with-unity-launchers with both binaries present (unityhub via symlink), plus idempotent re-run
    local h_both="${TMPDIR_WORK}/c14_home_both"
    mkdir -p "${h_both}"
    rc=0
    out="$(
        cd "${c14_src}" &&
            env -u XDG_DATA_HOME -u XDG_CONFIG_HOME -u XDG_CACHE_HOME \
                HOME="${h_both}" \
                UVCS_ALCOM_BIN="${fake_alcom}" \
                UVCS_UNITYHUB_BIN="${fake_uh_link}" \
                bash install.sh --with-unity-launchers 2>&1
    )" || rc=$?
    if [[ "${rc}" -ne 0 ]]; then
        failures+="C14b(install --with-unity-launchers run 1): exit=${rc}: ${out}"$'\n'
    else
        rc=0
        out="$(
            cd "${c14_src}" &&
                env -u XDG_DATA_HOME -u XDG_CONFIG_HOME -u XDG_CACHE_HOME \
                    HOME="${h_both}" \
                    UVCS_ALCOM_BIN="${fake_alcom}" \
                    UVCS_UNITYHUB_BIN="${fake_uh_link}" \
                    bash install.sh --with-unity-launchers 2>&1
        )" || rc=$?
        if [[ "${rc}" -ne 0 ]]; then
            failures+="C14b(install --with-unity-launchers run 2): exit=${rc}: ${out}"$'\n'
        fi

        if [[ ! -s "${h_both}/.local/lib/libuvcs_fts_fix.so" ]]; then
            failures+="C14b: libuvcs_fts_fix.so missing"$'\n'
        fi
        for w in cm plasticgui gluon alcom unityhub; do
            if [[ ! -x "${h_both}/.local/bin/${w}" ]]; then
                failures+="C14b: wrapper ${w} missing or not executable"$'\n'
            else
                if ! grep -Fq "# uvcs-glibc-fts-fix wrapper" "${h_both}/.local/bin/${w}"; then
                    failures+="C14b: wrapper ${w} missing marker '# uvcs-glibc-fts-fix wrapper'"$'\n'
                fi
                if [[ -n "${ORIG_HOME}" && "${ORIG_HOME}" != "${h_both}" ]] && grep -Fq "${ORIG_HOME}" "${h_both}/.local/bin/${w}"; then
                    failures+="C14b: installed wrapper ${w} contains hardcoded original HOME"$'\n'
                fi
                local inv_err=""
                inv_err="$(verify_wrapper_invocation "${h_both}/.local/bin/${w}" "c14b_${w}" "${h_both}")" || failures+="C14b(${w}): ${inv_err}"$'\n'
            fi
        done
        for d in unityvcs plasticx gluonx alcom unityhub; do
            local exp_bin
            case "${d}" in
                unityvcs|plasticx) exp_bin="${h_both}/.local/bin/plasticgui" ;;
                gluonx) exp_bin="${h_both}/.local/bin/gluon" ;;
                alcom) exp_bin="${h_both}/.local/bin/alcom" ;;
                unityhub) exp_bin="${h_both}/.local/bin/unityhub" ;;
                *) continue ;;
            esac
            if [[ ! -s "${h_both}/.local/share/applications/${d}.desktop" ]]; then
                failures+="C14b: ${d}.desktop missing"$'\n'
            else
                if ! grep -Fq "# Generated by uvcs-glibc-fts-fix" "${h_both}/.local/share/applications/${d}.desktop"; then
                    failures+="C14b: ${d}.desktop missing marker '# Generated by uvcs-glibc-fts-fix'"$'\n'
                fi
                df_err=""
                df_err="$(check_desktop_file "${h_both}/.local/share/applications/${d}.desktop" "${exp_bin}" "${h_both}")" || failures+="C14b(${d}): ${df_err}"$'\n'
                glib_err=""
                glib_err="$(verify_desktop_glib "${h_both}/.local/share/applications/${d}.desktop" "${exp_bin}")" || failures+="C14b(${d}): ${glib_err}"$'\n'
            fi
            if [[ -e "${h_both}/.local/share/applications/${d}.desktop.pre-uvcs-fts-fix" ]]; then
                failures+="C14b: unexpected backup created for clean ${d}.desktop"$'\n'
            fi
        done
    fi

    # C14c: Selective launcher installation when binaries are missing, non-executable, or directories
    local h_only_alcom="${TMPDIR_WORK}/c14_home_only_alcom"
    mkdir -p "${h_only_alcom}"
    rc=0
    out="$(
        cd "${c14_src}" &&
            env -u XDG_DATA_HOME -u XDG_CONFIG_HOME -u XDG_CACHE_HOME \
                HOME="${h_only_alcom}" \
                UVCS_ALCOM_BIN="${fake_alcom}" \
                UVCS_UNITYHUB_BIN="${fake_missing}" \
                bash install.sh --with-unity-launchers 2>&1
    )" || rc=$?
    if [[ "${rc}" -ne 0 ]]; then
        failures+="C14c(alcom only): exit=${rc}: ${out}"$'\n'
    else
        if [[ ! -x "${h_only_alcom}/.local/bin/alcom" || ! -s "${h_only_alcom}/.local/share/applications/alcom.desktop" ]]; then
            failures+="C14c(alcom only): failed to install alcom wrapper/desktop"$'\n'
        fi
        if [[ -e "${h_only_alcom}/.local/bin/unityhub" || -e "${h_only_alcom}/.local/share/applications/unityhub.desktop" ]]; then
            failures+="C14c(alcom only): unexpectedly installed unityhub despite missing binary"$'\n'
        fi
    fi

    local h_only_uh="${TMPDIR_WORK}/c14_home_only_uh"
    mkdir -p "${h_only_uh}"
    rc=0
    out="$(
        cd "${c14_src}" &&
            env -u XDG_DATA_HOME -u XDG_CONFIG_HOME -u XDG_CACHE_HOME \
                HOME="${h_only_uh}" \
                UVCS_ALCOM_BIN="${fake_nonexec}" \
                UVCS_UNITYHUB_BIN="${fake_uh_link}" \
                bash install.sh --with-unity-launchers 2>&1
    )" || rc=$?
    if [[ "${rc}" -ne 0 ]]; then
        failures+="C14c(unityhub only, non-exec alcom): exit=${rc}: ${out}"$'\n'
    else
        if [[ ! -x "${h_only_uh}/.local/bin/unityhub" || ! -s "${h_only_uh}/.local/share/applications/unityhub.desktop" ]]; then
            failures+="C14c(unityhub only): failed to install unityhub wrapper/desktop"$'\n'
        fi
        if [[ -e "${h_only_uh}/.local/bin/alcom" || -e "${h_only_uh}/.local/share/applications/alcom.desktop" ]]; then
            failures+="C14c(unityhub only): unexpectedly installed alcom despite non-executable binary"$'\n'
        fi
    fi

    local h_neither="${TMPDIR_WORK}/c14_home_neither"
    mkdir -p "${h_neither}"
    rc=0
    out="$(
        cd "${c14_src}" &&
            env -u XDG_DATA_HOME -u XDG_CONFIG_HOME -u XDG_CACHE_HOME \
                HOME="${h_neither}" \
                UVCS_ALCOM_BIN="${fake_dir}" \
                UVCS_UNITYHUB_BIN="${fake_missing}" \
                bash install.sh --with-unity-launchers 2>&1
    )" || rc=$?
    if [[ "${rc}" -ne 0 ]]; then
        failures+="C14c(neither present): exit=${rc}: ${out}"$'\n'
    else
        if [[ ! -x "${h_neither}/.local/bin/cm" ]]; then
            failures+="C14c(neither present): default UVCS wrappers not installed"$'\n'
        fi
        if [[ -e "${h_neither}/.local/bin/alcom" || -e "${h_neither}/.local/share/applications/alcom.desktop" ||
              -e "${h_neither}/.local/bin/unityhub" || -e "${h_neither}/.local/share/applications/unityhub.desktop" ]]; then
            failures+="C14c(neither present): unexpectedly installed alcom or unityhub"$'\n'
        fi
    fi

    # C14d: Backup safety for pre-existing user desktop files (preserved across repeated installs)
    local h_bak="${TMPDIR_WORK}/c14_home_backup"
    local orig_uh="${TMPDIR_WORK}/c14_orig_unityhub.desktop"
    local orig_alcom="${TMPDIR_WORK}/c14_orig_alcom.desktop"
    mkdir -p "${h_bak}/.local/share/applications"
    cat >"${orig_uh}" <<'EOF'
# Custom user Unity Hub desktop entry
[Desktop Entry]
Type=Application
Name=My Custom Unity Hub
Exec=/opt/custom/unityhub %U
EOF
    cat >"${orig_alcom}" <<'EOF'
# Custom user ALCOM desktop entry
[Desktop Entry]
Type=Application
Name=My Custom ALCOM
Exec=/opt/custom/alcom %u
EOF
    cp "${orig_uh}" "${h_bak}/.local/share/applications/unityhub.desktop"
    cp "${orig_alcom}" "${h_bak}/.local/share/applications/alcom.desktop"

    rc=0
    out="$(
        cd "${c14_src}" &&
            env -u XDG_DATA_HOME -u XDG_CONFIG_HOME -u XDG_CACHE_HOME \
                HOME="${h_bak}" \
                UVCS_ALCOM_BIN="${fake_alcom}" \
                UVCS_UNITYHUB_BIN="${fake_uh_link}" \
                bash install.sh --with-unity-launchers 2>&1
    )" || rc=$?
    if [[ "${rc}" -ne 0 ]]; then
        failures+="C14d(backup run 1): exit=${rc}: ${out}"$'\n'
    else
        for d in unityhub alcom; do
            local orig_ref
            if [[ "${d}" == "unityhub" ]]; then
                orig_ref="${orig_uh}"
            else
                orig_ref="${orig_alcom}"
            fi
            if [[ ! -f "${h_bak}/.local/share/applications/${d}.desktop.pre-uvcs-fts-fix" ]]; then
                failures+="C14d(run 1): missing backup ${d}.desktop.pre-uvcs-fts-fix"$'\n'
            elif ! cmp -s "${orig_ref}" "${h_bak}/.local/share/applications/${d}.desktop.pre-uvcs-fts-fix"; then
                failures+="C14d(run 1): backup ${d}.desktop.pre-uvcs-fts-fix content does not match original user file"$'\n'
            fi
            if ! grep -Fq "# Generated by uvcs-glibc-fts-fix" "${h_bak}/.local/share/applications/${d}.desktop"; then
                failures+="C14d(run 1): managed ${d}.desktop missing marker after backup"$'\n'
            fi
        done

        # Run 2 must NOT overwrite .pre-uvcs-fts-fix backups
        rc=0
        out="$(
            cd "${c14_src}" &&
                env -u XDG_DATA_HOME -u XDG_CONFIG_HOME -u XDG_CACHE_HOME \
                    HOME="${h_bak}" \
                    UVCS_ALCOM_BIN="${fake_alcom}" \
                    UVCS_UNITYHUB_BIN="${fake_uh_link}" \
                    bash install.sh --with-unity-launchers 2>&1
        )" || rc=$?
        if [[ "${rc}" -ne 0 ]]; then
            failures+="C14d(backup run 2): exit=${rc}: ${out}"$'\n'
        else
            if ! cmp -s "${orig_uh}" "${h_bak}/.local/share/applications/unityhub.desktop.pre-uvcs-fts-fix"; then
                failures+="C14d(run 2): unityhub.desktop.pre-uvcs-fts-fix was overwritten on second install"$'\n'
            fi
            if ! cmp -s "${orig_alcom}" "${h_bak}/.local/share/applications/alcom.desktop.pre-uvcs-fts-fix"; then
                failures+="C14d(run 2): alcom.desktop.pre-uvcs-fts-fix was overwritten on second install"$'\n'
            fi
        fi
    fi

    # C14d2: Symlinked and read-only (0444) pre-existing desktop files must NOT be clobbered
    local h_sym="${TMPDIR_WORK}/c14_home_symlink"
    local ext_dir="${TMPDIR_WORK}/c14_ext_dotfiles"
    mkdir -p "${h_sym}/.local/share/applications" "${ext_dir}"
    local ext_alcom="${ext_dir}/alcom.desktop"
    cp "${orig_alcom}" "${ext_alcom}"
    ln -s "${ext_alcom}" "${h_sym}/.local/share/applications/alcom.desktop"
    cp "${orig_uh}" "${h_sym}/.local/share/applications/unityhub.desktop"
    chmod 0444 "${h_sym}/.local/share/applications/unityhub.desktop"

    rc=0
    out="$(
        cd "${c14_src}" &&
            env -u XDG_DATA_HOME -u XDG_CONFIG_HOME -u XDG_CACHE_HOME \
                HOME="${h_sym}" \
                UVCS_ALCOM_BIN="${fake_alcom}" \
                UVCS_UNITYHUB_BIN="${fake_uh_link}" \
                bash install.sh --with-unity-launchers 2>&1
    )" || rc=$?
    if [[ "${rc}" -ne 0 ]]; then
        failures+="C14d2(symlink+0444 install): exit=${rc}: ${out}"$'\n'
    else
        if ! cmp -s "${orig_alcom}" "${ext_alcom}"; then
            failures+="C14d2: install.sh followed symlink and clobbered external dotfiles target!"$'\n'
        fi
        if [[ -L "${h_sym}/.local/share/applications/alcom.desktop" ]]; then
            failures+="C14d2: installed alcom.desktop remained a symlink instead of regular managed file"$'\n'
        fi
        if [[ ! -L "${h_sym}/.local/share/applications/alcom.desktop.pre-uvcs-fts-fix" ]]; then
            failures+="C14d2: symlink backup alcom.desktop.pre-uvcs-fts-fix was not preserved as symlink"$'\n'
        else
            local bak_target
            bak_target="$(readlink "${h_sym}/.local/share/applications/alcom.desktop.pre-uvcs-fts-fix" || true)"
            if [[ "${bak_target}" != "${ext_alcom}" ]]; then
                failures+="C14d2: symlink backup target mismatch"$'\n'
            fi
        fi
        if ! cmp -s "${orig_uh}" "${h_sym}/.local/share/applications/unityhub.desktop.pre-uvcs-fts-fix"; then
            failures+="C14d2: 0444 unityhub.desktop backup mismatch"$'\n'
        fi
        # Uninstall must restore the original symlink and 0444 file without touching external target
        rc=0
        out="$(
            env -u XDG_DATA_HOME -u XDG_CONFIG_HOME -u XDG_CACHE_HOME \
                HOME="${h_sym}" bash "${c14_src}/uninstall.sh" 2>&1
        )" || rc=$?
        if [[ "${rc}" -ne 0 ]]; then
            failures+="C14d2(symlink+0444 uninstall): exit=${rc}: ${out}"$'\n'
        else
            local rest_target
            rest_target="$(readlink "${h_sym}/.local/share/applications/alcom.desktop" || true)"
            if [[ ! -L "${h_sym}/.local/share/applications/alcom.desktop" || "${rest_target}" != "${ext_alcom}" ]]; then
                failures+="C14d2(uninstall): alcom.desktop symlink was not restored"$'\n'
            fi
            if [[ -e "${h_sym}/.local/share/applications/alcom.desktop.pre-uvcs-fts-fix" ||
                  -L "${h_sym}/.local/share/applications/alcom.desktop.pre-uvcs-fts-fix" ]]; then
                failures+="C14d2(uninstall): alcom.desktop.pre-uvcs-fts-fix backup was not cleaned up"$'\n'
            fi
            if ! cmp -s "${orig_alcom}" "${ext_alcom}"; then
                failures+="C14d2(uninstall): external dotfile was altered"$'\n'
            fi
            if [[ ! -f "${h_sym}/.local/share/applications/unityhub.desktop" ]] ||
               ! cmp -s "${orig_uh}" "${h_sym}/.local/share/applications/unityhub.desktop"; then
                failures+="C14d2(uninstall): 0444 unityhub.desktop was not restored"$'\n'
            fi
        fi
    fi
    chmod 0644 "${h_sym}/.local/share/applications/unityhub.desktop" 2>/dev/null || true

    # C14e: Special characters in $HOME for alcom.desktop and unityhub.desktop
    local special_names=("home's" "home(1)" "home \$var" 'home "q' 'home \dir' 'home%20test' $'home\ttab')
    local sp_name sp_home
    for sp_name in "${special_names[@]}"; do
        sp_home="${TMPDIR_WORK}/c14e/${sp_name}"
        mkdir -p "${sp_home}"
        rc=0
        out="$(
            cd "${c14_src}" &&
                env -u XDG_DATA_HOME -u XDG_CONFIG_HOME -u XDG_CACHE_HOME \
                    HOME="${sp_home}" \
                    UVCS_ALCOM_BIN="${fake_alcom}" \
                    UVCS_UNITYHUB_BIN="${fake_uh_link}" \
                    bash install.sh --with-unity-launchers 2>&1
        )" || rc=$?
        if [[ "${rc}" -ne 0 ]]; then
            failures+="C14e(${sp_name}): install.sh --with-unity-launchers failed (rc=${rc}): ${out}"$'\n'
            continue
        fi
        for d in alcom unityhub; do
            local df="${sp_home}/.local/share/applications/${d}.desktop"
            if ! grep -Fq "# Generated by uvcs-glibc-fts-fix" "${df}"; then
                failures+="C14e(${sp_name},${d}): missing marker comment"$'\n'
            fi
            glib_err=""
            glib_err="$(verify_desktop_glib "${df}" "${sp_home}/.local/bin/${d}")" || failures+="C14e(${sp_name},${d}): ${glib_err}"$'\n'
        done
    done

    # C14f: Reject unknown flags without installing anything
    local h_bad1="${TMPDIR_WORK}/c14_home_bad1"
    local h_bad2="${TMPDIR_WORK}/c14_home_bad2"
    mkdir -p "${h_bad1}" "${h_bad2}"
    err_file="${TMPDIR_WORK}/c14f_err.txt"

    rm -f -- "${err_file}"
    rc=0
    (
        cd "${c14_src}" &&
            env -u XDG_DATA_HOME -u XDG_CONFIG_HOME -u XDG_CACHE_HOME \
                HOME="${h_bad1}" bash install.sh --bogus-flag
    ) >/dev/null 2>"${err_file}" || rc=$?
    err_flat="$(flatten_file "${err_file}")"
    local leftovers1
    leftovers1="$(find "${h_bad1}" -mindepth 1 -print -quit)"
    if [[ "${rc}" -eq 0 ]]; then
        failures+="C14f(--bogus-flag): exited 0 instead of failing"$'\n'
    elif [[ ! -s "${err_file}" ]] || grep -Fqi "not implemented" "${err_file}" || ! grep -Eqi 'usage:|unknown' "${err_file}"; then
        failures+="C14f(--bogus-flag): expected Usage:/Unknown error (not 'not implemented'), got: '${err_flat}'"$'\n'
    elif [[ -n "${leftovers1}" ]]; then
        failures+="C14f(--bogus-flag): installed files into HOME despite invalid flag (${leftovers1})"$'\n'
    fi

    rm -f -- "${err_file}"
    rc=0
    (
        cd "${c14_src}" &&
            env -u XDG_DATA_HOME -u XDG_CONFIG_HOME -u XDG_CACHE_HOME \
                HOME="${h_bad2}" UVCS_ALCOM_BIN="${fake_alcom}" UVCS_UNITYHUB_BIN="${fake_uh_link}" \
                bash install.sh --with-unity-launchers --bogus-flag
    ) >/dev/null 2>"${err_file}" || rc=$?
    err_flat="$(flatten_file "${err_file}")"
    local leftovers2
    leftovers2="$(find "${h_bad2}" -mindepth 1 -print -quit)"
    if [[ "${rc}" -eq 0 ]]; then
        failures+="C14f(--with-unity-launchers --bogus-flag): exited 0 instead of failing"$'\n'
    elif [[ ! -s "${err_file}" ]] || grep -Fqi "not implemented" "${err_file}" || ! grep -Eqi 'usage:|unknown' "${err_file}"; then
        failures+="C14f(--with-unity-launchers --bogus-flag): expected Usage:/Unknown error (not 'not implemented'), got: '${err_flat}'"$'\n'
    elif [[ -n "${leftovers2}" ]]; then
        failures+="C14f(--with-unity-launchers --bogus-flag): installed files into HOME despite invalid flag (${leftovers2})"$'\n'
    fi

    if [[ -z "${failures}" ]]; then
        record_pass "C14" "install.sh --with-unity-launchers (default vs opt-in, binary checks, backup safety, special chars, unknown flag)"
    else
        record_fail "C14" "install.sh --with-unity-launchers (default vs opt-in, binary checks, backup safety, special chars, unknown flag)" "${failures%$'\n'}"
    fi
}

run_c15() {
    local failures=""
    local sc_out rc out err_file err_flat w d

    # C15a: Static checks on uninstall.sh
    if [[ ! -x "${UVCS_DIR}/uninstall.sh" ]]; then
        failures+="C15a: uninstall.sh is not executable"$'\n'
    fi
    rc=0
    sc_out="$(shellcheck --norc -o all -S style -x "${UVCS_DIR}/uninstall.sh" 2>&1)" || rc=$?
    if [[ "${rc}" -ne 0 ]]; then
        failures+="C15a(shellcheck uninstall.sh): exit=${rc}"$'\n'"${sc_out}"$'\n'
    fi
    if awk '!/^[[:space:]]*#/ && /\/home\/[A-Za-z0-9._-]+/ { found=1; exit 0 } END { exit !found }' "${UVCS_DIR}/uninstall.sh"; then
        failures+="C15a(uninstall.sh): contains hardcoded /home/<user> path"$'\n'
    fi
    if [[ -n "${ORIG_HOME}" ]] && grep -Fq "${ORIG_HOME}" "${UVCS_DIR}/uninstall.sh"; then
        failures+="C15a(uninstall.sh): contains hardcoded original HOME path"$'\n'
    fi

    local c15_src="${TMPDIR_WORK}/c15_src"
    copy_install_source "${c15_src}"

    local fake_bins="${TMPDIR_WORK}/c15_fake_bins"
    mkdir -p "${fake_bins}"
    local fake_alcom="${fake_bins}/alcom"
    local fake_uh="${fake_bins}/unityhub"
    printf '#!/usr/bin/env bash\nexit 0\n' >"${fake_alcom}"
    printf '#!/usr/bin/env bash\nexit 0\n' >"${fake_uh}"
    chmod 0755 "${fake_alcom}" "${fake_uh}"

    # C15b: End-to-end install --with-unity-launchers (with pre-existing unityhub.desktop) -> uninstall -> idempotent re-run
    local h_full="${TMPDIR_WORK}/c15_home_full"
    local orig_uh="${TMPDIR_WORK}/c15_orig_unityhub.desktop"
    mkdir -p "${h_full}/.local/share/applications"
    cat >"${orig_uh}" <<'EOF'
# Original user Unity Hub desktop file
[Desktop Entry]
Type=Application
Name=User Unity Hub
Exec=/usr/bin/unityhub %U
EOF
    cp "${orig_uh}" "${h_full}/.local/share/applications/unityhub.desktop"

    rc=0
    out="$(
        cd "${c15_src}" &&
            env -u XDG_DATA_HOME -u XDG_CONFIG_HOME -u XDG_CACHE_HOME \
                HOME="${h_full}" \
                UVCS_ALCOM_BIN="${fake_alcom}" \
                UVCS_UNITYHUB_BIN="${fake_uh}" \
                bash install.sh --with-unity-launchers 2>&1
    )" || rc=$?
    if [[ "${rc}" -ne 0 ]]; then
        failures+="C15b(precondition install --with-unity-launchers): exit=${rc}: ${out}"$'\n'
    elif [[ ! -f "${h_full}/.local/lib/libuvcs_fts_fix.so" ||
            ! -f "${h_full}/.local/bin/alcom" ||
            ! -f "${h_full}/.local/bin/unityhub" ||
            ! -f "${h_full}/.local/share/applications/unityhub.desktop.pre-uvcs-fts-fix" ]]; then
        failures+="C15b(precondition): install --with-unity-launchers did not create expected files and backup"$'\n'
    else
        rc=0
        out="$(
            env -u XDG_DATA_HOME -u XDG_CONFIG_HOME -u XDG_CACHE_HOME \
                HOME="${h_full}" bash "${c15_src}/uninstall.sh" 2>&1
        )" || rc=$?
        if [[ "${rc}" -ne 0 ]]; then
            failures+="C15b(uninstall.sh run 1): exit=${rc}: ${out}"$'\n'
        else
            if [[ -e "${h_full}/.local/lib/libuvcs_fts_fix.so" ]]; then
                failures+="C15b: libuvcs_fts_fix.so was not removed"$'\n'
            fi
            for w in cm plasticgui gluon alcom unityhub; do
                if [[ -e "${h_full}/.local/bin/${w}" ]]; then
                    failures+="C15b: managed wrapper bin/${w} was not removed"$'\n'
                fi
            done
            for d in unityvcs plasticx gluonx alcom; do
                if [[ -e "${h_full}/.local/share/applications/${d}.desktop" ]]; then
                    failures+="C15b: managed ${d}.desktop was not removed"$'\n'
                fi
            done
            if [[ ! -f "${h_full}/.local/share/applications/unityhub.desktop" ]]; then
                failures+="C15b: unityhub.desktop was not restored from backup"$'\n'
            elif ! cmp -s "${orig_uh}" "${h_full}/.local/share/applications/unityhub.desktop"; then
                failures+="C15b: restored unityhub.desktop does not match original user file"$'\n'
            fi
            if [[ -e "${h_full}/.local/share/applications/unityhub.desktop.pre-uvcs-fts-fix" ]]; then
                failures+="C15b: unityhub.desktop.pre-uvcs-fts-fix backup was not removed after restore"$'\n'
            fi

            # Second run on already-uninstalled HOME must exit 0 and preserve restored user desktop file
            rc=0
            out="$(
                env -u XDG_DATA_HOME -u XDG_CONFIG_HOME -u XDG_CACHE_HOME \
                    HOME="${h_full}" bash "${c15_src}/uninstall.sh" 2>&1
            )" || rc=$?
            if [[ "${rc}" -ne 0 ]]; then
                failures+="C15b(uninstall.sh idempotent run 2): exit=${rc}: ${out}"$'\n'
            elif ! cmp -s "${orig_uh}" "${h_full}/.local/share/applications/unityhub.desktop"; then
                failures+="C15b(run 2): second uninstall.sh altered or removed restored user unityhub.desktop"$'\n'
            fi
        fi
    fi

    # C15c: Standalone alcom.desktop backup restore and unityhub.desktop no-backup removal (independent of install.sh)
    local h_alcom_bak="${TMPDIR_WORK}/c15_home_alcom_bak"
    local orig_alcom="${TMPDIR_WORK}/c15_orig_alcom.desktop"
    mkdir -p "${h_alcom_bak}/.local/lib" "${h_alcom_bak}/.local/bin" "${h_alcom_bak}/.local/share/applications"
    cp "${SHIM}" "${h_alcom_bak}/.local/lib/libuvcs_fts_fix.so"
    printf '#!/usr/bin/env bash\n# uvcs-glibc-fts-fix wrapper\nexit 0\n' >"${h_alcom_bak}/.local/bin/alcom"
    printf '#!/usr/bin/env bash\n# uvcs-glibc-fts-fix wrapper\nexit 0\n' >"${h_alcom_bak}/.local/bin/unityhub"
    chmod 0755 "${h_alcom_bak}/.local/bin/alcom" "${h_alcom_bak}/.local/bin/unityhub"
    printf '# Generated by uvcs-glibc-fts-fix\n[Desktop Entry]\nType=Application\nName=ALCOM\nExec=alcom\n' \
        >"${h_alcom_bak}/.local/share/applications/alcom.desktop"
    printf '# Generated by uvcs-glibc-fts-fix\n[Desktop Entry]\nType=Application\nName=Unity Hub\nExec=unityhub\n' \
        >"${h_alcom_bak}/.local/share/applications/unityhub.desktop"
    printf '# Original user ALCOM desktop\n[Desktop Entry]\nType=Application\nName=User ALCOM\nExec=/usr/bin/alcom\n' \
        >"${orig_alcom}"
    cp "${orig_alcom}" "${h_alcom_bak}/.local/share/applications/alcom.desktop.pre-uvcs-fts-fix"

    rc=0
    out="$(
        env -u XDG_DATA_HOME -u XDG_CONFIG_HOME -u XDG_CACHE_HOME \
            HOME="${h_alcom_bak}" bash "${c15_src}/uninstall.sh" 2>&1
    )" || rc=$?
    if [[ "${rc}" -ne 0 ]]; then
        failures+="C15c(alcom backup restore): exit=${rc}: ${out}"$'\n'
    else
        if [[ -e "${h_alcom_bak}/.local/lib/libuvcs_fts_fix.so" ||
              -e "${h_alcom_bak}/.local/bin/alcom" ||
              -e "${h_alcom_bak}/.local/bin/unityhub" ||
              -e "${h_alcom_bak}/.local/share/applications/unityhub.desktop" ]]; then
            failures+="C15c: failed to remove shim, managed launcher wrappers, or managed unityhub.desktop"$'\n'
        fi
        if [[ ! -f "${h_alcom_bak}/.local/share/applications/alcom.desktop" ]] ||
           ! cmp -s "${orig_alcom}" "${h_alcom_bak}/.local/share/applications/alcom.desktop"; then
            failures+="C15c: failed to restore alcom.desktop from backup"$'\n'
        fi
        if [[ -e "${h_alcom_bak}/.local/share/applications/alcom.desktop.pre-uvcs-fts-fix" ]]; then
            failures+="C15c: alcom.desktop.pre-uvcs-fts-fix was not removed after restore"$'\n'
        fi
    fi

    # C15d: Safety - never deletes user files lacking our markers while still removing our managed files
    local h_safe="${TMPDIR_WORK}/c15_home_safe"
    local ref_dir="${TMPDIR_WORK}/c15_safe_refs"
    mkdir -p "${h_safe}/.local/lib" "${h_safe}/.local/bin" "${h_safe}/.local/share/applications" "${ref_dir}"
    printf '#!/usr/bin/env bash\necho user cm\n' >"${ref_dir}/cm"
    printf '#!/usr/bin/env bash\necho user alcom\n' >"${ref_dir}/alcom"
    printf '[Desktop Entry]\nType=Application\nName=User UnityVCS\nExec=/custom/uvcs\n' >"${ref_dir}/unityvcs.desktop"
    printf '[Desktop Entry]\nType=Application\nName=User ALCOM\nExec=/custom/alcom\n' >"${ref_dir}/alcom.desktop"

    cp "${ref_dir}/cm" "${h_safe}/.local/bin/cm"
    cp "${ref_dir}/alcom" "${h_safe}/.local/bin/alcom"
    chmod 0755 "${h_safe}/.local/bin/cm" "${h_safe}/.local/bin/alcom"
    cp "${ref_dir}/unityvcs.desktop" "${h_safe}/.local/share/applications/unityvcs.desktop"
    cp "${ref_dir}/alcom.desktop" "${h_safe}/.local/share/applications/alcom.desktop"

    # Also place managed files to confirm uninstall.sh actually cleans managed targets
    cp "${SHIM}" "${h_safe}/.local/lib/libuvcs_fts_fix.so"
    printf '#!/usr/bin/env bash\n# uvcs-glibc-fts-fix wrapper\nexit 0\n' >"${h_safe}/.local/bin/gluon"
    chmod 0755 "${h_safe}/.local/bin/gluon"
    printf '# Generated by uvcs-glibc-fts-fix\n[Desktop Entry]\nType=Application\nName=Gluon\nExec=gluon\n' \
        >"${h_safe}/.local/share/applications/gluonx.desktop"

    rc=0
    out="$(
        env -u XDG_DATA_HOME -u XDG_CONFIG_HOME -u XDG_CACHE_HOME \
            HOME="${h_safe}" bash "${c15_src}/uninstall.sh" 2>&1
    )" || rc=$?
    if [[ "${rc}" -ne 0 ]]; then
        failures+="C15d(safety): exit=${rc}: ${out}"$'\n'
    else
        for w in cm alcom; do
            if [[ ! -f "${h_safe}/.local/bin/${w}" ]] || ! cmp -s "${ref_dir}/${w}" "${h_safe}/.local/bin/${w}"; then
                failures+="C15d(safety): unmanaged user bin/${w} was deleted or modified"$'\n'
            fi
        done
        for d in unityvcs.desktop alcom.desktop; do
            if [[ ! -f "${h_safe}/.local/share/applications/${d}" ]] || ! cmp -s "${ref_dir}/${d}" "${h_safe}/.local/share/applications/${d}"; then
                failures+="C15d(safety): unmanaged user ${d} was deleted or modified"$'\n'
            fi
        done
        if [[ -e "${h_safe}/.local/lib/libuvcs_fts_fix.so" ||
              -e "${h_safe}/.local/bin/gluon" ||
              -e "${h_safe}/.local/share/applications/gluonx.desktop" ]]; then
            failures+="C15d(safety): managed files were not removed alongside preserved user files"$'\n'
        fi
    fi

    # C15e: Idempotency on a completely clean HOME (no .local directory)
    local h_empty="${TMPDIR_WORK}/c15_home_empty"
    mkdir -p "${h_empty}"
    rc=0
    out="$(
        env -u XDG_DATA_HOME -u XDG_CONFIG_HOME -u XDG_CACHE_HOME \
            HOME="${h_empty}" bash "${c15_src}/uninstall.sh" 2>&1
    )" || rc=$?
    if [[ "${rc}" -ne 0 ]]; then
        failures+="C15e(clean HOME run 1): exit=${rc}: ${out}"$'\n'
    else
        rc=0
        out="$(
            env -u XDG_DATA_HOME -u XDG_CONFIG_HOME -u XDG_CACHE_HOME \
                HOME="${h_empty}" bash "${c15_src}/uninstall.sh" 2>&1
        )" || rc=$?
        if [[ "${rc}" -ne 0 ]]; then
            failures+="C15e(clean HOME run 2): exit=${rc}: ${out}"$'\n'
        fi
    fi

    # C15f: Reject cases (unset HOME, unknown flag)
    err_file="${TMPDIR_WORK}/c15f_err.txt"
    rm -f -- "${err_file}"
    rc=0
    env -u HOME bash "${c15_src}/uninstall.sh" >/dev/null 2>"${err_file}" || rc=$?
    err_flat="$(flatten_file "${err_file}")"
    if [[ "${rc}" -eq 0 ]]; then
        failures+="C15f(unset HOME): exited 0 instead of failing"$'\n'
    elif [[ ! -s "${err_file}" ]] || grep -Fqi "not implemented" "${err_file}" || ! grep -Fq "HOME" "${err_file}"; then
        failures+="C15f(unset HOME): expected error mentioning HOME (not 'not implemented'), got: '${err_flat}'"$'\n'
    fi

    local h_rej="${TMPDIR_WORK}/c15_home_rej"
    mkdir -p "${h_rej}/.local/lib" "${h_rej}/.local/bin"
    cp "${SHIM}" "${h_rej}/.local/lib/libuvcs_fts_fix.so"
    printf '#!/usr/bin/env bash\n# uvcs-glibc-fts-fix wrapper\nexit 0\n' >"${h_rej}/.local/bin/cm"
    chmod 0755 "${h_rej}/.local/bin/cm"

    rm -f -- "${err_file}"
    rc=0
    env -u XDG_DATA_HOME -u XDG_CONFIG_HOME -u XDG_CACHE_HOME \
        HOME="${h_rej}" bash "${c15_src}/uninstall.sh" --bogus-flag >/dev/null 2>"${err_file}" || rc=$?
    err_flat="$(flatten_file "${err_file}")"
    if [[ "${rc}" -eq 0 ]]; then
        failures+="C15f(--bogus-flag): exited 0 instead of failing"$'\n'
    elif [[ ! -s "${err_file}" ]] || grep -Fqi "not implemented" "${err_file}" || ! grep -Eqi 'usage:|unknown' "${err_file}"; then
        failures+="C15f(--bogus-flag): expected Usage:/Unknown error (not 'not implemented'), got: '${err_flat}'"$'\n'
    elif [[ ! -f "${h_rej}/.local/lib/libuvcs_fts_fix.so" || ! -f "${h_rej}/.local/bin/cm" ]]; then
        failures+="C15f(--bogus-flag): removed installed files despite invalid flag"$'\n'
    fi

    if [[ -z "${failures}" ]]; then
        record_pass "C15" "uninstall.sh (shellcheck, full removal, backup restore, unmanaged file safety, idempotency, reject cases)"
    else
        record_fail "C15" "uninstall.sh (shellcheck, full removal, backup restore, unmanaged file safety, idempotency, reject cases)" "${failures%$'\n'}"
    fi
}

compile_helpers
create_fixture

echo "=== uvcs-fts-fix acceptance test suite ==="
echo "Shim under test: ${SHIM}"

run_c_criterion "C1" "Direct fts_open + fts_children(f, 0) with FTS_PHYSICAL, compar=NULL" "--c1"
run_c_criterion "C2" "Direct fts64_open + fts64_children(f, 0) with FTS_PHYSICAL, compar=NULL" "--c2"
run_c_criterion "C3" "dlopen(libc.so.6) + dlsym(fts_open / fts64_open)" "--c3"
run_c_criterion "C4" "Explicit FTS_NOSTAT and FTS_DEFER_STAT preserved (shim active)" "--c4"
run_c_criterion "C5" "FTS_LOGICAL symlink resolution (FTS_F, FTS_D, FTS_SLNONE)" "--c5"
run_c_criterion "C6" "Explicit caller compar preserved untouched (shim active)" "--c6"
run_c_criterion "C7" "8-thread concurrent dlopen/dlsym + fts stress test" "--c7"
run_c8
run_c9
run_c10
run_c11
run_c12
run_c13
run_c14
run_c15

echo "=== Summary: ${PASS_COUNT}/15 criteria passed, ${FAIL_COUNT}/15 failed ==="
if [[ "${FAIL_COUNT}" -ne 0 ]]; then
    echo "Failed criteria: ${FAILED_LIST[*]}"
    exit 1
fi
exit 0
