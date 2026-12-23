# <img src="docs/macubernetes.png" width="56" height="56" align="absmiddle" alt=""> Macubernetes

**English** · [简体中文](README.zh-CN.md)

**Macubernetes is a fast, fluid Kubernetes GUI for macOS 15 and later, built with SwiftUI and AppKit.** It’s the best way to manage Kubernetes on a Mac. Bar none.

Press ⌘1 and ⌘2 to switch between clusters. Each Pod list remembers where you scrolled. Open Pod YAML and press ⌘J to follow logs underneath it. Select an error and it stays in view while you check the image and probes above.

**0.4.2 · Build 16** · [Website and screenshots](https://vibecodingworks.github.io/macubernetes/en/) · [Release notes](https://github.com/vibecodingworks/macubernetes/releases/tag/v0.4.2) · [User guide (Chinese)](docs/M3.md) · [Test results and SHA-256 (Chinese)](docs/ACCEPTANCE-M3.md)

[Download for Apple Silicon (arm64)](https://github.com/vibecodingworks/macubernetes/releases/download/v0.4.2/Macubernetes-0.4.2-macOS-arm64.dmg) · [Download for Intel (x86_64)](https://github.com/vibecodingworks/macubernetes/releases/download/v0.4.2/Macubernetes-0.4.2-macOS-x86_64.dmg)

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/dark.png">
  <img alt="Macubernetes showing the lab clusters and resource navigator, a sortable Pod list and the selected Pod’s containers and images" src="docs/screenshots/online.png">
</picture>

## [Designed for Mac](https://vibecodingworks.github.io/macubernetes/en/#native)

- **Light, dark or both.** The sidebar, table and editor follow your Mac’s appearance. Keep the log console dark even in a light window. On macOS 26, the toolbar supports Liquid Glass.
- **48 ms at P95 for cached cluster switching and layout.** The [RC5 lab test](https://github.com/vibecodingworks/macubernetes/blob/v0.4.0-rc.5/docs/ACCEPTANCE-M3.md#断线与恢复) used two simulated clusters with 10,000 Pods each. It timed 30 switches to the cached direct cluster, including layout. API latency and time from keypress to first frame were outside the measurement.
- **Independent connections.** Connect directly or via an SSH jump host per cluster. If one API stops responding, keep filtering its last Pod list, reading open YAML and buffered logs, and working on other connected clusters.

## What can I do with Macubernetes?

| Task | Where to start |
| --- | --- |
| [Reach a private cluster through a jump host](https://vibecodingworks.github.io/macubernetes/en/#jump-host) | Import a trusted kubeconfig, choose SSH Tunnel and test the connection. Keep TLS verification enabled. |
| [Investigate a restarting Pod](https://vibecodingworks.github.io/macubernetes/en/#pod-logs) | Open Pod YAML and press ⌘J. Select the affected container and check its previous logs if available. |
| [Work across clusters](https://vibecodingworks.github.io/macubernetes/en/#kubectl) | Compare open YAML snapshots of the same kind. A local ⌘T terminal stays on its original cluster as you switch in the sidebar. |
| [Preview a YAML change](https://vibecodingworks.github.io/macubernetes/en/#dry-run) | Press ⌘S in the editor for a server-side dry run. Check the target and diff before confirming. |

## Install and try the app

Check **Apple menu → About This Mac** to identify your processor. Open the matching DMG, drag Macubernetes to Applications and eject the disk image. Both builds are ad hoc signed. They lack Developer ID signing and Apple notarization, so macOS may block them. You can also [build from source](#build-from-source). This release passed the app self-check on Apple Silicon. The Intel disk image was mounted and inspected. Intel runtime testing is pending.

**This release can modify cluster resources.** Try the preview and save workflow in the built-in lab before connecting to a live cluster.

You can [try the outage lab](https://vibecodingworks.github.io/macubernetes/en/#lab) without a cluster. On first launch, you’ll see two isolated local environments. Lab Alpha uses the system OpenSSH client to connect through a local jump host. Lab Beta connects directly. Both use temporary certificates and simulated resources.

1. Select **Lab Alpha**. Click the flask in the upper-right corner and simulate an unresponsive API or an SSH disconnection.
2. When the [offline banner](docs/screenshots/offline.png) appears, filter Pods by name. Switch to **Lab Beta** and watch the restart count for `api-gateway` continue to change.
3. Return to **Lab Alpha** and restore the network to see it reconnect. Press ⌘J to open the [diagnostics and resource changes panel](docs/screenshots/console.png). Reopen terminals and port forwards manually. Macubernetes never retries writes automatically.
4. When you’re done, turn off the [lab environment](lab/README.md) in the More menu at the bottom left. The app remembers your choice.

**What was tested?** In the [Build 14 outage test](docs/ACCEPTANCE-M3.md#构建-14--用户反馈验收), two simulated clusters each had 10,000 Pods. When the API behind SSH stopped responding for 60 seconds, the other cluster continued to stream updates, run terminals and forward ports. The separate real-cluster checks were read-only.

## Connect a cluster

The GUI connects to the Kubernetes API without requiring kubectl. Any external authentication plugins referenced by the configuration still need to be installed.

Press ⌘N to [add a cluster](docs/screenshots/add.png). Paste a kubeconfig or choose a local file. Macubernetes looks for files directly inside `~/.kube` and `~/.kube/clusters/`, checking `config` first. It skips hidden files, symlinks and other subdirectories. You can also pick a file elsewhere. It does not merge files listed in the `KUBECONFIG` environment variable.

![Review the selected context, API server, identity and namespace after importing a kubeconfig](docs/screenshots/add-imported.png)

**To connect through a jump host**, choose **SSH Tunnel** in [network settings](docs/screenshots/settings.png). Enter an SSH host alias or hostname. You can also specify the user, port and private key path. Verify the host fingerprint, configure `known_hosts` and set up an SSH agent or another non-interactive authentication method. Macubernetes starts and closes the tunnel for you.

By default, the jump host connects to the API address in your kubeconfig. If it points to a manually forwarded local port, set the remote target to the API host and port reachable from the jump host. Keep the TLS server name that matches the certificate. The app requires TLS verification. SSH tunnels cannot be combined with a kubeconfig `proxy-url` or additional port forwards in your SSH configuration.

Review the context, API server, identity and namespace. **Test Connection** checks access without saving. Choose **Save and Connect** to keep the configuration. After relaunching, reconnect to your own clusters manually. To [organize clusters](docs/screenshots/folder.png), right-click an entry and move it to a folder. Removing a folder returns its entries to the top level.

### How configurations are stored

- Each kubeconfig can be up to 8 MiB. Macubernetes saves a separate AES-GCM encrypted copy and keeps the key in macOS Keychain. Reimport the file to pick up changes. Legacy file references continue to work and become independent copies when edited and saved. The app leaves the source file, `~/.kube` and your current kubectl context untouched.
- File imports preserve the base directory for relative paths. When pasting an entire config, use absolute paths or inline certificates. Referenced certificates, keys and authentication programs must remain available. Only import trusted configurations. Authentication plugins and OpenSSH settings can run local commands. You must authorize external authentication plugins again after each launch.
- The app stores connection names, paths, contexts and SSH hosts in plain text in `~/Library/Application Support/Macubernetes/connections.json`. Keep secrets out of these fields and keep this file private. Encrypted copies live in the adjacent `Configurations` directory.

## Workspace

Sort or filter the Pod table. Overview summarizes the current Pod scope. [Nodes](docs/screenshots/nodes.png) and Namespaces query the API independently. If access is restricted, the app labels the limited view derived from loaded Pods. The same namespace picker is available across namespaced resource lists. Choose several namespaces per connection or clear the selection to see all namespaces your identity can list. A connection fixed to one namespace retains that scope. Offline snapshots stay in memory. If the API rejects authentication or authorization for the main subscription, the app clears the corresponding snapshot.

### View YAML and logs together

Select a Pod, open YAML in the inspector and press ⌘J to show that Pod’s logs below the document. Use ⌘F to find text, ⌘L to jump to a line and the arrows beside line numbers to fold sections. Choose Compare to compare an open snapshot of the same resource kind from another cluster.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/pod-workspace-dark.png">
  <img alt="Pod YAML with line numbers, folding controls and a field path above the live container log console" src="docs/screenshots/pod-workspace.png">
</picture>

Double-click a Pod to open a [dedicated log tab](docs/screenshots/logs.png). Both views stream the current container by default and reconnect after a temporary interruption. The previous container instance is available as a snapshot. Switch containers, pause streaming or [filter by level and text](docs/screenshots/logs-filter.png). The console preserves ANSI colors and holds the view steady while you select text. Each log view retains up to 2,000 lines or 1 MiB, whichever comes first. You can [review buffered lines offline](docs/screenshots/frozen.png). Gaps are possible during outages or traffic bursts. Check for sensitive data before sharing logs.

Each cluster supports up to 12 document tabs. Tabs track resource UIDs, so reopen a resource if it’s recreated under the same name. On a normal quit, Macubernetes remembers the window and pane sizes, expanded navigation sections, selected cluster and resource page. Layout preferences exclude logs, resource contents, filters and document tabs.

### Edit and confirm changes

Open a supported resource and type directly in its [YAML editor](docs/screenshots/m3-build-16/yaml-direct-open.png). Folding, search and line navigation stay available while you edit. Changes stay in a local draft and the editor checks syntax as you type. Kubernetes-managed and protected fields must keep their original values. **⌘S requests a server-side dry run.** Review the diff and destination, type the full `namespace/name` and confirm the save. On a version conflict, reload, review and preview again. If the outcome is unclear, check the live resource before submitting another change.

![Deployment change preview for a guarded edit in the main window](docs/screenshots/m3-build-16/yaml-direct-preview.png)

| Existing resource | Editable fields |
| --- | --- |
| Pod | Labels and image references for regular and init containers. A controller may revert these changes when it recreates a Pod. Edit the workload template for lasting changes. |
| [Deployment](docs/screenshots/deployments.png), StatefulSet, DaemonSet | Labels and supported `spec` fields, including images and replicas. Protected fields retain their original values. Containers with protected fields retain their names, count and order. |
| Service, Ingress, ReplicaSet, Job, CronJob, PVC | Labels and supported fields of `spec`. The API enforces immutability rules. |
| ConfigMap | Labels and ordinary text entries in `data`. Suspected credentials and `binaryData` retain their values. Immutable ConfigMaps allow label edits. |

Open a ConfigMap to see its keys and value previews. Expand a row to read the full value, or click its pencil to edit it in place. Add and remove keys from the same list. Switch to **YAML** for label edits.

Resource YAML shows the authorized API response and omits `metadata.managedFields`, as kubectl does by default. It includes inline values and leaves Secret references intact. Check for sensitive values before sharing a snapshot. Preview and edit limits are 2 MiB and 512 KiB. The API server enforces permissions, version checks and admission policies.

### Cluster, container and node terminals

- **Run commands on your Mac.** Select a connected cluster and press ⌘T to open a [local zsh session](docs/screenshots/context-terminal.png). Install `kubectl` separately. The shell uses a temporary HOME, a dedicated kubeconfig and the selected cluster’s direct connection or SSH tunnel. Switching clusters in the sidebar leaves the shell on its original target. Closing or disconnecting removes the temporary directory, so save files elsewhere. Commands have your local user and cluster identity permissions. Writes bypass the app’s confirmation dialog.
- **Run commands in a container.** Click the [terminal icon](docs/screenshots/terminal.png) in the Pod inspector or use the Pod row’s context menu. The terminal immediately opens the default running container. The adjacent menu lets you choose a different container. The app tries another shell when the runtime confirms the executable is missing. Your identity needs permission to create `pods/exec` requests. Try `help` in the simulated container.
- **Open a Linux node shell.** In Nodes, choose **Node Shell**. Macubernetes uses the connection's Kubernetes credentials to start a temporary privileged debug Pod on that node and connect to the host shell. This requires permission to read the Node, create, read and delete Pods, and use `pods/exec`. The namespace's admission policy must allow the debug Pod. No node SSH credentials are needed.
- **Connect to a node over SSH.** Choose **Node SSH** from the node's menu. Provide a trusted OpenSSH host alias and verify its key in `known_hosts`. The app checks the Kubernetes Node UID and uses strict OpenSSH host key verification. Saving a replacement cluster configuration requires confirming the node target again.
- **Forward a port.** Click the double arrow to open [port forwarding](docs/screenshots/forward.png). Leave the local port blank to allocate one automatically. Try remote port 8080 in the lab. You need permission to create `pods/portforward` requests. The listener binds to `127.0.0.1` and is accessible to other local processes.

Container and node shells open in tabs in the main window. Container shells and port forwards are tied to the cluster, namespace and Pod UID. Proxies must support SPDY upgrades. Disconnecting, replacing the target or closing the session ends the client stream. Input is never replayed. Whether a remote process continues to run depends on the container and command.

### Metrics, configuration and access

The Pods table can be sorted by total CPU or memory usage. [Pod Metrics](docs/screenshots/metrics.png) also shows usage totals and requires `metrics.k8s.io`. Pin a CRD from its definition or instance list to open its instance list directly under **Extensions** for that connection. You can also inspect Events, PVCs, PVs, StorageClasses, roles and bindings, and server versions. The [Helm view](docs/screenshots/helm.png) shows release status and revision history for releases stored in Secrets.

The [Secrets list](docs/screenshots/metadata.png) initially requests metadata only. Select a Secret to see its keys, then use a row’s eye button to reveal that value for 15 seconds. Changing selection, losing focus or disconnecting hides the value. On an editable Opaque Secret, the row’s pencil opens the value editor in place. It starts blank and loads the current value only if you ask for it. See the [user guide (Chinese)](docs/M3.md) for restrictions.

### Shortcuts and settings

Press ⌘, to customize the [app appearance](docs/screenshots/settings-general.png), [YAML editor](docs/screenshots/settings-editor.png) and [log console](docs/screenshots/settings-console.png).

| Shortcut | Action |
| --- | --- |
| ⌘0 / ⌥⌘0 | Toggle the navigator / Pod inspector |
| ⌘J | Toggle logs in Pod YAML, or diagnostics on other pages |
| ⌘T | Open a local terminal for the selected cluster |
| ⌘L | Go to a line in YAML |
| ⌘S | Preview a save in the YAML editor |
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
