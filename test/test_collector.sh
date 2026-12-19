#!/usr/bin/env bash
# Deterministic safety and contract tests for the read-only Bash collector.

set -euo pipefail;

PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)";
COLLECTOR_SCRIPT="${PROJECT_ROOT}/collect_systemd_evidence.sh";

fail() {
  printf 'TEST FAILURE: %s\n' "${1}" >&2;
  exit 1;
}

assert_file() {
  [[ -f "${1}" ]] || fail "expected file is missing: ${1}";
}

assert_mode() {
  local expected="${1}";
  local target="${2}";
  local actual;
  actual="$(stat -c '%a' "${target}")";
  [[ "${actual}" == "${expected}" ]] || fail "expected mode ${expected} for ${target}; found ${actual}";
}

assert_exit() {
  local expected="${1}";
  shift;
  set +e;
  "${@}" > "${TEST_STDOUT_FILE}" 2> "${TEST_STDERR_FILE}";
  local actual=$?;
  set -e;
  [[ "${actual}" -eq "${expected}" ]] || {
    cat "${TEST_STDOUT_FILE}" >&2 || true;
    cat "${TEST_STDERR_FILE}" >&2 || true;
    fail "expected exit ${expected} but got ${actual} for: ${*}";
  }
}

assert_file "${COLLECTOR_SCRIPT}";
bash -n "${COLLECTOR_SCRIPT}";

# Safety source scan: no systemctl state-changing command appears in executable code.
if grep -nE 'systemctl[[:space:]]+(start|stop|restart|reload|reset-failed|enable|disable|mask|unmask|kill)' "${COLLECTOR_SCRIPT}"; then
  fail "collector source contains a prohibited systemctl state-changing command";
fi
if grep -nE '^[[:space:]]*sudo[[:space:]]' "${COLLECTOR_SCRIPT}"; then
  fail "collector source invokes sudo";
fi
if grep -nE '(^|[^[:alnum:]_])eval([^[:alnum:]_]|$)' "${COLLECTOR_SCRIPT}"; then
  fail "collector source uses eval";
fi
if grep -nE 'curl[[:space:]].*(-L|--location)' "${COLLECTOR_SCRIPT}"; then
  fail "collector source follows redirects";
fi

TEMPORARY_ROOT="$(mktemp -d)";
LISTENER_PID="";
# Cleanup must run even when the listener has already exited: under set -e a
# failed kill would otherwise end the trap before the temporary tree is removed.
cleanup_test_run() {
  if [[ -n "${LISTENER_PID}" ]]; then
    kill "${LISTENER_PID}" 2>/dev/null || true;
    wait "${LISTENER_PID}" 2>/dev/null || true;
  fi;
  rm -rf "${TEMPORARY_ROOT}";
}
trap cleanup_test_run EXIT;
# Per-run capture files: two concurrent suite runs must not overwrite each other.
TEST_STDOUT_FILE="${TEMPORARY_ROOT}/command.stdout";
TEST_STDERR_FILE="${TEMPORARY_ROOT}/command.stderr";

# Dry run must create no output artifacts.
DRY_PARENT="${TEMPORARY_ROOT}/dry-run";
assert_exit 0 bash "${COLLECTOR_SCRIPT}" --unit example-api.service --output-dir "${DRY_PARENT}" --fixture healthy --dry-run;
[[ ! -e "${DRY_PARENT}" ]] || fail "dry-run created output parent";

# Invalid unit and unsafe URL must be rejected before collection.
assert_exit 2 bash "${COLLECTOR_SCRIPT}" --unit '../unsafe.service' --output-dir "${TEMPORARY_ROOT}/invalid-unit" --fixture healthy;
assert_exit 2 bash "${COLLECTOR_SCRIPT}" --unit example-api.service --output-dir "${TEMPORARY_ROOT}/unsafe-url" --health-url 'http://example.com/healthz';
assert_exit 2 bash "${COLLECTOR_SCRIPT}" --unit example-api.service --output-dir "${TEMPORARY_ROOT}/credential-url" --health-url 'http://127.0.0.1:8088/healthz?token=bad';

# Fixture mode produces a private, complete, deterministic contract bundle.
OUTPUT_PARENT="${TEMPORARY_ROOT}/collector";
assert_exit 0 bash "${COLLECTOR_SCRIPT}" --unit example-api.service --output-dir "${OUTPUT_PARENT}" --fixture permission_failure;
BUNDLE_DIRECTORY="$(find "${OUTPUT_PARENT}" -maxdepth 1 -mindepth 1 -type d -name 'evidence-*' | head -n 1)";
[[ -n "${BUNDLE_DIRECTORY}" ]] || fail "fixture collector did not create bundle";
assert_mode 700 "${BUNDLE_DIRECTORY}";

for artifact in collection.json manifest.tsv command-outcomes.tsv collector-summary.md systemctl-status.txt systemctl-show.txt unit-effective.txt journal.txt process.txt health.txt health.stderr path-metadata.txt; do
  assert_file "${BUNDLE_DIRECTORY}/${artifact}";
  assert_mode 600 "${BUNDLE_DIRECTORY}/${artifact}";
done

python3 - "${BUNDLE_DIRECTORY}/collection.json" "${BUNDLE_DIRECTORY}/manifest.tsv" <<'PY'
import csv
import json
import pathlib
import sys

collection = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
assert collection["schema_version"] == "1.2"
assert collection["unit"] == "example-api.service"
assert collection["privacy"]["redaction_filter"] == "assignment_patterns_v2"
assert collection["collection_context"]["journal_access"] == "not_applicable_fixture"
assert collection["collection_context"]["systemd_version"] == "not_applicable_fixture"
assert collection["collection_status"] in {"complete", "complete_with_command_failures", "partial"}, collection["collection_status"]
# Fixture metadata must describe the operator's flags, never the scenario's props.
assert collection["inputs"]["health_url_supplied"] is False, collection["inputs"]
assert collection["inputs"]["path_supplied"] is False, collection["inputs"]

rows = list(csv.DictReader(pathlib.Path(sys.argv[2]).read_text(encoding="utf-8").splitlines(), delimiter="\t"))
names = [row["artifact"] for row in rows]
assert "systemctl-show.txt" in names
assert "journal.txt" in names
# The manifest must cover the records that say how to read the evidence.
for record in ("command-outcomes.tsv", "collection.json", "collector-summary.md"):
    assert record in names, "manifest omits %s" % record
assert len(names) == len(set(names)), "manifest lists a file twice"

# artifact_count must mean the same thing to the collector and the analyzer.
bundle_dir = pathlib.Path(sys.argv[1]).parent
counted = sum(
    1
    for item in bundle_dir.iterdir()
    if item.is_file() and item.name not in {"manifest.tsv", "collection.json", "manifest.sha256"}
)
assert collection["artifact_count"] == counted, (collection["artifact_count"], counted)
PY

# The live property list must capture the restart policy the manager holds.
grep -qE -- '--property=([^,[:space:]]+,)*Restart(,|;|[[:space:]]|$)' "${COLLECTOR_SCRIPT}" \
  || fail "live systemctl show property list omits Restart";

# Unit verification keeps diagnostics even when the exit status is zero.
VERIFY_PARENT_DIRECTORY="${TEMPORARY_ROOT}/verify";
assert_exit 0 bash "${COLLECTOR_SCRIPT}" --unit example-api.service --output-dir "${VERIFY_PARENT_DIRECTORY}" --fixture ignored_directive --include-unit-verify;
VERIFY_BUNDLE_DIRECTORY="$(find "${VERIFY_PARENT_DIRECTORY}" -maxdepth 1 -mindepth 1 -type d -name 'evidence-*' | head -n 1)";
assert_file "${VERIFY_BUNDLE_DIRECTORY}/unit-verify.txt";
assert_mode 600 "${VERIFY_BUNDLE_DIRECTORY}/unit-verify.txt";
grep -q 'ignoring: on-failuer' "${VERIFY_BUNDLE_DIRECTORY}/unit-verify.txt" || fail "verify diagnostic missing from bundle";
[[ "$(grep -c '^unit-verify.txt' "${VERIFY_BUNDLE_DIRECTORY}/command-outcomes.tsv")" -eq 1 ]] || fail "unit-verify.txt must have exactly one outcome row";
[[ "$(grep -c '^unit-verify.txt' "${VERIFY_BUNDLE_DIRECTORY}/manifest.tsv")" -eq 1 ]] || fail "unit-verify.txt must have exactly one manifest row";
grep -q '^Restart=no$' "${VERIFY_BUNDLE_DIRECTORY}/systemctl-show.txt" || fail "ignored_directive fixture must report Restart=no";

# The safety boundary the README claims has to be a property of the source,
# not a sentence in a document. No state-changing verb may appear at all.
COLLECTOR_CODE_ONLY_FILE="${TEMPORARY_ROOT}/collector_code_only.sh";
sed -e '/^usage() {/,/^}/d' -e '/^[[:space:]]*#/d' "${COLLECTOR_SCRIPT}" > "${COLLECTOR_CODE_ONLY_FILE}";
grep -nE '(^|[^[:alnum:]_])sudo[[:space:]]' "${COLLECTOR_CODE_ONLY_FILE}" \
  && fail "collector code invokes sudo";
grep -nE 'systemctl([[:space:]]+-[^[:space:]]+)*[[:space:]]+(start|stop|restart|reload|enable|disable|mask|unmask|kill|reset-failed|edit|set-property|isolate|daemon-reload)([[:space:]]|$)' "${COLLECTOR_CODE_ONLY_FILE}" \
  && fail "collector code contains a state-changing systemctl invocation";
grep -nE '(^|[^[:alnum:]_])(rm|mv|truncate|tee)[[:space:]]+[^|;]*(/etc|/usr|/var|/run)/' "${COLLECTOR_CODE_ONLY_FILE}" \
  && fail "collector code writes outside its own output directory";

# A live run must never label its own artifacts as fixture output.
LIVE_PARENT_DIRECTORY="${TEMPORARY_ROOT}/live";
assert_exit 0 bash "${COLLECTOR_SCRIPT}" --unit nonexistent-for-tests.service --output-dir "${LIVE_PARENT_DIRECTORY}";
LIVE_BUNDLE_DIRECTORY="$(find "${LIVE_PARENT_DIRECTORY}" -maxdepth 1 -mindepth 1 -type d -name 'evidence-*' | head -n 1)";
grep -q 'synthetic fixture artifact' "${LIVE_BUNDLE_DIRECTORY}/command-outcomes.tsv" \
  && fail "a live bundle labelled an artifact as a synthetic fixture";
grep -q '"mode": "live_read_only"' "${LIVE_BUNDLE_DIRECTORY}/collection.json" || fail "live bundle does not record live mode";
grep -q '"journal_access"' "${LIVE_BUNDLE_DIRECTORY}/collection.json" || fail "live bundle records no journal access context";

# The manifest anchor must match the manifest it covers.
assert_file "${LIVE_BUNDLE_DIRECTORY}/manifest.sha256";
assert_mode 600 "${LIVE_BUNDLE_DIRECTORY}/manifest.sha256";
ANCHOR_DIGEST="$(awk '{print $1}' "${LIVE_BUNDLE_DIRECTORY}/manifest.sha256")";
ACTUAL_DIGEST="$(sha256sum "${LIVE_BUNDLE_DIRECTORY}/manifest.tsv" | awk '{print $1}')";
[[ "${ANCHOR_DIGEST}" == "${ACTUAL_DIGEST}" ]] || fail "manifest.sha256 does not match manifest.tsv";

# A bundle that lost artifacts must say so rather than report a clean run.
DEGRADED_PARENT_DIRECTORY="${TEMPORARY_ROOT}/degraded";
assert_exit 0 bash "${COLLECTOR_SCRIPT}" --unit nonexistent-for-tests.service --output-dir "${DEGRADED_PARENT_DIRECTORY}" --health-url 'http://127.0.0.1:9/nothing' --include-unit-verify;
DEGRADED_BUNDLE_DIRECTORY="$(find "${DEGRADED_PARENT_DIRECTORY}" -maxdepth 1 -mindepth 1 -type d -name 'evidence-*' | head -n 1)";
grep -qE '"collection_status": "(partial|complete_with_command_failures)"' "${DEGRADED_BUNDLE_DIRECTORY}/collection.json" \
  || fail "a degraded collection reported itself as complete";

# Redaction has to fail toward over-redaction. A partly redacted secret is the
# worst outcome: it looks handled and is not.
REDACTION_INPUT_FILE="${TEMPORARY_ROOT}/redact_in.txt";
REDACTION_OUTPUT_FILE="${TEMPORARY_ROOT}/redact_out.txt";
cat > "${REDACTION_INPUT_FILE}" <<'REDACT'
Environment="TOKEN=abc 123"
API_KEY = zzz111
Token=qqq
CLIENT_SECRET:shhh
DATABASE_URL=postgres://user:pw@host/db
ordinary line stays
REDACT
(
  # Consumed by the redact_to_file definition sourced below.
  # shellcheck disable=SC2034
  EVIDENCE_BUNDLE_DIRECTORY="${TEMPORARY_ROOT}";
  # shellcheck disable=SC1090
  eval "$(sed -n '/^redact_to_file() {/,/^}/p' "${COLLECTOR_SCRIPT}")";
  redact_to_file "${REDACTION_INPUT_FILE}" "${REDACTION_OUTPUT_FILE}";
);
for leaked in 'abc 123' 'zzz111' 'qqq' 'shhh' 'user:pw'; do
  grep -Fq -- "${leaked}" "${REDACTION_OUTPUT_FILE}" && fail "redaction left a secret value behind: ${leaked}";
done;
grep -Fq 'ordinary line stays' "${REDACTION_OUTPUT_FILE}" || fail "redaction removed an ordinary line";

# Two runs in the same second must not collide.
REPEAT_RUN_DIRECTORY="${TEMPORARY_ROOT}/twice";
assert_exit 0 bash "${COLLECTOR_SCRIPT}" --unit example-api.service --output-dir "${REPEAT_RUN_DIRECTORY}" --fixture healthy;
assert_exit 0 bash "${COLLECTOR_SCRIPT}" --unit example-api.service --output-dir "${REPEAT_RUN_DIRECTORY}" --fixture healthy;
[[ "$(find "${REPEAT_RUN_DIRECTORY}" -maxdepth 1 -mindepth 1 -type d -name 'evidence-*' | wc -l)" -eq 2 ]] \
  || fail "two runs in the same second did not produce two bundles";

# A missing required command is a usage error, never an artifact that reads
# like evidence about the unit.
EMPTY_PATH_DIRECTORY="${TEMPORARY_ROOT}/emptypath";
mkdir -p "${EMPTY_PATH_DIRECTORY}";
set +e;
BASH_EXECUTABLE="$(command -v bash)";
PATH="${EMPTY_PATH_DIRECTORY}" "${BASH_EXECUTABLE}" "${COLLECTOR_SCRIPT}" --unit example-api.service --output-dir "${TEMPORARY_ROOT}/nodeps" > /dev/null 2>&1;
DEPENDENCY_EXIT_CODE=$?;
set -e;
[[ "${DEPENDENCY_EXIT_CODE}" -eq 3 ]] || fail "collector did not exit 3 (environment error) when required commands were missing (got ${DEPENDENCY_EXIT_CODE})";

# A redaction that fails must produce an integrity error, never a captured
# artifact. The stub sed makes every transformation fail.
STUB_DIRECTORY="${TEMPORARY_ROOT}/stub_path";
mkdir -p "${STUB_DIRECTORY}";
printf '#!/bin/sh\nexit 1\n' > "${STUB_DIRECTORY}/sed";
chmod 755 "${STUB_DIRECTORY}/sed";
REDACTION_FAILURE_PARENT="${TEMPORARY_ROOT}/redaction_failure";
if command -v systemctl > /dev/null 2>&1; then
  PATH="${STUB_DIRECTORY}:${PATH}" bash "${COLLECTOR_SCRIPT}" \
    --unit nonexistent-for-tests.service --output-dir "${REDACTION_FAILURE_PARENT}" > /dev/null 2>&1 || true;
  REDACTION_FAILURE_BUNDLE="$(find "${REDACTION_FAILURE_PARENT}" -maxdepth 1 -mindepth 1 -type d -name 'evidence-*' | head -n 1)";
  [[ -n "${REDACTION_FAILURE_BUNDLE}" ]] || fail "no bundle was produced while testing redaction failure";
  grep -q 'redaction failed; artifact not retained' "${REDACTION_FAILURE_BUNDLE}/command-outcomes.tsv" \
    || fail "a failed redaction was not recorded as an integrity error";
  grep -q 'integrity_error' "${REDACTION_FAILURE_BUNDLE}/command-outcomes.tsv" \
    || fail "a failed redaction produced no integrity_error status";
  [[ ! -f "${REDACTION_FAILURE_BUNDLE}/systemctl-show.txt" ]] \
    || fail "an artifact whose redaction failed was retained anyway";
  grep -q '"collection_status": "partial"' "${REDACTION_FAILURE_BUNDLE}/collection.json" \
    || fail "a bundle that lost artifacts did not report itself as partial";
  grep -c '^systemctl-show.txt' "${REDACTION_FAILURE_BUNDLE}/manifest.tsv" > /dev/null \
    && fail "the manifest lists an artifact that was never retained";
else
  printf 'skipped: redaction-failure test needs systemctl on PATH\n';
fi;

# The journal window must carry an explicit zone. A bare timestamp is read in
# the host's local zone by systemd, which would make the recorded UTC value a lie.
grep -q "date -u +'%Y-%m-%d %H:%M:%S UTC'" "${COLLECTOR_SCRIPT}" \
  || fail "the journal until boundary does not carry an explicit UTC suffix";
grep -q '"journal_until_utc"' "${COLLECTOR_SCRIPT}" || fail "the collection window end is not recorded";
grep -q -- "--until=" "${COLLECTOR_SCRIPT}" || fail "the journal query is not bounded at both ends";

# The health probe must refuse a proxy, or a loopback URL can leave the host.
grep -q -- "--noproxy '\*'" "${COLLECTOR_SCRIPT}" || fail "the health probe does not disable proxies";

# An existing output parent keeps its own mode.
PRE_EXISTING_PARENT="${TEMPORARY_ROOT}/pre_existing";
mkdir -p "${PRE_EXISTING_PARENT}";
chmod 755 "${PRE_EXISTING_PARENT}";
assert_exit 0 bash "${COLLECTOR_SCRIPT}" --unit example-api.service --output-dir "${PRE_EXISTING_PARENT}" --fixture healthy;
PARENT_MODE="$(stat -c '%a' "${PRE_EXISTING_PARENT}")";
[[ "${PARENT_MODE}" == "755" ]] || fail "collector changed the mode of an existing output directory (now ${PARENT_MODE})";

# Metadata must describe hostname exposure honestly.
grep -q '"hostname_may_be_present": true' "${COLLECTOR_SCRIPT}" \
  || fail "collection metadata still claims hostnames are absent";

# The systemd version has to be the real one. A refactor once turned the option
# into --version_text, and the field silently became "unknown".
grep -q 'systemctl --version 2>/dev/null' "${COLLECTOR_SCRIPT}" \
  || fail "the collector does not call systemctl --version";
if command -v systemctl > /dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
  VERSION_PARENT="${TEMPORARY_ROOT}/version_capture";
  assert_exit 0 bash "${COLLECTOR_SCRIPT}" --unit nonexistent-for-tests.service --output-dir "${VERSION_PARENT}";
  VERSION_BUNDLE="$(find "${VERSION_PARENT}" -maxdepth 1 -mindepth 1 -type d -name 'evidence-*' | head -n 1)";
  grep -q '"systemd_version": "systemd ' "${VERSION_BUNDLE}/collection.json" \
    || fail "a live bundle did not record a systemd version";
else
  printf 'skipped: systemd version capture needs systemd as PID 1\n';
fi;

# No semantic token may carry a variable-naming suffix into a command or flag.
grep -nE -- '--[a-z-]+_(text|name|count|commands|value)' "${COLLECTOR_SCRIPT}" \
  && fail "a command-line option carries a variable-naming suffix";

# Collection records must be published through the checked writer.
for RECORD_NAME in collector-summary.md collection.json manifest.sha256; do
  RECORD_WRITE="$(printf 'write_private_text_file "%s%s}/%s"' '$' '{EVIDENCE_BUNDLE_DIRECTORY' "${RECORD_NAME}")";
  grep -Fq -- "${RECORD_WRITE}" "${COLLECTOR_SCRIPT}" \
    || fail "a collection record is written without the checked writer: ${RECORD_NAME}";
done;
grep -Fq 'fail_environment "cannot append to the command outcome record"' "${COLLECTOR_SCRIPT}" \
  || fail "a failed outcome append does not end the collection";

# The summary must describe health by its recorded status, not assume capture.
grep -Fq 'integrity error; the artifact was not retained' "${COLLECTOR_SCRIPT}" \
  || fail "the collector summary cannot report a health integrity error";

# A health failure must not stop the collector from attempting the rest.
grep -Fq 'health_temporary_file="";' "${COLLECTOR_SCRIPT}" \
  || fail "a health temporary-file failure still returns from live collection";

# Required records and vanished artifacts fail manifest finalization.
grep -Fq 'collection.json collector-summary.md; do' "${COLLECTOR_SCRIPT}" \
  || fail "the manifest writer no longer iterates the required collection records";
grep -Fq 'An artifact recorded as captured that is no longer on disk' "${COLLECTOR_SCRIPT}" \
  || fail "manifest finalization still skips a vanished captured artifact";

# The bundle directory mode is enforced, not assumed.
grep -Fq 'cannot secure the evidence bundle directory' "${COLLECTOR_SCRIPT}" \
  || fail "the bundle directory chmod result is unchecked";

# Fixture evidence is labelled as scenario-generated, never as operator input.
FIXTURE_EVIDENCE_PARENT="${TEMPORARY_ROOT}/fixture_evidence";
assert_exit 0 bash "${COLLECTOR_SCRIPT}" --unit example-api.service --output-dir "${FIXTURE_EVIDENCE_PARENT}" --fixture failed_config;
FIXTURE_EVIDENCE_BUNDLE="$(find "${FIXTURE_EVIDENCE_PARENT}" -maxdepth 1 -mindepth 1 -type d -name 'evidence-*' | head -n 1)";
grep -q '"health_probe_simulated": true' "${FIXTURE_EVIDENCE_BUNDLE}/collection.json" \
  || fail "a fixture with synthetic health evidence does not declare it";
grep -q '"health_url_supplied": false' "${FIXTURE_EVIDENCE_BUNDLE}/collection.json" \
  || fail "a fixture claims the operator supplied a health URL";

# curl reads ~/.curlrc and treats its lines as command-line options unless -q
# comes first. Without it, a file on the host can redirect the collector's own
# output outside the bundle. This was reproduced before it was fixed.
grep -q -- "curl -q --noproxy" "${COLLECTOR_SCRIPT}" \
  || fail "the health probe does not disable curl configuration files";

# The two health probe tests need a local HTTP listener. It binds a port the
# system assigns, so another process on a fixed port cannot turn a test into a
# skip, and it writes that port only after the socket is listening, so the test
# waits until the listener is ready, for at most 20 seconds of wall time,
# instead of sleeping a fixed time. It records the path of every GET.
# A listener that cannot start fails the suite; only a host without curl or
# python3 skips these tests.
LISTENER_SCRIPT="${TEMPORARY_ROOT}/counting_listener.py";
cat > "${LISTENER_SCRIPT}" <<'LISTENER_SOURCE'
import http.server
import os
import sys

port_file, request_log = sys.argv[1], sys.argv[2]


class CountingHandler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        with open(request_log, "a", encoding="utf-8") as handle:
            handle.write("GET " + self.path + "\n")
        body = b"ok\n"
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *arguments):
        pass


server = http.server.HTTPServer(("127.0.0.1", 0), CountingHandler)
with open(port_file + ".writing", "w", encoding="utf-8") as handle:
    handle.write(str(server.server_address[1]))
os.replace(port_file + ".writing", port_file)
server.serve_forever()
LISTENER_SOURCE
start_counting_listener() {
  local listener_name="${1}";
  local ready_deadline=$((SECONDS + 20));
  LISTENER_PORT_FILE="${TEMPORARY_ROOT}/${listener_name}.port";
  LISTENER_REQUEST_LOG="${TEMPORARY_ROOT}/${listener_name}.requests";
  : > "${LISTENER_REQUEST_LOG}";
  python3 -I "${LISTENER_SCRIPT}" "${LISTENER_PORT_FILE}" "${LISTENER_REQUEST_LOG}" > /dev/null 2>&1 &
  LISTENER_PID="${!}";
  while [[ ! -s "${LISTENER_PORT_FILE}" ]]; do
    kill -0 "${LISTENER_PID}" 2>/dev/null \
      || fail "the ${listener_name} listener exited before it was ready";
    [[ "${SECONDS}" -lt "${ready_deadline}" ]] \
      || fail "the ${listener_name} listener was not ready within 20 seconds";
    sleep 0.1;
  done;
  LISTENER_PORT="$(cat "${LISTENER_PORT_FILE}")";
  [[ "${LISTENER_PORT}" =~ ^[0-9]+$ ]] \
    || fail "the ${listener_name} listener reported port '${LISTENER_PORT}'";
}
stop_counting_listener() {
  kill "${LISTENER_PID}" 2>/dev/null || true;
  wait "${LISTENER_PID}" 2>/dev/null || true;
  LISTENER_PID="";
}

if command -v curl > /dev/null 2>&1 && command -v python3 > /dev/null 2>&1; then
  CURLRC_HOME="${TEMPORARY_ROOT}/curlrc_home";
  ESCAPE_TARGET="${TEMPORARY_ROOT}/escaped_by_curlrc.txt";
  mkdir -p "${CURLRC_HOME}";
  printf 'output = %s\n' "${ESCAPE_TARGET}" > "${CURLRC_HOME}/.curlrc";
  start_counting_listener curlrc;
  CURLRC_PARENT="${TEMPORARY_ROOT}/curlrc_bundle";
  # CURL_HOME and XDG_CONFIG_HOME are cleared: when CURL_HOME names a directory
  # with its own .curlrc, curl never reads the one under HOME, and this test
  # would pass with -q removed.
  env -u CURL_HOME -u XDG_CONFIG_HOME HOME="${CURLRC_HOME}" bash "${COLLECTOR_SCRIPT}" --unit nonexistent-for-tests.service \
    --output-dir "${CURLRC_PARENT}" --health-url "http://127.0.0.1:${LISTENER_PORT}/" > /dev/null 2>&1 || true;
  stop_counting_listener;
  [[ ! -e "${ESCAPE_TARGET}" ]] \
    || fail "a .curlrc redirected collector output outside the bundle";
  CURLRC_BUNDLE="$(find "${CURLRC_PARENT}" -maxdepth 1 -mindepth 1 -type d -name 'evidence-*' | head -n 1)";
  assert_file "${CURLRC_BUNDLE}/health.txt";
  # The missing outside file proves something only after a real response: a
  # request that got no body would leave nothing to redirect either way.
  [[ "$(cat "${CURLRC_BUNDLE}/health.txt")" == "ok" ]] \
    || fail "the .curlrc test got no health response body, so the redirection check proved nothing";
  [[ "$(awk -F'\t' '$1=="health.txt" {print $3 "/" $4}' "${CURLRC_BUNDLE}/command-outcomes.tsv")" == "captured/0" ]] \
    || fail "the .curlrc test health request was not captured with exit 0";
  CURLRC_REQUEST_COUNT="$(wc -l < "${LISTENER_REQUEST_LOG}")";
  [[ "${CURLRC_REQUEST_COUNT}" -eq 1 ]] \
    || fail "the .curlrc test listener received ${CURLRC_REQUEST_COUNT} requests, expected exactly 1";
else
  printf 'skipped: curl configuration test needs curl and python3\n';
fi;

# A collection record that could not be built must stop the run. Before this
# was fixed, a failed command substitution left an empty collector-summary.md
# or collection.json in a bundle reported as created, with a manifest that
# verified. Each stub below fails only the call it targets and leaves a marker
# file, so a test can show the targeted failure happened and not some earlier
# one. The id and awk stubs print STUB_OUTPUT and exit with STUB_EXIT, and the
# awk stub fires only for the program containing STUB_TARGET, so every check
# has its own case: a plausible value with a failing exit shows the exit status
# is checked, and a successful exit with a value that is not a number shows the
# value is checked. A run stopped this way keeps its evidence and its outcome record, has no
# collection.json and no manifest anchor, and is never announced as created.
STUB_MARKER="${TEMPORARY_ROOT}/stub_fired";
REAL_CAT_PATH="$(type -P cat)";
REAL_ID_PATH="$(type -P id)";
REAL_AWK_PATH="$(type -P awk)";
RECORD_STUB_DIRECTORY="${TEMPORARY_ROOT}/record_stub_path";
ID_STUB_DIRECTORY="${TEMPORARY_ROOT}/id_stub_path";
AWK_STUB_DIRECTORY="${TEMPORARY_ROOT}/awk_stub_path";
mkdir -p "${RECORD_STUB_DIRECTORY}" "${ID_STUB_DIRECTORY}" "${AWK_STUB_DIRECTORY}";
cat > "${RECORD_STUB_DIRECTORY}/cat" <<'RECORD_STUB'
#!/bin/bash
if [ "$#" -gt 0 ]; then exec "${STUB_REAL_CAT}" "$@"; fi;
stub_input="$(mktemp)";
"${STUB_REAL_CAT}" > "${stub_input}";
if [ "$(head -n 1 "${stub_input}")" = "${STUB_FAIL_LINE}" ]; then rm -f "${stub_input}"; : > "${STUB_MARKER}"; exit 1; fi;
"${STUB_REAL_CAT}" "${stub_input}";
rm -f "${stub_input}";
RECORD_STUB
cat > "${ID_STUB_DIRECTORY}/id" <<'ID_STUB'
#!/bin/bash
if [ "${1:-}" = "-u" ]; then
  : > "${STUB_MARKER}";
  if [ -n "${STUB_OUTPUT}" ]; then printf '%s\n' "${STUB_OUTPUT}"; fi;
  exit "${STUB_EXIT}";
fi;
exec "${STUB_REAL_ID}" "$@";
ID_STUB
cat > "${AWK_STUB_DIRECTORY}/awk" <<'AWK_STUB'
#!/bin/bash
if [ -z "${STUB_TARGET:-}" ]; then exec "${STUB_REAL_AWK}" "$@"; fi;
for stub_argument in "$@"; do
  case "${stub_argument}" in
    *"${STUB_TARGET}"*)
      : > "${STUB_MARKER}";
      if [ -n "${STUB_OUTPUT}" ]; then printf '%s\n' "${STUB_OUTPUT}"; fi;
      exit "${STUB_EXIT}";;
  esac;
done;
exec "${STUB_REAL_AWK}" "$@";
AWK_STUB
chmod 755 "${RECORD_STUB_DIRECTORY}/cat" "${ID_STUB_DIRECTORY}/id" "${AWK_STUB_DIRECTORY}/awk";

# Arguments: label, stub directory, fixture, line the cat stub fails on (or
# none), and whether collector-summary.md should exist after the stop. The id
# and awk stubs read STUB_TARGET, STUB_OUTPUT, and STUB_EXIT as set before the
# call.
assert_record_failure_stops_the_run() {
  local failure_label="${1}";
  local stub_directory="${2}";
  local fixture_name="${3}";
  local fail_line="${4}";
  local summary_expected="${5}";
  local failure_parent="${TEMPORARY_ROOT}/record_failure_${failure_label}";
  local failure_output failure_status failure_bundle bundle_count;
  rm -f "${STUB_MARKER}";
  set +e;
  failure_output="$(STUB_MARKER="${STUB_MARKER}" STUB_REAL_CAT="${REAL_CAT_PATH}" STUB_REAL_ID="${REAL_ID_PATH}" STUB_REAL_AWK="${REAL_AWK_PATH}" STUB_FAIL_LINE="${fail_line}" STUB_TARGET="${STUB_TARGET}" STUB_OUTPUT="${STUB_OUTPUT}" STUB_EXIT="${STUB_EXIT}" PATH="${stub_directory}:${PATH}" \
    bash "${COLLECTOR_SCRIPT}" --unit example-api.service --output-dir "${failure_parent}" --fixture "${fixture_name}" 2>&1)";
  failure_status="$?";
  set -e;
  [[ -f "${STUB_MARKER}" ]] \
    || fail "${failure_label}: the stub never fired, so the targeted failure was not tested";
  [[ "${failure_status}" -eq 3 ]] \
    || fail "${failure_label}: the run exited ${failure_status}, expected 3";
  [[ "${failure_output}" != *"Evidence bundle created"* ]] \
    || fail "${failure_label}: the run was still announced as created";
  bundle_count="$(find "${failure_parent}" -mindepth 1 -maxdepth 1 -type d -name 'evidence-*' | wc -l)";
  [[ "${bundle_count}" -eq 1 ]] \
    || fail "${failure_label}: expected one bundle directory, found ${bundle_count}";
  failure_bundle="$(find "${failure_parent}" -mindepth 1 -maxdepth 1 -type d -name 'evidence-*')";
  assert_file "${failure_bundle}/command-outcomes.tsv";
  [[ ! -e "${failure_bundle}/collection.json" ]] \
    || fail "${failure_label}: collection.json was written";
  [[ ! -e "${failure_bundle}/manifest.sha256" && ! -e "${failure_bundle}/manifest.tsv" ]] \
    || fail "${failure_label}: a manifest was written";
  if [[ "${summary_expected}" == "yes" ]]; then
    assert_file "${failure_bundle}/collector-summary.md";
  else
    [[ ! -e "${failure_bundle}/collector-summary.md" ]] \
      || fail "${failure_label}: collector-summary.md was written";
  fi;
}
STUB_TARGET=""; STUB_OUTPUT=""; STUB_EXIT=1;
assert_record_failure_stops_the_run summary_build "${RECORD_STUB_DIRECTORY}" failed_config "# Evidence Collection Summary" no;
assert_record_failure_stops_the_run metadata_build "${RECORD_STUB_DIRECTORY}" failed_config "{" yes;
assert_record_failure_stops_the_run effective_user_id "${ID_STUB_DIRECTORY}" failed_config none yes;
STUB_OUTPUT="1000"; STUB_EXIT=1;
assert_record_failure_stops_the_run effective_user_id_fails_with_a_number "${ID_STUB_DIRECTORY}" failed_config none yes;
STUB_OUTPUT="abc"; STUB_EXIT=0;
assert_record_failure_stops_the_run effective_user_id_not_a_number "${ID_STUB_DIRECTORY}" failed_config none yes;
# The awk targets below are awk program text, matched literally, so the
# dollar signs inside the single quotes are meant to stay unexpanded.
# shellcheck disable=SC2016
{
  STUB_TARGET='END {print n+0}'; STUB_OUTPUT=""; STUB_EXIT=1;
  assert_record_failure_stops_the_run status_count "${AWK_STUB_DIRECTORY}" incomplete_bundle none yes;
  STUB_TARGET='$3=="integrity_error"'; STUB_OUTPUT="0"; STUB_EXIT=1;
  assert_record_failure_stops_the_run missing_artifact_count "${AWK_STUB_DIRECTORY}" incomplete_bundle none yes;
  STUB_TARGET='$3=="captured"'; STUB_OUTPUT="0"; STUB_EXIT=1;
  assert_record_failure_stops_the_run nonzero_exit_count "${AWK_STUB_DIRECTORY}" failed_config none yes;
  # An empty count that exits 0 reads as 0 in bash arithmetic, so only the
  # digit check stops it.
  STUB_TARGET='$3=="integrity_error"'; STUB_OUTPUT=""; STUB_EXIT=0;
  assert_record_failure_stops_the_run artifact_count_empty "${AWK_STUB_DIRECTORY}" incomplete_bundle none yes;
  STUB_TARGET='$1=="ActiveState"'; STUB_OUTPUT="active"; STUB_EXIT=1;
  assert_record_failure_stops_the_run summary_active_state "${AWK_STUB_DIRECTORY}" failed_config none no;
  STUB_TARGET='$1=="Result"'; STUB_OUTPUT="success"; STUB_EXIT=1;
  assert_record_failure_stops_the_run summary_unit_result "${AWK_STUB_DIRECTORY}" failed_config none no;
  STUB_TARGET='$1=="health.txt" {print $3}'; STUB_OUTPUT="captured"; STUB_EXIT=1;
  assert_record_failure_stops_the_run summary_health_status "${AWK_STUB_DIRECTORY}" failed_config none no;
  STUB_TARGET='$1=="health.txt" {print $4}'; STUB_OUTPUT="0"; STUB_EXIT=1;
  assert_record_failure_stops_the_run summary_health_exit_code "${AWK_STUB_DIRECTORY}" failed_config none no;
}

# Controls: the same cat stub with a line no record starts with, and the awk
# stub with a target no program contains, must change nothing, so the stops
# above come from the targeted failures.
CONTROL_PARENT="${TEMPORARY_ROOT}/record_failure_control";
rm -f "${STUB_MARKER}";
STUB_MARKER="${STUB_MARKER}" STUB_REAL_CAT="${REAL_CAT_PATH}" STUB_FAIL_LINE="no record starts with this line" PATH="${RECORD_STUB_DIRECTORY}:${PATH}" \
  bash "${COLLECTOR_SCRIPT}" --unit example-api.service --output-dir "${CONTROL_PARENT}" --fixture failed_config > /dev/null 2>&1 \
  || fail "the control run with a stub that matches nothing did not complete";
[[ ! -e "${STUB_MARKER}" ]] || fail "the control stub fired";
[[ -n "$(find "${CONTROL_PARENT}" -mindepth 2 -maxdepth 2 -name manifest.sha256)" ]] \
  || fail "the control run produced no manifest anchor";
AWK_CONTROL_PARENT="${TEMPORARY_ROOT}/record_failure_awk_control";
rm -f "${STUB_MARKER}";
STUB_MARKER="${STUB_MARKER}" STUB_REAL_AWK="${REAL_AWK_PATH}" STUB_TARGET="no awk program contains this text" STUB_OUTPUT="0" STUB_EXIT=1 PATH="${AWK_STUB_DIRECTORY}:${PATH}" \
  bash "${COLLECTOR_SCRIPT}" --unit example-api.service --output-dir "${AWK_CONTROL_PARENT}" --fixture incomplete_bundle > /dev/null 2>&1 \
  || fail "the awk control run with a target that matches nothing did not complete";
[[ ! -e "${STUB_MARKER}" ]] || fail "the awk control stub fired";
[[ -n "$(find "${AWK_CONTROL_PARENT}" -mindepth 2 -maxdepth 2 -name manifest.sha256)" ]] \
  || fail "the awk control run produced no manifest anchor";

# One supplied health URL means one request. curl expands {a,b} and [1-3] in a
# URL into several requests unless --globoff is given, and the URL check
# accepts both characters in the path.
if command -v curl > /dev/null 2>&1 && command -v python3 > /dev/null 2>&1; then
  start_counting_listener glob;
  bash "${COLLECTOR_SCRIPT}" --unit nonexistent-for-tests.service --output-dir "${TEMPORARY_ROOT}/glob_bundle" \
    --health-url "http://127.0.0.1:${LISTENER_PORT}/probe{a,b}[1-2]" > /dev/null 2>&1 || true;
  stop_counting_listener;
  GLOB_REQUEST_COUNT="$(wc -l < "${LISTENER_REQUEST_LOG}")";
  [[ "${GLOB_REQUEST_COUNT}" -eq 1 ]] \
    || fail "one health URL produced ${GLOB_REQUEST_COUNT} requests, expected 1";
  [[ "$(cat "${LISTENER_REQUEST_LOG}")" == 'GET /probe{a,b}[1-2]' ]] \
    || fail "the health request path was not sent as written: $(cat "${LISTENER_REQUEST_LOG}")";
else
  printf 'skipped: health request count test needs curl and python3\n';
fi;

printf 'Collector tests passed.\n';
