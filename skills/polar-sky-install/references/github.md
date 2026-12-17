# Connect GitHub

**Tell the person:** Polar Sky reads people, teams, repositories and sharing from GitHub, and reads and fixes file access, through two GitHub Apps that belong to their organization. The App that reads people also asks for Members write, so that it can later remove people from teams you approve; Polar Sky does not do that yet. You open each page with everything filled in, and the person only clicks.

Offer this when the person asks to connect GitHub, or when their organization uses it. It is not a phase and not part of the install plan. It is the same flow in Cloud and On-Prem, with the differences below.

## Start

Call `list_integration_kinds`. Go on only if it lists GitHub. If it does not, say exactly "GitHub isn't available in Polar Sky yet." and stop. Do not run the script, and do not guide the person through creating the Apps.

Call `get_install_values` and read `~/polar-sky-install/values.env` before the first `open`, as the next section says. The generic steps in the main skill file for other systems (the person saves a secret file and runs the upload command) do not apply: GitHub's two Apps are guided by `scripts/github-apps.sh`, and you run the upload yourself after the person's yes.

## Cloud or On-Prem

Decide before the first `open`. The deployment is On-Prem when `get_install_values` says `has_engine` is true or `values.env` records On-Prem (`POLAR_SKY_DEPLOYMENT_MODEL='on_prem'`, an old `'hybrid'` or no such line). It is Cloud only when both say Cloud. If they disagree, ask, and never assume Cloud. The script keeps the choice in the install folder and refuses a change: `OTHER_SETUP` below.

Four guards keep the On-Prem content key out of Cloud:

1. The script names it `github_content_app_cluster_only.json`. No upload command names that file.
2. On-Prem, start this page only after the engine is connected (`check_engine_connection` sees both workers). Before that, Polar Sky still issues a content upload, because it decides where the content App's key belongs by whether the organization has an engine.
3. On-Prem, upload only if the answer of `start_integration_connection` says `content_credential` is `stays_in_your_cluster` and lists one upload, for `github_metadata_app.json`. Otherwise stop, call `report_issue` without any secret in it, and do not upload.
4. In Cloud, stop the same way if the answer says `stays_in_your_cluster`.

On-Prem, the cluster can work with one GitHub organization.

## The script

Run `<skill folder>/scripts/github-apps.sh` with one of these. Pass the organization's name in single quotes, never build a link yourself (the script builds and opens every link), and never read, print, search or open a key file: only the script reads the files in the next table.

| Command | What it does |
| --- | --- |
| `open <role> '<org>' cloud` or `on-prem` | Opens the page this App needs next and always prints its link. `<role>` is `metadata` (the first App) or `content` (the second). `--new` starts the form again |
| `key <role> [<app id>]` | Finds the downloaded key, proves with GitHub that it belongs to that App, moves it into the install folder and opens the install page. Without an App ID it looks the App up by the name it gave, and still requires that the organization owns the App. `--folder <folder>` or `--file <file>` name where it is |
| `wait <role>` | Checks every 5 seconds for 90 seconds that the App is installed, then writes its credential file. `--after <word>` keeps waiting while the answer is still that word |
| `status` | Reads only. Prints, per role, `NONE`, `OPENED`, `KEY` or `READY`, and the ids |
| `delete` | Removes only the files the script made. It needs its own yes |

The first four run right after you show them (Hard rule 1). The plan message below covers their moving the key from the person's Downloads folder into the install folder.

The script uses only `curl`, `jq` and `openssl`, and runs on macOS, Linux and WSL. Its answers are fixed words, written in capitals here: they never reach the person. The messages below are quoted: say them as written.

**Exit codes:** 0 done, 1 the person must act, 2 wrong input, 3 still waiting (`WAITING`), 4 GitHub is unreachable or busy (`GITHUB_BUSY`), 5 a problem on this computer.

**Files** in `~/polar-sky-install`, all readable only by the person's account:

| File | Holds |
| --- | --- |
| `github_metadata_app.pem`, then `github_metadata_app.json` | The first App's key, then its credential file |
| `github_content_app.pem`, then `github_content_app.json` | The second App's, in Cloud |
| `github_content_app_cluster_only.pem`, then `github_content_app_cluster_only.json` | The second App's, in On-Prem. It never goes to Polar Sky Cloud |
| `github-apps.json` | The organization and its id, the deployment, and per App its id, name and installation id. Not secret |
| `.github-metadata-opened`, `.github-content-opened` | Empty markers: a key counts only if it is newer than its marker |

The credential file is the key with the App's id and the installation's id, on one line. The `.pem` is removed once the credential file holds the same key. You never read either.

**What the script prints** (each line starts with its word):

- `open`: `FORM`, `APP_LIST`, `INSTALL` or `PERMISSIONS` says which page it opened, with `NAME <App name>` and then `OPENED <link>` or `OPEN_YOURSELF <link>`. `READY` means this App is finished; for a credential file that was already there it asks GitHub nothing, so it does not repeat the earlier check.
- `key`: `KEY_SAVED` and `FOLDER <folder>` (where it found the key), `EXTRA_KEYS <folder>` when a second key of the same App is there, then the page it opened as for `open`.
- `wait`: `READY`, `WAITING`, or one problem word below, with `OPENED <link>` where it opened a page.
- `OPENED <link>` means it opened the page. `OPEN_YOURSELF <link>` means it could not, for example over SSH or with no browser.

## The steps

Show each message to the person as written. `<org>` is the organization's login. `<first|second>` is the first or second App. Words in capitals never reach the person.

### Step 1: the plan

Say this once, before the first `open`, with the sentences in italics that fit the deployment:

> I'll connect GitHub to Polar Sky. GitHub needs two Apps that belong to your organization. One reads people, teams and sharing, and asks for the permission to remove people from teams you approve later. GitHub's Members write permission can also change organization owners; Polar Sky's code never does that. The other reads files and changes sharing.
>
> For each App, I'll open GitHub's page with everything filled in. You'll create the App, download its private key and install it. I'll move each key from your Downloads folder to the install folder. Your computer may ask you to allow that. *Cloud:* The keys stay on this computer until you approve sending them to Polar Sky Cloud. *On-Prem:* The key of the App that reads files goes only into your own cluster. Polar Sky Cloud never receives it. Your cluster can work with one GitHub organization. *Both:* Please don't paste a key here.
>
> You need to be an owner of the GitHub organization. It takes about ten minutes.
>
> What is your organization's name on GitHub, as in github.com/**name**? Reply with it and I'll start.

### Step 2: the first App's form

Run `open metadata '<org>' cloud` (or `on-prem`). On `FORM`, say:

> I've opened GitHub's page for the <first|second> App. The name and permissions are filled in. Scroll down and click **Create GitHub App**.

### Steps 3 and 4: the key

Right after step 2, say:

> After you click **Create GitHub App**, GitHub shows "Registration successful. You must generate a private key in order to install your GitHub App." Click the link in that message. In the **Private keys** section, which says "You have no key pairs", click **New**. If you opened the App later from the App list, there is no **Private keys** section: in the left menu choose **Credentials** and click **New key pair**. Never choose **New secret**: that is not the key. Your browser downloads a file. Leave it where it is, then say "done".

When the person says "done", run `key metadata`: it finds the App's ID itself from the name it gave. On `NO_APP` with no App ID given, ask for it and run `key metadata <app id>`:

> I couldn't find the App by its name. Open the App's page, **General**, and reply with the number next to **App ID** at the top of **About** (not the Client ID). It isn't secret.

On `KEY_SAVED`, say:

> I found the key in <folder> and moved it to the install folder, where only your account can read it.

If it also printed `EXTRA_KEYS`, add the `EXTRA_KEYS` message from the failures below.

### Step 5: install it

The same `key` command opened the install page when the App's permissions are right (`INSTALL`). Say:

> I've opened the install page. Keep **All repositories** selected and click **Install**. I'll see it when it's done.

If it printed `PERMISSIONS`, give that failure's message instead, and when the person says "continue", run `open metadata '<org>' cloud` (or `on-prem`) again: it checks the App's permissions again and opens the install page.

Then run `wait metadata`. While it answers `WAITING` (exit 3), run it again, for up to 10 minutes in all. Then say: "I haven't seen the install yet. Say "continue" when you've clicked **Install**." When the person says "continue", run `wait metadata` again. On a problem word, give that word's message and, for `SELECTED_REPOSITORIES`, `ACCEPT_PERMISSIONS` and `SUSPENDED` (the script has opened the installation's page), run `wait metadata --after <that word>` so the message is not repeated. When it answers `READY`, run `open content '<org>' cloud` (or `on-prem`) and say:

> The first App is ready: it belongs to <org> and its permissions are right. I've opened GitHub's page for the second App.

### Steps 6 to 9: the second App

The same as steps 2 to 5 for `content`: the form message, the key message, `key content`, the install page message, `wait content`. When `wait content` answers `READY`, both Apps are ready. Go to step 10.

### Step 10: the upload

In Cloud, both Apps' credential files go to Polar Sky. On-Prem, only the first App's does.

Call `start_integration_connection` with the `kind` for GitHub and `organization_id` set to the GitHub organization's id, which is the number in `organization_id` of `github-apps.json` (read only):

```bash
jq -r .organization_id "$HOME/polar-sky-install/github-apps.json"
```

Check the answer against the guards above before you show anything. Then show the returned commands in full and say, in Cloud:

> Both Apps are ready and installed on <org>. Next I'll send their two key files to Polar Sky, which stores them encrypted. I won't open or show them. These are the two commands: <commands>. Shall I send them?

On-Prem:

> Both GitHub Apps are ready and installed on <org>. Next I'll send one key file to Polar Sky: the App that reads people, teams and sharing. It cannot read your files. It asks for Members write, which Polar Sky will use only to remove people from teams you approve, and its code never changes organization owners. The other key stays here for your cluster. This is the command: <command>. Shall I send it?

The server's answer says "ask the person to run each command". For GitHub you run them yourself after the yes, once each, before the answer's expiry, as shown and with nothing added (never `-v` or `--trace`). The files are named in the answer: the person never saves one by hand, and you never read one. If an upload fails, call `start_integration_connection` again for new commands. Then call `finish_integration_connection` with the `pending_connection_id`. When Polar Sky's own check refuses a key, nothing was saved: call `start_integration_connection` again.

### Step 11, Cloud

After `finish_integration_connection`, say:

> GitHub is connected. Polar Sky and I checked both Apps with GitHub: they belong to <org>, they are installed only there, and their permissions are right.
>
> The two key files are still on this computer. Polar Sky has its own encrypted copy, so you don't need them. Shall I delete them?

After the yes, run `delete`, then say: "Deleted. Next, choose what Polar Sky monitors." Then call `check_integration_setup` for GitHub and give the person the steps it reports as missing or unknown.

### On-Prem: the content key goes into your cluster

Run this only after `finish_integration_connection` for the first App, and only when its answer is saved. The one key that stays here goes into a Kubernetes secret and GitHub is turned on in the engine's settings, in the same way [Engine install](engine.md) puts the Microsoft 365 secret and the customer settings in place.

Read only, first. The secret and the settings may already exist:

```bash
kubectl get secret polar-sky-data-source-github --namespace="${POLAR_SKY_NAMESPACE}" --ignore-not-found
```

```bash
kubectl get configmap polar-sky-customer-config --namespace="${POLAR_SKY_NAMESPACE}" --ignore-not-found -o name
```

Then say, once, with the commands of this section that apply in the message:

> Polar Sky checked the first App with GitHub and saved the connection.
>
> Now I'll put the second App's key into your cluster as a Kubernetes secret. Nothing in this step goes to Polar Sky Cloud. The dry run passed. These are the commands: <commands>. Shall I go ahead?

Run the dry run before you say that the dry run passed. Its yes covers the commands in the message: the secret (the dry run, then the create). The settings change and the request to Flux get their own yes, asked after the secret exists. The secret has three keys: `organization-id` and `integration-id` (Polar Sky's ids, not GitHub's numbers) and `content`, the credential file unchanged. `integration-id` is the `integration_id` in the answer of `finish_integration_connection`; `organization-id` is `POLAR_SKY_ORGANIZATION_ID` in `values.env`.

**The secret.** If it does not exist, dry-run, then create:

```bash
kubectl create secret generic polar-sky-data-source-github --namespace="${POLAR_SKY_NAMESPACE}" --from-literal=organization-id="${POLAR_SKY_ORGANIZATION_ID}" --from-literal=integration-id='<integration_id from finish>' --from-file=content="$HOME/polar-sky-install/github_content_app_cluster_only.json" --dry-run=server
```

Then create it:

```bash
kubectl create secret generic polar-sky-data-source-github --namespace="${POLAR_SKY_NAMESPACE}" --from-literal=organization-id="${POLAR_SKY_ORGANIZATION_ID}" --from-literal=integration-id='<integration_id from finish>' --from-file=content="$HOME/polar-sky-install/github_content_app_cluster_only.json"
```

If it exists, replace it in place, as [Replace the Microsoft 365 secret](engine.md#replace-the-microsoft-365-secret) does, with its own yes, then restart both workers with their own yes and wait for both rollouts as that section says. Dry-run first, then replace; each prints only that the secret was replaced:

```bash
kubectl create secret generic polar-sky-data-source-github --namespace="${POLAR_SKY_NAMESPACE}" --from-literal=organization-id="${POLAR_SKY_ORGANIZATION_ID}" --from-literal=integration-id='<integration_id from finish>' --from-file=content="$HOME/polar-sky-install/github_content_app_cluster_only.json" --dry-run=client -o yaml | kubectl replace --dry-run=server -f -
```

```bash
kubectl create secret generic polar-sky-data-source-github --namespace="${POLAR_SKY_NAMESPACE}" --from-literal=organization-id="${POLAR_SKY_ORGANIZATION_ID}" --from-literal=integration-id='<integration_id from finish>' --from-file=content="$HOME/polar-sky-install/github_content_app_cluster_only.json" --dry-run=client -o yaml | kubectl replace -f -
```

```bash
kubectl rollout restart deployment/polar-sky-document-discovery deployment/polar-sky-envelope-creation --namespace="${POLAR_SKY_NAMESPACE}"
```

Never use `kubectl apply` for the secret. When the cluster refuses to create it, say: "I couldn't create the secret in your cluster: your account isn't allowed to. Ask whoever manages the cluster to let you create secrets in the <namespace> namespace. The key is still only on this computer. Say "continue" when it's done."

**The settings.** Before you change them, say: "The key is in your cluster. Next I'll turn GitHub on in the engine's settings and ask Flux to apply it. The two engine workers then restart by themselves. Shall I go ahead?" Its yes covers the settings change and the request to Flux. GitHub is turned on in the ConfigMap `polar-sky-customer-config`, in its `values.yaml`, with these lines:

```yaml
dataSources:
  github:
    enabled: true
    secretName: polar-sky-data-source-github
```

Do it as [Fewer inference model replicas](engine.md#fewer-inference-model-replicas) does for its count, with the same care: the ConfigMap may hold the engine's API key, so never print what it holds.

- **It does not exist:** dry-run, then create it:

  ```bash
  printf 'dataSources:\n  github:\n    enabled: true\n    secretName: polar-sky-data-source-github\n' | kubectl create configmap polar-sky-customer-config --from-file=values.yaml=/dev/stdin --namespace="${POLAR_SKY_NAMESPACE}" --dry-run=server
  ```

  ```bash
  printf 'dataSources:\n  github:\n    enabled: true\n    secretName: polar-sky-data-source-github\n' | kubectl create configmap polar-sky-customer-config --from-file=values.yaml=/dev/stdin --namespace="${POLAR_SKY_NAMESPACE}"
  ```

- **It exists:** save it to the private file and show only the names of its top-level settings, with the first command of [Fewer inference model replicas](engine.md#fewer-inference-model-replicas) for an existing ConfigMap. When there is no top-level `dataSources` and no `JSON values` line, add the lines to the saved file:

  ```bash
  cd ~/polar-sky-install && printf '\ndataSources:\n  github:\n    enabled: true\n    secretName: polar-sky-data-source-github\n' >> customer-config-values.yaml
  ```

  Then patch only its `values.yaml` with the two patch commands of that section (dry run, then patch), and delete the saved file at the end, whether or not anything changed. When a top-level `dataSources` or a `JSON values` line is there, do not edit the file: you cannot see it. Ask the person to add the `github` block under `dataSources` (in JSON values, the same keys inside `"dataSources"`), in their own terminal with `kubectl edit configmap polar-sky-customer-config --namespace=<namespace>`, and show it again after, as that section says.

**Flux and the workers.** Ask Flux to apply it now, as [Change the number of inference model replicas](engine.md#change-the-number-of-inference-model-replicas) does:

```bash
kubectl annotate helmrelease polar-sky --namespace="${POLAR_SKY_NAMESPACE}" --overwrite reconcile.fluxcd.io/requestedAt="$(date +%s)"
```

Flux applies it in two updates. Check every minute or so (read only) until this prints `true`, then ask Flux again with the command above, so the second update starts now:

```bash
kubectl get helmrelease polar-sky --namespace="${POLAR_SKY_NAMESPACE}" -o jsonpath='{.spec.values.dataSources.github.enabled}'
```

The second update adds a volume to both workers, so they restart by themselves. A secret that was replaced needs the restart above, by hand. Wait for both (read only):

```bash
kubectl rollout status deployment/polar-sky-document-discovery --namespace="${POLAR_SKY_NAMESPACE}" --timeout=10m && kubectl rollout status deployment/polar-sky-envelope-creation --namespace="${POLAR_SKY_NAMESPACE}" --timeout=10m
```

Then check that each worker loaded the key (read only; each prints only a count, never the lines):

```bash
kubectl logs deployment/polar-sky-document-discovery --namespace="${POLAR_SKY_NAMESPACE}" | grep 'On-Prem data source registered' | grep -c github
```

```bash
kubectl logs deployment/polar-sky-envelope-creation --namespace="${POLAR_SKY_NAMESPACE}" | grep 'On-Prem data source registered' | grep -c github
```

A count of 1 or more in both is the success. This also needs an engine image that includes GitHub. If a log has no such line, say: "The key is in your cluster, but the engine hasn't loaded GitHub yet. Nothing is lost, and Polar Sky Cloud has not received the key. I've reported it to Polar Sky without any secret in it." Then call `report_issue`, outcome `blocked`, with nothing from the cluster in it.

### Step 12, On-Prem

Once both logs show the success line, say:

> GitHub is connected, and your engine has loaded its App's key. I checked that App from this computer when I saved its credential: it belongs to <org>, is installed only there, and its permissions were right then. Polar Sky Cloud can't check it, because it never sees the key. That's expected.
>
> The two key files are still on this computer. Shall I delete them?

After the yes, run `delete`, then say: "Deleted. Next, choose what Polar Sky monitors." `delete` clears this computer only. On GitHub both Apps, their installs and one key each must stay, or the connection breaks. Tell the person so if they ask to remove them.

## A later conversation

Run `status`, then `open` for the first role that is not `READY`. If its form was opened but there is no key (`APP_LIST`), say:

> Welcome back. I opened the form for the <first|second> App last time, but I don't have its key. I've opened <org>'s App list. If "<App name>" is there, open it, choose **Credentials** in the left menu, click **New key pair** (never **New secret**), and say "done". If it isn't, say "create".

"create" runs `open <role> '<org>' <deployment> --new`, which opens the form again. If a key file is in the install folder but the script has no App ID saved for it (a conversation stopped after it moved the key), run `key <role>` again with the same role, adding the App's ID when the person has it: it recognizes the held key, checks that it belongs to that App and that <org> owns the App, saves the App and goes on. Do this before you offer `delete`, which removes both Apps' keys from this computer. When the key is there already, `open` goes on from where it stopped: it checks the App's permissions and opens the install page (`INSTALL` or `PERMISSIONS`). When both Apps are `READY`, go on at step 10.

## The failures

Exit 1 unless noted. Say the message of the word the script printed, with each `<…>` filled in. After a message that ends with "continue", run the same command again when the person says it.

| Word or case | Message |
| --- | --- |
| Form not shown; then `open --new` | If GitHub shows "page not found" (a 404), you're not an owner of <org>, or you're signed in to another GitHub account. Ask an owner to do this step with you, or switch to your own account. Say "continue" and I'll open the page again. Nothing has been connected yet. |
| `OPEN_YOURSELF` (0) | Please open this link on a computer where you're signed in to GitHub: <link>. Then copy the key file into the polar-sky-install folder here. |
| `NOT_A_NAME` (2), `NO_ORGANIZATION` | I can't find that organization on GitHub. Please send the name as it appears in github.com/**name**. |
| `OTHER_SETUP` (2) | I've already started this for <org>. Shall I finish that one, or delete its files and start again? |
| `NOT_AN_APP_ID` (2), `NO_APP` with an App ID | GitHub doesn't know that App ID. It's the number next to **App ID** at the top of the App's page, not the Client ID. |
| `NO_KEY` | I can't find the <first\|second> App's key in <folder>. If your browser saved it somewhere else, tell me the folder. If you can't find it, make a new key on the App's page. Please don't paste the key here. |
| `FOLDER_BLOCKED` | Your computer didn't let me look in <folder>. *Mac:* Allow it in System Settings, Privacy & Security, Files and Folders, or move the key file into the polar-sky-install folder. *Others:* Please move the key file into the polar-sky-install folder. *Both:* Then say "continue". |
| `KEY_MISMATCH` | The key I found doesn't belong to App <id>. Check the number. If it's right, make a new key on that App's page. |
| `WRONG_OWNER` | That App belongs to <owner>, not <org>. Run `open <role> '<org>' <deployment> --new` first, which opens the form again, then say: Please create it again from the page I've opened. |
| `SAME_APP`, `SWAPPED` | That's the other App. Please send the App ID of "<App name>". |
| `PERMISSIONS` | GitHub didn't keep every permission. On the page I've opened, under **Permissions & events**, set: <list>. Click **Save changes**, then say "continue". |
| `ACCEPT_PERMISSIONS` | The App is right, but <org> still has to accept the change. Please accept the new permissions on the page I've opened. |
| `SELECTED_REPOSITORIES` | The <first\|second> App is installed, but only on some of <org>'s repositories. Polar Sky would miss the rest. On the GitHub page that's open, choose **All repositories** and click **Save**. I'll continue on my own. |
| `INSTALLED_ELSEWHERE` | The App is also installed outside <org>. Please uninstall it there. |
| `SUSPENDED` | The App is suspended in <org>. On the page I've opened, click **Unsuspend**. |
| `EXTRA_KEYS` (0) | There's another key for this App in <folder>. You can delete that file, and that key on the App's page. |
| `GITHUB_BUSY` (4) | GitHub isn't answering. I'll try again in a few minutes. Nothing is lost. |
| `FILE_EXISTS` (5) | There's already a key file for this App in the install folder, and I won't replace it. |
| `NO_TOOL` (5) | I need <tool> on this computer to continue. |
| Cluster refuses | I couldn't create the secret in your cluster: your account isn't allowed to. Ask whoever manages the cluster to let you create secrets in the <namespace> namespace. The key is still only on this computer. Say "continue" when it's done. |
| Engine log has no success line | The key is in your cluster, but the engine hasn't loaded GitHub yet. Nothing is lost, and Polar Sky Cloud has not received the key. I've reported it to Polar Sky without any secret in it. |

Three more words are for you only. `NOT_OPENED` (2) means you ran `key` or `wait` before `open` for that role: run `open` first. `NOT_SAVED` (5) means the script could not write a file in the install folder: tell the person that something on this computer stopped it, and check the folder's permissions and free space. `NO_KEY` from `wait` without a folder line means no key was saved yet: run `key` first. Call `report_issue` for every failure that stops the flow, with no ids, names or paths in it.

`PERMISSIONS` prints each difference, such as `members:read missing` or `pull_requests:read extra`. Turn each into GitHub's words for the person: `metadata`, `contents` and `administration` are **Repository permissions**; `members` and `organization_administration` are **Organization permissions**, **Members** and **Administration**. The levels are **Read-only**, **Read and write** and **No access**. A permission that is extra is set to the level the App needs, or to **No access** when the App does not need it. The metadata App takes Members as **Read-only** or **Read and write**, and neither is reported as extra or missing beyond that.

When the person says an App ID that is the other App's, `SAME_APP` or `SWAPPED` has the name to give: it is the name of the App this role needs.
