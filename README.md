# kpick

**An interactive Kubernetes namespace / pod / command picker, implemented as a Bash script.**

`kpick` walks the operator through *namespace → pod → command* in three `fzf` prompts. You pick the namespace, you pick the pod, you pick one of the `kubectl` commands defined in a small YAML config (for example "shell (sh)" to drop into a shell on the selected pod), and `kpick` runs it.

<img width="815" height="450" alt="exec" src="https://github.com/user-attachments/assets/227077c6-0fc5-4a2a-8317-f0d49ddee03b" />
<br>
<img width="815" height="450" alt="logs" src="https://github.com/user-attachments/assets/1a92b74a-5766-48f9-81a4-79d42a0f204e" />

# Feature

- **Three-Step Interactive Picker**
  - On launch, all namespaces in the current context are fetched and presented in an `fzf` picker with incremental search. After a namespace is chosen, every pod in that namespace is listed in a second `fzf` picker showing `POD / STATUS / CONTAINER` columns. Finally, the commands defined in the YAML config are presented in a third `fzf` picker so the action to take against the selected pod can also be chosen at runtime.
- **Live Preview of the Resolved Command**
  - The command picker shows an `fzf` preview pane with the fully resolved `kubectl` invocation for the highlighted entry, including `{namespace}` / `{pod}` substitution. The user sees exactly what is going to run before pressing Enter.
- **Config-Driven Command Library**
  - The set of available actions is defined in `kpick.yaml` (default) as a list of `{ name, command }` entries. The same picker workflow is reused for `exec`, `logs`, `describe`, `get events`, or any other `kubectl` subcommand without modifying the script.
- **Flexible Per-Command Format**
  - Each entry's `command` field accepts both a single string (`"exec -it {pod} -- sh"`) and a YAML array form, the latter being recommended when arguments contain spaces or shell metacharacters (for example passing an `sh -c "..."` payload).
- **Placeholder Substitution**
  - `{namespace}` and `{pod}` placeholders inside any configured command are replaced at runtime with the values the user selected. If `-n` / `--namespace` is missing from the configured command, the selected namespace is added automatically.
- **Context and Kubeconfig Aware**
  - `--kubeconfig` and `--context` flags are forwarded to every `kubectl` invocation, so the tool works seamlessly against multiple clusters without changing the user's current context.
- **Safe Preview Mode**
  - A `--dry-run` flag prints the fully assembled `kubectl` command line without executing it, useful for verifying placeholder substitution and config files end-to-end.

# Installation

`kpick` is a single Bash script. Place it somewhere on your `PATH` and make it executable:

```
chmod +x kpick.sh
mv kpick.sh /usr/local/bin/kpick
```

The following commands must be available on the host:

- `bash` (4.x or later)
- `kubectl` — already configured with a valid context
- `fzf` — for the incremental-search picker UI
- `yq` (the Go implementation by mikefarah, or the Python `yq` package) — for parsing the YAML config

On macOS all four can be installed via Homebrew:

```
brew install bash kubectl fzf yq
```

# Configuration

The application requires a YAML configuration file (default: `kpick.yaml` in the same directory as the script). It defines a `commands` list — each entry has a human-readable `name` (shown in the picker, searchable by `fzf`) and a `command` field carrying the arguments that follow `kubectl`.

```
commands:
  - name: "shell (sh) — drop into the pod with sh"
    command: "exec -it {pod} -- sh"

  - name: "logs (follow) — tail logs"
    command: "logs -f {pod}"

  - name: "describe — show pod details"
    command: "describe pod {pod}"

  - name: "events — namespace events sorted by time"
    command: "get events --sort-by=.lastTimestamp"

  # Array form is recommended when arguments contain spaces or shell metacharacters.
  - name: "env+ps — run ps and env inside the pod"
    command:
      - exec
      - -it
      - "{pod}"
      - --
      - /bin/sh
      - -c
      - "ps -ef && echo --- && env"
```

- `{namespace}`: replaced with the namespace selected via `fzf`
- `{pod}`: replaced with the pod selected via `fzf`
- If no `-n` / `--namespace` argument is present in the configured command, the selected namespace is automatically prepended as `-n <namespace>` to the final `kubectl` invocation.

The config file path can be overridden either with the `-c` / `--config` flag or by exporting the `KPICK_CONFIG` environment variable.

# Running the Application

You can start the application with several optional flags to customize its behavior:

```
[namespace]              Skip the namespace picker and use this value directly (positional argument)
-c, --config <path>      Path to the YAML config file (default: ./kpick.yaml)
-n, --namespace <name>   Skip the namespace picker and use <name> directly
    --kubeconfig <path>  Forwarded to every kubectl invocation
    --context <name>     Forwarded to every kubectl invocation
    --dry-run            Print the final kubectl command and exit without executing
-h, --help               Show usage and exit

Example commands:
./kpick.sh                                                  # pick namespace, then pod, then command, then run
./kpick.sh kube-system                                      # skip namespace selection (positional argument)
./kpick.sh -c ./prod.yaml                                   # use an alternate config
./kpick.sh -n kube-system                                   # skip namespace selection (flag)
./kpick.sh --kubeconfig ~/.kube/staging --context staging   # target a different cluster
./kpick.sh --dry-run                                        # preview the command without running it
```

# Workflow

The end-to-end flow inside a single invocation looks like this:

```
[launch]
   |
   v
kubectl get ns                  --->  fzf picker [1/3] (namespace)
   |
   v
kubectl -n <ns> get pods        --->  fzf picker [2/3] (pod, with STATUS / CONTAINER columns)
   |
   v
commands[] from kpick.yaml      --->  fzf picker [3/3] (command, with resolved-command preview pane)
   |
   v
kubectl [--kubeconfig ...] [--context ...] [-n <ns>] <selected command with placeholders substituted>
```

The final step uses `exec` so the chosen `kubectl` command fully replaces the script process — interactive sessions such as `exec -it ... -- sh` behave exactly as if `kubectl` had been invoked directly from the shell.

# Key Bindings

While any of the three `fzf` pickers is on screen, the standard `fzf` bindings apply:

- Type any text: Incremental fuzzy-search through the visible list
- Arrow Up / Down: Move selection
- Enter: Confirm the highlighted entry and proceed to the next step
- Esc / Ctrl+C: Cancel the picker (the script exits without running anything)
- Ctrl+J / Ctrl+K: Move down / up (Vim-style)

In the third picker (command selection), a preview pane is shown at the bottom of the screen with the fully resolved `kubectl` line for the currently highlighted entry.

Once a `kubectl exec -it` session has started, key bindings are governed by the remote shell (the script is no longer in the loop).

# Troubleshooting

- **`command 'fzf' (or 'yq') not found`** — install the missing dependency listed in the Installation section.
- **`設定ファイルに commands[] が定義されていません`** — the YAML file is missing the top-level `commands` list. Check the example in the Configuration section.
- **`namespace が 1 件も取得できませんでした`** — your current context cannot list namespaces. Verify with `kubectl get ns`, check RBAC permissions, or switch contexts with `--context`.
- **`namespace '<ns>' に pod が存在しません`** — the chosen namespace is empty, or your user lacks list permission for pods in it.
- **The configured command does something unexpected** — re-run with `--dry-run` to see the fully assembled `kubectl` invocation including placeholder substitution. The third picker's preview pane shows the same line live as you scroll the list.

# License

MIT license
