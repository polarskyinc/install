#!/usr/bin/env bash
# Google Cloud targets for check-cloud-access.sh: gke checks the cluster project as the application default credentials, google-service-accounts the service account project as the gcloud account.

google_project_pattern='^[a-z][a-z0-9-]{4,28}[a-z0-9]$'
google_region_pattern='^[a-z]+-[a-z]+[0-9]+$'
google_zone_pattern='^[a-z]+-[a-z]+[0-9]+-[a-z]$'
google_zones_pattern='^\["[a-z0-9-]+"(,"[a-z0-9-]+")*\]$'
google_parent_pattern='^(folders|organizations)/[0-9]+$'
google_billing_pattern='^[0-9A-F]{6}-[0-9A-F]{6}-[0-9A-F]{6}$'
google_email_pattern='^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$'
google_account=""
google_project_status=""
google_batches=0
google_tab="$(printf '\t')"

google_policy_program='
def among($list): . as $item | $list | any(. == $item);
def rules: (.spec.rules // []);
def region_of: (capture("^(?<region>[a-z]+-[a-z]+[0-9]+)") | .region);
def location_names: [., "zones:" + ., "regions:" + ., "in:" + . + "-locations"] + (if region_of != . then ["in:" + region_of + "-locations"] else [] end);
def result($status; $words; $blocks): [$status, $words, $blocks] | @tsv;
if any(rules[]; .condition != null) then result("UNKNOWN"; "set with a condition the check cannot evaluate"; "no")
elif $evaluation == "enforced" then
  if any(rules[]; .enforce == true) then result("MISSING"; "enforced"; "yes") else result("ALLOWED"; "not enforced"; "no") end
elif $evaluation == "locations" then
  ([rules[].values.allowedValues[]?]) as $allowed
  | ([rules[].values.deniedValues[]?]) as $denied
  | if any(rules[]; .denyAll == true) then result("MISSING"; "denies every location"; "yes")
    elif any(rules[]; .allowAll == true) or (($allowed | length) == 0 and ($denied | length) == 0) then result("ALLOWED"; "allows every location"; "no")
    else
      [$locations[] | select(any(location_names[]; among($denied)))] as $blocked
      | [$locations[] | select(($allowed | length) > 0 and (any(location_names[]; among($allowed)) | not))] as $unsure
      | [$locations[] | location_names[]] as $names
      | [$denied[] | select(among($names) | not)] as $other_denied
      | if ($blocked | length) > 0 then result("MISSING"; "denies " + ($blocked | join(", ")); "yes")
        elif ($unsure | length) > 0 then result("UNKNOWN"; "allows only " + ($allowed | join(", ")) + ", and the check cannot tell whether that covers " + ($unsure | join(", ")); "no")
        elif ($other_denied | length) > 0 then result("UNKNOWN"; "denies " + ($other_denied | join(", ")) + ", and the check cannot tell whether that covers " + ($locations | join(", ")); "no")
        else result("ALLOWED"; "allows " + ($locations | join(", ")); "no")
        end
    end
elif $evaluation == "member_domains" then
  ([rules[].values.allowedValues[]?]) as $allowed
  | ([rules[].values.deniedValues[]?]) as $denied
  | if any(rules[]; .denyAll == true) then result("MISSING"; "allows no member domain"; "yes")
    elif $customer != "" and any($denied[]; . == $customer or . == "is:" + $customer) then result("MISSING"; "denies the members of the organization of the project (customer ID " + $customer + ")"; "yes")
    elif ($denied | length) > 0 then result("UNKNOWN"; "denies " + ($denied | join(", ")) + ", and the check cannot tell whether that covers the members of the organization of the project"; "no")
    elif any(rules[]; .allowAll == true) or ($allowed | length) == 0 then result("ALLOWED"; "allows every member domain"; "no")
    elif $customer != "" and any($allowed[]; . == $customer or . == "is:" + $customer) then result("ALLOWED"; "allows the members of the organization of the project (customer ID " + $customer + ")"; "no")
    else result("UNKNOWN"; "allows only " + ($allowed | join(", ")) + (if $customer == "" then ", and the check could not read the customer ID of the organization of the project" else ", which does not name the organization of the project (customer ID " + $customer + ")" end); "no")
    end
elif $evaluation == "allowed_members" then
  if (any(rules[]; .enforce == true) | not) then result("ALLOWED"; "not enforced"; "no")
  else
    [rules[] | select(.enforce == true) | .parameters // {}] as $parameters
    | ([$parameters[].allowedMemberSubjects[]?]) as $subjects
    | ([$parameters[].allowedPrincipalSets[]?]) as $sets
    | ([$ancestors[] | select(("//cloudresourcemanager.googleapis.com/" + .) | among($sets))] | first // "") as $ancestor
    | if $member != "" and ($member | among($subjects)) then result("ALLOWED"; "enforced, and it allows " + $member; "no")
      elif $ancestor != "" then result("ALLOWED"; "enforced, and it allows the members of " + $ancestor; "no")
      else result("UNKNOWN"; "enforced, and the check found neither " + (if $member == "" then "the member" else $member end) + " nor its folder or organization among the members it allows"; "yes")
      end
  end
else result("UNKNOWN"; "the check cannot read a policy of this kind"; "no")
end
'

google_check_value() {
  local target="$1" name="$2" pattern="$3" words="$4" required="$5" value
  value="${!name:-}"
  if [ -z "${value}" ]; then
    if [ "${required}" = required ]; then
      problem "${target}: ${name} is missing from values.env"
    fi
    return 0
  fi
  printf '%s' "${value}" | grep -Eq "${pattern}" || problem "${target}: ${name} must be ${words}, not ${value}"
}

google_token() {
  if [ "$1" = application_default ]; then
    gcloud auth application-default print-access-token </dev/null 2>/dev/null
  elif [ -n "${google_account}" ]; then
    gcloud auth print-access-token --account="${google_account}" </dev/null 2>/dev/null
  else
    gcloud auth print-access-token </dev/null 2>/dev/null
  fi
}

google_gcloud() {
  if [ -n "${google_account}" ]; then
    gcloud "$@" --account="${google_account}" --quiet </dev/null
  else
    gcloud "$@" --quiet </dev/null
  fi
}

google_request() {
  local identity="$1" url="$2" out="$3" body="${4:-}" code
  if [ -n "${body}" ]; then
    code="$(google_token "${identity}" | sed 's/^/Authorization: Bearer /' |
      curl -sS --max-time 60 -H @- -H 'Content-Type: application/json' --data-binary @"${body}" -o "${out}" -w '%{http_code}' "${url}" 2>"${out}.error")"
  else
    code="$(google_token "${identity}" | sed 's/^/Authorization: Bearer /' |
      curl -sS --max-time 60 -H @- -o "${out}" -w '%{http_code}' "${url}" 2>"${out}.error")"
  fi
  printf '%s' "${code:-000}"
}

google_answer_words() {
  local code="$1" out="$2" detail=""
  if [ "${code}" = 000 ]; then
    detail="$(sed -n 1p "${out}.error" 2>/dev/null | cut -c 1-160)"
    printf 'Google could not be reached%s' "${detail:+ (${detail})}"
    return 0
  fi
  if [ -s "${out}" ]; then
    detail="$(jq -r 'if (.error | type) == "object" then [.error.status, (.error.message // "" | split("\n")[0] | sub(" *Remediate access.*$"; "") | .[0:160])] | map(select(. != null and . != "")) | join(": ") | gsub("—"; "-") else "" end' "${out}" 2>/dev/null)"
  fi
  printf 'Google answered %s%s' "${code}" "${detail:+ (${detail})}"
}

google_gcloud_words() {
  local line
  line="$(sed -n 's/^ERROR: ([^)]*) //p' "$1" | sed -n 1p | sed 's/ *This command is authenticated as .*$//' | cut -c 1-200)"
  [ -n "${line}" ] || line="$(sed -n 1p "$1" | cut -c 1-200)"
  printf '%s' "${line:-gcloud failed without a message}"
}

google_ok_json() {
  [ "$1" = 200 ] && jq -e 'type == "object"' "$2" >/dev/null 2>&1
}

google_application_default_email() {
  google_token application_default | sed 's/^/access_token=/' |
    curl -sS --max-time 30 --data-binary @- https://oauth2.googleapis.com/tokeninfo 2>/dev/null |
    jq -r '.email // empty' 2>/dev/null
}

google_gcloud_email() {
  if [ -n "${google_account}" ]; then
    printf '%s' "${google_account}"
  else
    gcloud config get-value account --quiet 2>/dev/null
  fi
}

google_api_title() {
  case "$1" in
    compute.googleapis.com) printf 'Compute Engine API' ;;
    container.googleapis.com) printf 'Kubernetes Engine API' ;;
    iam.googleapis.com) printf 'IAM API' ;;
    cloudquotas.googleapis.com) printf 'Cloud Quotas API' ;;
    cloudbilling.googleapis.com) printf 'Cloud Billing API' ;;
    *) printf '%s API' "$1" ;;
  esac
}

google_state() {
  local value
  value="$(awk -F '\t' -v name="$1" '$1 == name {print $2; exit}' "${work}/${current_target}-$2" 2>/dev/null)"
  printf '%s' "${value:-unknown}"
}

google_enable_state() {
  if [ -f "${work}/${current_target}-enabler" ]; then
    cut -f1 "${work}/${current_target}-enabler"
  else
    google_state serviceusage.services.enable permissions
  fi
}

google_enabler() {
  [ ! -f "${work}/${current_target}-enabler" ] || cut -f2 "${work}/${current_target}-enabler"
}

google_test_enabler() {
  local project="$1" email="$2" result state
  result="$(google_test_one gcloud "https://cloudresourcemanager.googleapis.com/v1/projects/${project}:testIamPermissions" serviceusage.services.enable \
    "${work}/${current_target}-enable.json")"
  case "${result%%${google_tab}*}" in
    allowed) state=held ;;
    missing) state=missing ;;
    *) state=failed ;;
  esac
  printf '%s\t%s\n' "${state}" "${email}" >"${work}/${current_target}-enabler"
}

google_api_off_words() {
  local title
  title="$(google_api_title "$1")"
  if [ "$(google_enable_state)" = held ]; then
    printf 'the %s is off in project %s, so this cannot be read yet. The install turns it on, which is free, and then checks again' "${title}" "$2"
  else
    printf 'the %s is off in project %s, so this cannot be read until it is on' "${title}" "$2"
  fi
}

google_api_off_finding() {
  local api="$1" project="$2" kind="$3" subject="$4" suffix="${5:-}"
  if [ "$(google_enable_state)" = held ]; then
    waiting_finding "${api}" "${kind}" "${subject}" "$(google_api_off_words "${api}" "${project}")${suffix}"
  else
    finding UNKNOWN "${kind}" "" "${subject}" "$(google_api_off_words "${api}" "${project}")${suffix}"
  fi
}

google_test_permissions() {
  local identity="$1" url="$2" names="$3" held="$4" failed="$5" chunk code reason name
  : >"${held}"
  : >"${failed}"
  google_batches=$((google_batches + 1))
  split -l 100 "${names}" "${work}/batch-${google_batches}-"
  for chunk in "${work}/batch-${google_batches}-"*; do
    [ -s "${chunk}" ] || continue
    jq -Rn '{permissions: [inputs | select(length > 0)]}' <"${chunk}" >"${chunk}.body"
    code="$(google_request "${identity}" "${url}" "${chunk}.answer" "${chunk}.body")"
    if google_ok_json "${code}" "${chunk}.answer"; then
      jq -r '.permissions[]?' "${chunk}.answer" >>"${held}"
    else
      reason="$(google_answer_words "${code}" "${chunk}.answer")"
      while IFS= read -r name; do
        if [ -n "${name}" ]; then
          printf '%s\t%s\n' "${name}" "${reason}" >>"${failed}"
        fi
      done <"${chunk}"
    fi
  done
}

google_test_list() {
  local identity="$1" url="$2" list="$3" prefix="${work}/${current_target}"
  jq -r '.permissions[].name' "${list}" >"${prefix}-names"
  google_test_permissions "${identity}" "${url}" "${prefix}-names" "${prefix}-held" "${prefix}-failed"
}

google_permissions() {
  local where="$1" list="$2" who="$3" prefix="${work}/${current_target}"
  local held_count total missing_names cover state name failure ask_role reason data
  jq -r --rawfile held "${prefix}-held" --rawfile failed "${prefix}-failed" '
    ($held | split("\n") | map(select(length > 0))) as $held
    | ($failed | split("\n") | map(select(length > 0) | split("\t") | {key: .[0], value: .[1]}) | from_entries) as $failed
    | .permissions[]
    | [.name, (if (.name as $name | $held | any(. == $name)) then "held" elif $failed[.name] then "failed" else "missing" end)]
    | @tsv' "${list}" >"${prefix}-permissions"
  missing_names="$(jq -Rn --slurpfile list "${list}" --rawfile states "${prefix}-permissions" '
    ($states | split("\n") | map(select(length > 0) | split("\t") | {key: .[0], value: .[1]}) | from_entries) as $states
    | [$list[0].permissions[] | select(.purpose == "install" and $states[.name] == "missing") | .name]')"
  cover="$(role_cover "${list}" "${missing_names}" | jq -Rn '[inputs | select(length > 0)]')"
  held_count="$(jq -r --rawfile states "${prefix}-permissions" '
    ($states | split("\n") | map(select(length > 0) | split("\t") | {key: .[0], value: .[1]}) | from_entries) as $states
    | [.permissions[] | select(.purpose == "install" and $states[.name] == "held")] | length' "${list}")"
  total="$(jq '[.permissions[] | select(.purpose == "install")] | length' "${list}")"
  if [ "${held_count}" -eq "${total}" ]; then
    finding ALLOWED permissions "" "permissions on ${where}" "you hold all ${total} the install uses here"
  elif [ "${held_count}" -gt 0 ]; then
    finding ALLOWED permissions "" "permissions on ${where}" "you hold ${held_count} of the ${total} the install uses here; the others follow"
  fi
  jq -r --argjson cover "${cover}" --rawfile states "${prefix}-permissions" --rawfile failed "${prefix}-failed" '
    ($states | split("\n") | map(select(length > 0) | split("\t") | {key: .[0], value: .[1]}) | from_entries) as $states
    | ($failed | split("\n") | map(select(length > 0) | split("\t") | {key: .[0], value: .[1]}) | from_entries) as $failed
    | .permissions[]
    | select(.purpose == "install" and $states[.name] != "held")
    | [$states[.name], .name, ($failed[.name] // "-"),
       (.granted_by as $granted | ([$granted[] | select(. as $role | $cover | any(. == $role))] | first) // $granted[0])]
    | @tsv' "${list}" >"${prefix}-permission-lines"
  while IFS="${google_tab}" read -r state name failure ask_role; do
    data="$(jq -c --arg name "${name}" --arg where "${where}" '.permissions[] | select(.name == $name) | {name, where: $where, granted_by, reason}' "${list}")"
    reason="$(printf '%s' "${data}" | jq -r '.reason')"
    if [ "${state}" = missing ]; then
      finding MISSING permission "" "permission ${name} on ${where}" "${reason}" "grant ${who} ${ask_role} on ${where}" "${data}"
    else
      finding UNKNOWN permission "" "permission ${name} on ${where}" "${failure}, so the check could not tell whether it is held" "" "${data}"
    fi
  done <"${prefix}-permission-lines"
}

google_apis() {
  local project="$1" list="$2" prefix="${work}/${current_target}" api reason enable enabler code out
  local may="you may turn it on" unsure="the Google account may turn it on" may_not="you may not turn on APIs in this project" ask=""
  enable="$(google_enable_state)"
  enabler="$(google_enabler)"
  if [ -n "${enabler}" ]; then
    may="the gcloud account ${enabler}, which the install turns on APIs with, may turn it on"
    unsure="the gcloud account ${enabler}, which the install turns on APIs with, may turn it on"
    may_not="the gcloud account ${enabler}, which the install turns on APIs with, may not turn on APIs in this project"
    ask=", since the gcloud account ${enabler}, which the install turns on APIs with, may not"
  fi
  : >"${prefix}-api-states"
  jq -r '.apis[] | [.name, .reason] | @tsv' "${list}" >"${prefix}-api-lines"
  while IFS="${google_tab}" read -r api reason; do
    out="${prefix}-api-${api}.json"
    code="$(google_request gcloud "https://serviceusage.googleapis.com/v1/projects/${project}/services/${api}" "${out}")"
    if ! google_ok_json "${code}" "${out}"; then
      printf '%s\tunknown\n' "${api}" >>"${prefix}-api-states"
      finding UNKNOWN api "" "API ${api} in project ${project}" "the check could not read whether it is on: $(google_answer_words "${code}" "${out}")"
    elif [ "$(jq -r '.state // empty' "${out}")" = ENABLED ]; then
      printf '%s\ton\n' "${api}" >>"${prefix}-api-states"
      finding ALLOWED api "" "API ${api} in project ${project}" "on"
    else
      printf '%s\toff\n' "${api}" >>"${prefix}-api-states"
      case "${enable}" in
        held) finding ALLOWED api "" "API ${api} in project ${project}" "off now; ${may}, and the install does so when it needs it" ;;
        failed) finding UNKNOWN api "" "API ${api} in project ${project}" "off now, and the check could not tell whether ${unsure}" ;;
        *) finding MISSING api "APIs and billing" "API ${api} in project ${project}" "off, and ${may_not}" "turn on ${api} in project ${project}${ask}. ${reason}" ;;
      esac
    fi
  done <"${prefix}-api-lines"
}

google_billing() {
  local project="$1" prefix="${work}/${current_target}" answer subject
  subject="billing of project ${project}"
  if answer="$(google_gcloud billing projects describe "${project}" --format='value(billingEnabled)' 2>"${prefix}-billing.error")"; then
    case "${answer}" in
      True) finding ALLOWED billing "" "${subject}" "a billing account is linked" ;;
      False) finding MISSING billing "APIs and billing" "${subject}" "no billing account is linked, and Google refuses to turn on Compute Engine and Kubernetes Engine without one" "link a billing account to project ${project}. A billing administrator does this in the Cloud Console, under Billing" ;;
      *) finding UNKNOWN billing "" "${subject}" "the check could not read whether a billing account is linked (gcloud answered ${answer:-nothing})" ;;
    esac
  elif [ "$(google_state cloudbilling.googleapis.com api-states)" = off ]; then
    google_api_off_finding cloudbilling.googleapis.com "${project}" billing "${subject}"
  else
    finding UNKNOWN billing "" "${subject}" "the check could not read whether a billing account is linked: $(google_gcloud_words "${prefix}-billing.error")"
  fi
}

google_quota_need_words() {
  if [ "${replicas}" -eq 1 ] && [ "$1" -gt 0 ]; then
    printf ' (with 1 replica of the inference model)'
  elif [ "${replicas}" -lt 3 ] && [ "$1" -gt 0 ]; then
    printf ' (with %s replicas of the inference model)' "${replicas}"
  fi
}

google_quota_needs() {
  if [ "$1" -eq 0 ]; then
    printf 'the install is not expected to use any of it'
  else
    printf 'the install needs %s%s' "$1" "$(google_quota_need_words "$2")"
  fi
}

google_quota_need_sentence() {
  if [ "$1" -eq 0 ]; then
    printf 'The install is not expected to use any of it'
  elif [ "$3" = free ]; then
    printf 'It needs at least %s free%s' "$1" "$(google_quota_need_words "$2")"
  else
    printf 'It needs to be at least %s%s' "$1" "$(google_quota_need_words "$2")"
  fi
}

google_regional_quota() {
  local project="$1" region="$2" metric="$3" need="$4" per="$5" region_read="$6" region_reason="$7" prefix="${work}/${current_target}"
  local subject line limit usage free at_least ok data
  subject="quota ${metric} in region ${region}"
  if [ "${region_read}" = off ]; then
    google_api_off_finding compute.googleapis.com "${project}" quota "${subject}" ". $(google_quota_need_sentence "${need}" "${per}" free)"
    return 0
  fi
  if [ "${region_read}" = no ]; then
    finding UNKNOWN quota "" "${subject}" "${region_reason}. $(google_quota_need_sentence "${need}" "${per}" free)"
    return 0
  fi
  line="$(jq -r --arg metric "${metric}" --argjson need "${need}" '
    [.quotas[] | select(.metric == $metric)] | first // empty
    | [(.limit | floor), (.usage | floor), ((.limit - .usage) | floor), ((.usage + $need) | ceil), (if .limit - .usage >= $need then "yes" else "no" end)]
    | @tsv' "${prefix}-region.json")"
  if [ -z "${line}" ]; then
    finding UNKNOWN quota "" "${subject}" "region ${region} reports no quota named ${metric}. $(google_quota_need_sentence "${need}" "${per}" free)"
    return 0
  fi
  IFS="${google_tab}" read -r limit usage free at_least ok <<EOF
${line}
EOF
  data="$(jq -cn --arg name "${metric}" --arg where "region ${region} of project ${project}" \
    --argjson limit "${limit}" --argjson usage "${usage}" --argjson at_least "${at_least}" \
    '{name: $name, where: $where, limit: $limit, usage: $usage, at_least: $at_least}')"
  if [ "${ok}" = yes ]; then
    finding ALLOWED quota "" "${subject}" "${free} free of ${limit}; $(google_quota_needs "${need}" "${per}")"
  else
    finding MISSING quota "" "${subject}" "${free} free of ${limit} (${usage} in use); $(google_quota_needs "${need}" "${per}")" \
      "raise quota ${metric} in region ${region} of project ${project} to at least ${at_least}" "${data}"
  fi
}

google_global_quota() {
  local project="$1" metric="$2" need="$3" per="$4" prefix="${work}/${current_target}"
  local subject quota_id out code limit ok reason data
  subject="quota ${metric} of project ${project}"
  quota_id="$(printf '%s' "${metric}" | tr '_' '-')-per-project"
  out="${prefix}-quota-${quota_id}.answer"
  code="$(google_request gcloud "https://cloudquotas.googleapis.com/v1/projects/${project}/locations/global/services/compute.googleapis.com/quotaInfos/${quota_id}" "${out}")"
  if google_ok_json "${code}" "${out}"; then
    limit="$(jq -r '[.dimensionsInfos[]? | select((.applicableLocations // []) | any(. == "global")) | .details.value | tonumber | floor] | first // empty' "${out}")"
    if [ -z "${limit}" ]; then
      finding UNKNOWN quota "" "${subject}" "the Cloud Quotas API reports no limit for it. $(google_quota_need_sentence "${need}" "${per}" limit)"
      return 0
    fi
    ok="$(jq -rn --argjson limit "${limit}" --argjson need "${need}" 'if $limit >= $need then "yes" else "no" end')"
    if [ "${ok}" = yes ]; then
      finding ALLOWED quota "" "${subject}" "the limit for all regions is ${limit}; $(google_quota_needs "${need}" "${per}"). Google reports this limit but not what is in use, so the check compares the limit alone"
    else
      data="$(jq -cn --arg name "${metric}" --arg where "all regions of project ${project}" --argjson limit "${limit}" --argjson at_least "${need}" \
        '{name: $name, where: $where, limit: $limit, usage: null, at_least: $at_least}')"
      finding MISSING quota "" "${subject}" "the limit for all regions is ${limit}; $(google_quota_needs "${need}" "${per}")" \
        "raise quota ${metric} of project ${project} to at least ${need}, plus what the project already uses in other regions" "${data}"
    fi
    return 0
  fi
  if [ "$(google_state cloudquotas.quotas.get permissions)" = missing ]; then
    reason="the Google account may not read quotas through the Cloud Quotas API (cloudquotas.quotas.get), so the check could not read it"
  elif jq -e '[.error.details[]?.reason] | any(. == "SERVICE_DISABLED")' "${out}" >/dev/null 2>&1; then
    google_api_off_finding cloudquotas.googleapis.com "${project}" quota "${subject}" ". $(google_quota_need_sentence "${need}" "${per}" limit)"
    return 0
  else
    reason="the check could not read it: $(google_answer_words "${code}" "${out}")"
  fi
  finding UNKNOWN quota "" "${subject}" "${reason}. $(google_quota_need_sentence "${need}" "${per}" limit)"
}

google_quotas() {
  local project="$1" region="$2" list="$3" prefix="${work}/${current_target}" region_read=yes region_reason="" metric scope need per
  if ! google_gcloud compute regions describe "${region}" --project="${project}" --format='json(quotas)' >"${prefix}-region.json" 2>"${prefix}-region.error" ||
    ! jq -e '.quotas | type == "array"' "${prefix}-region.json" >/dev/null 2>&1; then
    region_read=no
    if [ "$(google_state compute.googleapis.com api-states)" = off ]; then
      region_read=off
    elif [ "$(google_state compute.regions.get permissions)" = missing ]; then
      region_reason="the Google account may not read the quotas of region ${region} (compute.regions.get), so the check could not read it"
    else
      region_reason="the check could not read the quotas of region ${region}: $(google_gcloud_words "${prefix}-region.error")"
    fi
  fi
  jq -r --argjson replicas "${replicas}" '.quotas[] | [.metric, .scope, ([.needed - (3 - $replicas) * .per_inference_replica, 0] | max), .per_inference_replica] | @tsv' \
    "${list}" >"${prefix}-quota-lines"
  while IFS="${google_tab}" read -r metric scope need per; do
    if [ "${scope}" = region ]; then
      google_regional_quota "${project}" "${region}" "${metric}" "${need}" "${per}" "${region_read}" "${region_reason}"
    else
      google_global_quota "${project}" "${metric}" "${need}" "${per}"
    fi
  done <"${prefix}-quota-lines"
}

google_project_ancestors() {
  local project="$1" identity="$2" prefix="${work}/${current_target}" code
  printf '{}' >"${prefix}-ancestry.body"
  code="$(google_request "${identity}" "https://cloudresourcemanager.googleapis.com/v1/projects/${project}:getAncestry" "${prefix}-ancestry.json" "${prefix}-ancestry.body")"
  if google_ok_json "${code}" "${prefix}-ancestry.json"; then
    jq -c '[.ancestor[]?.resourceId | .type + "s/" + .id]' "${prefix}-ancestry.json"
  else
    jq -cn --arg project "projects/${project}" '[$project]'
  fi
}

google_parent_chain() {
  local resource="$1" prefix="${work}/${current_target}" chain="" depth=0 code
  while [ -n "${resource}" ] && [ "${depth}" -lt 12 ]; do
    chain="${chain} ${resource}"
    depth=$((depth + 1))
    case "${resource}" in
      folders/*)
        code="$(google_request gcloud "https://cloudresourcemanager.googleapis.com/v3/${resource}" "${prefix}-folder-${depth}.json")"
        if google_ok_json "${code}" "${prefix}-folder-${depth}.json"; then
          resource="$(jq -r '.parent // empty' "${prefix}-folder-${depth}.json")"
        else
          resource=""
        fi
        ;;
      *) resource="" ;;
    esac
  done
  printf '%s\n' ${chain} | jq -Rnc '[inputs | select(length > 0)]'
}

google_customer() {
  local ancestors="$1" list="$2" prefix="${work}/${current_target}" organization code
  jq -e '[.organization_policies[] | .evaluation] | any(. == "member_domains")' "${list}" >/dev/null || return 0
  organization="$(printf '%s' "${ancestors}" | jq -r '[.[] | select(startswith("organizations/"))] | first // empty')"
  [ -n "${organization}" ] || return 0
  code="$(google_request gcloud "https://cloudresourcemanager.googleapis.com/v3/${organization}" "${prefix}-organization.json")"
  if google_ok_json "${code}" "${prefix}-organization.json"; then
    jq -r '.directoryCustomerId // empty' "${prefix}-organization.json"
  fi
}

google_read_policy() {
  local resource="$1" constraint="$2" out="$3"
  google_request gcloud "https://orgpolicy.googleapis.com/v2/${resource}/policies/${constraint}:getEffectivePolicy" "${out}"
}

google_evaluate_policy() {
  jq -r --arg evaluation "$2" --argjson locations "$3" --arg member "$4" --argjson ancestors "$5" --arg customer "$6" \
    "${google_policy_program}" "$1"
}

google_policies() {
  local resource="$1" where="$2" list="$3" member="$4" ancestors="$5" customer="$6" locations="$7" prefix="${work}/${current_target}"
  local constraint evaluation blocks_when reason out code result status words blocks subject why
  jq -r '.organization_policies[] | [.constraint, .evaluation, .blocks_when, .reason] | @tsv' "${list}" >"${prefix}-policy-lines"
  while IFS="${google_tab}" read -r constraint evaluation blocks_when reason; do
    subject="organization policy ${constraint} on ${where}"
    out="${prefix}-policy-${constraint}.json"
    code="$(google_read_policy "${resource}" "${constraint}" "${out}")"
    if ! google_ok_json "${code}" "${out}"; then
      if [ "$(google_state orgpolicy.policy.get permissions)" = missing ]; then
        why="the Google account may not read organization policies (orgpolicy.policy.get), so the check could not read it"
      else
        why="the check could not read it: $(google_answer_words "${code}" "${out}")"
      fi
      finding UNKNOWN policy "" "${subject}" "${why}. It blocks the install when ${blocks_when}, so please confirm it does not"
      continue
    fi
    result="$(google_evaluate_policy "${out}" "${evaluation}" "${locations}" "${member}" "${ancestors}" "${customer}")"
    IFS="${google_tab}" read -r status words blocks <<EOF
${result}
EOF
    case "${status}" in
      ALLOWED) finding ALLOWED policy "" "${subject}" "${words}" ;;
      MISSING) finding MISSING policy "Organization policies" "${subject}" "${words}. ${reason}" \
        "change organization policy ${constraint} for ${where}, or make an exception there. ${reason}" ;;
      *) finding UNKNOWN policy "" "${subject}" "${words}. It blocks the install when ${blocks_when}, so please confirm it does not" ;;
    esac
  done <"${prefix}-policy-lines"
}

google_name() {
  local project="$1" kind="$2" name="$3" api="$4" match="$5" prefix="${work}/${current_target}" subject found=no
  shift 5
  subject="${kind} name ${name} in project ${project}"
  if ! google_gcloud "$@" >"${prefix}-name.out" 2>"${prefix}-name.error"; then
    if [ "$(google_state "${api}" api-states)" = off ]; then
      google_api_off_finding "${api}" "${project}" name "${subject}"
    else
      finding UNKNOWN name "" "${subject}" "the check could not list them: $(google_gcloud_words "${prefix}-name.error")"
    fi
    return 0
  fi
  if [ "${match}" = email ]; then
    grep -q "^${name}@" "${prefix}-name.out" && found=yes
  else
    grep -Fxq -- "${name}" "${prefix}-name.out" && found=yes
  fi
  if [ "${found}" = no ]; then
    finding ALLOWED name "" "${subject}" "free"
  elif grep -Fxq -- "${name}" "${prefix}-state-names"; then
    finding ALLOWED name "" "${subject}" "taken by this install itself, from an earlier run its recipe folder remembers"
  else
    finding MISSING name "Names the install creates" "${subject}" "a ${kind} with this name already exists, and this install did not create it" \
      "tell the person what the ${kind} ${name} in project ${project} is, and remove it if nothing needs it: the install cannot build over it"
  fi
}

google_names() {
  local project="$1" prefix="${work}/${current_target}"
  jq -r '[.resources[]?.instances[]?.attributes | (.name?, .account_id?) | strings] | .[]' \
    "${install_folder}/on-prem-infrastructure-gke/terraform.tfstate" >"${prefix}-state-names" 2>/dev/null || : >"${prefix}-state-names"
  google_name "${project}" cluster gke-polar-sky container.googleapis.com exact container clusters list --project="${project}" --format='value(name)'
  google_name "${project}" network vpc-gke-polar-sky compute.googleapis.com exact compute networks list --project="${project}" --format='value(name)'
  google_name "${project}" "service account" gke-polar-sky-node iam.googleapis.com email iam service-accounts list --project="${project}" --format='value(email)'
}

google_project_state() {
  local identity="$1" project="$2" prefix="${work}/${current_target}" code
  code="$(google_request "${identity}" "https://cloudresourcemanager.googleapis.com/v3/projects/${project}" "${prefix}-project.json")"
  case "${code}" in
    200)
      if [ "$(jq -r '.state // "ACTIVE"' "${prefix}-project.json" 2>/dev/null)" = ACTIVE ]; then
        printf 'exists'
      else
        printf 'deleting'
      fi
      ;;
    403 | 404) printf 'absent' ;;
    *) printf 'error\t%s' "$(google_answer_words "${code}" "${prefix}-project.json")" ;;
  esac
}

google_find_project() {
  local identity="$1" project="$2" list="$3"
  google_project_status="$(google_project_state "${identity}" "${project}")"
  google_test_list "${identity}" "https://cloudresourcemanager.googleapis.com/v1/projects/${project}:testIamPermissions" "${list}"
  if [ "${google_project_status}" != exists ] && [ -s "${work}/${current_target}-held" ]; then
    google_project_status=exists
  fi
}

google_install_roles() {
  jq -r '[.roles[] | select(.purpose == "install") | .name] | join(", ")' "$1"
}

google_unreadable_project() {
  local project="$1" list="$2" who="$3" state="$4"
  case "${state}" in
    deleting)
      finding MISSING project "Projects" "project ${project}" "it is marked for deletion" "restore project ${project}, or tell the person which project to use instead"
      ;;
    absent)
      finding UNKNOWN project "" "project ${project}" "it does not exist, or ${who} may not see it. If it exists, please grant ${who} these roles on it: $(google_install_roles "${list}"). If it is a new project, the check tests the right to create it once the install knows the folder or organization it goes in"
      ;;
    *)
      finding UNKNOWN project "" "project ${project}" "the check could not read it: ${state#*${google_tab}}"
      ;;
  esac
}

google_test_one() {
  local identity="$1" url="$2" permission="$3" out="$4" code
  printf '{"permissions":["%s"]}' "${permission}" >"${out}.body"
  code="$(google_request "${identity}" "${url}" "${out}" "${out}.body")"
  if ! google_ok_json "${code}" "${out}"; then
    printf 'unknown\t%s' "$(google_answer_words "${code}" "${out}")"
  elif jq -e --arg permission "${permission}" '(.permissions // []) | any(. == $permission)' "${out}" >/dev/null; then
    printf 'allowed'
  else
    printf 'missing'
  fi
}

google_bundle_quotas() {
  jq -r --argjson replicas "${replicas}" --arg region "$2" '
    [.quotas[] | {metric, scope, need: ([.needed - (3 - $replicas) * .per_inference_replica, 0] | max)} | select(.need > 0)] as $quotas
    | if ($quotas | length) == 0 then empty else
      "| Quota | Where | At least |", "| --- | --- | --- |",
      ($quotas[] | "| `\(.metric)` | \(if .scope == "region" then "region " + $region else "all regions" end) | \(.need) |")
    end' "$1"
}

google_bundle() {
  local project="$1" parent="$2" billing="$3" list="$4" who="$5" region="$6" create="$7" link="$8" owner="$9" builder="${10}" quotas
  quotas="$(google_bundle_quotas "${list}" "${region}")"
  {
    printf '## A new project: %s\n\n' "${project}"
    printf 'Project `%s` does not exist yet, and %s cannot set it up alone. Please do one of these.\n\n' "${project}" "${who}"
    if [ "${owner}" = blocked ]; then
      printf 'Only one way is offered: organization policy `iam.managed.allowedPolicyMembers` on `%s` may refuse the Owner role Google gives whoever creates a project, so %s would hold no rights in a project they create.\n\n' "${parent}" "${who}"
      printf '**Create it for them.**\n\n'
    else
      printf '**Let %s create it.**\n\n' "${who}"
      [ "${create}" = allowed ] || printf -- '- Grant `roles/resourcemanager.projectCreator` on `%s`.\n' "${parent}"
      if [ "${link}" != none ] && [ "${link}" != allowed ]; then
        if [ -n "${billing}" ]; then
          printf -- '- Grant `roles/billing.user` on billing account `%s`.\n' "${billing}"
        else
          printf -- '- Grant `roles/billing.user` on the billing account the project will use.\n'
        fi
      fi
      if [ -n "${quotas}" ]; then
        printf -- '- Once the project exists, make sure its quotas are at least those in the table below. A new project often starts with no L4 GPUs.\n'
      fi
      if [ "${builder}" = "${who}" ]; then
        printf '\nGoogle makes whoever creates a project its Owner, so %s then holds every right the install needs in it.' "${who}"
      else
        printf '\nGoogle makes whoever creates a project its Owner. The install builds the cluster as %s, its application default credentials, so %s then grants %s the roles listed under the second way.' "${builder}" "${who}" "${builder}"
      fi
      if [ "${owner}" = unknown ]; then
        printf ' This works only if organization policy `iam.managed.allowedPolicyMembers` on `%s` allows that Owner role; the check could not read it.' "${parent}"
      fi
      printf '\n\n**Or create it for them.**\n\n'
    fi
    printf -- '- Create project `%s` in `%s`.\n' "${project}" "${parent}"
    if [ "${link}" != none ]; then
      if [ -n "${billing}" ]; then
        printf -- '- Link billing account `%s` to it.\n' "${billing}"
      else
        printf -- '- Link a billing account to it.\n'
      fi
    fi
    printf -- '- Grant %s these roles on it:\n' "${builder}"
    jq -r '.roles[] | select(.purpose == "install") | "  - `\(.name)`: \(.reason)"' "${list}"
    if [ -n "${quotas}" ]; then
      printf -- '- Make sure its quotas are at least those in the table below.\n\n%s\n' "${quotas}"
    fi
  } | request_section "40-${current_target}-new-project"
}

google_new_project() {
  local project="$1" parent="$2" billing="$3" billing_needed="$4" list="$5" who="$6" identity="$7" creator="$8" member="$9"
  local region="${10}" locations="${11}" builder="${12:-$6}" prefix="${work}/${current_target}" chain customer result create link=none owner=no
  local status words blocks code
  context where "New project goes in" "${parent}"
  [ -z "${billing}" ] || context where "Billing account" "${billing}"
  chain="$(google_parent_chain "${parent}")"
  result="$(google_test_one "${identity}" "https://cloudresourcemanager.googleapis.com/v3/${parent}:testIamPermissions" resourcemanager.projects.create "${prefix}-create.json")"
  create="${result%%${google_tab}*}"
  case "${create}" in
    allowed) finding ALLOWED new_project "" "create project ${project} in ${parent}" "you may create projects there" ;;
    missing) finding MISSING new_project "" "create project ${project} in ${parent}" "you may not create projects there" \
      "grant ${who} roles/resourcemanager.projectCreator on ${parent}, or create the project for them (see the new project section)" ;;
    *) finding UNKNOWN new_project "" "create project ${project} in ${parent}" "the check could not tell whether the Google account may create projects there: ${result#*${google_tab}}" ;;
  esac
  if [ "${billing_needed}" = yes ]; then
    if [ -z "${billing}" ]; then
      link=unknown
      finding UNKNOWN new_project "" "link a billing account to project ${project}" "no billing account was chosen yet, so the check could not test whether the Google account may link one"
    else
      result="$(google_test_one "${identity}" "https://cloudbilling.googleapis.com/v1/billingAccounts/${billing}:testIamPermissions" billing.resourceAssociations.create "${prefix}-billing-link.json")"
      link="${result%%${google_tab}*}"
      case "${link}" in
        allowed) finding ALLOWED new_project "" "link billing account ${billing} to project ${project}" "you may link it" ;;
        missing) finding MISSING new_project "" "link billing account ${billing} to project ${project}" "you may not link projects to it" \
          "grant ${who} roles/billing.user on billing account ${billing}, or link it for them (see the new project section)" ;;
        *) finding UNKNOWN new_project "" "link billing account ${billing} to project ${project}" "the check could not tell whether the Google account may link it: ${result#*${google_tab}}" ;;
      esac
    fi
  fi
  code="$(google_read_policy "${parent}" iam.managed.allowedPolicyMembers "${prefix}-owner-policy.json")"
  if google_ok_json "${code}" "${prefix}-owner-policy.json"; then
    result="$(google_evaluate_policy "${prefix}-owner-policy.json" allowed_members "[]" "${creator}" "${chain}" "")"
    IFS="${google_tab}" read -r status words blocks <<EOF
${result}
EOF
    if [ "${status}" = ALLOWED ]; then
      finding ALLOWED new_project "" "Owner of a new project under ${parent}" "organization policy iam.managed.allowedPolicyMembers is ${words}, so Google can make you Owner of the project you create"
    else
      owner=unknown
      [ "${blocks}" = yes ] && owner=blocked
      finding UNKNOWN new_project "" "Owner of a new project under ${parent}" "organization policy iam.managed.allowedPolicyMembers is ${words}, so it may refuse the Owner role Google gives whoever creates a project"
    fi
  else
    owner=unknown
    finding UNKNOWN new_project "" "Owner of a new project under ${parent}" "the check could not read organization policy iam.managed.allowedPolicyMembers, which can refuse the Owner role Google gives whoever creates a project: $(google_answer_words "${code}" "${prefix}-owner-policy.json")"
  fi
  customer="$(google_customer "${chain}" "${list}")"
  google_policies "${parent}" "${parent}" "${list}" "${member}" "${chain}" "${customer}" "${locations}"
  if [ "${create}" = allowed ] && { [ "${link}" = none ] || [ "${link}" = allowed ]; } && [ "${owner}" = no ]; then
    finding ALLOWED new_project "" "project ${project}" "it does not exist yet, and you may create it; the check reads its access, APIs and quotas once it exists"
    return 0
  fi
  google_bundle "${project}" "${parent}" "${billing}" "${list}" "${who}" "${region}" "${create}" "${link}" "${owner}" "${builder}"
}

google_kubernetes_note() {
  request_appendix 50-gke-kubernetes-rights <<'EOF'
## Appendix: Kubernetes rights inside the new cluster

`roles/container.admin` also grants the rights the install uses inside the new cluster. Polar Sky proved the exact list of those rights (the `container.*` permissions) for the install's preflight check only: in the test runs, Flux and the engine chart ran under `roles/container.admin`. A custom role in its place may need more Kubernetes rights for those two steps.
EOF
}

prepare_target_gke() {
  if [ "${POLAR_SKY_DEPLOYMENT_MODEL:-on_prem}" = cloud ]; then
    problem "gke: a Cloud install builds no cluster, and POLAR_SKY_DEPLOYMENT_MODEL is cloud"
  fi
  google_check_value gke CLUSTER_PROJECT_ID "${google_project_pattern}" "a Google Cloud project ID" required
  google_check_value gke CLUSTER_REGION "${google_region_pattern}" "a Google Cloud region such as us-central1" required
  google_check_value gke CLUSTER_ZONE "${google_zone_pattern}" "a zone such as us-central1-a" optional
  google_check_value gke CLUSTER_GPU_ZONES "${google_zones_pattern}" 'a list of zones such as ["us-central1-a","us-central1-b"]' optional
  google_check_value gke CLUSTER_PROJECT_PARENT "${google_parent_pattern}" "folders/<id> or organizations/<id>" optional
  google_check_value gke CLUSTER_BILLING_ACCOUNT_ID "${google_billing_pattern}" "a billing account ID such as 012345-6789AB-CDEF01" optional
  if ! command -v gcloud >/dev/null 2>&1; then
    problem "gke: gcloud is not installed"
    return 0
  fi
  gcloud auth application-default print-access-token >/dev/null 2>&1 ||
    problem "gke: the application default credentials are not signed in; run gcloud auth application-default login with the Google account that builds the cluster"
  gcloud auth print-access-token >/dev/null 2>&1 || problem "gke: gcloud is not signed in; run gcloud auth login"
}

check_target_gke() {
  local project="${CLUSTER_PROJECT_ID}" region="${CLUSTER_REGION}" list="${access_folder}/gke.json"
  local application_default_email gcloud_email who locations ancestors customer member
  google_account=""
  application_default_email="$(google_application_default_email)"
  gcloud_email="$(google_gcloud_email)"
  who="${application_default_email:-the Google account of your application default credentials}"
  printf 'GKE cluster in project %s, region %s, as %s\n' "${project}" "${region}" "${who}"
  context title "The new GKE cluster"
  context who "" "${who}"
  context where "Google account" "${who} (its application default credentials build the cluster)"
  if [ -n "${gcloud_email}" ] && [ "${gcloud_email}" != "${application_default_email}" ]; then
    context where "gcloud account" "${gcloud_email} (reads the project for the check, and creates it when it is new)"
  fi
  context where "Project" "${project}"
  context where "Region" "${region}"
  context scope project "project ${project}"
  context term quota_note "Google reports the limit of a quota that covers all regions, but not what is in use, so add what the project already runs in other regions."
  locations="$(jq -cn --arg region "${region}" --arg zone "${CLUSTER_ZONE:-}" --argjson zones "${CLUSTER_GPU_ZONES:-[]}" \
    '[$region] + (if $zone != "" then [$zone] else [] end) + $zones | unique')"
  member="serviceAccount:gke-polar-sky-node@${project}.iam.gserviceaccount.com"
  google_find_project application_default "${project}" "${list}"
  if [ "${google_project_status}" = absent ] && [ -n "${CLUSTER_PROJECT_PARENT:-}" ]; then
    google_new_project "${project}" "${CLUSTER_PROJECT_PARENT}" "${CLUSTER_BILLING_ACCOUNT_ID:-}" yes "${list}" "${gcloud_email:-the active gcloud account}" gcloud \
      "user:${gcloud_email}" "${member}" "${region}" "${locations}" "${who}"
    [ -s "${work}/sections/40-gke-new-project.txt" ] && google_kubernetes_note
    return 0
  fi
  if [ "${google_project_status}" != exists ]; then
    google_unreadable_project "${project}" "${list}" "${who}" "${google_project_status}"
    return 0
  fi
  google_permissions "project ${project}" "${list}" "${who}"
  if [ -n "${gcloud_email}" ] && [ "${gcloud_email}" != "${application_default_email}" ]; then
    google_test_enabler "${project}" "${gcloud_email}"
  fi
  if jq -es 'any(.[]; .target == "gke" and .kind == "permission")' "${work}/findings.jsonl" >/dev/null; then
    google_kubernetes_note
  fi
  google_apis "${project}" "${list}"
  google_billing "${project}"
  google_quotas "${project}" "${region}" "${list}"
  ancestors="$(google_project_ancestors "${project}" application_default)"
  customer="$(google_customer "${ancestors}" "${list}")"
  google_policies "projects/${project}" "project ${project}" "${list}" "${member}" "${ancestors}" "${customer}" "${locations}"
  google_names "${project}"
}

prepare_target_google_service_accounts() {
  google_check_value google-service-accounts GOOGLE_CLOUD_PROJECT_ID "${google_project_pattern}" "a Google Cloud project ID" required
  google_check_value google-service-accounts GOOGLE_CLOUD_ACCOUNT "${google_email_pattern}" "a plain email address" optional
  google_check_value google-service-accounts GOOGLE_CLOUD_PROJECT_PARENT "${google_parent_pattern}" "folders/<id> or organizations/<id>" optional
  if ! command -v gcloud >/dev/null 2>&1; then
    problem "google-service-accounts: gcloud is not installed"
    return 0
  fi
  google_account="${GOOGLE_CLOUD_ACCOUNT:-}"
  google_token gcloud >/dev/null ||
    problem "google-service-accounts: gcloud is not signed in as ${GOOGLE_CLOUD_ACCOUNT:-an active account}; run gcloud auth login${GOOGLE_CLOUD_ACCOUNT:+ ${GOOGLE_CLOUD_ACCOUNT} --no-activate}"
  google_account=""
}

check_target_google_service_accounts() {
  local project="${GOOGLE_CLOUD_PROJECT_ID}" list="${access_folder}/google-service-accounts.json" email who
  google_account="${GOOGLE_CLOUD_ACCOUNT:-}"
  email="$(google_gcloud_email)"
  who="${email:-the active gcloud account}"
  printf 'Google service accounts in project %s, as %s\n' "${project}" "${who}"
  context title "The Polar Sky service accounts"
  context who "" "${who}"
  context where "Google account" "${who} (the gcloud account that sets up the Polar Sky service accounts)"
  context where "Project" "${project}"
  context scope project "project ${project}"
  google_find_project gcloud "${project}" "${list}"
  if [ "${google_project_status}" = absent ] && [ -n "${GOOGLE_CLOUD_PROJECT_PARENT:-}" ]; then
    google_new_project "${project}" "${GOOGLE_CLOUD_PROJECT_PARENT}" "" no "${list}" "${who}" gcloud "user:${email}" "" "" "[]"
    google_account=""
    return 0
  fi
  if [ "${google_project_status}" != exists ]; then
    google_unreadable_project "${project}" "${list}" "${who}" "${google_project_status}"
    google_account=""
    return 0
  fi
  google_permissions "project ${project}" "${list}" "${who}"
  google_apis "${project}" "${list}"
  google_policies "projects/${project}" "project ${project}" "${list}" "" "[]" "" "[]"
  google_account=""
}
