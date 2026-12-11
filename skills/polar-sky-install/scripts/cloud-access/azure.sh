#!/usr/bin/env bash
# The aks target for check-cloud-access.sh: checks the Azure subscription of a new AKS cluster as the Azure CLI's sign-in, with its effective role actions, role conditions, deny assignments, resource providers, machine sizes, quotas and Azure Policy.

azure_subscription_pattern='^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
azure_region_pattern='^[a-z][a-z0-9]+$'
azure_size_pattern='^Standard_[A-Za-z0-9_]+$'
azure_tab="$(printf '\t')"
azure_gpu_size="Standard_NC8as_T4_v3"
azure_resource_group="rg-polar-sky"
azure_cluster_name="aks-polar-sky"
azure_management="https://management.azure.com"
azure_everyone="00000000-0000-0000-0000-000000000000"
azure_who=""
azure_who_label=""
azure_object_id=""
azure_scope=""

azure_match_program='
def globmatch($text; $pattern):
  ($text | ascii_downcase) as $lowered
  | ($pattern | ascii_downcase | split("*")) as $parts
  | if ($parts | length) == 1 then $lowered == $parts[0]
    else ($lowered | startswith($parts[0])) and ($lowered | endswith($parts[-1]))
      and (($lowered | length) >= (($parts[0] | length) + ($parts[-1] | length)))
      and (reduce $parts[1:-1][] as $middle ({at: ($parts[0] | length), ok: true};
            if .ok then (($lowered[.at:] | index($middle)) as $found
              | if $found == null then {at: .at, ok: false} else {at: (.at + $found + ($middle | length)), ok: true} end)
            else . end)
          | .ok and .at <= (($lowered | length) - ($parts[-1] | length)))
    end;
def covers($pattern; $action): globmatch($action; $pattern);
def overlaps($pattern; $action): globmatch($action; $pattern) or globmatch($pattern; $action);
def grants($block; $action):
  any(($block.actions // [])[]; covers(.; $action)) and (any(($block.notActions // [])[]; overlaps(.; $action)) | not);
def denies($block; $action):
  any(($block.actions // [])[]; overlaps(.; $action)) and (any(($block.notActions // [])[]; covers(.; $action)) | not);
'

azure_error_words() {
  local line
  line="$(sed -n '/./{p;q;}' "$1" 2>/dev/null | sed 's/^ERROR: //' | cut -c 1-200)"
  printf '%s' "${line:-the Azure CLI failed without a message}"
}

azure_error_has() {
  grep -q "$2" "$1" 2>/dev/null
}

azure_get() {
  az rest --method get --url "$1" --output json </dev/null >"$2" 2>"$2.error"
}

azure_get_all() {
  local url="$1" out="$2" page=0
  printf '[]' >"${out}"
  while [ -n "${url}" ] && [ "${page}" -lt 20 ]; do
    page=$((page + 1))
    azure_get "${url}" "${out}.page" || {
      cp "${out}.page.error" "${out}.error"
      return 1
    }
    jq -e '.value | type == "array"' "${out}.page" >/dev/null 2>&1 || {
      printf 'Azure answered without a list\n' >"${out}.error"
      return 1
    }
    jq -s '.[0] + .[1].value' "${out}" "${out}.page" >"${out}.next" && mv "${out}.next" "${out}"
    url="$(jq -r '.nextLink // empty' "${out}.page")"
  done
  if [ -n "${url}" ]; then
    printf 'Azure answered more than %s pages, and the check reads no further\n' "${page}" >"${out}.error"
    return 1
  fi
}

azure_identity() {
  local subscription="$1" name type principal
  if ! az account show --subscription "${subscription}" --output json </dev/null >"${work}/aks-account.json" 2>"${work}/aks-account.error"; then
    return 1
  fi
  name="$(jq -r '.user.name // empty' "${work}/aks-account.json")"
  type="$(jq -r '.user.type // empty' "${work}/aks-account.json")"
  if [ "${type}" = servicePrincipal ]; then
    azure_who="service principal ${name}"
    azure_who_label="Azure service principal (application ID)"
    principal="$(az ad sp show --id "${name}" --query id --output tsv </dev/null 2>/dev/null)"
  else
    azure_who="user ${name}"
    azure_who_label="Azure user"
    principal="$(az ad signed-in-user show --query id --output tsv </dev/null 2>/dev/null)"
  fi
  case "${principal}" in
    *[!0-9a-fA-F-]* | "") azure_object_id="" ;;
    *) azure_object_id="${principal}" ;;
  esac
  printf '%s' "${name}" >"${work}/aks-user-name"
  context where "${azure_who_label}" "${name}"
}

azure_role_assignments() {
  local subscription="$1" assignee definition index=0 out
  assignee="${azure_object_id:-$(cat "${work}/aks-user-name")}"
  printf '[]' >"${work}/aks-conditioned.json"
  if ! az role assignment list --assignee "${assignee}" --scope "/subscriptions/${subscription}" --include-inherited --include-groups --output json \
    </dev/null >"${work}/aks-assignments.json" 2>"${work}/aks-assignments.error" ||
    ! jq -e 'type == "array"' "${work}/aks-assignments.json" >/dev/null 2>&1; then
    return 1
  fi
  if [ -z "${azure_object_id}" ]; then
    azure_object_id="$(jq -r '[.[] | select(.principalType == "ServicePrincipal" or .principalType == "User") | .principalId] | first // empty' "${work}/aks-assignments.json")"
  fi
  jq -r '.[] | select((.condition // "") != "") | [.roleDefinitionId, (.roleDefinitionName // .roleDefinitionId)] | @tsv' "${work}/aks-assignments.json" \
    >"${work}/aks-conditioned-lines"
  while IFS="${azure_tab}" read -r definition name; do
    index=$((index + 1))
    out="${work}/aks-conditioned-${index}.json"
    if azure_get "${azure_management}${definition}?api-version=2022-04-01" "${out}"; then
      jq --arg role "${name}" '[.properties.permissions[]? | {role: $role, actions: (.actions // []), notActions: (.notActions // [])}]' "${out}" >"${out}.blocks"
    else
      jq -n --arg role "${name}" '[{role: $role, actions: ["*"], notActions: []}]' >"${out}.blocks"
    fi
    jq -s '.[0] + .[1]' "${work}/aks-conditioned.json" "${out}.blocks" >"${work}/aks-conditioned.next" &&
      mv "${work}/aks-conditioned.next" "${work}/aks-conditioned.json"
  done <"${work}/aks-conditioned-lines"
}

azure_deny_assignments() {
  local subscription="$1" filter
  if [ -n "${azure_object_id}" ]; then
    filter="atScope()%20and%20assignedTo('${azure_object_id}')"
  else
    filter="atScope()"
  fi
  azure_get_all "${azure_management}/subscriptions/${subscription}/providers/Microsoft.Authorization/denyAssignments?api-version=2022-04-01&\$filter=${filter}" \
    "${work}/aks-deny.json" || return 1
  jq --arg object "${azure_object_id}" --arg everyone "${azure_everyone}" '
    [.[] | .properties as $deny
      | ([$deny.principals[]?.id]) as $principals
      | ([$deny.excludePrincipals[]?.id]) as $excluded
      | select($object == "" or (($excluded | any(. == $object)) | not))
      | {name: ($deny.denyAssignmentName // .name),
         applies: (if $object != "" or ($principals | any(. == $everyone)) then "yes" else "maybe" end),
         blocks: [$deny.permissions[]? | {actions: (.actions // []), notActions: (.notActions // [])}]}]' \
    "${work}/aks-deny.json" >"${work}/aks-deny-blocks.json"
}

azure_action_states() {
  local list="$1" names="$2"
  jq -r --slurpfile objects "${work}/aks-permissions.json" --slurpfile conditioned "${work}/aks-conditioned.json" \
    --slurpfile deny "${work}/aks-deny-blocks.json" --argjson names "${names}" "${azure_match_program}"'
    $names[] as $action
    | ([$objects[0][] | select(grants(.; $action))] | length) as $granting
    | ([$conditioned[0][] | select(grants(.; $action))]) as $conditioned_granting
    | ([$deny[0][] | select(any(.blocks[]; denies(.; $action)))] | first) as $denied
    | if $denied != null and $denied.applies == "yes" then [$action, "denied", $denied.name]
      elif $granting > ($conditioned_granting | length) then
        (if $denied != null then [$action, "maybe_denied", $denied.name] else [$action, "allowed", "-"] end)
      elif ($conditioned_granting | length) > 0 then [$action, "conditioned", ([$conditioned_granting[] | .role] | unique | join(", "))]
      else [$action, "missing", "-"]
      end
    | @tsv' -n
}

azure_permissions() {
  local subscription="$1" list="$2" where="subscription ${azure_scope}" action state detail data reason held total names providers cover ask_role missing_names
  names="$(jq -c '[.permissions[] | select(.purpose == "install") | .name]' "${list}")"
  providers="$(jq -c '[.resource_providers[] | .namespace + "/register/action"]' "${list}")"
  if ! azure_get_all "${azure_management}/subscriptions/${subscription}/providers/Microsoft.Authorization/permissions?api-version=2022-04-01" \
    "${work}/aks-permissions.json"; then
    reason="the check could not read what you may do on the subscription: $(azure_error_words "${work}/aks-permissions.json.error")"
    printf '%s' "${names}" | jq -r --arg reason "${reason}" '.[] | [., "unknown", $reason] | @tsv' >"${work}/aks-action-states"
    printf '%s' "${providers}" | jq -r --arg reason "${reason}" '.[] | [., "unknown", $reason] | @tsv' >"${work}/aks-register-states"
  else
    if ! azure_role_assignments "${subscription}"; then
      finding UNKNOWN role_conditions "" "role assignment conditions of ${azure_who}" \
        "the check could not list the role assignments of ${azure_who} ($(azure_error_words "${work}/aks-assignments.error")), so it could not tell whether a condition limits one"
    fi
    if ! azure_deny_assignments "${subscription}"; then
      printf '[]' >"${work}/aks-deny-blocks.json"
      finding UNKNOWN deny_assignments "" "deny assignments on ${where}" \
        "the check could not read them ($(azure_error_words "${work}/aks-deny.json.error")), so it could not tell whether one refuses an action the install needs"
    fi
    azure_action_states "${list}" "${names}" >"${work}/aks-action-states"
    azure_action_states "${list}" "${providers}" >"${work}/aks-register-states"
  fi
  total="$(jq '[.permissions[] | select(.purpose == "install")] | length' "${list}")"
  held="$(awk -F '\t' '$2 == "allowed"' "${work}/aks-action-states" | wc -l | tr -d ' ')"
  if [ "${held}" -eq "${total}" ]; then
    finding ALLOWED permissions "" "actions on ${where}" "you hold all ${total} the install uses here"
  elif [ "${held}" -gt 0 ]; then
    finding ALLOWED permissions "" "actions on ${where}" "you hold ${held} of the ${total} the install uses here; the others follow"
  fi
  missing_names="$(awk -F '\t' '$2 == "missing" {print $1}' "${work}/aks-action-states" | jq -Rn '[inputs | select(length > 0)]')"
  cover="$(role_cover "${list}" "${missing_names}" | jq -Rn '[inputs | select(length > 0)]')"
  while IFS="${azure_tab}" read -r action state detail; do
    [ "${state}" != allowed ] || continue
    data="$(jq -c --arg name "${action}" --arg where "${where}" '.permissions[] | select(.name == $name) | {name, where: $where, granted_by, reason}' "${list}")"
    reason="$(printf '%s' "${data}" | jq -r '.reason')"
    case "${state}" in
      missing)
        ask_role="$(printf '%s' "${data}" | jq -r --argjson cover "${cover}" '(.granted_by as $granted | [$granted[] | select(. as $role | $cover | any(. == $role))] | first) // .granted_by[0]')"
        finding MISSING permission "" "action ${action} on ${where}" "${reason}" "grant ${azure_who} the role ${ask_role} on ${where}" "${data}"
        ;;
      denied)
        printf -- '- `%s`: deny assignment %s refuses it.\n' "${action}" "${detail}" >>"${work}/aks-denied"
        finding MISSING permission "" "action ${action} on ${where}" "deny assignment ${detail} refuses it. ${reason}" \
          "lift deny assignment ${detail} for ${azure_who} on ${where} (deny assignments come from deployment stacks, Azure Blueprints or managed applications). Granting a role does not help while it refuses the action" \
          "$(printf '%s' "${data}" | jq -c '. + {refused: true}')"
        ;;
      maybe_denied)
        finding UNKNOWN permission "" "action ${action} on ${where}" "deny assignment ${detail} may refuse it: it names principals, and the check could not find the object ID of ${azure_who} to tell whether it is one of them" "" "${data}"
        ;;
      conditioned)
        finding UNKNOWN permission "" "action ${action} on ${where}" "only role ${detail} grants it, and that role is assigned to ${azure_who} with a condition the check cannot read, such as one that limits which roles it may assign" "" "${data}"
        ;;
      *)
        finding UNKNOWN permission "" "action ${action} on ${where}" "${detail}, so the check could not tell whether it is held" "" "${data}"
        ;;
    esac
  done <"${work}/aks-action-states"
  if [ -s "${work}/aks-denied" ]; then
    {
      printf '## Refused by a deny assignment\n\n'
      printf 'A deny assignment refuses these actions to %s on %s, so granting a role does not give them. Deny assignments come from deployment stacks, Azure Blueprints or managed applications. Please lift them for %s:\n\n' \
        "${azure_who}" "${where}" "${azure_who}"
      cat "${work}/aks-denied"
    } | request_section 30-aks-denied
  fi
  if printf '%s' "${cover}" | jq -e 'any(.[]; . == "User Access Administrator")' >/dev/null; then
    azure_narrower_choice "${where}"
  fi
}

azure_narrower_choice() {
  {
    printf 'A narrower choice than `User Access Administrator`: grant `Role Based Access Control Administrator` on %s, with a condition that lets it add and remove only the `Network Contributor` role (role ID %s), which the install gives the new cluster on its virtual network. The condition must cover removing as well as adding, or removing the cluster fails. The check cannot read role conditions, so with this choice it reports the two role assignment actions as could not be checked, which is expected. The condition, in the Azure portal'"'"'s advanced condition editor:\n\n' \
      "$1" "4d97b98b-1d4f-4787-a291-c67834d212e7"
    printf '```text\n'
    printf "((!(ActionMatches{'Microsoft.Authorization/roleAssignments/write'})) OR (@Request[Microsoft.Authorization/roleAssignments:RoleDefinitionId] ForAnyOfAnyValues:GuidEquals {4d97b98b-1d4f-4787-a291-c67834d212e7})) AND ((!(ActionMatches{'Microsoft.Authorization/roleAssignments/delete'})) OR (@Resource[Microsoft.Authorization/roleAssignments:RoleDefinitionId] ForAnyOfAnyValues:GuidEquals {4d97b98b-1d4f-4787-a291-c67834d212e7}))\n"
    printf '```\n'
  } | request_grant_note
}

azure_eligible_roles() {
  local subscription="$1" where="subscription ${azure_scope}" out="${work}/aks-eligible.json" definition role scope index=0 granted
  awk -F '\t' '$2 == "missing" {print $1}' "${work}/aks-action-states" >"${work}/aks-not-held"
  [ -s "${work}/aks-not-held" ] || return 0
  if ! azure_get_all "${azure_management}/subscriptions/${subscription}/providers/Microsoft.Authorization/roleEligibilityScheduleInstances?api-version=2020-10-01&\$filter=asTarget()" "${out}"; then
    if azure_error_has "${out}.error" AadPremiumLicenseRequired; then
      finding UNKNOWN eligible_roles "" "roles ${azure_who} may activate in Privileged Identity Management" \
        "the check cannot tell whether one would grant what is missing: Azure answers that reading them needs a Microsoft Entra ID P2 or Governance licence the tenant does not have (AadPremiumLicenseRequired)"
    else
      finding UNKNOWN eligible_roles "" "roles ${azure_who} may activate in Privileged Identity Management" \
        "the check could not read them, so it cannot tell whether one would grant what is missing: $(azure_error_words "${out}.error")"
    fi
    return 0
  fi
  jq -r --arg subscription "/subscriptions/${subscription}" '.[] | .properties
    | select((.scope // "") == $subscription or ((.scope // "") | ascii_downcase | startswith("/subscriptions/") | not))
    | [.roleDefinitionId, (.expandedProperties.roleDefinition.displayName // .roleDefinitionId), .scope] | @tsv' "${out}" >"${work}/aks-eligible-lines"
  while IFS="${azure_tab}" read -r definition role scope; do
    index=$((index + 1))
    azure_get "${azure_management}${definition}?api-version=2022-04-01" "${work}/aks-eligible-${index}.json" || continue
    granted="$(jq -r --rawfile names "${work}/aks-not-held" "${azure_match_program}"'
      [.properties.permissions[]?] as $blocks
      | [$names | split("\n")[] | select(length > 0) | select(. as $action | any($blocks[]; grants(.; $action)))] | join(", ")' \
      "${work}/aks-eligible-${index}.json")"
    [ -n "${granted}" ] || continue
    finding MISSING eligible_role "" "eligible role ${role} on ${scope}" \
      "it is not active. Activate ${role} in Privileged Identity Management (Azure portal, Privileged Identity Management, My roles), which grants ${granted}. You do this yourself, so the access request leaves it out"
  done <"${work}/aks-eligible-lines"
}

azure_resource_providers() {
  local subscription="$1" list="$2" namespace reason state may out
  : >"${work}/aks-provider-states"
  jq -r '.resource_providers[] | [.namespace, .reason] | @tsv' "${list}" >"${work}/aks-provider-lines"
  while IFS="${azure_tab}" read -r namespace reason; do
    out="${work}/aks-provider-${namespace}.json"
    may="$(awk -F '\t' -v name="${namespace}/register/action" '$1 == name {print $2; exit}' "${work}/aks-register-states")"
    if ! az provider show --namespace "${namespace}" --subscription "${subscription}" --output json </dev/null >"${out}" 2>"${out}.error"; then
      printf '%s\tunknown\n' "${namespace}" >>"${work}/aks-provider-states"
      finding UNKNOWN resource_provider "" "resource provider ${namespace} in subscription ${azure_scope}" "the check could not read whether it is registered: $(azure_error_words "${out}.error")"
      continue
    fi
    state="$(jq -r '.registrationState // empty' "${out}")"
    case "${state}" in
      Registered | Registering)
        printf '%s\ton\n' "${namespace}" >>"${work}/aks-provider-states"
        finding ALLOWED resource_provider "" "resource provider ${namespace} in subscription ${azure_scope}" "$(printf '%s' "${state}" | tr '[:upper:]' '[:lower:]')"
        ;;
      *)
        case "${may}" in
          allowed)
            printf '%s\toff_may\n' "${namespace}" >>"${work}/aks-provider-states"
            finding ALLOWED resource_provider "" "resource provider ${namespace} in subscription ${azure_scope}" "not registered now; you may register it, which is free, and the install does so with your yes"
            ;;
          missing | denied)
            printf '%s\toff\n' "${namespace}" >>"${work}/aks-provider-states"
            finding MISSING resource_provider "Resource providers" "resource provider ${namespace} in subscription ${azure_scope}" "not registered, and you may not register it. ${reason}" \
              "register resource provider ${namespace} in subscription ${azure_scope}, which is free. ${reason}"
            ;;
          *)
            printf '%s\toff\n' "${namespace}" >>"${work}/aks-provider-states"
            finding UNKNOWN resource_provider "" "resource provider ${namespace} in subscription ${azure_scope}" "not registered, and the check could not tell whether you may register it. ${reason}"
            ;;
        esac
        ;;
    esac
  done <"${work}/aks-provider-lines"
}

azure_unread_finding() {
  local kind="$1" subject="$2" error="$3" suffix="${4:-}" provider_state
  provider_state="$(awk -F '\t' '$1 == "Microsoft.Compute" {print $2; exit}' "${work}/aks-provider-states")"
  case "${provider_state}" in
    off_may)
      waiting_finding Microsoft.Compute "${kind}" "${subject}" "resource provider Microsoft.Compute is not registered in subscription ${azure_scope}, so this cannot be read yet. The install registers it, which is free, and then checks again${suffix}"
      ;;
    off)
      finding UNKNOWN "${kind}" "" "${subject}" "resource provider Microsoft.Compute is not registered in subscription ${azure_scope}, so this cannot be read until it is${suffix}"
      ;;
    *)
      finding UNKNOWN "${kind}" "" "${subject}" "the check could not read it: $(azure_error_words "${error}")${suffix}"
      ;;
  esac
}

azure_machine_sizes() {
  local subscription="$1" region="$2" size="$3" out="${work}/aks-skus.json" name restrictions
  if ! az vm list-skus --location "${region}" --subscription "${subscription}" --all --resource-type virtualMachines \
    --query "[?contains(['${size}','${azure_gpu_size}'], name)].{name:name,family:family,locationRestrictions:restrictions[?type=='Location'].reasonCode}" \
    --output json </dev/null >"${out}" 2>"${out}.error" || ! jq -e 'type == "array"' "${out}" >/dev/null 2>&1; then
    printf '[]' >"${out}"
    : >"${work}/aks-skus-unread"
    azure_unread_finding machine_size "machine sizes ${size} and ${azure_gpu_size} in region ${region}" "${out}.error"
    return 1
  fi
  for name in "${size}" "${azure_gpu_size}"; do
    if ! jq -e --arg name "${name}" 'any(.[]; .name == $name)' "${out}" >/dev/null; then
      finding MISSING machine_size "Machine sizes" "machine size ${name} in region ${region}" "Azure does not offer it in this region to subscription ${azure_scope}" \
        "nothing to grant: Azure does not offer ${name} in region ${region}, so the person chooses another region"
      continue
    fi
    restrictions="$(jq -r --arg name "${name}" '[.[] | select(.name == $name) | .locationRestrictions[]?] | unique | join(", ")' "${out}")"
    if [ -n "${restrictions}" ]; then
      finding MISSING machine_size "Machine sizes" "machine size ${name} in region ${region}" "Azure blocks it for this subscription in this region (${restrictions})" \
        "ask Azure support to allow ${name} in region ${region} for subscription ${azure_scope}, which can go in the same support case as a quota increase, or the person chooses another region"
    else
      finding ALLOWED machine_size "" "machine size ${name} in region ${region}" "allowed (family $(jq -r --arg name "${name}" '[.[] | select(.name == $name) | .family] | first // "unknown"' "${out}"))"
    fi
  done
}

azure_replica_words() {
  if [ "$2" -gt 0 ] && [ "${replicas}" -eq 1 ]; then
    printf ' (with 1 replica of the inference model)'
  elif [ "$2" -gt 0 ] && [ "${replicas}" -lt 3 ]; then
    printf ' (with %s replicas of the inference model)' "${replicas}"
  fi
}

azure_quotas() {
  local subscription="$1" region="$2" list="$3" size="$4" out="${work}/aks-usage.json" family code name need per subject line limit usage free at_least data where needs
  family="$(jq -r --arg name "${size}" '[.[] | select(.name == $name) | .family] | first // empty' "${work}/aks-skus.json" 2>/dev/null)"
  where="region ${region} of subscription ${azure_scope}"
  if ! az vm list-usage --location "${region}" --subscription "${subscription}" --output json </dev/null >"${out}" 2>"${out}.error" ||
    ! jq -e 'type == "array"' "${out}" >/dev/null 2>&1; then
    printf '[]' >"${out}"
    azure_unread_finding quota "vCPU quotas in region ${region}" "${out}.error" ". The install needs $(jq -r --argjson replicas "${replicas}" '[.quotas[] | "\([.needed - (3 - $replicas) * .per_inference_replica, 0] | max) in \(.name)"] | join(", ")' "${list}")"
    return 0
  fi
  jq -r --argjson replicas "${replicas}" --arg family "${family}" --arg size "${size}" '.quotas[]
    | [(if .name == "System node size family vCPUs" then (if $family == "" then "?" + $size else $family end) else .code end),
       ([.needed - (3 - $replicas) * .per_inference_replica, 0] | max), .per_inference_replica, .name]
    | @tsv' "${list}" >"${work}/aks-quota-lines"
  while IFS="${azure_tab}" read -r code need per name; do
    needs="the install needs ${need} vCPUs$(azure_replica_words "${need}" "${per}")"
    case "${code}" in
      "?"*)
        if [ -e "${work}/aks-skus-unread" ]; then
          azure_unread_finding quota "vCPU quota of the family of ${size} in region ${region}" "${work}/aks-skus.json.error" ". ${needs}"
        else
          finding UNKNOWN quota "" "vCPU quota of the family of ${size} in region ${region}" "Azure lists no machine family for ${size} in this region, so the check could not read its quota. ${needs}"
        fi
        continue
        ;;
    esac
    case "${name}" in
      *"${code}"*) subject="vCPU quota ${code} in region ${region}" ;;
      *) subject="vCPU quota ${name} (${code}) in region ${region}" ;;
    esac
    line="$(jq -r --arg code "${code}" '[.[] | select(.name.value == $code)] | first // empty | [(.limit | tonumber | floor), (.currentValue | tonumber | floor)] | @tsv' "${out}")"
    if [ -z "${line}" ]; then
      finding UNKNOWN quota "" "${subject}" "region ${region} reports no quota named ${code}. ${needs}"
      continue
    fi
    IFS="${azure_tab}" read -r limit usage <<EOF
${line}
EOF
    free=$((limit - usage))
    at_least=$((usage + need))
    if [ "${free}" -ge "${need}" ]; then
      finding ALLOWED quota "" "${subject}" "${free} free of ${limit}; ${needs}"
    else
      data="$(jq -cn --arg name "${code}" --arg where "${where}" --argjson limit "${limit}" --argjson usage "${usage}" --argjson at_least "${at_least}" \
        '{name: $name, where: $where, limit: $limit, usage: $usage, at_least: $at_least}')"
      finding MISSING quota "" "${subject}" "${free} free of ${limit} (${usage} in use); ${needs}" \
        "raise the vCPU quota ${code} in ${where} to at least ${at_least}, on the subscription's Usage + quotas page in the Azure portal" "${data}"
    fi
  done <"${work}/aks-quota-lines"
}

azure_policy_body() {
  local kind="$1" region="$2" size="$3" tags
  tags='{"environment": "test", "project": "polar-sky", "managed_by": "opentofu", "purpose": "polar-sky-on-prem"}'
  case "${kind}" in
    group)
      jq -n --arg region "${region}" --arg name "${azure_resource_group}" --argjson tags "${tags}" \
        '{resourceDetails: {resourceContent: {type: "Microsoft.Resources/resourceGroups", name: $name, location: $region, tags: $tags}, apiVersion: "2021-04-01"}}'
      ;;
    network)
      jq -n --arg region "${region}" --arg name "vnet-${azure_cluster_name}" --argjson tags "${tags}" \
        '{resourceDetails: {resourceContent: {type: "Microsoft.Network/virtualNetworks", name: $name, location: $region, tags: $tags,
          properties: {addressSpace: {addressPrefixes: ["10.0.0.0/16"]}}}, apiVersion: "2024-05-01"}}'
      ;;
    cluster)
      jq -n --arg region "${region}" --arg name "${azure_cluster_name}" --arg size "${size}" --arg gpu "${azure_gpu_size}" --argjson tags "${tags}" \
        '{resourceDetails: {resourceContent: {type: "Microsoft.ContainerService/managedClusters", name: $name, location: $region, tags: $tags,
          identity: {type: "SystemAssigned"},
          properties: {disableLocalAccounts: false,
            agentPoolProfiles: [{name: "system", mode: "System", vmSize: $size}, {name: "gpu", mode: "User", vmSize: $gpu}],
            networkProfile: {networkPlugin: "azure", networkPluginMode: "overlay", networkDataplane: "cilium", networkPolicy: "cilium", loadBalancerSku: "standard"}}},
          apiVersion: "2025-01-01"}}'
      ;;
  esac
}

azure_policies() {
  local subscription="$1" region="$2" size="$3" kind words subject out denials other
  for kind in group network cluster; do
    case "${kind}" in
      group) words="the resource group ${azure_resource_group} in ${region}" ;;
      network) words="the virtual network vnet-${azure_cluster_name} in ${region}" ;;
      cluster) words="the cluster ${azure_cluster_name} in ${region}, with machine sizes ${size} and ${azure_gpu_size} and local accounts on" ;;
    esac
    subject="Azure Policy for ${words}"
    out="${work}/aks-policy-${kind}.json"
    azure_policy_body "${kind}" "${region}" "${size}" >"${out}.body"
    if ! az rest --method post --url "${azure_management}/subscriptions/${subscription}/providers/Microsoft.PolicyInsights/checkPolicyRestrictions?api-version=2024-10-01" \
      --body @"${out}.body" --output json </dev/null >"${out}" 2>"${out}.error"; then
      finding UNKNOWN policy "" "${subject}" "the check could not ask Azure Policy: $(azure_error_words "${out}.error")"
      continue
    fi
    if ! jq -e '(.contentEvaluationResult.policyEvaluations | type) == "array"' "${out}" >/dev/null 2>&1; then
      finding UNKNOWN policy "" "${subject}" "Azure Policy answered in a form the check cannot read as allowed or denied"
      continue
    fi
    denials="$(jq -r '[.contentEvaluationResult.policyEvaluations[]
      | select((.evaluationResult // "" | ascii_downcase) == "noncompliant" and ((.effectDetails.policyEffect // "deny") | ascii_downcase) == "deny")
      | ((.policyInfo.policyAssignmentId // "an assignment" | split("/") | last) + (if .evaluationDetails.reason then " (" + .evaluationDetails.reason + ")" else "" end))]
      | unique | join(", ")' "${out}")"
    other="$(jq -r '[.contentEvaluationResult.policyEvaluations[] | select((.evaluationResult // "" | ascii_downcase) != "noncompliant") | .evaluationResult // "no result"] | unique | join(", ")' "${out}")"
    if [ -n "${denials}" ]; then
      finding MISSING policy "Azure Policy" "${subject}" "Azure Policy denies it: policy assignment ${denials}" \
        "change policy assignment ${denials}, or give subscription ${azure_scope} an exemption, so that Azure Policy allows ${words}, which the install creates"
    elif [ -n "${other}" ]; then
      finding UNKNOWN policy "" "${subject}" "Azure Policy answered ${other}, which the check cannot read as allowed or denied"
    else
      finding ALLOWED policy "" "${subject}" "no policy denies it"
    fi
  done
}

azure_names() {
  local subscription="$1" answer subject
  subject="resource group name ${azure_resource_group} in subscription ${azure_scope}"
  answer="$(az group exists --name "${azure_resource_group}" --subscription "${subscription}" </dev/null 2>"${work}/aks-group.error")"
  case "${answer}" in
    false) finding ALLOWED name "" "${subject}" "free" ;;
    true)
      if jq -e --arg name "${azure_resource_group}" '[.resources[]? | select(.type == "azurerm_resource_group") | .instances[]?.attributes.name] | any(. == $name)' \
        "${install_folder}/on-prem-infrastructure-aks/terraform.tfstate" >/dev/null 2>&1; then
        finding ALLOWED name "" "${subject}" "taken by this install itself, from an earlier run its recipe folder remembers"
      else
        finding MISSING name "Names the install creates" "${subject}" "a resource group with this name already exists, and this install did not create it" \
          "tell the person what the resource group ${azure_resource_group} in subscription ${azure_scope} is, and remove it if nothing needs it: the install cannot build over it"
      fi
      ;;
    *) finding UNKNOWN name "" "${subject}" "the check could not look it up: $(azure_error_words "${work}/aks-group.error")" ;;
  esac
}

prepare_target_aks() {
  if [ "${POLAR_SKY_DEPLOYMENT_MODEL:-on_prem}" = cloud ]; then
    problem "aks: a Cloud install builds no cluster, and POLAR_SKY_DEPLOYMENT_MODEL is cloud"
  fi
  if [ -z "${CLUSTER_SUBSCRIPTION_ID:-}" ]; then
    problem "aks: CLUSTER_SUBSCRIPTION_ID is missing from values.env"
  elif ! printf '%s' "${CLUSTER_SUBSCRIPTION_ID}" | grep -Eq "${azure_subscription_pattern}"; then
    problem "aks: CLUSTER_SUBSCRIPTION_ID must be an Azure subscription ID, not ${CLUSTER_SUBSCRIPTION_ID}"
  fi
  if [ -z "${CLUSTER_REGION:-}" ]; then
    problem "aks: CLUSTER_REGION is missing from values.env"
  elif ! printf '%s' "${CLUSTER_REGION}" | grep -Eq "${azure_region_pattern}"; then
    problem "aks: CLUSTER_REGION must be an Azure region such as eastus, not ${CLUSTER_REGION}"
  fi
  if [ -z "${CLUSTER_SYSTEM_VM_SIZE:-}" ]; then
    problem "aks: CLUSTER_SYSTEM_VM_SIZE is missing from values.env; pick the system pool's machine size first"
  elif ! printf '%s' "${CLUSTER_SYSTEM_VM_SIZE}" | grep -Eq "${azure_size_pattern}"; then
    problem "aks: CLUSTER_SYSTEM_VM_SIZE must be an Azure machine size such as Standard_D4s_v5, not ${CLUSTER_SYSTEM_VM_SIZE}"
  fi
  if ! command -v az >/dev/null 2>&1; then
    problem "aks: the Azure CLI (az) is not installed"
    return 0
  fi
  if [ -n "${CLUSTER_SUBSCRIPTION_ID:-}" ]; then
    az account show --subscription "${CLUSTER_SUBSCRIPTION_ID}" --output none </dev/null >/dev/null 2>&1 ||
      problem "aks: the Azure CLI is not signed in, or cannot see subscription ${CLUSTER_SUBSCRIPTION_ID}; run az login, then run the check again"
  fi
}

check_target_aks() {
  local subscription="${CLUSTER_SUBSCRIPTION_ID}" region="${CLUSTER_REGION}" size="${CLUSTER_SYSTEM_VM_SIZE}" list="${access_folder}/aks.json" name
  context title "The new AKS cluster"
  if ! azure_identity "${subscription}"; then
    finding UNKNOWN identity "" "Azure sign-in" "the check could not read who the Azure CLI is signed in as: $(azure_error_words "${work}/aks-account.error")"
    return 0
  fi
  name="$(jq -r '.name // empty' "${work}/aks-account.json")"
  azure_scope="${name:+${name} }(${subscription})"
  printf 'AKS cluster in subscription %s, region %s, as %s\n' "${azure_scope}" "${region}" "${azure_who}"
  context who "" "${azure_who}"
  context where "Subscription" "${azure_scope}"
  context where "Region" "${region}"
  context where "System machine size" "${size}"
  context scope subscription "subscription ${azure_scope}"
  context term permission action
  context term permissions actions
  context timing "" "On Azure, a new role grant can take up to about 30 minutes to apply, so the person waits that long before running the check again."
  azure_permissions "${subscription}" "${list}"
  azure_eligible_roles "${subscription}"
  azure_resource_providers "${subscription}" "${list}"
  azure_machine_sizes "${subscription}" "${region}" "${size}" || :
  azure_quotas "${subscription}" "${region}" "${list}" "${size}"
  azure_policies "${subscription}" "${region}" "${size}"
  azure_names "${subscription}"
}
