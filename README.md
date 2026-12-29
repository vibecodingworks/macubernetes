# <img src="docs/macubernetes.png" width="56" height="56" align="absmiddle" alt=""> Macubernetes

**English** · [简体中文](README.zh-CN.md)

**Macubernetes is a fast, fluid Kubernetes GUI for macOS 15 and later, built with SwiftUI and AppKit.** It’s the best way to manage Kubernetes on a Mac. Bar none.

Press ⌘1 and ⌘2 to switch between staging and production. Compare the two Deployments, update the image and keep production’s replica count. Press ⌘S to save the edited Deployment. After the rollout, check events, inspect nodes and open a terminal to verify the service, all in one window.

**0.4.5 · Build 19** · [Website and screenshots](https://vibecodingworks.github.io/macubernetes/en/) · [Release notes](https://github.com/vibecodingworks/macubernetes/releases/tag/v0.4.5) · [User guide (Chinese)](docs/M3.md) · [Test results and SHA-256 (Chinese)](docs/ACCEPTANCE-M3.md)

[Download for Apple Silicon (arm64)](https://github.com/vibecodingworks/macubernetes/releases/download/v0.4.5/Macubernetes-0.4.5-macOS-arm64.dmg) · [Download for Intel (x86_64)](https://github.com/vibecodingworks/macubernetes/releases/download/v0.4.5/Macubernetes-0.4.5-macOS-x86_64.dmg)

[![Lab Alpha’s Pods table with color-coded status icons, container readiness, restart counts and CPU and memory usage](docs/screenshots/m3-build-19/pods.png)](https://vibecodingworks.github.io/macubernetes/en/#preview)

In this [Lab Alpha overview](docs/screenshots/m3-build-19/overview.png), 16 of 20 Pods are `Running` and 13 are ready. Click [需关注 (Needs attention)](docs/screenshots/m3-build-19/attention.png) to see the three failures and one unready Pod.

## [Designed for Mac](https://vibecodingworks.github.io/macubernetes/en/#native)

- **Switch clusters from the keyboard.** Each cluster remembers your namespace selection. A terminal opened with ⌘T stays on its original cluster while you check configuration elsewhere.
- **Edit where you read.** Find fields with ⌘F, jump to a line with ⌘L and fold long YAML sections. Your [YAML draft](docs/screenshots/m3-build-19/yaml-themed-draft.png) keeps its selection, folds and undo history when you switch themes. The editor can follow the workspace theme or use its own palette and appearance.
- **Share a theme.** Choose one of four [built-in themes](docs/screenshots/m3-build-19/theme.png). Adjust light and dark colors for the workspace, resource states, YAML and logs. [Export a theme](docs/THEMES.md) as JSON to share with a teammate.
- **[Measured on the 0.4.2 release](https://vibecodingworks.github.io/macubernetes/notes/kubernetes-rollout-on-mac/#memory).** On an M1 Pro connected to two simulated clusters with 10,000 Pods each, the combined client memory footprint had a median of **311 MiB** over 150 seconds, excluding the simulator. In a [separate test of 30 switches](docs/ACCEPTANCE-M3.md#发行安装包), the time from queuing ⌘2 in the app to capturing the first complete window frame of the online target cluster was **98.4 ms at P95**.

## Managing Kubernetes on a Mac

| Task | Where to start |
| --- | --- |
| [Roll out an application](https://vibecodingworks.github.io/macubernetes/notes/kubernetes-rollout-on-mac/) | Compare loaded YAML snapshots of the same kind across clusters. Edit the Deployment and save it from the same tab. The app runs the server-side validation in the background. |
| [Change configuration](https://vibecodingworks.github.io/macubernetes/en/#configmap) | Edit multiline ConfigMap values by key. Edit supported Opaque Secret keys in place, then click Save. |
| [Troubleshoot a rollout](https://vibecodingworks.github.io/macubernetes/notes/kubernetes-rollout-on-mac/#verify) | Check [ready replicas across namespaces](docs/screenshots/m3-build-19/deployment-namespace-selection.png), events and node status. If the cluster provides the Metrics API, review CPU and memory usage alongside live logs. |
| [Trace a route](#edit-and-save) | Follow an Ingress rule to its Service. Check ports and selectors, then open each resource to edit and save it. |
| [Review Helm releases](https://vibecodingworks.github.io/macubernetes/en/#helm) | Check status and revisions by namespace for releases stored in Secrets. |
| [Pin custom resources](https://vibecodingworks.github.io/macubernetes/en/#custom-resources) | Keep the resource types you use most in each cluster’s sidebar, one click away from their instances. |
| [Reach a private cluster](https://vibecodingworks.github.io/macubernetes/en/#jump-host) | Connect through an SSH jump host with TLS verification. The original kubeconfig and your kubectl context stay untouched. |

## Install and try the app

Check **Apple menu → About This Mac** to identify your processor. Open the matching DMG, drag Macubernetes to Applications and eject the disk image. Both builds are ad hoc signed. They lack Developer ID signing and Apple notarization, so macOS may block them. You can also [build from source](#build-from-source).

**If you use 0.4.3 or earlier, install 0.4.5 manually once.** Macubernetes then checks GitHub daily, downloads updates for the installed architecture in the background and normally installs them on quit. Both options are enabled by default. Change them in Settings → General (设置 → 通用), or choose Macubernetes → 检查更新… to check manually.

**This release can modify cluster resources.** Try editing and saving in the built-in lab before connecting to a live cluster.

**[Rehearse a change in two built-in clusters](https://vibecodingworks.github.io/macubernetes/en/#lab).** The lab is off by default. On first launch, click “打开实验环境” (Open Lab) to try it without a kubeconfig. Lab Alpha connects through a local SSH jump host and Lab Beta connects directly. Both use simulated resources.

1. Open the YAML for the `default/api-gateway` Deployment in both clusters. Click Compare and choose the other cluster’s snapshot. Both start with one replica.
2. In one cluster, change `spec.replicas` from `1` to `2` and press ⌘S. Check that the editor shows Saved and the replica count is 2. Change it back to 1 and save again.
3. Open [api-gateway-settings](docs/screenshots/m3-build-19/configmap-keys.png) under ConfigMaps and expand a key. Then check Nodes and Events.

The [lab](lab/README.md) uses fixed examples and does not run a real rollout. Turn it off in the More menu at the bottom left. The app remembers your choice.

## Connect a cluster

The GUI connects to the Kubernetes API without requiring kubectl. Any external authentication plugins referenced by the configuration still need to be installed.

Press ⌘N to [add a cluster](docs/screenshots/m3-build-19/add.png). Paste a kubeconfig or choose a local file. Macubernetes looks for files directly inside `~/.kube` and `~/.kube/clusters/`, checking `config` first. It skips hidden files, symlinks and other subdirectories. You can also pick a file elsewhere. It does not merge files listed in the `KUBECONFIG` environment variable.

![Review the selected context, API server, identity and namespace after importing a kubeconfig](docs/screenshots/m3-build-19/add-imported.png)

**To connect through a jump host**, choose **SSH Tunnel** in [network settings](docs/screenshots/m3-build-19/settings.png). Enter an SSH host alias or hostname. You can also specify the user, port and private key path. Verify the host fingerprint, configure `known_hosts` and set up an SSH agent or another non-interactive authentication method. Macubernetes starts and closes the tunnel for you.

By default, the jump host connects to the API address in your kubeconfig. If it points to a manually forwarded local port, set the remote target to the API host and port reachable from the jump host. Keep the TLS server name that matches the certificate. The app requires TLS verification. SSH tunnels cannot be combined with a kubeconfig `proxy-url` or additional port forwards in your SSH configuration.

Review the context, API server, identity and namespace. **Test Connection** checks access without saving. Choose **Save and Connect** to keep the configuration. After relaunching, reconnect to your own clusters manually. To [organize clusters](docs/screenshots/m3-build-19/folder.png), right-click an entry and move it to a folder. Removing a folder returns its entries to the top level.

### How configurations are stored

- Each kubeconfig can be up to 8 MiB. Macubernetes saves a separate AES-GCM encrypted copy and keeps the key in macOS Keychain. Reimport the file to pick up changes. Legacy file references continue to work and become independent copies when edited and saved. The app leaves the source file, `~/.kube` and your current kubectl context untouched.
- File imports preserve the base directory for relative paths. When pasting an entire config, use absolute paths or inline certificates. Referenced certificates, keys and authentication programs must remain available. Only import trusted configurations. Authentication plugins and OpenSSH settings can run local commands. You must authorize external authentication plugins again after each launch.
- The app stores connection names, paths, contexts and SSH hosts in plain text in `~/Library/Application Support/Macubernetes/connections.json`. Keep secrets out of these fields and keep this file private. Encrypted copies live in the adjacent `Configurations` directory.

## Workspace

Double-click the cluster name or an empty part of the title bar to fill the available desktop. Double-click again to restore the window. Macubernetes respects the macOS options to minimize or do nothing on double-click.

In the [Pods table](docs/screenshots/m3-build-19/pods.png), click **需关注** (Needs attention) to focus on failures, unready Pods and unknown states within the current filters. Hover over Ready for each container's state, or search for reasons such as `CrashLoopBackOff` and `OOMKilled`. The inspector shows the Kubernetes phase alongside the display status when they differ.

Sort or filter the Pod table. Overview summarizes the current Pod scope. [Nodes](docs/screenshots/m3-build-19/nodes.png) and Namespaces query the API independently. If access is restricted, the app labels the limited view derived from loaded Pods. The same namespace picker is available across namespaced resource lists. Choose several namespaces per connection or clear the selection to see all namespaces your identity can list. A connection fixed to one namespace retains that scope. Offline snapshots stay in memory. If the API rejects authentication or authorization for the main subscription, the app clears the corresponding snapshot.

### View YAML and logs together

Select a Pod, open YAML in the inspector and press ⌘J to show that Pod’s logs below the document. Use ⌘F to find text, ⌘L to jump to a line and the arrows beside line numbers to fold sections. Choose Compare to compare an open snapshot of the same resource kind from another cluster.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/m3-build-19/pod-workspace-dark.png">
  <img alt="Pod YAML with line numbers, folding controls and a field path above the live container log console" src="docs/screenshots/m3-build-19/pod-workspace.png">
</picture>

Double-click a Pod to open a [dedicated log tab](docs/screenshots/m3-build-19/logs.png). Both views stream the current container by default and reconnect after a temporary interruption. The previous container instance is available as a snapshot. Switch containers, pause streaming or [filter by level and text](docs/screenshots/m3-build-19/logs-filter.png). The console preserves ANSI colors and holds the view steady while you select text. Each log view retains up to 2,000 lines or 1 MiB, whichever comes first. You can [review buffered lines offline](docs/screenshots/m3-build-19/frozen.png). Gaps are possible during outages or traffic bursts. Check for sensitive data before sharing logs.

Each cluster supports up to 12 document tabs. Tabs track resource UIDs, so reopen a resource if it’s recreated under the same name. On a normal quit, Macubernetes remembers the window and pane sizes, expanded navigation sections, selected cluster and resource page. Layout preferences exclude logs, resource contents, filters and document tabs.

### Edit and save

Open a supported resource and type directly in its [YAML editor](docs/screenshots/m3-build-19/deployment-save.png). Folding, search and line navigation stay available while you edit. Changes stay in a local draft and the editor checks syntax as you type. Kubernetes-managed and protected fields must keep their original values. **Press ⌘S or click Save** to validate and submit in one action. The app runs a server-side dry run and, if it passes, saves to the cluster and resource already open in the tab. On a version conflict, review your draft and reload the latest resource before saving again. If the outcome is unclear, check the live resource before submitting another change.

| Existing resource | Editable fields |
| --- | --- |
| Pod | Labels and image references for regular and init containers. A controller may revert these changes when it recreates a Pod. Edit the workload template for lasting changes. |
| [Deployment](docs/screenshots/m3-build-19/deployments.png), StatefulSet, DaemonSet | Labels and supported `spec` fields, including images and replicas. Protected fields retain their original values. Containers with protected fields retain their names, count and order. |
| Service, Ingress, ReplicaSet, Job, CronJob, PVC | Labels and supported fields of `spec`. The API enforces immutability rules. |
| ConfigMap | Labels and ordinary text entries in `data`. Suspected credentials and `binaryData` retain their values. Immutable ConfigMaps allow label edits. |

Open a ConfigMap to see its keys and value previews. Expand a row to read the full value, or click its pencil to edit it in place. Add and remove keys from the same list and click **Save** when ready. Switch to **YAML** for label edits.

Resource YAML shows the authorized API response and omits `metadata.managedFields`, as kubectl does by default. It includes inline values and leaves Secret references intact. Check for sensitive values before sharing a snapshot. Preview and edit limits are 2 MiB and 512 KiB. The API server enforces permissions, version checks and admission policies.

### Cluster, container and node terminals

- **Run commands on your Mac.** Select a connected cluster and press ⌘T to open a [local zsh session](docs/screenshots/m3-build-19/context-terminal.png). Install `kubectl` separately. The shell uses a temporary HOME, a dedicated kubeconfig and the selected cluster’s direct connection or SSH tunnel. Switching clusters in the sidebar leaves the shell on its original target. Closing or disconnecting removes the temporary directory, so save files elsewhere. Commands have your local user and cluster identity permissions. Commands run independently of the app’s version and target checks on editor saves.
- **Run commands in a container.** Open a [container shell](docs/screenshots/m3-build-19/pod-shell-ash.png) from the Pod inspector or use the Pod row’s context menu. The terminal immediately opens the default running container. The adjacent menu lets you choose a different container. The app tries another shell when the runtime confirms the executable is missing. Your identity needs permission to create `pods/exec` requests. Try `help` in the simulated container.
- **Open a Linux node shell.** In Nodes, choose **Node Shell**. Macubernetes uses the connection's Kubernetes credentials to start a temporary privileged debug Pod on that node and connect to the host shell. This requires permission to read the Node, create, read and delete Pods, and use `pods/exec`. The namespace's admission policy must allow the debug Pod. No node SSH credentials are needed.
- **Connect to a node over SSH.** Choose **Node SSH** from the node's menu. Provide a trusted OpenSSH host alias and verify its key in `known_hosts`. The app checks the Kubernetes Node UID and uses strict OpenSSH host key verification. Saving a replacement cluster configuration requires confirming the node target again.
- **Forward a port.** Click the double arrow to open [port forwarding](docs/screenshots/m3-build-19/forward.png). Leave the local port blank to allocate one automatically. Try remote port 8080 in the lab. You need permission to create `pods/portforward` requests. The listener binds to `127.0.0.1` and is accessible to other local processes.

Container and node shells open in tabs in the main window. Container shells and port forwards are tied to the cluster, namespace and Pod UID. Proxies must support SPDY upgrades. Disconnecting, replacing the target or closing the session ends the client stream. Input is never replayed. Whether a remote process continues to run depends on the container and command.

### Metrics, configuration and access

The Pods table can be sorted by total CPU or memory usage. [Pod Metrics](docs/screenshots/m3-build-19/metrics.png) also shows usage totals and requires `metrics.k8s.io`. Right-click a CRD or use **固定到扩展** (Pin to Extensions) above its instances. Click its Kind under **Extensions** to reopen the list in one step. Pins are saved per connection. You can also inspect Events, PVCs, PVs, StorageClasses, roles and bindings, and server versions. The [Helm view](docs/screenshots/m3-build-19/helm.png) shows release status and revision history for releases stored in Secrets.

The [Secrets list](docs/screenshots/m3-build-19/metadata.png) initially requests metadata only. Select a Secret to see its keys, then use a row’s eye button to reveal that value for 15 seconds. Changing selection, losing focus or disconnecting hides the value. On an editable Opaque Secret, the row’s pencil opens the value editor in place. It starts blank and loads the current value only if you ask for it. Click **Save** to validate and submit a key change in one action. Creating or deleting a whole Secret still requires confirmation. See the [user guide (Chinese)](docs/M3.md) for restrictions.

### Shortcuts and settings

Press ⌘, to customize the [app appearance](docs/screenshots/m3-build-19/general.png), [theme](docs/screenshots/m3-build-19/theme.png), [YAML editor](docs/screenshots/m3-build-19/editor.png) and [log console](docs/screenshots/m3-build-19/console.png).

| Shortcut | Action |
| --- | --- |
| ⌘0 / ⌥⌘0 | Toggle the navigator / Pod inspector |
| ⌘J | Toggle logs in Pod YAML, or diagnostics on other pages |
| ⌘T | Open a local terminal for the selected cluster |
| ⌘L | Go to a line in YAML |
| ⌘S | Save the current YAML edits |
| ⌘, | Open Macubernetes settings |
| ⌘1 through ⌘9 | Switch clusters in sidebar order, including those in folders |
| ⌘F | Filter the current resource list or search the document |
| ⌘{ / ⌘} | Go to the previous / next tab |
| ⌘W | Close the current document tab or window |
| ⌘R | Refresh the current list or document, reconnecting the Pod list |
| ⌘N | Add a cluster |

## Build from source

SwiftUI and AppKit provide the native windows and tables. A separate Go process handles SSH forwarding, Kubernetes requests, watches and retries over a local gRPC service on a Unix domain socket. Each cluster has its own session. The app includes a local lab service.

Use a Swift 6.2 or newer toolchain, the macOS 26 SDK or later, and Go 1.26. The first build downloads dependencies. Run these commands from the repository root.

```bash
./packaging/build.sh "$PWD/../Macubernetes-local.app"
"$PWD/../Macubernetes-local.app/Contents/MacOS/Macubernetes" --self-check
KH_QA_PODS=10000 "$PWD/../Macubernetes-local.app/Contents/MacOS/Macubernetes" --self-check
./lab/check.sh
```

Self-checks use a temporary HOME, temporary configurations and in-memory keys. See the [lab guide (Chinese)](lab/README.md) for more tests. Release builds include [third-party notices](THIRD_PARTY_NOTICES.txt).

## Build disk images

Run `./packaging/release.py` with Python 3.9 or later to create an Apple Silicon DMG, an Intel DMG and a native app for your Mac in `dist/`. The script mounts each image read-only and checks the app signature, the architectures of all three executables and the Applications shortcut. By default it runs the self-check for your Mac’s architecture. On Apple Silicon with Rosetta, pass `--test-both` to test the Intel build as well.

Use `--output` to choose a dedicated output directory. Once both images pass verification, the script replaces older Macubernetes apps and installers in that directory. Quit any running copy before packaging. The script creates local files only. It does not create a GitHub Release.

For a public release, run `swift package resolve` followed by `./packaging/release.py --sign-updates .build/artifacts/macubernetes/Sparkle/bin`. The signing Mac needs the Sparkle key matching `SUPublicEDKey` in Keychain under the account `com.vibecodingworks.macubernetes`. Upload both DMGs and the unmodified signed feeds `appcast-arm64.xml` and `appcast-x86_64.xml` to the same GitHub release before marking it Latest.
