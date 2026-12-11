#!/usr/bin/env bash
# Checks, only reading, that the person's cloud identities hold every access the Polar Sky install needs, prints ALLOWED, MISSING or UNKNOWN for each item, and writes one access request for their IT team.
set -u

script_folder="$(cd "$(dirname "$0")" && pwd)"
access_folder="$(cd "${script_folder}/../access" 2>/dev/null && pwd)"
install_folder="${POLAR_SKY_INSTALL_FOLDER:-${HOME}/polar-sky-install}"
request_name="access-request.md"
request_file="${install_folder}/${request_name}"
replicas="${POLAR_SKY_INFERENCE_MODEL_REPLICAS:-3}"
problems=0
work=""
current_target=""
targets=""

usage() {
  cat <<'EOF'
Usage: check-cloud-access.sh <target>...

Checks, only reading, that you hold every cloud access the Polar Sky install needs. When something is
missing or could not be checked, it writes one access request for your IT team. Several targets in one
call write one request.

Targets:
  gke                      a new GKE cluster in CLUSTER_PROJECT_ID, as your application default credentials
  google-service-accounts  the project for the Polar Sky service accounts, as your gcloud account
  eks                      a new EKS cluster in CLUSTER_REGION, as the AWS CLI's sign-in
  aks                      a new AKS cluster in CLUSTER_SUBSCRIPTION_ID, as the Azure CLI's sign-in
  kubernetes               an existing cluster, as the user of the current kubectl context

Values it reads (load values.env first):
  POLAR_SKY_DEPLOYMENT_MODEL          cloud or on_prem (default on_prem); gke and kubernetes need on_prem
  POLAR_SKY_INSTALL_FOLDER            the folder the request goes in (default ~/polar-sky-install)
  POLAR_SKY_INFERENCE_MODEL_REPLICAS  1, 2 or 3 (default 3); fewer replicas need fewer GPUs and vCPUs
  CLUSTER_PROJECT_ID                  gke: the cluster's project
  CLUSTER_REGION                      gke, eks and aks: the cluster's region, such as us-central1, us-east-1 or eastus
  CLUSTER_ZONE                        gke, optional: the zone of the control plane and system nodes
  CLUSTER_GPU_ZONES                   gke, optional: the GPU zones, such as ["us-central1-a","us-central1-b"]
  CLUSTER_PROJECT_PARENT              gke, only for a project that does not exist yet: folders/<id> or organizations/<id>
  CLUSTER_BILLING_ACCOUNT_ID          gke, only for a project that does not exist yet: its billing account,
                                      such as 012345-6789AB-CDEF01
  GOOGLE_CLOUD_PROJECT_ID             google-service-accounts: the project for the service accounts
  GOOGLE_CLOUD_ACCOUNT                google-service-accounts, optional: the second Google account that sets them up
  GOOGLE_CLOUD_PROJECT_PARENT         google-service-accounts, only for a project that does not exist yet:
                                      folders/<id> or organizations/<id>
  AWS_PROFILE, AWS_CONFIG_FILE        eks, optional: the AWS CLI profile and config file to sign in with
  CLUSTER_SUBSCRIPTION_ID             aks: the Azure subscription ID
  CLUSTER_SYSTEM_VM_SIZE              aks: the system pool's machine size the install picked, such as Standard_D4s_v5
  POLAR_SKY_NAMESPACE                 kubernetes: the Polar Sky namespace (default polar-sky-on-prem)

Output: one line per item, ALLOWED, MISSING (with what IT must do) or UNKNOWN (with why it could not be
checked), then one last line:
  ACCESS OK
  ACCESS OK AFTER THE INSTALL TURNS ON: <list>
      nothing is missing, and the only items left could not be read because a Google API is off or an
      Azure resource provider is not registered, which you may turn on yourself. The install turns them
      on (free, with your yes) and runs the check again.
  ACCESS NEEDS A REQUEST: <n> missing, <m> could not be checked[, <w> wait until the install turns on <list>]
The request is access-request.md in the install folder. It leaves out the items that only wait for what
the install turns on. A run with nothing missing or unknown removes an earlier one.

Exit status: 0 for ACCESS OK, 1 for ACCESS NEEDS A REQUEST, 2 when the check could not finish: a usage or
input problem (then nothing was checked) or a request it could not write; either way an earlier request
is left as it is. 3 for ACCESS OK AFTER THE INSTALL TURNS ON.
EOF
}

problem() {
  printf 'PROBLEM  %s\n' "$1"
  problems=$((problems + 1))
}

request_not_written() {
  printf 'PROBLEM  the access request could not be written to %s. Fix what stops it, such as a full disk or a folder you may not write to, then run the check again. An earlier request there is out of date, so do not send it\n' \
    "${request_file}"
  exit 2
}

function_name() {
  printf '%s' "$1" | tr '-' '_'
}

cleanup() {
  case "${work}" in
    */polar-sky-access.*) rm -rf "${work}" ;;
  esac
}

record_finding() {
  local status="$1" kind="$2" section="$3" subject="$4" reason="$5" ask="$6" data="$7" waits_for="$8"
  [ -n "${data}" ] || data=null
  jq -cn --arg target "${current_target}" --arg status "${status}" --arg kind "${kind}" --arg section "${section}" \
    --arg subject "${subject}" --arg reason "${reason}" --arg ask "${ask}" --argjson data "${data}" --arg waits_for "${waits_for}" \
    '{target: $target, status: $status, kind: $kind, section: $section, subject: $subject, reason: $reason, ask: $ask, data: $data,
      waits_for: $waits_for}' \
    >>"${work}/findings.jsonl"
  printf '%-8s %s: %s\n' "${status}" "${subject}" "${reason}"
  if [ "${status}" = MISSING ] && [ -n "${ask}" ]; then
    printf '         IT: %s\n' "${ask}"
  fi
}

finding() {
  record_finding "$1" "$2" "$3" "$4" "$5" "${6:-}" "${7:-}" ""
}

waiting_finding() {
  record_finding UNKNOWN "$2" "" "$3" "$4" "" "" "$1"
}

context() {
  jq -cn --arg target "${current_target}" --arg kind "$1" --arg label "$2" --arg value "${3:-}" \
    '{target: $target, kind: $kind, label: $label, value: $value}' >>"${work}/context.jsonl"
}

request_section() {
  cat >"${work}/sections/$1.txt"
}

request_appendix() {
  cat >"${work}/appendix/$1.txt"
}

request_grant_note() {
  cat >"${work}/grant-notes/${current_target}.txt"
}

count_status() {
  jq -s --arg status "$1" '[.[] | select(.status == $status and .waits_for == "")] | length' "${work}/findings.jsonl"
}

count_waiting() {
  jq -s '[.[] | select(.waits_for != "")] | length' "${work}/findings.jsonl"
}

waiting_list() {
  jq -rs '[.[] | select(.waits_for != "") | .waits_for] | reduce .[] as $name ([]; if any(.[]; . == $name) then . else . + [$name] end) | join(", ")' \
    "${work}/findings.jsonl"
}

case "${1:-}" in
  -h | --help)
    usage
    exit 0
    ;;
  "")
    usage
    exit 2
    ;;
esac

for module in "${script_folder}"/cloud-access/*.sh; do
  . "${module}"
done

for target in "$@"; do
  case "${target}" in
    *[!a-z0-9-]*) target_known=no ;;
    *) type "check_target_$(function_name "${target}")" >/dev/null 2>&1 && target_known=yes || target_known=no ;;
  esac
  if [ "${target_known}" = no ]; then
    printf 'Unknown target: %s\n\n' "${target}"
    usage
    exit 2
  fi
  case " ${targets} " in
    *" ${target} "*) ;;
    *) targets="${targets} ${target}" ;;
  esac
done
targets="${targets# }"

for tool in jq curl; do
  command -v "${tool}" >/dev/null 2>&1 || problem "${tool} is not installed, and the check needs it"
done
case "${replicas}" in
  1 | 2 | 3) ;;
  *) problem "POLAR_SKY_INFERENCE_MODEL_REPLICAS must be 1, 2 or 3, the replicas of the inference model the engine runs" ;;
esac
[ -n "${access_folder}" ] || problem "the access lists are missing next to this script; get the skill again"
if [ "${problems}" -eq 0 ]; then
  for target in ${targets}; do
    current_target="${target}"
    "prepare_target_$(function_name "${target}")"
  done
fi
if [ "${problems}" -gt 0 ]; then
  printf '\nNothing was checked. Fix the problems above, then run the check again.\n'
  exit 2
fi

umask 077
work="$(mktemp -d "${TMPDIR:-/tmp}/polar-sky-access.XXXXXX")" || exit 2
trap cleanup EXIT
mkdir "${work}/sections" "${work}/appendix" "${work}/grant-notes"
: >"${work}/findings.jsonl"
: >"${work}/context.jsonl"

printf 'Polar Sky cloud access check: %s\n' "${targets}"
for target in ${targets}; do
  current_target="${target}"
  printf '\n'
  "check_target_$(function_name "${target}")"
done
current_target=""

missing_count="$(count_status MISSING)"
unknown_count="$(count_status UNKNOWN)"
waiting_count="$(count_waiting)"
printf '\n'
if [ "${missing_count}" -eq 0 ] && [ "${unknown_count}" -eq 0 ]; then
  if [ -e "${request_file}" ]; then
    rm -f "${request_file}"
    printf 'Removed the earlier access request %s: nothing is missing now.\n' "${request_file}"
  fi
  if [ "${waiting_count}" -gt 0 ]; then
    printf 'ACCESS OK AFTER THE INSTALL TURNS ON: %s\n' "$(waiting_list)"
    exit 3
  fi
  printf 'ACCESS OK\n'
  exit 0
fi

mkdir -p "${install_folder}" || request_not_written
write_request >"${work}/request.raw" || request_not_written
cat -s "${work}/request.raw" >"${work}/request.txt" || request_not_written
mv "${work}/request.txt" "${request_file}" || request_not_written
printf 'Wrote the access request for your IT team: %s\n' "${request_file}"
if [ "${waiting_count}" -gt 0 ]; then
  printf 'ACCESS NEEDS A REQUEST: %d missing, %d could not be checked, %d wait until the install turns on %s\n' \
    "${missing_count}" "${unknown_count}" "${waiting_count}" "$(waiting_list)"
else
  printf 'ACCESS NEEDS A REQUEST: %d missing, %d could not be checked\n' "${missing_count}" "${unknown_count}"
fi
exit 1
