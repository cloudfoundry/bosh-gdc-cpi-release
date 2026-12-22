#!/usr/bin/env bash
# Copyright 2026 Google LLC
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

# Deploy, trigger, and monitor the CFBOSH Concourse deployment pipeline on GKE.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
# shellcheck source-path=SCRIPTDIR source=stemcell.sh
source "${SCRIPT_DIR}/stemcell.sh"

CONCOURSE_TYPE="${CONCOURSE_TYPE:-prod}"
FLY_TARGET="${FLY_TARGET:-cfbosh-concourse-gke}"
PIPELINE_NAME="${PIPELINE_NAME:-cfbosh-deployment}"
WAIT_JOB="${CONCOURSE_WAIT_JOB:-promote-candidate}"
CPI_VERSION="${CPI_VERSION:-}"
DRY_RUN="false"
ROTATE_KEY="false"
ATTACH_ONLY="false"
MAX_WAIT_MINUTES="${CONCOURSE_MAX_WAIT_MINUTES:-0}"
BASELINE_TARGET_ID_OVERRIDE=""
BASELINE_MAX_BUILD_ID_OVERRIDE=""
RETRIED_JOBS_INIT=" "
STATUS_FILE="${CONCOURSE_STATUS_FILE:-/tmp/concourse-status.json}"

STEMCELL_BUILDER_REPO_URL="${STEMCELL_BUILDER_REPO_URL:-https://github.com/cloudfoundry/bosh-linux-stemcell-builder.git}"
STEMCELL_BUILDER_BRANCH="${STEMCELL_BUILDER_BRANCH:-ubuntu-noble}"
STEMCELL_VERSION="${STEMCELL_VERSION:-}"
STEMCELL_BUILDER_TAG="${STEMCELL_BUILDER_TAG:-}"
STEMCELL_BUILDER_PR_REF="${STEMCELL_BUILDER_PR_REF:-}"

PORT_FORWARD_PID=""
TMP_DIR="$(mktemp -d -t ci-concourse-XXXXXX)"

cleanup() {
  if [[ -n "${PORT_FORWARD_PID}" ]] && kill -0 "${PORT_FORWARD_PID}" 2>/dev/null; then
    kill "${PORT_FORWARD_PID}" 2>/dev/null || true
    echo "[INFO] Terminated Concourse port-forward process ${PORT_FORWARD_PID}"
  fi
  rm -rf "${TMP_DIR}"
}
trap cleanup EXIT

usage() {
  cat <<EOF
Usage: $0 [options]

Options:
  --type <prod|poc>        Target Concourse environment (default: prod)
  --fly-target <name>      Fly CLI target alias (default: cfbosh-concourse-gke)
  --wait-job <job>         Concourse job to watch after triggering:
                           none | start-deployments | bosh-bootstrap | bosh-deployment | promote-candidate
                           (default: promote-candidate)
  --cpi-version <version>  Candidate CPI release version in gs://cfbosh-cicd/cpi_releases/
  --stemcell-version <ver> Published GDC Ubuntu Noble stemcell version on bosh.io (gs://bosh-core-stemcells/)
                           (default: auto-resolved latest published version)
  --status-file <path>     Output JSON file for Concourse execution metadata
  --max-wait-minutes <min> Maximum minutes to monitor before cleanly handing off with status=in_progress
                           (0 = unlimited; default: 0)
  --attach-only            Attach to an already-configured active Concourse run without re-applying
                           pipeline config or triggering start-deployments
  --baseline-target-id <n> Baseline build ID of --wait-job from an earlier monitoring phase
  --baseline-max-build-id <n> Baseline max build ID across jobs from an earlier monitoring phase
  --retried-jobs <list>    Space-delimited list of jobs already retried in an earlier monitoring phase
  --rotate-key             Rotate cfbosh-cicd-sa service account key before updating pipeline
  --dry-run                Validate and render pipeline manifest without applying or triggering
  -h, --help               Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
  --type)
    CONCOURSE_TYPE="$2"
    shift 2
    ;;
  --fly-target | --fly_target)
    FLY_TARGET="$2"
    shift 2
    ;;
  --wait-job)
    WAIT_JOB="$2"
    shift 2
    ;;
  --cpi-version)
    CPI_VERSION="$2"
    shift 2
    ;;
  --stemcell-version)
    STEMCELL_VERSION="$2"
    STEMCELL_BUILDER_TAG="ubuntu-noble/v${STEMCELL_VERSION}"
    shift 2
    ;;
  --status-file)
    STATUS_FILE="$2"
    shift 2
    ;;
  --max-wait-minutes)
    MAX_WAIT_MINUTES="$2"
    shift 2
    ;;
  --attach-only)
    ATTACH_ONLY="true"
    shift
    ;;
  --baseline-target-id)
    BASELINE_TARGET_ID_OVERRIDE="$2"
    shift 2
    ;;
  --baseline-max-build-id)
    BASELINE_MAX_BUILD_ID_OVERRIDE="$2"
    shift 2
    ;;
  --retried-jobs)
    RETRIED_JOBS_INIT=" ${2#"${2%%[![:space:]]*}"} "
    shift 2
    ;;
  --rotate-key)
    ROTATE_KEY="true"
    shift
    ;;
  --dry-run)
    DRY_RUN="true"
    shift
    ;;
  -h | --help)
    usage
    exit 0
    ;;
  *)
    echo "[ERROR] Unknown argument: $1" >&2
    usage
    exit 1
    ;;
  esac
done

setup_gcp_auth() {
  if [[ -n "${CFBOSH_CICD_SERVICE_ACCOUNT_KEY:-}" ]]; then
    echo "[INFO] Authenticating GCP service account for Concourse CI/CD..."
    local sa_key_file="${TMP_DIR}/gcp-sa-key.json"
    umask 077
    printf '%s' "${CFBOSH_CICD_SERVICE_ACCOUNT_KEY}" >"${sa_key_file}"
    if [[ "${GITHUB_ACTIONS:-}" == "true" ]]; then
      while IFS= read -r kline; do
        kline="${kline#"${kline%%[![:space:]]*}"}"
        kline="${kline%"${kline##*[![:space:]]}"}"
        if [[ -n "${kline}" && "${kline}" != "{" && "${kline}" != "}" ]]; then
          echo "::add-mask::${kline}"
        fi
      done < <(jq -r '(.private_key // empty), (.private_key_id // empty), (.client_id // empty), (.client_email // empty)' "${sa_key_file}" 2>/dev/null || true)
    fi
    gcloud auth activate-service-account --key-file="${sa_key_file}" --quiet >/dev/null 2>&1
    export GOOGLE_APPLICATION_CREDENTIALS="${sa_key_file}"
  fi
  gcloud config set project cfbosh-cicd --quiet >/dev/null 2>&1
}

ensure_dependencies() {
  echo "[INFO] Ensuring Concourse CLI dependencies (gke-gcloud-auth-plugin, bosh, fly, yq)..."
  export USE_GKE_GCLOUD_AUTH_PLUGIN=True
  mkdir -p "${HOME}/.local/bin"
  export PATH="${HOME}/.local/bin:${PATH}"

  if ! command -v gke-gcloud-auth-plugin >/dev/null 2>&1; then
    echo "[INFO] Installing gke-gcloud-auth-plugin..."
    local plugin_src
    plugin_src="$(curl -fsSL https://dl.google.com/dl/cloudsdk/channels/rapid/components-2.json | jq -r '.components[] | select(.id == "gke-gcloud-auth-plugin-linux-x86_64") | .data.source')"
    curl -fsSL "https://dl.google.com/dl/cloudsdk/channels/rapid/${plugin_src}" | tar -xzf - --strip-components=1 -C "${HOME}/.local/bin" bin/gke-gcloud-auth-plugin
    chmod +x "${HOME}/.local/bin/gke-gcloud-auth-plugin"
  fi

  if ! command -v bosh >/dev/null 2>&1; then
    echo "[INFO] Installing BOSH CLI v7.8.2..."
    curl -fsSL "https://github.com/cloudfoundry/bosh-cli/releases/download/v7.8.2/bosh-cli-7.8.2-linux-amd64" -o "${HOME}/.local/bin/bosh"
    chmod +x "${HOME}/.local/bin/bosh"
  fi

  if ! command -v fly >/dev/null 2>&1; then
    echo "[INFO] Installing Concourse fly CLI v7.13.2 from gs://cfbosh-cicd/fly/7.13.2/fly.tgz..."
    gcloud storage cp "gs://cfbosh-cicd/fly/7.13.2/fly.tgz" "${TMP_DIR}/fly.tgz"
    tar -xzf "${TMP_DIR}/fly.tgz" -C "${HOME}/.local/bin"
    chmod +x "${HOME}/.local/bin/fly"
  fi

  if ! command -v yq >/dev/null 2>&1 || ! yq --version 2>&1 | grep -qE 'mikefarah|v4\.'; then
    echo "[INFO] Installing yq v4.44.3..."
    curl -fsSL "https://github.com/mikefarah/yq/releases/download/v4.44.3/yq_linux_amd64" -o "${HOME}/.local/bin/yq"
    chmod +x "${HOME}/.local/bin/yq"
  fi
}

rotate_concourse_sa_key() {
  local key_file_name="cfbosh-cicd-sa-key.json"
  local service_account="cfbosh-cicd-sa@cfbosh-cicd.iam.gserviceaccount.com"
  local bucket_path="gs://cfbosh-cicd/cicd_sa_keys/cfbosh-cicd-sa"
  local local_key_path="${TMP_DIR}/${key_file_name}"

  echo "[INFO] Rotating service account key for Concourse CI/CD..."
  local existing_keys
  existing_keys="$(gcloud iam service-accounts keys list \
    --iam-account="${service_account}" \
    --managed-by=user \
    --format="value(name)")"

  gcloud iam service-accounts keys create "${local_key_path}" \
    --iam-account="${service_account}" \
    --quiet >/dev/null 2>&1
  if [[ "${GITHUB_ACTIONS:-}" == "true" && -s "${local_key_path}" ]]; then
    while IFS= read -r kline; do
      kline="${kline#"${kline%%[![:space:]]*}"}"
      kline="${kline%"${kline##*[![:space:]]}"}"
      if [[ -n "${kline}" && "${kline}" != "{" && "${kline}" != "}" ]]; then
        echo "::add-mask::${kline}"
      fi
    done < <(jq -r '(.private_key // empty), (.private_key_id // empty), (.client_id // empty), (.client_email // empty)' "${local_key_path}" 2>/dev/null || true)
  fi
  gcloud storage cp "${local_key_path}" "${bucket_path}/${key_file_name}" --quiet >/dev/null 2>&1
  rm -f "${local_key_path}"

  if [[ -n "${existing_keys}" ]]; then
    for key in ${existing_keys}; do
      echo "[INFO] Deleting old service account key..."
      gcloud iam service-accounts keys delete "${key}" \
        --iam-account="${service_account}" \
        --quiet >/dev/null 2>&1 || echo "[WARN] Could not delete old service account key"
    done
  fi
}

prepare_stemcell_builder_repo() {
  resolve_latest_stemcell_version
  export STEMCELL_VERSION
  if [[ -z "${STEMCELL_BUILDER_TAG:-}" ]]; then
    STEMCELL_BUILDER_TAG="${STEMCELL_BUILDER_BRANCH}/v${STEMCELL_VERSION}"
  fi
  local stemcell_dir="${TMP_DIR}/bosh-linux-stemcell-builder"
  rm -rf "${stemcell_dir}"
  echo "[INFO] Cloning stemcell builder from ${STEMCELL_BUILDER_REPO_URL} (branch: ${STEMCELL_BUILDER_BRANCH})..."
  git clone --depth 1 --branch "${STEMCELL_BUILDER_BRANCH}" --single-branch "${STEMCELL_BUILDER_REPO_URL}" "${stemcell_dir}"
  git config --global --add safe.directory "${stemcell_dir}"
  if [[ -n "${STEMCELL_BUILDER_PR_REF:-}" ]]; then
    echo "[INFO] Checking out PR ref ${STEMCELL_BUILDER_PR_REF}..."
    git -C "${stemcell_dir}" fetch --depth 1 origin "${STEMCELL_BUILDER_PR_REF}:stemcell-pr"
    git -C "${stemcell_dir}" -c advice.detachedHead=false checkout stemcell-pr
  elif [[ -n "${STEMCELL_BUILDER_TAG:-}" ]]; then
    echo "[INFO] Checking out stemcell release tag ${STEMCELL_BUILDER_TAG}..."
    if git -C "${stemcell_dir}" fetch --depth 1 origin "refs/tags/${STEMCELL_BUILDER_TAG}:refs/tags/${STEMCELL_BUILDER_TAG}" 2>/dev/null; then
      git -C "${stemcell_dir}" -c advice.detachedHead=false checkout "tags/${STEMCELL_BUILDER_TAG}"
    else
      echo "[WARN] Tag ${STEMCELL_BUILDER_TAG} not found in ${STEMCELL_BUILDER_REPO_URL}; using ${STEMCELL_BUILDER_BRANCH} branch HEAD."
    fi
  fi
  local stemcell_commit
  stemcell_commit="$(git -C "${stemcell_dir}" rev-parse --short HEAD)"
  echo "[INFO] Stemcell builder ready at commit ${stemcell_commit} (${STEMCELL_BUILDER_REPO_URL} ${STEMCELL_BUILDER_PR_REF:-${STEMCELL_BUILDER_TAG:-${STEMCELL_BUILDER_BRANCH}}})"
}

trigger_and_monitor_pipeline() {
  local namespace="cfbosh-concourse"
  local cluster_name="cfbosh-concourse-ci"
  if [[ "${CONCOURSE_TYPE}" == "poc" ]]; then
    namespace="cfbosh-concourse-poc"
    cluster_name="cfbosh-concourse-poc"
  fi

  export WORK_DIR="${TMP_DIR}/concourse-work"
  mkdir -p "${WORK_DIR}"
  export NAMESPACE="${namespace}"
  export CLUSTER_NAME="${cluster_name}"

  # Source helper functions from ci/utils.sh
  # shellcheck source=ci/utils.sh
  source "${SCRIPT_DIR}/utils.sh"

  local admin_pass
  admin_pass="$(get_admin_password)"
  if [[ "${GITHUB_ACTIONS:-}" == "true" && -n "${admin_pass}" ]]; then
    echo "::add-mask::${admin_pass}"
  fi

  ensure_concourse_connection() {
    if [[ -z "${CONCOURSE_CLUSTER_URL:-}" ]] || ! curl -ks --max-time 5 "${CONCOURSE_CLUSTER_URL}/api/v1/info" >/dev/null 2>&1; then
      if [[ -n "${PORT_FORWARD_PID:-}" ]] && kill -0 "${PORT_FORWARD_PID}" 2>/dev/null; then
        kill "${PORT_FORWARD_PID}" 2>/dev/null || true
      fi
      connect_to_concourse_cluster
      fly -t "${FLY_TARGET}" login -c "${CONCOURSE_CLUSTER_URL}" -u admin -p "${admin_pass}" >/dev/null
    fi
  }

  local uploaded_failure_reports=" "

  # Uploads a scrubbed failing-step summary JSON and gzipped full step log to
  # gs://cfbosh-cicd-agent-status/concourse-failures/ without printing raw
  # Concourse logs to public GitHub Actions output.
  upload_concourse_failure_report() {
    local job_name="$1"
    local build_name="$2"
    local build_id="$3"
    local build_status="$4"
    local status_bucket="${CONCOURSE_STATUS_BUCKET:-gs://cfbosh-cicd-agent-status}"
    [[ -n "${build_id}" && "${build_id}" != "0" && "${build_id}" != "null" ]] || return 0
    if [[ "${uploaded_failure_reports}" == *" ${job_name}:${build_id} "* ]]; then
      return 0
    fi
    command -v python3 >/dev/null 2>&1 || return 0

    ensure_concourse_connection || return 0
    local out_dir="${TMP_DIR}/failure_${job_name}_${build_name}"
    mkdir -p "${out_dir}"

    local run_tag="run_${GITHUB_RUN_NUMBER:-manual}_${job_name}_${build_name}"
    local gcs_prefix="${status_bucket}/concourse-failures/${run_tag}"

    if ! CONCOURSE_URL="${CONCOURSE_CLUSTER_URL}" \
      FLY_TARGET_NAME="${FLY_TARGET}" \
      BUILD_ID="${build_id}" \
      BUILD_NAME="${build_name}" \
      BUILD_STATUS="${build_status}" \
      JOB_NAME="${job_name}" \
      PIPELINE_NAME="${PIPELINE_NAME}" \
      CPI_VERSION="${CPI_VERSION:-}" \
      STEMCELL_VERSION="${STEMCELL_VERSION:-}" \
      GCS_FULL_LOG_URI="${gcs_prefix}/step.log.gz" \
      OUT_DIR="${out_dir}" \
      python3 - <<'PYEOF' 2>/dev/null; then
import gzip, json, os, re, urllib.request
from datetime import datetime, timezone

def load_fly_token(target):
    rc = os.path.expanduser("~/.flyrc")
    if not os.path.exists(rc):
        return ""
    in_target = False
    with open(rc, "r", encoding="utf-8", errors="replace") as f:
        for line in f:
            if re.match(r"^  " + re.escape(target) + r":\s*$", line):
                in_target = True
                continue
            if in_target and re.match(r"^  \S", line):
                break
            if in_target:
                m = re.search(r"value:\s*[\"']?([^\"'\s]+)", line)
                if m:
                    return m.group(1)
    return ""

base = os.environ["CONCOURSE_URL"].rstrip("/")
token = load_fly_token(os.environ["FLY_TARGET_NAME"])
if not token:
    raise SystemExit(0)

headers = {"Authorization": f"Bearer {token}"}

def fetch(path):
    req = urllib.request.Request(f"{base}{path}", headers=headers)
    with urllib.request.urlopen(req, timeout=60) as resp:
        return resp.read().decode("utf-8", errors="replace")

bid = os.environ["BUILD_ID"]
plan = json.loads(fetch(f"/api/v1/builds/{bid}/plan"))
step_names = {}
def walk(node):
    if isinstance(node, dict):
        if "id" in node:
            for key in ("task", "get", "put"):
                if key in node and isinstance(node[key], dict):
                    step_names[node["id"]] = node[key].get("name", node["id"])
                    break
        for v in node.values():
            walk(v)
    elif isinstance(node, list):
        for v in node:
            walk(v)
walk(plan.get("plan", plan))

logs_by_origin = {}
failed_origins = []
error_msgs = []
req = urllib.request.Request(f"{base}/api/v1/builds/{bid}/events", headers=headers)
with urllib.request.urlopen(req, timeout=60) as resp:
    for raw_line in resp:
        line = raw_line.decode("utf-8", errors="replace").rstrip("\r\n")
        if line == "event: end":
            break
        if not line.startswith("data:"):
            continue
        try:
            ev = json.loads(line[5:].strip())
        except Exception:
            continue
        etype = ev.get("event")
        data = ev.get("data") or {}
        oid = (data.get("origin") or {}).get("id", "")
        if etype == "log":
            logs_by_origin.setdefault(oid, []).append(data.get("payload", ""))
        elif etype in ("finish-task", "finish-get", "finish-put"):
            if data.get("exit_status", 0) != 0 and oid:
                failed_origins.append(oid)
        elif etype == "error":
            if oid:
                failed_origins.append(oid)
            if data.get("message"):
                error_msgs.append(data["message"])

# Prefer non-cleanup failed step (skip restore-cloud-config ensure step).
chosen_oid = ""
for oid in failed_origins:
    if step_names.get(oid, "") != "restore-cloud-config":
        chosen_oid = oid
        break
if not chosen_oid and failed_origins:
    chosen_oid = failed_origins[0]
if not chosen_oid and logs_by_origin:
    chosen_oid = max(logs_by_origin, key=lambda k: len(logs_by_origin[k]))

raw_log = "".join(logs_by_origin.get(chosen_oid, []))
if error_msgs:
    raw_log += "\n[CONCOURSE_ERROR] " + "\n[CONCOURSE_ERROR] ".join(error_msgs) + "\n"

# Deterministic secret scrubbing before uploading to GCS.
scrubbed = re.sub(
    r"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z0-9 ]*PRIVATE KEY-----",
    "[REDACTED_PRIVATE_KEY]",
    raw_log,
)
# Also redact truncated or unclosed PEM private key blocks.
scrubbed = re.sub(
    r"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*",
    "[REDACTED_PRIVATE_KEY]",
    scrubbed,
)
scrubbed = re.sub(r"\r+", "\n", scrubbed)
redacted_lines = []
secret_kv = re.compile(
    r'(?i)("?(?:password|passwd|secret|token|private_key|client_secret|access_key|api_key)"?\s*[:=]).*'
)
token_pat = re.compile(
    r"(?i)\b(?:Bearer|Basic)\s+[A-Za-z0-9._~+/=-]+"
    r"|ya29\.[A-Za-z0-9._-]+"
    r"|gh[pousr]_[A-Za-z0-9]{20,}"
    r"|AIza[0-9A-Za-z_-]{20,}"
)
for ln in scrubbed.splitlines():
    ln = secret_kv.sub(r"\1 [REDACTED]", ln)
    ln = token_pat.sub("[REDACTED_TOKEN]", ln)
    redacted_lines.append(ln)

full_text = "\n".join(redacted_lines) + "\n"
out_dir = os.environ["OUT_DIR"]
with gzip.open(os.path.join(out_dir, "step.log.gz"), "wt", encoding="utf-8") as gz:
    gz.write(full_text)

# Build compact error-focused excerpt (avoid post-failure cleanup/tar noise).
err_pat = re.compile(r"(?i)(FAIL|ERROR|Failure|Failures:|timeout|timed out|panic:|exit status|invalid_grant|CONCOURSE_ERROR|rspec \./)")
matched = [ln for ln in redacted_lines if err_pat.search(ln)]
excerpt = matched[-80:] if matched else redacted_lines[-80:]

summary = {
    "timestamp_utc": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "github_run_number": os.environ.get("GITHUB_RUN_NUMBER", ""),
    "github_run_id": os.environ.get("GITHUB_RUN_ID", ""),
    "pipeline": os.environ["PIPELINE_NAME"],
    "job": os.environ["JOB_NAME"],
    "build_name": os.environ["BUILD_NAME"],
    "build_id": bid,
    "status": os.environ["BUILD_STATUS"],
    "failed_step": step_names.get(chosen_oid, chosen_oid or "unknown"),
    "cpi_version": os.environ.get("CPI_VERSION", ""),
    "stemcell_version": os.environ.get("STEMCELL_VERSION", ""),
    "full_log_gcs_uri": os.environ["GCS_FULL_LOG_URI"],
    "total_lines": len(redacted_lines),
    "error_excerpt": excerpt,
}
with open(os.path.join(out_dir, "summary.json"), "w", encoding="utf-8") as f:
    json.dump(summary, f, indent=2)
PYEOF
      echo "[WARN] Failed to extract Concourse failure report for ${job_name} #${build_name}; continuing."
      rm -rf "${out_dir}"
      return 0
    fi

    if [[ -f "${out_dir}/summary.json" && -f "${out_dir}/step.log.gz" ]]; then
      if gcloud storage cp "${out_dir}/summary.json" "${gcs_prefix}/summary.json" >/dev/null 2>&1 \
        && gcloud storage cp "${out_dir}/step.log.gz" "${gcs_prefix}/step.log.gz" >/dev/null 2>&1; then
        uploaded_failure_reports="${uploaded_failure_reports}${job_name}:${build_id} "
        echo "[INFO] Uploaded scrubbed Concourse failure report to ${gcs_prefix}/summary.json"
      else
        echo "[WARN] Failed to upload Concourse failure report for ${job_name} #${build_name} to ${gcs_prefix}."
      fi
    fi
    rm -rf "${out_dir}"
  }

  ensure_concourse_connection

  echo "[INFO] Ensuring Concourse pipeline '${PIPELINE_NAME}' is unpaused..."
  fly -t "${FLY_TARGET}" unpause-pipeline -p "${PIPELINE_NAME}"

  if [[ -n "${CPI_VERSION}" ]]; then
    echo "[INFO] Verifying candidate CPI artifact in gs://cfbosh-cicd/cpi_releases/bosh_gdch_cpi_release_${CPI_VERSION}.tgz..."
    gcloud storage ls "gs://cfbosh-cicd/cpi_releases/bosh_gdch_cpi_release_${CPI_VERSION}.tgz"
  fi

  if [[ -n "${STEMCELL_VERSION}" ]]; then
    local stemcell_url=""
    stemcell_url="$(resolve_published_stemcell_url "${STEMCELL_VERSION}")"
    echo "[INFO] Verifying published GDC stemcell ${STEMCELL_VERSION} at ${stemcell_url}..."
    curl -fsSI "${stemcell_url}" >/dev/null
  fi

  echo "[INFO] Checking Concourse resource '${PIPELINE_NAME}/bosh-cpi-releases'..."
  fly -t "${FLY_TARGET}" check-resource -r "${PIPELINE_NAME}/bosh-cpi-releases"

  if [[ "${GITHUB_ACTIONS:-}" == "true" ]]; then
    case "${WAIT_JOB}" in
    none | start-deployments | bosh-bootstrap)
      echo "[WARN] WAIT_JOB='${WAIT_JOB}' exits before 'bosh-deployment' completes and can mask deployment failures; upgrading WAIT_JOB to 'bosh-deployment'."
      WAIT_JOB="bosh-deployment"
      ;;
    esac
  fi

  local pre_jobs_json="[]"
  pre_jobs_json="$(fly -t "${FLY_TARGET}" jobs -p "${PIPELINE_NAME}" --json 2>/dev/null || echo '[]')"
  local active_job=""
  active_job="$(echo "${pre_jobs_json}" | jq -r '.[] | select(.name != "report-orphaned-vms" and (.next_build.status == "started" or .next_build.status == "pending")) | "\(.name) #\(.next_build.name)"' | head -n 1 || true)"

  local baseline_target_id=0
  baseline_target_id="$(echo "${pre_jobs_json}" | jq -r --arg j "${WAIT_JOB}" '(.[] | select(.name == $j) | .finished_build.id) // 0')"
  if [[ -n "${BASELINE_TARGET_ID_OVERRIDE}" ]]; then
    baseline_target_id="${BASELINE_TARGET_ID_OVERRIDE}"
  fi
  local baseline_max_build_id=0
  baseline_max_build_id="$(echo "${pre_jobs_json}" | jq -r '[.[] | .finished_build.id // 0] | max // 0')"
  if [[ -n "${BASELINE_MAX_BUILD_ID_OVERRIDE}" ]]; then
    baseline_max_build_id="${BASELINE_MAX_BUILD_ID_OVERRIDE}"
  fi

  local build_num=""
  if [[ "${ATTACH_ONLY}" == "true" ]]; then
    build_num="$(echo "${pre_jobs_json}" | jq -r '.[] | select(.name == "start-deployments") | .finished_build.name // "latest"')"
    echo "[INFO] Resuming monitoring of Concourse pipeline '${PIPELINE_NAME}' (${active_job:-idle}, from start-deployments #${build_num}) through '${WAIT_JOB}' (baseline build id=${baseline_target_id})..."
  elif [[ -n "${active_job}" ]]; then
    build_num="$(echo "${pre_jobs_json}" | jq -r '.[] | select(.name == "start-deployments") | .finished_build.name // "latest"')"
    echo "[INFO] Active Concourse deployment is currently running (${active_job}, from start-deployments #${build_num}); monitoring through '${WAIT_JOB}'..."
  else
    echo "[INFO] Triggering Concourse job '${PIPELINE_NAME}/start-deployments'..."
    local trigger_out
    trigger_out="$(fly -t "${FLY_TARGET}" trigger-job -j "${PIPELINE_NAME}/start-deployments" 2>&1 | tee /dev/stderr)"
    build_num="$(echo "${trigger_out}" | sed -n 's/.*started .* #\([0-9][0-9]*\)$/\1/p' | tail -n 1)"
    echo "[INFO] Triggered ${PIPELINE_NAME}/start-deployments build #${build_num:-latest}"
  fi

  local final_status="success"
  local retried_jobs="${RETRIED_JOBS_INIT}"
  if [[ "${WAIT_JOB}" != "none" ]]; then
    echo "[INFO] Monitoring Concourse pipeline '${PIPELINE_NAME}' until '${WAIT_JOB}' completes (baseline build id=${baseline_target_id})..."
    local watched_builds=" "
    local reported_finished=" "
    local idle_polls=0
    local monitor_start_epoch
    monitor_start_epoch="$(date +%s)"
    while true; do
      ensure_concourse_connection
      local cur_jobs_json
      cur_jobs_json="$(fly -t "${FLY_TARGET}" jobs -p "${PIPELINE_NAME}" --json 2>/dev/null || echo '[]')"

      # Report completion status for any previously started job builds without streaming raw worker stdout/stderr
      local finished_entries
      finished_entries="$(echo "${cur_jobs_json}" | jq -r '.[] | select(.finished_build != null) | "\(.name):\(.finished_build.name):\(.finished_build.status):\(.paused):\(.finished_build.id)"')"
      if [[ -n "${finished_entries}" ]]; then
        while IFS=: read -r f_name f_build f_status f_paused f_id; do
          [[ -z "${f_name}" || -z "${f_build}" ]] && continue
          if [[ "${watched_builds}" == *" ${f_name}:${f_build} "* && "${reported_finished}" != *" ${f_name}:${f_build} "* ]]; then
            reported_finished="${reported_finished}${f_name}:${f_build} "
            echo "[INFO] Concourse job '${PIPELINE_NAME}/${f_name}' build #${f_build} finished with status '${f_status}'."
            # Re-trigger a failed intermediate job right away (once per job) instead of waiting for the
            # rest of the pipeline to go idle: BATs/CATs run in parallel for hours, so deferring the
            # retry until everything else finished previously pushed the run past the GitHub job timeout.
            # Same filters as the idle-time fallback below: only 'failed'/'errored' builds (never undo a
            # manual abort) of unpaused jobs (a re-triggered build of a paused job would stay pending
            # forever and keep the loop from ever going idle).
            case "${f_status}" in
            failed | errored)
              upload_concourse_failure_report "${f_name}" "${f_build}" "${f_id}" "${f_status}" || true
              if [[ "${f_paused}" != "true" && "${f_name}" != "${WAIT_JOB}" && "${f_name}" != "report-orphaned-vms" && "${retried_jobs}" != *" ${f_name} "* ]]; then
                retried_jobs="${retried_jobs}${f_name} "
                echo "[WARN] Concourse job '${f_name} #${f_build} (${f_status})' failed; re-triggering '${PIPELINE_NAME}/${f_name}' once..."
                ensure_concourse_connection
                fly -t "${FLY_TARGET}" trigger-job -j "${PIPELINE_NAME}/${f_name}" || true
              fi
              ;;
            esac
          fi
        done <<<"${finished_entries}"
      fi

      # Check if target WAIT_JOB finished a new build since baseline_target_id
      local target_fin_id target_fin_status target_fin_name
      target_fin_id="$(echo "${cur_jobs_json}" | jq -r --arg j "${WAIT_JOB}" '(.[] | select(.name == $j) | .finished_build.id) // 0')"
      target_fin_status="$(echo "${cur_jobs_json}" | jq -r --arg j "${WAIT_JOB}" '(.[] | select(.name == $j) | .finished_build.status) // ""')"
      target_fin_name="$(echo "${cur_jobs_json}" | jq -r --arg j "${WAIT_JOB}" '(.[] | select(.name == $j) | .finished_build.name) // ""')"

      if ((target_fin_id > baseline_target_id)); then
        if [[ "${target_fin_status}" == "succeeded" ]]; then
          echo "[INFO] Target Concourse job '${PIPELINE_NAME}/${WAIT_JOB}' build #${target_fin_name} succeeded."
          break
        else
          upload_concourse_failure_report "${WAIT_JOB}" "${target_fin_name}" "${target_fin_id}" "${target_fin_status}" || true
          echo "[ERROR] Target Concourse job '${PIPELINE_NAME}/${WAIT_JOB}' build #${target_fin_name} finished with status '${target_fin_status}'." >&2
          exit 1
        fi
      fi

      if ((MAX_WAIT_MINUTES > 0)); then
        local elapsed_sec=$(($(date +%s) - monitor_start_epoch))
        if ((elapsed_sec >= MAX_WAIT_MINUTES * 60)); then
          echo "[WARN] Reached max wait window (${MAX_WAIT_MINUTES}m) while Concourse pipeline '${PIPELINE_NAME}' is still in progress; handing off monitoring..."
          final_status="in_progress"
          break
        fi
      fi

      # Log any job currently in 'started' state without running 'fly watch' (prevents internal
      # Concourse task stdout/stderr from being streamed to public GitHub Actions logs)
      local started_entries
      started_entries="$(echo "${cur_jobs_json}" | jq -r '.[] | select(.next_build.status == "started") | "\(.name):\(.next_build.name)"')"
      if [[ -n "${started_entries}" ]]; then
        idle_polls=0
        while IFS=: read -r j_name j_build; do
          [[ -z "${j_name}" || -z "${j_build}" ]] && continue
          if [[ "${watched_builds}" != *" ${j_name}:${j_build} "* ]]; then
            watched_builds="${watched_builds}${j_name}:${j_build} "
            echo "[INFO] Concourse job '${PIPELINE_NAME}/${j_name}' build #${j_build} is running (logs retained in internal Concourse cluster)..."
          fi
        done <<<"${started_entries}"
        sleep 15
        continue
      fi

      # If no deployment jobs have a started or pending build anymore, wait a few polls
      # for Concourse's scheduler to transition between upstream 'put' and downstream trigger
      local active_count
      active_count="$(echo "${cur_jobs_json}" | jq '[.[] | select(.name != "report-orphaned-vms" and .next_build != null)] | length')"
      if ((active_count == 0)); then
        idle_polls=$((idle_polls + 1))
        if ((idle_polls >= 3)); then
          local failed_job_name failed_job_desc
          failed_job_name="$(echo "${cur_jobs_json}" | jq -r --argjson base "${baseline_max_build_id}" '.[] | select(.name != "report-orphaned-vms" and (.paused | not) and ((.finished_build.id // 0) > $base) and (.finished_build.status == "failed" or .finished_build.status == "errored")) | .name' | head -n 1 || true)"
          failed_job_desc="$(echo "${cur_jobs_json}" | jq -r --argjson base "${baseline_max_build_id}" '.[] | select(.name != "report-orphaned-vms" and (.paused | not) and ((.finished_build.id // 0) > $base) and (.finished_build.status == "failed" or .finished_build.status == "errored" or .finished_build.status == "aborted")) | "\(.name) #\(.finished_build.name) (\(.finished_build.status))"' | head -n 1 || true)"
          if [[ -n "${failed_job_name}" && "${retried_jobs}" != *" ${failed_job_name} "* ]]; then
            local r_bname r_bid r_bstat
            IFS=: read -r r_bname r_bid r_bstat <<<"$(echo "${cur_jobs_json}" | jq -r --arg j "${failed_job_name}" '.[] | select(.name == $j and .finished_build != null) | "\(.finished_build.name):\(.finished_build.id):\(.finished_build.status)"' | head -n 1 || true)"
            [[ -n "${r_bid:-}" ]] && upload_concourse_failure_report "${failed_job_name}" "${r_bname}" "${r_bid}" "${r_bstat}" || true
            retried_jobs="${retried_jobs}${failed_job_name} "
            idle_polls=0
            echo "[WARN] Concourse job '${failed_job_desc}' failed; re-triggering '${PIPELINE_NAME}/${failed_job_name}' once..."
            ensure_concourse_connection
            fly -t "${FLY_TARGET}" trigger-job -j "${PIPELINE_NAME}/${failed_job_name}" || true
            sleep 15
            continue
          fi
          if [[ -n "${failed_job_desc}" ]]; then
            local failed_entries f_job_only f_bname f_bid f_bstat
            failed_entries="$(echo "${cur_jobs_json}" | jq -r --argjson base "${baseline_max_build_id}" '.[] | select(.name != "report-orphaned-vms" and (.paused | not) and ((.finished_build.id // 0) > $base) and (.finished_build.status == "failed" or .finished_build.status == "errored" or .finished_build.status == "aborted")) | "\(.name):\(.finished_build.name):\(.finished_build.id):\(.finished_build.status)"' || true)"
            while IFS=: read -r f_job_only f_bname f_bid f_bstat; do
              [[ -n "${f_bid:-}" ]] && upload_concourse_failure_report "${f_job_only}" "${f_bname}" "${f_bid}" "${f_bstat}" || true
            done <<<"${failed_entries}"
            echo "[ERROR] Concourse pipeline halted before '${WAIT_JOB}' completed; failed job: ${failed_job_desc}" >&2
            exit 1
          fi
        fi
      else
        idle_polls=0
      fi

      sleep 15
    done
  fi

  local latest_log=""
  latest_log="$(gcloud storage ls "gs://cfbosh-cicd/cicd-deployment-logs/log_*.md" 2>/dev/null | sort | tail -n 1 || true)"
  if [[ -n "${latest_log}" ]]; then
    echo "[INFO] Latest Concourse deployment log recorded in GCS: ${latest_log}"
    local logged_stemcell=""
    logged_stemcell="$(gcloud storage cat "${latest_log}" 2>/dev/null | sed -nE 's/.*bosh-stemcell-([0-9]+\.[0-9]+)-gdch-kvm-ubuntu-noble\.tgz.*/\1/p' | head -n 1 || true)"
    if [[ -n "${logged_stemcell}" ]]; then
      STEMCELL_VERSION="${logged_stemcell}"
    fi
  fi

  echo "[INFO] Current Concourse jobs status in '${PIPELINE_NAME}':"
  fly -t "${FLY_TARGET}" jobs -p "${PIPELINE_NAME}"

  local jobs_json="[]"
  jobs_json="$(fly -t "${FLY_TARGET}" jobs -p "${PIPELINE_NAME}" --json 2>/dev/null || echo '[]')"

  jq -n \
    --arg status "${final_status}" \
    --arg pipeline "${PIPELINE_NAME}" \
    --arg cluster "${cluster_name}" \
    --arg start_build "${build_num:-latest}" \
    --arg wait_job "${WAIT_JOB}" \
    --arg latest_log "${latest_log}" \
    --arg cpi_version "${CPI_VERSION}" \
    --arg stemcell_version "${STEMCELL_VERSION}" \
    --argjson jobs "${jobs_json}" \
    '{
      status: $status,
      pipeline: $pipeline,
      cluster: $cluster,
      start_deployments_build: $start_build,
      wait_job: $wait_job,
      latest_deployment_log: $latest_log,
      cpi_version: $cpi_version,
      stemcell_version: $stemcell_version,
      jobs: ($jobs | map({name: .name, paused: .paused, status: (.finished_build.status // "pending"), next_status: (.next_build.status // "idle")}))
    }' >"${STATUS_FILE}"

  local trimmed_retried="${retried_jobs#"${retried_jobs%%[![:space:]]*}"}"
  trimmed_retried="${trimmed_retried%"${trimmed_retried##*[![:space:]]}"}"
  if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
    {
      echo "concourse_status=${final_status}"
      echo "concourse_build=${build_num:-latest}"
      echo "concourse_log_uri=${latest_log}"
      echo "stemcell_version=${STEMCELL_VERSION}"
      echo "baseline_target_id=${baseline_target_id}"
      echo "baseline_max_build_id=${baseline_max_build_id}"
      echo "retried_jobs=${trimmed_retried}"
    } >>"${GITHUB_OUTPUT}"
  fi
}

main() {
  cd "${REPO_ROOT}"
  setup_gcp_auth
  ensure_dependencies

  if [[ "${GITHUB_ACTIONS:-}" == "true" ]]; then
    [[ -n "${GDC_ORG:-}" ]] && echo "::add-mask::${GDC_ORG}"
    [[ -n "${GDC_CONSOLE_URL:-}" ]] && echo "::add-mask::${GDC_CONSOLE_URL}"
  fi

  if [[ "${ATTACH_ONLY}" == "true" ]]; then
    gcloud container clusters get-credentials cfbosh --region us-east1 --project cfbosh-cicd --quiet >/dev/null 2>&1
    trigger_and_monitor_pipeline
    return
  fi

  if [[ "${ROTATE_KEY}" == "true" ]]; then
    rotate_concourse_sa_key
  fi

  prepare_stemcell_builder_repo

  local configure_args=(
    "--skip-login"
    "--type" "${CONCOURSE_TYPE}"
    "--fly_target" "${FLY_TARGET}"
  )
  if [[ "${DRY_RUN}" == "true" ]]; then
    configure_args+=("--dry-run")
  fi

  echo "[INFO] Configuring Concourse deployment pipeline (${configure_args[*]})..."
  "${SCRIPT_DIR}/configure.sh" "${configure_args[@]}"

  if [[ "${DRY_RUN}" == "true" ]]; then
    echo "[INFO] Dry-run completed successfully."
    exit 0
  fi

  trigger_and_monitor_pipeline
}

main "$@"
