#!/usr/bin/env bash
# The eks target for check-cloud-access.sh: checks the AWS account of a new EKS cluster as the AWS CLI's sign-in, with the IAM policy simulator, Service Quotas and EC2 reads.

aws_region_pattern='^[a-z]{2}(-[a-z]+)+-[0-9]+$'
aws_tab="$(printf '\t')"
aws_cluster_name="eks-polar-sky"
aws_instance_types="m5.xlarge g4dn.4xlarge g4dn.8xlarge g4dn.12xlarge"
aws_simulation_batch=100
aws_check_statement="PolarSkyAccessCheckReads"
aws_principal=""
aws_account=""
aws_partition="aws"
aws_who=""
aws_simulation=""
aws_simulation_words=""

aws_sample_program='
def fill($words): reduce $words[] as $word (.; if index("*") != null then index("*") as $at | .[0:$at] + $word + .[$at + 1:] else . end);
def sample($region):
  if . == "*" then "*"
  else
    (if test(":role/aws-service-role/") then fill(["eks-nodegroup.amazonaws.com/AWSServiceRoleForAmazonEKSNodegroup"])
     elif test(":role/") then fill(["cluster"])
     elif test(":policy/") then fill(["cluster-autoscaler"])
     elif test(":oidc-provider/") then fill([$region, "0123456789ABCDEF0123456789ABCDEF"])
     else . end)
    | split("*") | join("polar-sky")
  end;
def as_list: if type == "array" then . else [.] end;
def context_sets:
  [(.Condition // {}) | to_entries[] | .value | to_entries[] | {key: .key, values: (.value | as_list)}]
  | reduce .[] as $condition ([[]]; [.[] as $set | $condition.values[] as $value | $set + [{key: $condition.key, value: $value}]]);
'

aws_cli() {
  AWS_PAGER="" aws "$@" </dev/null
}

aws_error_code() {
  sed -n 's/.*An error occurred (\([A-Za-z0-9.]*\)).*/\1/p' "$1" 2>/dev/null | sed -n 1p
}

aws_error_words() {
  local line
  line="$(grep -m 1 'error occurred' "$1" 2>/dev/null | sed 's/^[[:space:]]*//' | cut -c 1-200)"
  [ -n "${line}" ] || line="$(sed -n '/./{p;q;}' "$1" 2>/dev/null | cut -c 1-200)"
  printf '%s' "${line:-the AWS CLI failed without a message}"
}

aws_denied() {
  case "$(aws_error_code "$1")" in
    AccessDenied | AccessDeniedException | UnauthorizedOperation) return 0 ;;
    *) return 1 ;;
  esac
}

aws_install_actions() {
  jq -r '.permissions[] | select(.purpose == "install" and .name != "iam:CreateServiceLinkedRole") | .name' "$1"
}

aws_dry_runs() {
  cat <<'EOF'
ec2:AllocateAddress|ec2 allocate-address --domain vpc
ec2:AssociateRouteTable|ec2 associate-route-table --route-table-id rtb-0123456789abcdef0 --subnet-id subnet-0123456789abcdef0
ec2:AttachInternetGateway|ec2 attach-internet-gateway --internet-gateway-id igw-0123456789abcdef0 --vpc-id vpc-0123456789abcdef0
ec2:CreateInternetGateway|ec2 create-internet-gateway
ec2:CreateLaunchTemplate|ec2 create-launch-template --launch-template-name eks-polar-sky-access-check --launch-template-data {}
ec2:CreateRoute|ec2 create-route --route-table-id rtb-0123456789abcdef0 --destination-cidr-block 0.0.0.0/0 --gateway-id igw-0123456789abcdef0
ec2:CreateRouteTable|ec2 create-route-table --vpc-id vpc-0123456789abcdef0
ec2:CreateSecurityGroup|ec2 create-security-group --group-name eks-polar-sky-access-check --description access-check --vpc-id vpc-0123456789abcdef0
ec2:CreateSubnet|ec2 create-subnet --vpc-id vpc-0123456789abcdef0 --cidr-block 10.0.0.0/24
ec2:CreateVpc|ec2 create-vpc --cidr-block 10.0.0.0/16
ec2:DescribeAddresses|ec2 describe-addresses
ec2:DescribeAddressesAttribute|ec2 describe-addresses-attribute --attribute domain-name
ec2:DescribeAvailabilityZones|ec2 describe-availability-zones
ec2:DescribeInternetGateways|ec2 describe-internet-gateways
ec2:DescribeLaunchTemplateVersions|ec2 describe-launch-template-versions --launch-template-name eks-polar-sky-access-check
ec2:DescribeLaunchTemplates|ec2 describe-launch-templates
ec2:DescribeNatGateways|ec2 describe-nat-gateways
ec2:DescribeNetworkAcls|ec2 describe-network-acls
ec2:DescribeNetworkInterfaces|ec2 describe-network-interfaces
ec2:DescribeRouteTables|ec2 describe-route-tables
ec2:DescribeSecurityGroups|ec2 describe-security-groups
ec2:DescribeSubnets|ec2 describe-subnets
ec2:DescribeVpcAttribute|ec2 describe-vpc-attribute --vpc-id vpc-0123456789abcdef0 --attribute enableDnsSupport
ec2:DescribeVpcs|ec2 describe-vpcs
ec2:RevokeSecurityGroupEgress|ec2 revoke-security-group-egress --group-id sg-0123456789abcdef0 --protocol -1 --cidr 0.0.0.0/0
EOF
}

aws_identity() {
  local caller role_name session arn
  if ! aws_cli sts get-caller-identity --output json >"${work}/eks-identity.json" 2>"${work}/eks-identity.error"; then
    return 1
  fi
  caller="$(jq -r '.Arn // empty' "${work}/eks-identity.json")"
  aws_account="$(jq -r '.Account // empty' "${work}/eks-identity.json")"
  aws_partition="$(printf '%s' "${caller}" | cut -d: -f2)"
  aws_simulation=yes
  case "${caller}" in
    arn:*:sts::*:assumed-role/*)
      role_name="$(printf '%s' "${caller}" | cut -d: -f6 | cut -d/ -f2)"
      session="$(printf '%s' "${caller}" | cut -d: -f6 | cut -d/ -f3-)"
      arn="$(aws_cli iam get-role --role-name "${role_name}" --query Role.Arn --output text 2>/dev/null)"
      case "${arn}" in
        arn:*:iam::*:role/*) aws_principal="${arn}" ;;
        *) aws_principal="arn:${aws_partition}:iam::${aws_account}:role/${role_name}" ;;
      esac
      aws_who="role ${aws_principal}"
      context where "AWS principal" "role ${aws_principal} (signed in as session ${session})"
      ;;
    arn:*:iam::*:user/*)
      aws_principal="${caller}"
      aws_who="IAM user ${aws_principal}"
      context where "AWS principal" "${aws_who}"
      ;;
    arn:*:iam::*:root)
      aws_principal="${caller}"
      aws_who="the root user of AWS account ${aws_account}"
      aws_simulation=root
      context where "AWS principal" "${aws_who}"
      ;;
    *)
      aws_principal="${caller}"
      aws_who="${caller}"
      aws_simulation=no
      aws_simulation_words="the AWS policy simulator cannot test a sign-in of this kind (${caller})"
      context where "AWS principal" "${aws_who}"
      ;;
  esac
}

aws_simulation_groups() {
  local list="$1" region="$2"
  aws_install_actions "${list}" | jq -Rn '[inputs | select(length > 0)]' >"${work}/eks-install-actions.json"
  jq -c --slurpfile install "${work}/eks-install-actions.json" --arg region "${region}" "${aws_sample_program}"'
    $install[0] as $install
    | [.Statement[] | select(.Effect == "Allow")] as $statements
    | ($statements[] | . as $statement
        | [(.Action | as_list)[] | select(. as $action | $install | any(. == $action))] as $actions
        | select(($actions | length) > 0)
        | (.Resource | as_list)[] as $resource
        | ($statement | context_sets)[] as $context
        | {actions: $actions, resource: ($resource | sample($region)), context: $context}),
      ([$install[] | select(. as $action | [$statements[] | (.Action | as_list)[]] | any(. == $action) | not)] as $rest
        | select(($rest | length) > 0)
        | {actions: $rest, resource: "*", context: []})' "${work}/eks-policy.json"
}

aws_simulate() {
  local out="$1" error="$2" resource="$3" context_entries="$4" actions="$5"
  set -- iam simulate-principal-policy --policy-source-arn "${aws_principal}" --action-names ${actions}
  [ "${resource}" = "*" ] || set -- "$@" --resource-arns "${resource}"
  [ -z "${context_entries}" ] || set -- "$@" --context-entries ${context_entries}
  aws_cli "$@" --output json >"${out}" 2>"${error}"
}

aws_simulate_group() {
  local group="$1" index="$2" resource context_entries chunk action part=0 out
  resource="$(printf '%s' "${group}" | jq -r '.resource')"
  context_entries="$(printf '%s' "${group}" | jq -r '[.context[] | "ContextKeyName=\(.key),ContextKeyValues=\(.value),ContextKeyType=string"] | join(" ")')"
  printf '%s' "${group}" | jq -r --argjson size "${aws_simulation_batch}" '.actions as $actions | range(0; $actions | length; $size) as $at | $actions[$at:$at + $size] | join(" ")' \
    >"${work}/eks-chunks-${index}"
  while IFS= read -r chunk; do
    part=$((part + 1))
    out="${work}/eks-simulation-${index}-${part}"
    if aws_simulate "${out}.json" "${out}.error" "${resource}" "${context_entries}" "${chunk}" &&
      jq -e '.EvaluationResults | type == "array"' "${out}.json" >/dev/null 2>&1; then
      jq -r '.EvaluationResults[]
        | [.EvalActionName, .EvalDecision,
           (if .OrganizationsDecisionDetail.AllowedByOrganizations == false then "organizations"
            elif .PermissionsBoundaryDecisionDetail.AllowedByPermissionsBoundary == false then "boundary"
            else "-" end)]
        | @tsv' "${out}.json" >>"${work}/eks-results"
    elif aws_denied "${out}.error" && [ "${index}" -eq 1 ] && [ "${part}" -eq 1 ]; then
      aws_simulation=no
      aws_simulation_words="you may not use the AWS policy simulator (iam:SimulatePrincipalPolicy)"
      return 1
    elif [ "$(aws_error_code "${out}.error")" = NoSuchEntity ] && [ "${index}" -eq 1 ] && [ "${part}" -eq 1 ]; then
      aws_simulation=no
      aws_simulation_words="the AWS policy simulator does not know ${aws_principal}, which happens when the path of an IAM Identity Center role could not be read"
      return 1
    else
      for action in ${chunk}; do
        printf '%s\terror\t%s\n' "${action}" "$(aws_error_words "${out}.error")" >>"${work}/eks-results"
      done
    fi
  done <"${work}/eks-chunks-${index}"
}

aws_dry_run() {
  local action="$1" command="$2" out="${work}/eks-dry-run.error"
  aws_cli ${command} --dry-run --region "${CLUSTER_REGION}" >/dev/null 2>"${out}"
  case "$(aws_error_code "${out}")" in
    DryRunOperation) printf '%s\tallowed\t-\n' "${action}" ;;
    UnauthorizedOperation) printf '%s\tmissing\t-\n' "${action}" ;;
    *) printf '%s\terror\t%s\n' "${action}" "the dry run did not answer whether it is allowed ($(aws_error_words "${out}"))" ;;
  esac
}

aws_dry_run_results() {
  local action command
  aws_dry_runs >"${work}/eks-dry-runs"
  while IFS='|' read -r action command; do
    grep -Fxq -- "${action}" "${work}/eks-install-action-names" || continue
    aws_dry_run "${action}" "${command}"
  done <"${work}/eks-dry-runs" >"${work}/eks-results"
  context timing "" "On AWS, an IAM change can take about a minute to reach EC2, so the person waits a minute before running the check again."
}

aws_states() {
  local list="$1"
  jq -r --rawfile results "${work}/eks-results" --arg simulation "${aws_simulation}" --arg words "${aws_simulation_words}" '
    ($results | split("\n") | map(select(length > 0) | split("\t") | {action: .[0], decision: .[1], detail: .[2]})) as $rows
    | .permissions[] | select(.purpose == "install" and .name != "iam:CreateServiceLinkedRole") | .name as $action
    | [$rows[] | select(.action == $action)] as $mine
    | if $simulation == "root" then [$action, "allowed", "-"]
      elif ($mine | length) == 0 and $simulation == "no" then [$action, "unknown", ($words + ", and a dry run cannot test it")]
      elif ($mine | length) == 0 then [$action, "unknown", "the policy simulator gave no answer for it"]
      elif any($mine[]; .decision == "explicitDeny") then [$action, "refused", "explicit-" + ([$mine[] | select(.decision == "explicitDeny") | .detail] | first)]
      elif any($mine[]; .decision == "implicitDeny" and .detail != "-") then [$action, "refused", "implicit-" + ([$mine[] | select(.decision == "implicitDeny" and .detail != "-") | .detail] | first)]
      elif any($mine[]; .decision == "implicitDeny" or .decision == "missing") then [$action, "missing", "-"]
      elif any($mine[]; .decision == "error") then [$action, "unknown", ([$mine[] | select(.decision == "error") | .detail] | first)]
      elif all($mine[]; .decision == "allowed") then [$action, "allowed", "-"]
      else [$action, "unknown", "the policy simulator answered " + ([$mine[] | .decision] | unique | join(", "))]
      end
    | @tsv' "${list}"
}

aws_refusal_words() {
  case "$1" in
    explicit-organizations) printf 'an organization policy (service control policy) of the account denies it' ;;
    explicit-boundary) printf 'the permissions boundary of %s denies it' "${aws_who}" ;;
    explicit-*) printf 'a deny statement refuses it, in one of the policies of %s, in an organization policy or in a permissions boundary' "${aws_who}" ;;
    implicit-organizations) printf 'the organization policies (service control policies) of the account do not allow it' ;;
    *) printf 'the permissions boundary of %s does not allow it' "${aws_who}" ;;
  esac
}

aws_root_permissions() {
  local where="$1" subject="organization policies of $1" organization
  local limited="you signed in as the root user, which may do everything the install does unless an organization policy limits the account"
  local confirm="its organization policies (service control policies) may still refuse actions to the root user, which the check cannot read. Please confirm they refuse none of the actions the install uses"
  if aws_cli organizations describe-organization --output json >"${work}/eks-organization.json" 2>"${work}/eks-organization.error"; then
    organization="$(jq -r '.Organization.Id // empty' "${work}/eks-organization.json" 2>/dev/null)"
    finding ALLOWED permissions "" "actions in ${where}" "${limited}"
    finding UNKNOWN organization "" "${subject}" "the account belongs to ${organization:+organization }${organization:-an organization}, and ${confirm}"
  elif [ "$(aws_error_code "${work}/eks-organization.error")" = AWSOrganizationsNotInUseException ]; then
    finding ALLOWED permissions "" "actions in ${where}" "you signed in as the root user, which may do everything the install does, and the account belongs to no organization whose policies could limit it"
  else
    finding ALLOWED permissions "" "actions in ${where}" "${limited}"
    finding UNKNOWN organization "" "${subject}" "the check could not tell whether the account belongs to an organization ($(aws_error_words "${work}/eks-organization.error")). If it does, ${confirm}"
  fi
}

aws_permissions() {
  local list="$1" region="$2" where="AWS account ${aws_account}" group index=0 held total action state detail data reason words
  jq --arg account "${aws_account}" --arg partition "${aws_partition}" \
    'walk(if type == "string" then gsub("ACCOUNT_ID"; $account) | gsub("^arn:aws:"; "arn:" + $partition + ":") else . end)' \
    "${access_folder}/eks-policy.json" >"${work}/eks-policy.json"
  aws_install_actions "${list}" >"${work}/eks-install-action-names"
  : >"${work}/eks-results"
  if [ "${aws_simulation}" = yes ]; then
    aws_simulation_groups "${list}" "${region}" >"${work}/eks-groups"
    while IFS= read -r group; do
      index=$((index + 1))
      aws_simulate_group "${group}" "${index}" || break
    done <"${work}/eks-groups"
  fi
  [ "${aws_simulation}" != no ] || aws_dry_run_results
  aws_states "${list}" >"${work}/eks-states"
  total="$(wc -l <"${work}/eks-states" | tr -d ' ')"
  held="$(awk -F '\t' '$2 == "allowed"' "${work}/eks-states" | wc -l | tr -d ' ')"
  if [ "${aws_simulation}" = root ]; then
    aws_root_permissions "${where}"
  elif [ "${held}" -eq "${total}" ]; then
    finding ALLOWED permissions "" "actions in ${where}" "you hold all ${total} the install uses here"
  elif [ "${held}" -gt 0 ]; then
    finding ALLOWED permissions "" "actions in ${where}" "you hold ${held} of the ${total} the install uses here; the others follow"
  fi
  : >"${work}/eks-refused"
  while IFS="${aws_tab}" read -r action state detail; do
    [ "${state}" != allowed ] || continue
    data="$(jq -c --arg name "${action}" --arg where "${where}" '.permissions[] | select(.name == $name) | {name, where: $where, granted_by, reason}' "${list}")"
    reason="$(printf '%s' "${data}" | jq -r '.reason')"
    case "${state}" in
      missing)
        finding MISSING permission "" "action ${action} in ${where}" "${reason}" \
          "attach the policy in this request to ${aws_who}, or add ${action} to a policy it holds" "${data}"
        ;;
      refused)
        words="$(aws_refusal_words "${detail}")"
        printf -- '- `%s`: %s.\n' "${action}" "${words}" >>"${work}/eks-refused"
        finding MISSING permission "" "action ${action} in ${where}" "${words}. ${reason}" \
          "lift what refuses ${action} for ${aws_who}: ${words}. Attaching a policy does not help while it is refused" "${data}"
        ;;
      *)
        finding UNKNOWN permission "" "action ${action} in ${where}" "${detail}, so the check could not tell whether it is held" "" "${data}"
        ;;
    esac
  done <"${work}/eks-states"
  if [ -s "${work}/eks-refused" ]; then
    {
      printf '## Refused by a policy\n\n'
      printf 'A deny statement, an organization policy (service control policy) or a permissions boundary refuses these actions to %s, so attaching the policy in this request does not give them. Please lift what refuses them:\n\n' "${aws_who}"
      cat "${work}/eks-refused"
    } | request_section 30-eks-refused
  fi
}

aws_service_linked_roles() {
  local list="$1" roles_ok="$2" service reason role_name subject out decision detail
  jq -r '.service_linked_roles[] | [.service, (.reason | capture("^(?<name>AWSServiceRoleFor[A-Za-z0-9]+)").name // "AWSServiceRole"), .reason] | @tsv' \
    "${list}" >"${work}/eks-service-linked-roles"
  while IFS="${aws_tab}" read -r service role_name reason; do
    subject="service-linked role ${role_name} in AWS account ${aws_account}"
    if [ "${roles_ok}" = yes ] && jq -e --arg path "/aws-service-role/${service}/" 'any(.[]; .path == $path)' "${work}/eks-roles.json" >/dev/null; then
      finding ALLOWED service_linked_role "" "${subject}" "exists"
      continue
    fi
    case "${aws_simulation}" in
      root) finding ALLOWED service_linked_role "" "${subject}" "does not exist yet; AWS creates it when the install first needs it" ; continue ;;
      no)
        finding UNKNOWN service_linked_role "" "${subject}" "$([ "${roles_ok}" = yes ] && printf 'it does not exist yet' || printf 'the check could not list the service-linked roles'), and ${aws_simulation_words}, so the check could not tell whether you may create it. ${reason}"
        continue
        ;;
    esac
    out="${work}/eks-service-linked-role-${service}"
    if aws_simulate "${out}.json" "${out}.error" "arn:${aws_partition}:iam::${aws_account}:role/aws-service-role/${service}/${role_name}" \
      "ContextKeyName=iam:AWSServiceName,ContextKeyValues=${service},ContextKeyType=string" iam:CreateServiceLinkedRole &&
      jq -e '.EvaluationResults | type == "array"' "${out}.json" >/dev/null 2>&1; then
      decision="$(jq -r '[.EvaluationResults[].EvalDecision] | if length > 0 and all(. == "allowed") then "allowed" elif any(. == "explicitDeny") then "explicitDeny" else "implicitDeny" end' "${out}.json")"
      detail="$(jq -r '[.EvaluationResults[] | if .OrganizationsDecisionDetail.AllowedByOrganizations == false then "organizations" elif .PermissionsBoundaryDecisionDetail.AllowedByPermissionsBoundary == false then "boundary" else empty end] | first // "-"' "${out}.json")"
    else
      decision=error
      detail="$(aws_error_words "${out}.error")"
    fi
    if [ "${roles_ok}" != yes ] && [ "${decision}" != allowed ]; then
      finding UNKNOWN service_linked_role "" "${subject}" "the check could not list the service-linked roles, so it could not tell whether this one exists. ${reason}"
      continue
    fi
    case "${decision}" in
      allowed) finding ALLOWED service_linked_role "" "${subject}" "$([ "${roles_ok}" = yes ] && printf 'does not exist yet; you may create it, and AWS creates it when the install first needs it' || printf 'you may create it if it does not exist')" ;;
      implicitDeny)
        if [ "${detail}" = "-" ]; then
          finding MISSING service_linked_role "Service-linked roles" "${subject}" "it does not exist yet, and you may not create it (iam:CreateServiceLinkedRole). ${reason}" \
            "create it in AWS account ${aws_account} with aws iam create-service-linked-role --aws-service-name ${service}, or attach the policy in this request to ${aws_who}, which lets it create the role"
        else
          finding MISSING service_linked_role "Service-linked roles" "${subject}" "it does not exist yet, and $(aws_refusal_words "implicit-${detail}"). ${reason}" \
            "create it in AWS account ${aws_account} with aws iam create-service-linked-role --aws-service-name ${service}"
        fi
        ;;
      explicitDeny)
        finding MISSING service_linked_role "Service-linked roles" "${subject}" "it does not exist yet, and $(aws_refusal_words "explicit-${detail}"). ${reason}" \
          "create it in AWS account ${aws_account} with aws iam create-service-linked-role --aws-service-name ${service}"
        ;;
      *) finding UNKNOWN service_linked_role "" "${subject}" "it does not exist yet, and the check could not tell whether you may create it (${detail}). ${reason}" ;;
    esac
  done <"${work}/eks-service-linked-roles"
}

aws_quota_usage() {
  local code="$1" region="$2"
  case "${code}" in
    L-F678F1CE) aws_cli ec2 describe-vpcs --region "${region}" --query 'Vpcs[].VpcId' --output json ;;
    L-0263D0A3) aws_cli ec2 describe-addresses --region "${region}" --query 'Addresses[].AllocationId' --output json ;;
    L-A4707A72) aws_cli ec2 describe-internet-gateways --region "${region}" --query 'InternetGateways[].InternetGatewayId' --output json ;;
    L-1194D53C) aws_cli eks list-clusters --region "${region}" --query 'clusters' --output json ;;
    L-848C634D) aws_cli efs describe-file-systems --region "${region}" --query 'FileSystems[].FileSystemId' --output json ;;
    *) return 1 ;;
  esac 2>/dev/null | jq -er 'if type == "array" then length else empty end' 2>/dev/null
}

aws_replica_words() {
  if [ "$2" -gt 0 ] && [ "${replicas}" -eq 1 ]; then
    printf ' (with 1 replica of the inference model)'
  elif [ "$2" -gt 0 ] && [ "${replicas}" -lt 3 ]; then
    printf ' (with %s replicas of the inference model)' "${replicas}"
  fi
}

aws_quota() {
  local region="$1" service="$2" code="$3" name="$4" unit="$5" need="$6" per="$7" out="${work}/eks-quota-${3}"
  local subject limit usage free at_least needs data where
  where="region ${region} of AWS account ${aws_account}"
  subject="quota ${name} (${code}) in region ${region}"
  needs="the install needs ${need}$([ "${unit}" = vCPU ] && printf ' vCPUs')$(aws_replica_words "${need}" "${per}")"
  if ! aws_cli service-quotas get-service-quota --service-code "${service}" --quota-code "${code}" --region "${region}" --output json \
    >"${out}.json" 2>"${out}.error"; then
    if [ "$(aws_error_code "${out}.error")" = NoSuchResourceException ]; then
      aws_cli service-quotas get-aws-default-service-quota --service-code "${service}" --quota-code "${code}" --region "${region}" --output json \
        >"${out}.json" 2>"${out}.error" || : >"${out}.json"
    else
      : >"${out}.json"
    fi
  fi
  limit="$(jq -r '.Quota.Value // empty | floor' "${out}.json" 2>/dev/null)"
  if [ -z "${limit}" ]; then
    if aws_denied "${out}.error"; then
      finding UNKNOWN quota "" "${subject}" "you may not read quotas through Service Quotas (servicequotas:GetServiceQuota and servicequotas:GetAWSDefaultServiceQuota), so the check could not read it. The ${needs#the }"
    else
      finding UNKNOWN quota "" "${subject}" "the check could not read it: $(aws_error_words "${out}.error"). The ${needs#the }"
    fi
    return 0
  fi
  usage="$(aws_quota_usage "${code}" "${region}")"
  if [ -n "${usage}" ]; then
    free=$((limit - usage))
    at_least=$((usage + need))
    data="$(jq -cn --arg name "${name} (${code})" --arg where "${where}" --argjson limit "${limit}" --argjson usage "${usage}" --argjson at_least "${at_least}" \
      '{name: $name, where: $where, limit: $limit, usage: $usage, at_least: $at_least}')"
    if [ "${free}" -ge "${need}" ]; then
      finding ALLOWED quota "" "${subject}" "${free} free of ${limit}; ${needs}"
    else
      finding MISSING quota "" "${subject}" "${free} free of ${limit} (${usage} in use); ${needs}" \
        "raise quota ${name} (${code}, service ${service}) in ${where} to at least ${at_least}, in the Service Quotas console" "${data}"
    fi
    return 0
  fi
  data="$(jq -cn --arg name "${name} (${code})" --arg where "${where}" --argjson limit "${limit}" --argjson at_least "${need}" \
    '{name: $name, where: $where, limit: $limit, usage: null, at_least: $at_least}')"
  if [ "${limit}" -ge "${need}" ]; then
    finding ALLOWED quota "" "${subject}" "the limit is ${limit}; ${needs}. AWS reports this limit but not what is in use, so the check compares the limit alone"
  else
    finding MISSING quota "" "${subject}" "the limit is ${limit}; ${needs}" \
      "raise quota ${name} (${code}, service ${service}) in ${where} to at least ${need}, plus what the account already uses, in the Service Quotas console" "${data}"
  fi
}

aws_quotas() {
  local list="$1" region="$2" service code name unit need per
  jq -r --argjson replicas "${replicas}" '.quotas[] | [.service, .code, .name, .unit, ([.needed - (3 - $replicas) * .per_inference_replica, 0] | max), .per_inference_replica] | @tsv' \
    "${list}" >"${work}/eks-quota-lines"
  while IFS="${aws_tab}" read -r service code name unit need per; do
    aws_quota "${region}" "${service}" "${code}" "${name}" "${unit}" "${need}" "${per}"
  done <"${work}/eks-quota-lines"
}

aws_instance_type_offerings() {
  local region="$1" types type missing=""
  types="$(printf '%s' "${aws_instance_types}" | tr ' ' ',')"
  if ! aws_cli ec2 describe-instance-type-offerings --location-type region --filters "Name=instance-type,Values=${types}" --region "${region}" \
    --query 'InstanceTypeOfferings[].InstanceType' --output json >"${work}/eks-offerings.json" 2>"${work}/eks-offerings.error" ||
    ! jq -e 'type == "array"' "${work}/eks-offerings.json" >/dev/null 2>&1; then
    if aws_denied "${work}/eks-offerings.error"; then
      finding UNKNOWN instance_types "" "instance types ${aws_instance_types} in region ${region}" "you may not list the instance types offered (ec2:DescribeInstanceTypeOfferings), so the check could not tell whether AWS offers them here"
    else
      finding UNKNOWN instance_types "" "instance types ${aws_instance_types} in region ${region}" "the check could not list them: $(aws_error_words "${work}/eks-offerings.error")"
    fi
    return 0
  fi
  for type in ${aws_instance_types}; do
    if ! jq -e --arg type "${type}" 'any(.[]; . == $type)' "${work}/eks-offerings.json" >/dev/null; then
      missing="${missing} ${type}"
      finding MISSING instance_types "Region" "instance type ${type} in region ${region}" "AWS does not offer it in this region, and the cluster's server groups use it" \
        "nothing to grant: AWS does not offer ${type} in region ${region}, so the person chooses another region"
    fi
  done
  [ -n "${missing}" ] || finding ALLOWED instance_types "" "instance types ${aws_instance_types} in region ${region}" "all offered"
}

aws_name_taken() {
  local kind="$1" name="$2" where="$3" article=a
  local subject="${kind} name ${name} in ${where}"
  case "${kind}" in
    IAM*) article=an ;;
  esac
  if grep -Fxq -- "${name}" "${work}/eks-state-names"; then
    finding ALLOWED name "" "${subject}" "taken by this install itself, from an earlier run its recipe folder remembers"
  else
    finding MISSING name "Names the install creates" "${subject}" "${article} ${kind} with this name already exists, and this install did not create it" \
      "tell the person what the ${kind} ${name} in ${where} is, and remove it if nothing needs it: the install cannot build over it. IAM names hold across every region of the account, so it may belong to an install in another region"
  fi
}

aws_names() {
  local region="$1" roles_ok="$2" where="AWS account ${aws_account}" name found
  jq -r '[.resources[]?.instances[]?.attributes | (.name?) | strings] | .[]' \
    "${install_folder}/on-prem-infrastructure-eks/terraform.tfstate" >"${work}/eks-state-names" 2>/dev/null || : >"${work}/eks-state-names"
  if aws_cli eks describe-cluster --name "${aws_cluster_name}" --region "${region}" --query cluster.status --output text \
    >"${work}/eks-cluster.out" 2>"${work}/eks-cluster.error"; then
    aws_name_taken cluster "${aws_cluster_name}" "region ${region} of ${where}"
  elif [ "$(aws_error_code "${work}/eks-cluster.error")" = ResourceNotFoundException ]; then
    finding ALLOWED name "" "cluster name ${aws_cluster_name} in region ${region} of ${where}" "free"
  else
    finding UNKNOWN name "" "cluster name ${aws_cluster_name} in region ${region} of ${where}" "the check could not look it up: $(aws_error_words "${work}/eks-cluster.error")"
  fi
  if [ "${roles_ok}" = yes ]; then
    found=no
    for name in $(jq -r --arg prefix "${aws_cluster_name}-" '.[] | select(.name | startswith($prefix)) | .name' "${work}/eks-roles.json"); do
      found=yes
      aws_name_taken "IAM role" "${name}" "${where}"
    done
    [ "${found}" = yes ] || finding ALLOWED name "" "IAM role names starting ${aws_cluster_name}- in ${where}" "free"
  else
    finding UNKNOWN name "" "IAM role names starting ${aws_cluster_name}- in ${where}" "the check could not list the IAM roles: $(aws_error_words "${work}/eks-roles.error")"
  fi
  if aws_cli iam list-policies --scope Local --query 'Policies[].PolicyName' --output json >"${work}/eks-policies.json" 2>"${work}/eks-policies.error" &&
    jq -e 'type == "array"' "${work}/eks-policies.json" >/dev/null 2>&1; then
    found=no
    for name in $(jq -r --arg prefix "${aws_cluster_name}-" '.[] | select(startswith($prefix))' "${work}/eks-policies.json"); do
      found=yes
      aws_name_taken "IAM policy" "${name}" "${where}"
    done
    [ "${found}" = yes ] || finding ALLOWED name "" "IAM policy names starting ${aws_cluster_name}- in ${where}" "free"
  else
    finding UNKNOWN name "" "IAM policy names starting ${aws_cluster_name}- in ${where}" "the check could not list the IAM policies: $(aws_error_words "${work}/eks-policies.error")"
  fi
}

aws_request_policy() {
  jq --slurpfile list "${access_folder}/eks.json" --arg sid "${aws_check_statement}" '
    def as_list: if type == "array" then . else [.] end;
    def among($names): . as $name | $names | any(. == $name);
    [$list[0].permissions[] | select(.purpose == "check") | .name] as $checks
    | [.Statement[] | (.Action | as_list)[] | select(among($checks))] as $found
    | [$checks[] | select(among($found))] as $moved
    | .Statement |= (
        [.[]
          | if any((.Action | as_list)[]; among($moved)) then .Action |= [as_list[] | select(among($moved) | not)] else . end
          | select((.Action | as_list | length) > 0)]
        + (if ($moved | length) > 0 then [{Sid: $sid, Effect: "Allow", Action: $moved, Resource: "*"}] else [] end))' \
    "${work}/eks-policy.json"
}

request_grants_eks() {
  jq -es 'any(.[]; .target == "eks" and .status != "ALLOWED" and .waits_for == "" and (.kind == "permission" or .kind == "service_linked_role"))' \
    "${work}/findings.jsonl" >/dev/null || return 0
  printf '### The new EKS cluster\n\n'
  printf 'Create this IAM policy in AWS account %s and attach it to %s. It holds every action the install uses, each limited to the resources the install creates where AWS allows that.\n\n' "${aws_account}" "${aws_who}"
  printf 'Its last statement, `%s`, is optional: building the cluster does not need it, but it holds the reads the access check uses, so the check can confirm this grant when the person runs it again. Without it, that run reports what those reads cover as could not be checked.\n\n' "${aws_check_statement}"
  printf '```json\n'
  aws_request_policy
  printf '```\n\n'
  printf 'Or attach these AWS managed policies to %s, which grant more than the install needs:\n\n' "${aws_who}"
  jq -r '.roles[] | select(.purpose == "install") | "- `\(.name)`: \(.reason)"' "${access_folder}/eks.json"
  printf '\n'
  if jq -es 'any(.[]; .target == "eks" and .kind == "permission" and .status != "ALLOWED" and .waits_for == "")' "${work}/findings.jsonl" >/dev/null; then
    printf 'The appendix lists each action that is missing or could not be checked, with the managed policy that grants it.\n\n'
  fi
}

prepare_target_eks() {
  if [ "${POLAR_SKY_DEPLOYMENT_MODEL:-on_prem}" = cloud ]; then
    problem "eks: a Cloud install builds no cluster, and POLAR_SKY_DEPLOYMENT_MODEL is cloud"
  fi
  if [ -z "${CLUSTER_REGION:-}" ]; then
    problem "eks: CLUSTER_REGION is missing from values.env"
  elif ! printf '%s' "${CLUSTER_REGION}" | grep -Eq "${aws_region_pattern}"; then
    problem "eks: CLUSTER_REGION must be an AWS region such as us-east-1, not ${CLUSTER_REGION}"
  fi
  if ! command -v aws >/dev/null 2>&1; then
    problem "eks: the AWS CLI (aws) is not installed"
    return 0
  fi
  aws_cli sts get-caller-identity --output json >/dev/null 2>&1 ||
    problem "eks: the AWS CLI is not signed in${AWS_PROFILE:+ for profile ${AWS_PROFILE}}; sign in with the AWS account the install uses, then run the check again"
}

check_target_eks() {
  local region="${CLUSTER_REGION}" list="${access_folder}/eks.json" roles_ok=yes
  context title "The new EKS cluster"
  if ! aws_identity; then
    finding UNKNOWN identity "" "AWS sign-in" "the check could not read who the AWS CLI is signed in as: $(aws_error_words "${work}/eks-identity.error")"
    return 0
  fi
  printf 'EKS cluster in AWS account %s, region %s, as %s\n' "${aws_account}" "${region}" "${aws_who}"
  context who "" "${aws_who}"
  context where "AWS account" "${aws_account}"
  context where "Region" "${region}"
  context scope account "AWS account ${aws_account}"
  context term permission action
  context term permissions actions
  context term roles "managed policies"
  context term grants "Policy to attach"
  context term quota_note "AWS reports the limit of some quotas but not what is in use, so add what the account already runs to those."
  aws_permissions "${list}" "${region}"
  if ! aws_cli iam list-roles --query 'Roles[].{name: RoleName, path: Path}' --output json >"${work}/eks-roles.json" 2>"${work}/eks-roles.error" ||
    ! jq -e 'type == "array"' "${work}/eks-roles.json" >/dev/null 2>&1; then
    roles_ok=no
  fi
  aws_service_linked_roles "${list}" "${roles_ok}"
  aws_quotas "${list}" "${region}"
  aws_instance_type_offerings "${region}"
  aws_names "${region}" "${roles_ok}"
}
