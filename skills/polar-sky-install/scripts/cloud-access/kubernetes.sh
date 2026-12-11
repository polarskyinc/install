#!/usr/bin/env bash
# The kubernetes target for check-cloud-access.sh: asks an existing cluster, with kubectl auth can-i, for each right the install needs there.

kubernetes_can_i() {
  local answer
  answer="$(kubectl auth can-i "$@" </dev/null 2>"${work}/kubernetes-can-i.error" | sed -n 1p)"
  case "${answer}" in
    yes*) printf 'yes' ;;
    no*) printf 'no' ;;
    *) printf 'error' ;;
  esac
}

prepare_target_kubernetes() {
  if [ "${POLAR_SKY_DEPLOYMENT_MODEL:-on_prem}" = cloud ]; then
    problem "kubernetes: a Cloud install uses no cluster, and POLAR_SKY_DEPLOYMENT_MODEL is cloud"
  fi
  if ! command -v kubectl >/dev/null 2>&1; then
    problem "kubernetes: kubectl is not installed"
    return 0
  fi
  [ -n "$(kubectl config current-context 2>/dev/null)" ] ||
    problem "kubernetes: kubectl has no current context; point it at the cluster the install uses"
}

check_target_kubernetes() {
  local list="${access_folder}/kubernetes.json" kubernetes_context namespace user who where held=0 total=0
  local name verb resource scope reason granted_by data answer words
  kubernetes_context="$(kubectl config current-context 2>/dev/null)"
  namespace="${POLAR_SKY_NAMESPACE:-$(jq -r '[.permissions[].namespace | strings] | first // "polar-sky-on-prem"' "${list}")}"
  user="$(kubectl auth whoami -o jsonpath='{.status.userInfo.username}' 2>/dev/null)"
  who="${user:-the user of kubectl context ${kubernetes_context}}"
  where="the cluster of kubectl context ${kubernetes_context}"
  printf 'Existing cluster of kubectl context %s, namespace %s, as %s\n' "${kubernetes_context}" "${namespace}" "${who}"
  context title "The existing Kubernetes cluster"
  context who "" "${who}"
  context where "Kubernetes user" "${who}"
  context where "Cluster" "kubectl context ${kubernetes_context}"
  context where "Namespace" "${namespace}"
  context scope cluster "${where}"
  if [ "$(kubernetes_can_i '*' '*' --all-namespaces)" = yes ]; then
    finding ALLOWED permissions "" "Kubernetes rights in ${where}" "you are a cluster administrator, so you hold every right the install needs"
    return 0
  fi
  jq -r --arg namespace "${namespace}" '.permissions[]
    | [(if .scope == "namespace" then "\(.verb) \(.resource) in \($namespace)" else "\(.verb) \(.resource)" end),
       .verb, .resource, .scope, .reason, (.granted_by | tojson)]
    | @tsv' "${list}" >"${work}/kubernetes-rights"
  : >"${work}/kubernetes-lines"
  while IFS="$(printf '\t')" read -r name verb resource scope reason granted_by; do
    total=$((total + 1))
    if [ "${scope}" = namespace ]; then
      answer="$(kubernetes_can_i "${verb}" "${resource}" --namespace "${namespace}")"
    else
      answer="$(kubernetes_can_i "${verb}" "${resource}")"
    fi
    if [ "${answer}" = yes ]; then
      held=$((held + 1))
      continue
    fi
    words="$(sed -n 1p "${work}/kubernetes-can-i.error" | cut -c 1-200)"
    printf '%s\t%s\t%s\t%s\t%s\n' "${answer}" "${name}" "${reason}" "${granted_by}" "${words:--}" >>"${work}/kubernetes-lines"
  done <"${work}/kubernetes-rights"
  if [ "${held}" -eq "${total}" ]; then
    finding ALLOWED permissions "" "Kubernetes rights in ${where}" "you hold all ${total} the install needs"
  elif [ "${held}" -gt 0 ]; then
    finding ALLOWED permissions "" "Kubernetes rights in ${where}" "you hold ${held} of the ${total} the install needs; the others follow"
  fi
  while IFS="$(printf '\t')" read -r answer name reason granted_by words; do
    data="$(jq -cn --arg name "${name}" --arg where "${where}" --arg reason "${reason}" --argjson granted_by "${granted_by}" \
      '{name: $name, where: $where, granted_by: $granted_by, reason: $reason}')"
    if [ "${answer}" = no ]; then
      finding MISSING permission "" "right ${name} in ${where}" "${reason}" \
        "bind ${who} to the cluster role cluster-admin in ${where}, or grant this right alone" "${data}"
    else
      finding UNKNOWN permission "" "right ${name} in ${where}" "kubectl could not ask the cluster (${words}), so the check could not tell whether it is held" "" "${data}"
    fi
  done <"${work}/kubernetes-lines"
}
