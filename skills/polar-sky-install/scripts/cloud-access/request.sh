#!/usr/bin/env bash
# Writes the access request for check-cloud-access.sh from its findings, its context lines, the access lists and the sections the targets add.

role_cover_program='
def among($names): . as $item | $names | any(. == $item);
def grants($role; $names): [.permissions[] | select(.name | among($names)) | select(.granted_by | any(. == $role)) | .name];
def cover($names):
  . as $list
  | [.roles[] | select(.purpose == "install")] as $roles
  | def pick($left; $chosen):
      if ($left | length) == 0 then $chosen
      else
        [$roles[] | . as $role | {role: $role, names: ($list | grants($role.name; $left))} | select((.names | length) > 0)] as $candidates
        | if ($candidates | length) == 0 then $chosen
          else ($candidates | sort_by(-(.names | length)) | .[0]) as $best
          | pick([$left[] | select(among($best.names) | not)]; $chosen + [$best.role])
          end
      end;
    pick($names; [])
  | sort_by(.name as $name | $roles | map(.name) | index($name));
def cell: tostring | gsub("[|]"; "\\|") | gsub("\n"; " ");
def term($context; $target; $label; $default): ([$context[] | select(.target == $target and .kind == "term" and .label == $label) | .value] | first) // $default;
def unique_in_order: reduce .[] as $item ([]; if any(.[]; . == $item) then . else . + [$item] end);
def capitalized: (.[0:1] | ascii_upcase) + .[1:];
'

role_cover() {
  jq -r --argjson names "$2" "${role_cover_program} cover(\$names) | .[].name" "$1"
}

target_has_items() {
  jq -es --arg target "$1" 'any(.[]; .target == $target and .status != "ALLOWED" and .waits_for == "")' "${work}/findings.jsonl" >/dev/null
}

target_term() {
  jq -rs --arg target "$1" --arg label "$2" --arg default "$3" "${role_cover_program}"' term(.; $target; $label; $default)' "${work}/context.jsonl"
}

request_where() {
  local target
  printf '## Who and where\n\n'
  for target in ${targets}; do
    target_has_items "${target}" || continue
    jq -rs --arg target "${target}" '
      ([.[] | select(.target == $target and .kind == "title") | .label] | first // $target) as $title
      | "### \($title)\n", (.[] | select(.target == $target and .kind == "where") | "- \(.label): \(.value)"), ""' \
      "${work}/context.jsonl"
  done
}

request_default_grants() {
  local target="$1"
  jq -r --arg target "${target}" --slurpfile findings "${work}/findings.jsonl" --slurpfile context "${work}/context.jsonl" \
    "${role_cover_program}"'
    ([$findings[] | select(.target == $target and .status == "MISSING" and .kind == "permission" and .data.refused != true) | .data.name]) as $names
    | if ($names | length) == 0 then empty else
      cover($names) as $roles
      | [$context[] | select(.target == $target)] as $lines
      | ([$lines[] | select(.kind == "title") | .label] | first // $target) as $title
      | ([$lines[] | select(.kind == "who") | .value] | first // "the person") as $who
      | "### \($title)\n",
        ($roles | group_by(.scope)[] | .[0].scope as $scope
          | ([$lines[] | select(.kind == "scope" and .label == $scope) | .value] | first // $scope) as $where
          | "Grant \($who) \(if length == 1 then "this role" else "these roles" end) on \($where):\n", (.[] | "- `\(.name)`: \(.reason)"), "")
      end' "${access_folder}/${target}.json"
  if [ -f "${work}/grant-notes/${target}.txt" ] && jq -es --arg target "${target}" \
    'any(.[]; .target == $target and .status == "MISSING" and .kind == "permission")' "${work}/findings.jsonl" >/dev/null; then
    cat "${work}/grant-notes/${target}.txt"
    printf '\n'
  fi
}

request_grants() {
  local target hook headings="" nouns=""
  : >"${work}/grants.txt"
  for target in ${targets}; do
    hook="request_grants_$(function_name "${target}")"
    if type "${hook}" >/dev/null 2>&1; then
      "${hook}" >"${work}/grants-${target}.txt"
    else
      request_default_grants "${target}" >"${work}/grants-${target}.txt"
      [ ! -s "${work}/grants-${target}.txt" ] || nouns="${nouns}$(target_term "${target}" permissions permissions)
"
    fi
    if [ -s "${work}/grants-${target}.txt" ]; then
      cat "${work}/grants-${target}.txt" >>"${work}/grants.txt"
      headings="${headings}$(target_term "${target}" grants "Roles to grant")
"
    fi
  done
  [ -s "${work}/grants.txt" ] || return 0
  printf '## %s\n\n' "$(printf '%s' "${headings}" | jq -Rrn '[inputs | select(length > 0)] | unique | if length == 1 then .[0] else "Access to grant" end')"
  cat "${work}/grants.txt"
  if [ -n "${nouns}" ]; then
    printf 'The appendix lists the exact %s behind these roles, for an IT team that prefers a custom role.\n\n' \
      "$(printf '%s' "${nouns}" | jq -Rrn "${role_cover_program}"' [inputs | select(length > 0)] | unique_in_order | join(" and ")')"
  fi
}

request_quotas() {
  jq -r --slurpfile findings "${work}/findings.jsonl" --slurpfile context "${work}/context.jsonl" "${role_cover_program}"'
    [$findings[] | select(.status == "MISSING" and .kind == "quota")] as $quotas
    | if ($quotas | length) == 0 then empty else
      "## Quota increases\n",
      "| Quota | Where | Limit now | In use | Raise the limit to at least |",
      "| --- | --- | --- | --- | --- |",
      ($quotas[] | .data | "| `\(.name)` | \(.where | cell) | \(.limit // "not read") | \(.usage // "not reported") | \(.at_least) |"),
      "",
      ([$quotas[] | select(.data.usage == null) | .target] | unique_in_order
        | map(term($context; .; "quota_note"; "The check could not read what is in use for some of these, so add what already runs to the amount shown."))
        | unique_in_order | .[] | . + "\n")
    end' -n
}

request_generic() {
  jq -rs '
    [.[] | select(.status == "MISSING" and (.kind as $kind | ["permission", "quota", "new_project", "eligible_role"] | any(. == $kind) | not))] as $items
    | ($items | reduce .[].section as $section ([]; if any(.[]; . == $section) then . else . + [$section] end)) as $sections
    | $sections[] as $section
    | "## \($section)\n", ($items[] | select(.section == $section) | "- " + (.ask | (.[0:1] | ascii_upcase) + .[1:])), ""' \
    "${work}/findings.jsonl"
}

request_fragments() {
  local fragment
  for fragment in "${work}/$1"/*.txt; do
    [ -f "${fragment}" ] || continue
    cat "${fragment}"
    printf '\n'
  done
}

request_unknowns() {
  jq -r --slurpfile findings "${work}/findings.jsonl" --slurpfile context "${work}/context.jsonl" "${role_cover_program}"'
    def title($target): ([$context[] | select(.target == $target and .kind == "title") | .label] | first // $target);
    [$findings[] | select(.status == "UNKNOWN" and .waits_for == "")] as $unknown
    | if ($unknown | length) == 0 then empty else
      "## What the check could not confirm\n",
      "The check could not read these. Please confirm each one, or grant what it needs.\n",
      ($unknown | map(select(.kind == "permission")) | group_by([.target, .data.where, .reason])[]
        | .[0].target as $target
        | "- \(length) \(if length == 1 then term($context; $target; "permission"; "permission") else term($context; $target; "permissions"; "permissions") end) on \(.[0].data.where) (\(title($target)), listed in the appendix): \(.[0].reason)"),
      ($unknown[] | select(.kind != "permission") | "- \(.subject): \(.reason)"),
      ""
    end' -n
}

request_timing() {
  printf '## When it is done\n\n'
  printf 'A new grant can take a few minutes to apply. Please tell the person when it is done: they wait a few minutes, then run the check again, which should find nothing missing.\n'
  jq -rs '[.[] | select(.kind == "timing") | .value] | unique | .[] | "\n" + .' "${work}/context.jsonl"
  printf '\n'
}

request_permission_appendix() {
  local order
  order="$(printf '%s\n' ${targets} | jq -Rn '[inputs]')"
  jq -r --argjson order "${order}" --slurpfile findings "${work}/findings.jsonl" --slurpfile context "${work}/context.jsonl" \
    "${role_cover_program}"'
    def title($target): ([$context[] | select(.target == $target and .kind == "title") | .label] | first // $target);
    [$findings[] | select(.kind == "permission" and .status != "ALLOWED" and .waits_for == "")] as $permissions
    | if ($permissions | length) == 0 then empty else
      ([$order[] as $target | select(any($permissions[]; .target == $target)) | $target]) as $present
      | ($present | map(term($context; .; "permissions"; "permissions")) | unique_in_order | join(" and ")) as $plural
      | ($present | map(term($context; .; "permission"; "permission")) | unique_in_order | join(" or ")) as $singular
      | ($present | map(term($context; .; "roles"; "roles")) | unique_in_order | join(" or ")) as $roles
      | "## Appendix: exact \($plural)\n",
      "Every \($singular) that is missing or could not be checked, with the \($roles) that grant it.\n",
      ($order[] as $target
        | [$permissions[] | select(.target == $target)] as $rows
        | select(($rows | length) > 0)
        | "### \(title($target))\n",
          "| \(term($context; $target; "permission"; "permission") | capitalized) | Where | Status | Granted by | Why it is needed |",
          "| --- | --- | --- | --- | --- |",
          ($rows[] | "| `\(.data.name)` | \(.data.where | cell) | \(if .status == "MISSING" then "missing" else "could not be checked" end) | \(.data.granted_by | map("`" + . + "`") | join(", ")) | \(.data.reason | cell) |"),
          "")
    end' -n
}

write_request() {
  printf '# Access request for the Polar Sky install\n\n' &&
    printf 'The Polar Sky install checked, only reading, the cloud access it needs. This request lists what is missing and what the check could not confirm. Please grant what it asks for, or confirm what it could not check. It holds no passwords, keys or tokens.\n\n' &&
    request_where &&
    request_grants &&
    request_quotas &&
    request_generic &&
    request_fragments sections &&
    request_unknowns &&
    request_timing &&
    request_permission_appendix &&
    request_fragments appendix
}
