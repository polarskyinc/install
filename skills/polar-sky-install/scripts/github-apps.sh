#!/usr/bin/env bash
# Opens GitHub's pages for the two Polar Sky Apps and moves a downloaded App key into ~/polar-sky-install once GitHub proves it belongs to the App: it prints only fixed words, ids, links and folders, never a key.
set +x
exec 2>/dev/null
set -u
umask 077
export LC_ALL=C

folder="${HOME}/polar-sky-install"
state_file="${folder}/github-apps.json"
api_host='https://api.github.com'
login_pattern='^[A-Za-z0-9][A-Za-z0-9-]{0,38}$'
key_first_line='-----BEGIN RSA PRIVATE KEY-----'
maximum_key_bytes=8192
maximum_candidates=10
maximum_clock_skew=60
maximum_checks=19
seconds_between_checks=5

role=""
organization=""
deployment=""
permission_list=""
creation_list=""
ceiling_list=""
key_target=""
json_target=""
marker_file=""
api_status=""
api_body=""
api_server_time=""
http_epoch=""
key_copy=""
headers_file=""
state_temporary=""
blocked_folder=""
searched_folders=""
candidates=""
candidate_count=0
chosen_candidate=""
tried_candidates=""
proof=""
downloads=""
wait_word=""
wait_details=""
wait_link=""
wait_installation_id=""
installations_body=""
fetched_organization_id=""
organization_id_from_owner="null"

say() { printf '%s\n' "$1"; }

finish() {
  say "$1"
  exit "${2:-0}"
}

usage() {
  finish "usage: github-apps.sh open <metadata|content> <organization> <cloud|on-prem> [--new] | key <metadata|content> [<app id>] [--folder <folder>|--file <file>] | wait <metadata|content> [--after <word>] | status | delete" 2
}

have() { command -v "$1" >/dev/null 2>&1; }

cleanup() {
  [ -z "${key_copy}" ] || rm -f -- "${key_copy}"
  [ -z "${headers_file}" ] || rm -f -- "${headers_file}"
  [ -z "${state_temporary}" ] || rm -f -- "${state_temporary}"
}
trap cleanup EXIT

require_tools() {
  local tool
  for tool in curl jq openssl; do
    have "${tool}" || finish "NO_TOOL ${tool}" 5
  done
}

prepare_folder() {
  mkdir -p "${folder}" || finish "NOT_SAVED" 5
  headers_file="$(mktemp "${folder}/.github-headers.XXXXXX")" || finish "NOT_SAVED" 5
}

over_ssh() { [ -n "${SSH_CONNECTION:-}" ] || [ -n "${SSH_TTY:-}" ]; }

running_in_wsl() {
  case "$(uname -r)" in
    *[Mm]icrosoft*) return 0 ;;
  esac
  [ -n "${WSL_DISTRO_NAME:-}" ]
}

validate_role() {
  case "${role}" in
    metadata | content) ;;
    *) usage ;;
  esac
}

other_role() {
  if [ "${role}" = metadata ]; then
    printf 'content'
  else
    printf 'metadata'
  fi
}

set_permissions() {
  case "$1" in
    metadata)
      permission_list="metadata:read administration:read members:read organization_administration:read"
      creation_list="metadata:read administration:read members:write organization_administration:read"
      ceiling_list="${creation_list}"
      ;;
    content)
      permission_list="metadata:read contents:read members:read administration:write"
      creation_list="${permission_list}"
      ceiling_list="${permission_list}"
      ;;
  esac
}

role_description() {
  case "${role}" in
    metadata) printf 'Reads people, teams, repositories and sharing, and removes people from teams you approve.' ;;
    content) printf 'Reads files and changes sharing for Polar Sky.' ;;
  esac
}

app_name() {
  local prefix name
  case "${role}" in
    metadata) prefix="Polar Sky Metadata" ;;
    content) prefix="Polar Sky Content" ;;
  esac
  name="${prefix} ${organization}"
  name="${name:0:34}"
  while :; do
    case "${name}" in
      *" " | *"-") name="${name%?}" ;;
      *) break ;;
    esac
  done
  printf '%s' "${name}"
}

uri() { jq -rn --arg value "$1" '$value | @uri'; }

form_link() {
  local link pair
  set_permissions "${role}"
  link="https://github.com/organizations/${organization}/settings/apps/new"
  link="${link}?name=$(uri "$(app_name)")&description=$(uri "$(role_description)")"
  link="${link}&url=$(uri 'https://polarsky.ai')&public=false&webhook_active=false"
  for pair in ${creation_list}; do
    link="${link}&${pair%%:*}=${pair#*:}"
  done
  printf '%s' "${link}"
}

set_role_paths() {
  local stem="github_${role}_app"
  if [ "${role}" = content ] && [ "${deployment}" = on-prem ]; then
    stem="github_content_app_cluster_only"
  fi
  key_target="${folder}/${stem}.pem"
  json_target="${folder}/${stem}.json"
  marker_file="${folder}/.github-${role}-opened"
}

create_marker() {
  [ -e "${marker_file}" ] || : >"${marker_file}" || finish "NOT_SAVED" 5
}

browser_opener() {
  local link="$1"
  over_ssh && return 1
  case "$(uname -s)" in
    Darwin)
      have open || return 1
      open "${link}" >/dev/null 2>&1 </dev/null
      ;;
    Linux)
      if running_in_wsl && have powershell.exe; then
        powershell.exe -NoProfile -Command "Start-Process '${link}'" >/dev/null 2>&1 </dev/null
      elif { [ -n "${DISPLAY:-}" ] || [ -n "${WAYLAND_DISPLAY:-}" ]; } && have xdg-open; then
        xdg-open "${link}" >/dev/null 2>&1 </dev/null
      else
        return 1
      fi
      ;;
    *) return 1 ;;
  esac
}

open_link() {
  if browser_opener "$1"; then
    say "OPENED $1"
  else
    say "OPEN_YOURSELF $1"
  fi
}

sanitize() { printf '%s' "$1" | tr -d '[:cntrl:]'; }

sanitize_lines() { printf '%s' "$1" | tr -d '\000-\011\013-\037\177'; }

valid_slug() {
  case "$1" in
    '' | *[!A-Za-z0-9-]* | -*) return 1 ;;
  esac
}

lower_case() { printf '%s' "$1" | tr 'A-Z' 'a-z'; }

same_login() { [ "$(lower_case "$1")" = "$(lower_case "$2")" ]; }

url_safe() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }

http_date_to_epoch() {
  local day month_name year clock month hours minutes seconds
  local era year_of_era month_index day_of_year day_of_era days
  read -r _ day month_name year clock _ <<<"$1"
  case "${month_name}" in
    Jan) month=1 ;;
    Feb) month=2 ;;
    Mar) month=3 ;;
    Apr) month=4 ;;
    May) month=5 ;;
    Jun) month=6 ;;
    Jul) month=7 ;;
    Aug) month=8 ;;
    Sep) month=9 ;;
    Oct) month=10 ;;
    Nov) month=11 ;;
    Dec) month=12 ;;
    *) return 1 ;;
  esac
  case "${day}:${year}:${clock}" in
    [0-9]:[0-9][0-9][0-9][0-9]:[0-9][0-9]:[0-9][0-9]:[0-9][0-9]) ;;
    [0-9][0-9]:[0-9][0-9][0-9][0-9]:[0-9][0-9]:[0-9][0-9]:[0-9][0-9]) ;;
    *) return 1 ;;
  esac
  hours="${clock%%:*}"
  minutes="${clock#*:}"
  seconds="${minutes#*:}"
  minutes="${minutes%%:*}"
  day=$((10#${day}))
  year=$((10#${year}))
  hours=$((10#${hours}))
  minutes=$((10#${minutes}))
  seconds=$((10#${seconds}))
  [ "${year}" -ge 1970 ] || return 1
  if [ "${month}" -le 2 ]; then
    year=$((year - 1))
  fi
  era=$((year / 400))
  year_of_era=$((year - era * 400))
  month_index=$(((month + 9) % 12))
  day_of_year=$(((153 * month_index + 2) / 5 + day - 1))
  day_of_era=$((year_of_era * 365 + year_of_era / 4 - year_of_era / 100 + day_of_year))
  days=$((era * 146097 + day_of_era - 719468))
  http_epoch=$((days * 86400 + hours * 3600 + minutes * 60 + seconds))
}

read_server_time() {
  local line
  api_server_time=""
  [ -s "${headers_file}" ] || return 0
  while IFS= read -r line || [ -n "${line}" ]; do
    line="${line%$'\r'}"
    case "${line}" in
      [Dd]ate:*)
        if http_date_to_epoch "${line#*:}"; then
          api_server_time="${http_epoch}"
        fi
        ;;
    esac
  done <"${headers_file}"
}

read_response() {
  local response="$1"
  api_status="${response##*$'\n'}"
  api_body="${response%$'\n'*}"
  case "${api_status}" in
    [0-9][0-9][0-9]) ;;
    *)
      api_status="none"
      api_body=""
      ;;
  esac
  read_server_time
}

public_request() {
  local response
  response="$(curl -q --silent --max-time 20 --proto '=https' -H 'Accept: application/vnd.github+json' \
    -H 'X-GitHub-Api-Version: 2022-11-28' --dump-header "${headers_file}" --write-out '\n%{http_code}' "${api_host}$1")"
  read_response "${response}"
}

signed_request() {
  local key_file="$1" app_id="$2" path="$3" now="$4" header claims signature response
  header="$(printf '{"alg":"RS256","typ":"JWT"}' | url_safe)"
  claims="$(printf '{"iat":%d,"exp":%d,"iss":"%s"}' "$((now - 60))" "$((now + 540))" "${app_id}" | url_safe)"
  signature="$(printf '%s.%s' "${header}" "${claims}" | openssl dgst -sha256 -sign "${key_file}" -passin pass: -binary | url_safe)"
  if [ -z "${signature}" ]; then
    api_status="unsigned"
    api_body=""
    api_server_time=""
    return 1
  fi
  response="$(printf 'Authorization: Bearer %s.%s.%s\n' "${header}" "${claims}" "${signature}" |
    curl -q --silent --max-time 20 --proto '=https' -H @- -H 'Accept: application/vnd.github+json' \
      -H 'X-GitHub-Api-Version: 2022-11-28' --dump-header "${headers_file}" --write-out '\n%{http_code}' "${api_host}${path}")"
  read_response "${response}"
}

request_app() { request_signed "$1" "$2" /app; }

request_signed() {
  local key_file="$1" app_id="$2" path="$3" now skew
  now="$(date +%s)"
  signed_request "${key_file}" "${app_id}" "${path}" "${now}" || return 0
  if [ "${api_status}" = 401 ] && [ -n "${api_server_time}" ]; then
    skew=$((now - api_server_time))
    if [ "${skew}" -lt 0 ]; then
      skew=$((0 - skew))
    fi
    if [ "${skew}" -gt "${maximum_clock_skew}" ]; then
      signed_request "${key_file}" "${app_id}" "${path}" "${api_server_time}"
    fi
  fi
}

permission_differences() {
  printf '%s' "$2" | jq -r --arg expected "$1" --arg ceiling "${3:-$1}" '
    def rank: {"read": 1, "write": 2, "admin": 3}[.] // 0;
    def levels: split(" ") | map(split(":") | {key: .[0], value: .[1]}) | from_entries;
    def clean: tostring | explode | map(select(. > 31 and . != 127)) | implode;
    ($expected | levels) as $want
    | ($ceiling | levels) as $most
    | (.permissions // {}) as $have
    | ([$want | to_entries[] | select((($have[.key] // "none") | rank) < (.value | rank)) | "\(.key | clean):\(.value | clean) missing"]
      + [$have | to_entries[] | select((($most[.key] // "none") | rank) < (.value | rank)) | "\(.key | clean):\(.value | clean) extra"])[]'
}

state_ready() { [ -f "${state_file}" ] && jq -e . "${state_file}" >/dev/null 2>&1; }

state_top() { jq -r --arg field "$1" '.[$field] // empty' "${state_file}"; }

state_role() { jq -r --arg role "$1" --arg field "$2" '.[$role][$field] // empty' "${state_file}"; }

begin_state_write() {
  state_temporary="$(mktemp "${folder}/.github-apps.XXXXXX")" || finish "NOT_SAVED" 5
}

commit_state_write() {
  mv -f -- "${state_temporary}" "${state_file}" || finish "NOT_SAVED" 5
  state_temporary=""
}

create_state() {
  local organization_id="$1"
  begin_state_write
  jq -nc --arg organization "${organization}" --argjson organization_id "${organization_id}" --arg deployment "${deployment}" \
    '{organization: $organization, organization_id: $organization_id, deployment: $deployment,
      metadata: {app_id: null, slug: null, installation_id: null}, content: {app_id: null, slug: null, installation_id: null}}' \
    >"${state_temporary}" || finish "NOT_SAVED" 5
  commit_state_write
}

save_app() {
  begin_state_write
  jq -c --arg role "${role}" --arg app_id "$1" --arg slug "$2" --argjson organization_id "$3" \
    '.[$role].app_id = $app_id | .[$role].slug = $slug | .organization_id = (.organization_id // $organization_id)' \
    "${state_file}" >"${state_temporary}" || finish "NOT_SAVED" 5
  commit_state_write
}

fetch_organization_id() {
  public_request "/orgs/${organization}"
  case "${api_status}" in
    200)
      fetched_organization_id="$(printf '%s' "${api_body}" | jq -r 'select(.type == "Organization") | .id // empty')"
      case "${fetched_organization_id}" in
        '' | *[!0-9]*) finish "NO_ORGANIZATION" 1 ;;
      esac
      ;;
    404) finish "NO_ORGANIZATION" 1 ;;
    403 | 429) fetched_organization_id="null" ;;
    *) finish "GITHUB_BUSY" 4 ;;
  esac
}

load_or_create_state() {
  if [ -e "${state_file}" ]; then
    state_ready || finish "FILE_EXISTS" 5
    if ! same_login "$(state_top organization)" "${organization}" || [ "$(state_top deployment)" != "${deployment}" ]; then
      say "OTHER_SETUP"
      say "ORGANIZATION $(sanitize "$(state_top organization)")"
      finish "DEPLOYMENT $(sanitize "$(state_top deployment)")" 2
    fi
    return 0
  fi
  fetch_organization_id
  create_state "${fetched_organization_id}"
}

show_app_page() {
  local slug app_name differences
  slug="$(printf '%s' "${api_body}" | jq -r '.slug // empty')"
  app_name="$(sanitize "$(printf '%s' "${api_body}" | jq -r '.name // empty')")"
  valid_slug "${slug}" || finish "GITHUB_BUSY" 4
  set_permissions "${role}"
  differences="$(permission_differences "${permission_list}" "${api_body}" "${ceiling_list}")"
  if [ -n "${differences}" ]; then
    say "PERMISSIONS"
    say "$(sanitize_lines "${differences}")"
    say "NAME ${app_name}"
    open_link "https://github.com/organizations/${organization}/settings/apps/${slug}/permissions"
    exit 1
  fi
  say "INSTALL"
  say "NAME ${app_name}"
  open_link "https://github.com/apps/${slug}/installations/new"
  exit 0
}

show_held_key() {
  local app_id
  app_id="$(state_role "${role}" app_id)"
  [ -n "${app_id}" ] || finish "FILE_EXISTS" 5
  request_app "${key_target}" "${app_id}"
  case "${api_status}" in
    200) ;;
    401 | unsigned) finish "KEY_MISMATCH" 1 ;;
    404) finish "NO_APP" 1 ;;
    *) finish "GITHUB_BUSY" 4 ;;
  esac
  show_app_page
}

command_open() {
  local argument new=0
  [ "$#" -ge 3 ] || usage
  role="$1"
  organization="$2"
  deployment="$3"
  shift 3
  for argument in "$@"; do
    case "${argument}" in
      --new) new=1 ;;
      *) usage ;;
    esac
  done
  validate_role
  case "${deployment}" in
    cloud | on-prem) ;;
    *) usage ;;
  esac
  if ! [[ ${organization} =~ ${login_pattern} ]]; then
    finish "NOT_A_NAME" 2
  fi
  require_tools
  prepare_folder
  load_or_create_state
  set_role_paths
  if [ "${new}" -eq 1 ]; then
    if [ -e "${key_target}" ] || [ -e "${json_target}" ]; then
      finish "FILE_EXISTS" 5
    fi
    rm -f -- "${marker_file}"
  fi
  if [ -e "${json_target}" ]; then
    finish "READY" 0
  fi
  if [ -e "${key_target}" ]; then
    show_held_key
  fi
  if [ -e "${marker_file}" ]; then
    say "APP_LIST"
    say "NAME $(app_name)"
    open_link "https://github.com/organizations/${organization}/settings/apps"
    exit 0
  fi
  create_marker
  say "FORM"
  say "NAME $(app_name)"
  open_link "$(form_link)"
  exit 0
}

windows_downloads_folder() {
  local windows_folder
  windows_folder="$(powershell.exe -NoProfile -Command "(New-Object -ComObject Shell.Application).NameSpace('shell:Downloads').Self.Path")" ||
    return 1
  windows_folder="${windows_folder%%$'\r'*}"
  [ -n "${windows_folder}" ] || return 1
  downloads="$(wslpath -u "${windows_folder}")" || return 1
  [ -n "${downloads}" ]
}

find_downloads_folder() {
  downloads=""
  case "$(uname -s)" in
    Linux)
      if running_in_wsl && have powershell.exe && have wslpath; then
        windows_downloads_folder || downloads=""
      elif have xdg-user-dir; then
        downloads="$(xdg-user-dir DOWNLOAD)" || downloads=""
        [ "${downloads}" != "${HOME}" ] || downloads=""
      fi
      ;;
  esac
  [ -n "${downloads}" ] || downloads="${HOME}/Downloads"
}

consider_file() {
  local path="$1" check_age="$2" size first_line=""
  [ "${candidate_count}" -lt "${maximum_candidates}" ] || return 1
  [ -f "${path}" ] && [ ! -L "${path}" ] || return 1
  size="$(wc -c <"${path}")" || return 1
  size="${size//[[:space:]]/}"
  case "${size}" in
    '' | *[!0-9]*) return 1 ;;
  esac
  [ "${size}" -le "${maximum_key_bytes}" ] || return 1
  IFS= read -r first_line <"${path}" || [ -n "${first_line}" ] || return 1
  first_line="${first_line%$'\r'}"
  [ "${first_line}" = "${key_first_line}" ] || return 1
  if [ "${check_age}" -eq 1 ] && ! [ "${path}" -nt "${marker_file}" ]; then
    return 1
  fi
  candidates="${candidates}${path}"$'\n'
  candidate_count=$((candidate_count + 1))
}

scan_folder() {
  local directory="${1%/}" names name
  searched_folders="${searched_folders}${directory}"$'\n'
  [ -d "${directory}" ] || return 0
  names="$(ls -1t -- "${directory}")" || {
    blocked_folder="${directory}"
    return 0
  }
  while IFS= read -r name; do
    case "${name}" in
      github_*_app*.pem) continue ;;
      *.pem) consider_file "${directory}/${name}" 1 ;;
    esac
  done <<<"${names}"
}

collect_candidates() {
  case "$1" in
    --file)
      consider_file "$2" 0
      searched_folders="${2%/*}"$'\n'
      ;;
    --folder) scan_folder "$2" ;;
    *)
      scan_folder "${folder}"
      find_downloads_folder
      scan_folder "${downloads}"
      ;;
  esac
}

prove_candidate() {
  local candidate="$1" app_id="$2" answered_id
  proof="wrong"
  key_copy="$(mktemp "${folder}/.github-key.XXXXXX")" || finish "NOT_SAVED" 5
  if cp -- "${candidate}" "${key_copy}"; then
    request_app "${key_copy}" "${app_id}"
    case "${api_status}" in
      200)
        answered_id="$(printf '%s' "${api_body}" | jq -r '.id // empty')"
        if [ "${answered_id}" = "${app_id}" ]; then
          proof="proven"
        fi
        ;;
      404) proof="no_app" ;;
      401 | unsigned) ;;
      *) proof="busy" ;;
    esac
  fi
  if [ "${proof}" != proven ]; then
    rm -f -- "${key_copy}"
    key_copy=""
  fi
}

report_extra_keys() {
  local app_id="$1" other
  while IFS= read -r other; do
    [ -n "${other}" ] || continue
    case $'\n'"${tried_candidates}" in
      *$'\n'"${other}"$'\n'*) continue ;;
    esac
    prove_candidate "${other}" "${app_id}"
    if [ "${proof}" = proven ]; then
      rm -f -- "${key_copy}"
      key_copy=""
      say "EXTRA_KEYS ${other%/*}"
      return 0
    fi
  done <<<"${candidates}"
}

check_owner() {
  local owner_login owner_id known_id
  owner_login="$(printf '%s' "${api_body}" | jq -r '.owner.login // empty')"
  owner_id="$(printf '%s' "${api_body}" | jq -r '.owner.id // empty')"
  known_id="$(state_top organization_id)"
  if [ -z "${owner_login}" ] || ! same_login "${owner_login}" "${organization}" ||
    { [ -n "${known_id}" ] && [ "${known_id}" != "${owner_id}" ]; }; then
    say "WRONG_OWNER"
    finish "OWNER $(sanitize "${owner_login}")" 1
  fi
  case "${owner_id}" in
    '' | *[!0-9]*) owner_id="null" ;;
  esac
  organization_id_from_owner="${owner_id}"
}

check_role() {
  local own_differences other_differences
  set_permissions "${role}"
  own_differences="$(permission_differences "${permission_list}" "${api_body}" "${ceiling_list}")"
  set_permissions "$(other_role)"
  other_differences="$(permission_differences "${permission_list}" "${api_body}" "${ceiling_list}")"
  set_permissions "${role}"
  if [ -n "${own_differences}" ] && [ -z "${other_differences}" ]; then
    say "SWAPPED"
    finish "NAME $(app_name)" 1
  fi
}

adopt_held_key() {
  local app_id="$1"
  request_app "${key_target}" "${app_id}"
  case "${api_status}" in
    200) ;;
    401 | unsigned) finish "FILE_EXISTS" 5 ;;
    404) finish "NO_APP" 1 ;;
    *) finish "GITHUB_BUSY" 4 ;;
  esac
  [ "$(printf '%s' "${api_body}" | jq -r '.id // empty')" = "${app_id}" ] || finish "FILE_EXISTS" 5
  check_owner
  check_role
  save_app "${app_id}" "$(printf '%s' "${api_body}" | jq -r '.slug // empty')" "${organization_id_from_owner}"
}

app_slug() {
  printf '%s' "$(app_name)" | tr 'A-Z' 'a-z' | tr -c 'a-z0-9\n' '-'
}

find_app_id() {
  local slug
  slug="$(app_slug)"
  valid_slug "${slug}" || finish "NO_APP" 1
  public_request "/apps/${slug}"
  case "${api_status}" in
    200) ;;
    404) finish "NO_APP" 1 ;;
    *) finish "GITHUB_BUSY" 4 ;;
  esac
  [ "$(printf '%s' "${api_body}" | jq -r '.slug // empty')" = "${slug}" ] || finish "NO_APP" 1
  app_id="$(printf '%s' "${api_body}" | jq -r '.id // empty')"
  case "${app_id}" in
    '' | *[!0-9]* | ????????????????*) finish "NO_APP" 1 ;;
  esac
}

command_key() {
  local app_id="" source_mode="" source_value="" held_id candidate_dir saved_body
  [ "$#" -ge 1 ] || usage
  role="$1"
  shift
  case "${1:-}" in
    '' | --*) ;;
    *)
      app_id="$1"
      shift
      ;;
  esac
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --folder | --file)
        [ "$#" -ge 2 ] && [ -z "${source_mode}" ] || usage
        source_mode="$1"
        source_value="$2"
        shift 2
        ;;
      *) usage ;;
    esac
  done
  validate_role
  if [ -n "${app_id}" ]; then
    case "${app_id}" in
      *[!0-9]* | ????????????????*) finish "NOT_AN_APP_ID" 2 ;;
    esac
  fi
  case "${source_value}" in
    "~/"*) source_value="${HOME}/${source_value#\~/}" ;;
  esac
  require_tools
  state_ready || finish "NOT_OPENED" 2
  organization="$(state_top organization)"
  deployment="$(state_top deployment)"
  set_role_paths
  prepare_folder
  [ -n "${app_id}" ] || find_app_id
  held_id="$(state_role "$(other_role)" app_id)"
  if [ -n "${held_id}" ] && [ "${held_id}" = "${app_id}" ]; then
    say "SAME_APP"
    finish "NAME $(app_name)" 1
  fi
  if [ -e "${json_target}" ]; then
    finish "FILE_EXISTS" 5
  fi
  if [ -e "${key_target}" ]; then
    held_id="$(state_role "${role}" app_id)"
    if [ -z "${held_id}" ]; then
      adopt_held_key "${app_id}"
    elif [ "${held_id}" != "${app_id}" ]; then
      finish "FILE_EXISTS" 5
    fi
    show_held_key
  fi
  if [ -z "${source_mode}" ] && [ ! -e "${marker_file}" ]; then
    finish "NOT_OPENED" 2
  fi
  collect_candidates "${source_mode}" "${source_value}"
  while IFS= read -r chosen_candidate; do
    [ -n "${chosen_candidate}" ] || continue
    tried_candidates="${tried_candidates}${chosen_candidate}"$'\n'
    prove_candidate "${chosen_candidate}" "${app_id}"
    case "${proof}" in
      proven) break ;;
      no_app) finish "NO_APP" 1 ;;
      busy) finish "GITHUB_BUSY" 4 ;;
    esac
    chosen_candidate=""
  done <<<"${candidates}"
  if [ -z "${chosen_candidate}" ]; then
    if [ -n "${blocked_folder}" ]; then
      say "FOLDER_BLOCKED"
      finish "FOLDER ${blocked_folder}" 1
    fi
    if [ "${candidate_count}" -gt 0 ]; then
      finish "KEY_MISMATCH" 1
    fi
    say "NO_KEY"
    while IFS= read -r candidate_dir; do
      [ -z "${candidate_dir}" ] || say "FOLDER ${candidate_dir}"
    done <<<"${searched_folders}"
    exit 1
  fi
  check_owner
  check_role
  if ! ln "${key_copy}" "${key_target}"; then
    if [ -e "${key_target}" ]; then
      finish "FILE_EXISTS" 5
    fi
    finish "NOT_SAVED" 5
  fi
  rm -f -- "${key_copy}"
  key_copy=""
  rm -f -- "${chosen_candidate}"
  save_app "${app_id}" "$(printf '%s' "${api_body}" | jq -r '.slug // empty')" "${organization_id_from_owner}"
  say "KEY_SAVED"
  say "FOLDER ${chosen_candidate%/*}"
  saved_body="${api_body}"
  report_extra_keys "${app_id}"
  api_body="${saved_body}"
  show_app_page
}

save_installation() {
  begin_state_write
  jq -c --arg role "${role}" --arg installation_id "$1" '.[$role].installation_id = $installation_id' \
    "${state_file}" >"${state_temporary}" || finish "NOT_SAVED" 5
  commit_state_write
}

installation_filter='def mine: select(((.account.id | tostring) == $id) or ($id == "" and ((.account.login // "") | ascii_downcase) == $login));'

installation_html_link() {
  local link="$1"
  case "${link}" in
    https://github.com/*[!A-Za-z0-9/_.-]* | https://github.com/) ;;
    https://github.com/*)
      printf '%s' "${link}"
      return 0
      ;;
  esac
  printf 'https://github.com/organizations/%s/settings/installations/%s' "${organization}" "${wait_installation_id}"
}

evaluate_installations() {
  local app_id="$1" known_id login mine others suspended selection differences app_differences app_slug
  wait_word=""
  wait_details=""
  wait_link=""
  wait_installation_id=""
  request_signed "${key_target}" "${app_id}" "/app/installations?per_page=100"
  case "${api_status}" in
    200) ;;
    401 | unsigned)
      wait_word="KEY_MISMATCH"
      return 0
      ;;
    404)
      wait_word="NO_APP"
      return 0
      ;;
    *)
      wait_word="BUSY"
      return 0
      ;;
  esac
  installations_body="${api_body}"
  if ! printf '%s' "${installations_body}" | jq -e 'type == "array"' >/dev/null 2>&1; then
    wait_word="BUSY"
    return 0
  fi
  known_id="$(state_top organization_id)"
  login="$(lower_case "${organization}")"
  mine="$(printf '%s' "${installations_body}" | jq -c --arg id "${known_id}" --arg login "${login}" "${installation_filter} [.[] | mine] | .[0] // empty")"
  others="$(printf '%s' "${installations_body}" | jq -r --arg id "${known_id}" --arg login "${login}" "${installation_filter} length - ([.[] | mine] | length)")"
  if [ -z "${mine}" ]; then
    if [ "${others}" -gt 0 ]; then
      wait_word="INSTALLED_ELSEWHERE"
    else
      wait_word="NONE"
    fi
    return 0
  fi
  wait_installation_id="$(printf '%s' "${mine}" | jq -r '.id // empty')"
  case "${wait_installation_id}" in
    '' | *[!0-9]*)
      wait_word="BUSY"
      return 0
      ;;
  esac
  wait_link="$(installation_html_link "$(printf '%s' "${mine}" | jq -r '.html_url // empty')")"
  suspended="$(printf '%s' "${mine}" | jq -r 'if .suspended_at then "yes" else "no" end')"
  selection="$(printf '%s' "${mine}" | jq -r '.repository_selection // empty')"
  if [ "${suspended}" = yes ]; then
    wait_word="SUSPENDED"
    return 0
  fi
  if [ "${selection}" != all ]; then
    wait_word="SELECTED_REPOSITORIES"
    return 0
  fi
  set_permissions "${role}"
  differences="$(permission_differences "${permission_list}" "${mine}" "${ceiling_list}")"
  if [ -n "${differences}" ]; then
    request_app "${key_target}" "${app_id}"
    if [ "${api_status}" != 200 ]; then
      wait_word="BUSY"
      return 0
    fi
    app_differences="$(permission_differences "${permission_list}" "${api_body}" "${ceiling_list}")"
    if [ -n "${app_differences}" ]; then
      app_slug="$(printf '%s' "${api_body}" | jq -r '.slug // empty')"
      if ! valid_slug "${app_slug}"; then
        wait_word="BUSY"
        return 0
      fi
      wait_word="PERMISSIONS"
      wait_details="$(sanitize_lines "${app_differences}")"
      wait_link="https://github.com/organizations/${organization}/settings/apps/${app_slug}/permissions"
    else
      wait_word="ACCEPT_PERMISSIONS"
      wait_details="$(sanitize_lines "${differences}")"
    fi
    return 0
  fi
  if [ "${others}" -gt 0 ]; then
    wait_word="INSTALLED_ELSEWHERE"
    return 0
  fi
  wait_word="READY"
}

report_wait_problem() {
  say "${wait_word}"
  [ -z "${wait_details}" ] || say "${wait_details}"
  case "${wait_word}" in
    INSTALLED_ELSEWHERE) ;;
    *) [ -z "${wait_link}" ] || open_link "${wait_link}" ;;
  esac
  exit 1
}

write_credential() {
  local app_id="$1"
  key_copy="$(mktemp "${folder}/.github-credential.XXXXXX")" || finish "NOT_SAVED" 5
  jq -cn --arg app_id "${app_id}" --arg installation_id "${wait_installation_id}" --rawfile private_key "${key_target}" \
    '{app_id: $app_id, installation_id: $installation_id, private_key: $private_key}' >"${key_copy}" || finish "NOT_SAVED" 5
  jq -e --rawfile private_key "${key_target}" '.private_key == $private_key' "${key_copy}" >/dev/null 2>&1 || finish "NOT_SAVED" 5
  if ! ln "${key_copy}" "${json_target}"; then
    if [ -e "${json_target}" ]; then
      finish "FILE_EXISTS" 5
    fi
    finish "NOT_SAVED" 5
  fi
  rm -f -- "${key_copy}"
  key_copy=""
  save_installation "${wait_installation_id}"
  remove_key_held_in_credential
}

remove_key_held_in_credential() {
  [ -e "${key_target}" ] || return 0
  if jq -e --rawfile private_key "${key_target}" '.private_key == $private_key' "${json_target}" >/dev/null 2>&1; then
    rm -f -- "${key_target}"
  fi
}

command_wait() {
  local after_word="" app_id checks=0
  [ "$#" -ge 1 ] || usage
  role="$1"
  shift
  case "$#" in
    0) ;;
    2)
      [ "$1" = "--after" ] || usage
      after_word="$2"
      case "${after_word}" in
        SELECTED_REPOSITORIES | ACCEPT_PERMISSIONS | SUSPENDED | PERMISSIONS | INSTALLED_ELSEWHERE) ;;
        *) usage ;;
      esac
      ;;
    *) usage ;;
  esac
  validate_role
  require_tools
  state_ready || finish "NOT_OPENED" 2
  organization="$(state_top organization)"
  deployment="$(state_top deployment)"
  set_role_paths
  prepare_folder
  if [ -e "${json_target}" ]; then
    remove_key_held_in_credential
    finish "READY" 0
  fi
  app_id="$(state_role "${role}" app_id)"
  if [ -z "${app_id}" ] || [ ! -e "${key_target}" ]; then
    finish "NO_KEY" 1
  fi
  while :; do
    evaluate_installations "${app_id}"
    case "${wait_word}" in
      KEY_MISMATCH) finish "KEY_MISMATCH" 1 ;;
      NO_APP) finish "NO_APP" 1 ;;
      READY)
        write_credential "${app_id}"
        finish "READY" 0
        ;;
      NONE | BUSY) ;;
      "${after_word}") ;;
      *) report_wait_problem ;;
    esac
    checks=$((checks + 1))
    [ "${checks}" -lt "${maximum_checks}" ] || break
    sleep "${seconds_between_checks}"
  done
  if [ "${wait_word}" = BUSY ]; then
    finish "GITHUB_BUSY" 4
  fi
  finish "WAITING" 3
}

role_state_word() {
  if [ -e "${folder}/${1}.json" ]; then
    printf 'READY'
  elif [ -e "${folder}/${1}.pem" ]; then
    printf 'KEY'
  elif [ -e "${folder}/.github-${role}-opened" ]; then
    printf 'OPENED'
  else
    printf 'NONE'
  fi
}

command_status() {
  local stem state_word app_id slug installation_id
  [ "$#" -eq 0 ] || usage
  have jq || finish "NO_TOOL jq" 5
  if ! state_ready; then
    say "metadata NONE"
    finish "content NONE" 0
  fi
  organization="$(state_top organization)"
  deployment="$(state_top deployment)"
  say "ORGANIZATION $(sanitize "${organization}")"
  say "DEPLOYMENT $(sanitize "${deployment}")"
  for role in metadata content; do
    set_role_paths
    stem="${key_target##*/}"
    stem="${stem%.pem}"
    state_word="$(role_state_word "${stem}")"
    app_id="$(sanitize "$(state_role "${role}" app_id)")"
    slug="$(sanitize "$(state_role "${role}" slug)")"
    installation_id="$(sanitize "$(state_role "${role}" installation_id)")"
    say "${role} ${state_word} app_id=${app_id} slug=${slug} installation_id=${installation_id} file=${stem}.json"
  done
  exit 0
}

command_delete() {
  local stem extension path removed="" name
  [ "$#" -eq 0 ] || usage
  for stem in github_metadata_app github_content_app github_content_app_cluster_only; do
    for extension in pem json; do
      path="${folder}/${stem}.${extension}"
      if [ -e "${path}" ] || [ -L "${path}" ]; then
        rm -f -- "${path}" || finish "NOT_DELETED ${stem}.${extension}" 5
        removed="${removed}${stem}.${extension}"$'\n'
      fi
    done
  done
  for name in github-apps.json .github-metadata-opened .github-content-opened; do
    path="${folder}/${name}"
    if [ -e "${path}" ] || [ -L "${path}" ]; then
      rm -f -- "${path}" || finish "NOT_DELETED ${name}" 5
      removed="${removed}${name}"$'\n'
    fi
  done
  for path in "${folder}"/.github-key.* "${folder}"/.github-headers.* "${folder}"/.github-apps.* "${folder}"/.github-credential.*; do
    if [ -f "${path}" ] && [ ! -L "${path}" ]; then
      rm -f -- "${path}" || finish "NOT_DELETED ${path##*/}" 5
      removed="${removed}${path##*/}"$'\n'
    fi
  done
  say "DELETED"
  [ -z "${removed}" ] || printf '%s' "${removed}"
  exit 0
}

[ "$#" -ge 1 ] || usage
command_name="$1"
shift
case "${command_name}" in
  open) command_open "$@" ;;
  key) command_key "$@" ;;
  wait) command_wait "$@" ;;
  status) command_status "$@" ;;
  delete) command_delete "$@" ;;
  *) usage ;;
esac
