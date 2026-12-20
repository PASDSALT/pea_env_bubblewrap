# Pea.Env.Bubblewrap

**Pea.Env.Bubblewrap** is a Linux sandbox environment driver for [Pea](https://github.com/PASDSALT/pea) (Pat's Elixir Agent). It implements `Pea.Env` using [bubblewrap](https://github.com/containers/bubblewrap) (`bwrap`) and `nsenter` so every shell command and file tool in a Pea session runs inside one lightweight, session-scoped Linux namespace instead of directly on your host.

By default, the agent can read host system binaries and libraries (`/usr`, `/etc`), read and write the session's workspace root (with `.git` and `.jj` mounted read-only), and use its own disposable `/tmp` and `HOME` directories—with outbound networking disabled and every process and scratch file removed when the session stops.

> **Note:** Linux only—requires `bwrap`, `nsenter` (from `util-linux`), and unprivileged user namespaces enabled in the kernel. Bubblewrap isolates sessions with Linux namespaces rather than a container daemon or hardware VM: it protects the rest of your host filesystem and cuts off network access by default, while sharing the host kernel, mounting the workspace root read-write (except `.git` and `.jj` by default), and exposing `/usr` and `/etc` read-only. As with any `Pea.Env` driver, the BEAM node itself, model API requests, and session storage stay on the host.

## Why this exists

Pea's built-in `Pea.Env.Local` runs tools directly on the host machine with no isolation—convenient for local scripts, risky once an agent can run arbitrary bash commands, edit files, and install packages.

Creating a fresh sandbox for every single `bash` call causes its own problems: scratch files in `/tmp` disappear between commands, background servers die immediately, and file tools (`Pea.Tool.Read`, `Pea.Tool.Write`, `Pea.Tool.Edit`) can see a different filesystem from shell commands.

`Pea.Env.Bubblewrap` implements Pea's session-scoped `Pea.Env` contract using Linux namespaces—with no Docker daemon, container images, or root privileges required:

- **One long-lived sandbox per session.** A lightweight holder process keeps the namespaces alive until the session stops, so `/tmp` files, background processes started with `&`, and `ps` persist across turns and are torn down cleanly together at shutdown.
- **One consistent view for shell and file tools.** Both `Pea.Tool.Bash` and Pea's file tools resolve paths through the exact same mount table—returning `{:error, :erofs}` on read-only mounts and `{:error, :eacces}` on unmounted host paths—and timed-out foreground commands can hand off cleanly to background tasks via `Pea.Env.handoff/3`.
- **Safe defaults, explicit opt-ins.** Outbound networking is off, `.git` and `.jj` are read-only, and your host home directory and other paths stay hidden unless explicitly mounted via `:read_only` or `:read_write`.

## How it works

### Session holder and commands

`Pea.Env.Bubblewrap.start/1` starts a holder `bwrap` process with new user, PID, mount, network (unless `network: true`), IPC, UTS, and cgroup namespaces, running a minimal PID 1 bash loop that reaps orphaned children and ignores `TERM`, `INT`, and `HUP`. Each command joins the running namespaces via `nsenter` through `Pea.Env.Port`, supporting per-command process-group termination (`Pea.Env.kill/2`) and foreground-to-background handoff (`Pea.Env.handoff/3`).

When the session stops—or if its owning BEAM process exits—the holder is killed, the kernel terminates every process in the PID namespace, and the session's private `/tmp` and `HOME` directories are deleted.

### Default mounts

Later rows override earlier ones:

| Path inside env | Access | Source |
| --- | --- | --- |
| `/usr`, `/etc` | Read-only | Host (plus `/bin`, `/lib`, `/lib64`, `/sbin` as host symlinks or read-only binds) |
| `/tmp`, `HOME` | Read-write | Private per-session directories under `:cache_dir` (deleted on stop) |
| `/dev`, `/proc` | Private | New `/dev` and `/proc` for the namespace |
| Workspace `:root` | Read-write | Host `:root` directory |
| `.git`, `.jj` inside `:root` | Read-only | Host VCS directories (set `vcs: :read_write` to allow writes) |
| `:read_only` paths | Read-only | Optional extra host paths mounted at the same path |
| `:read_write` paths | Read-write | Optional extra host paths mounted at the same path |

### Options

Configure `{Pea.Env.Bubblewrap, opts}` with any of:

- `:network` — `false` by default (loopback `lo` only). Set `true` to share the host network (if `/etc/resolv.conf` symlinks outside `/etc`, its target is also mounted read-only).
- `:read_only` / `:read_write` — lists of extra host paths mounted at the same path inside the env (for example, toolchains like `~/.local/share/mise` or skill directories).
- `:vcs` — `:read_only` (default) or `:read_write` for `.git` and `.jj` inside `:root`.
- `:env` — map of extra environment variables merged over the minimal defaults (`PATH`, `HOME`, `LANG`, `TERM`).
- `:cache_dir` — host directory where per-session `/tmp` and `HOME` directories are created (defaults to `Pea.Env.Bubblewrap.cache_dir/0`, respecting `XDG_CACHE_HOME`).
- `:executable` — path to `bwrap` (defaults to finding `bwrap` on `PATH`).
- `:setup` — standard `Pea.Env` option running a one-time bash command in `:root` before the session's first turn.

### Isolation limits

Bubblewrap is a lightweight Linux namespace sandbox, not a hardware VM. Commands share the host Linux kernel, can read host files under `/usr`, `/etc`, `:root`, and any extra `:read_only` or `:read_write` mounts, and can modify files inside the writable `:root` workspace. No independent security assessment has been performed.

## Try it

### Prerequisites

Requires Linux with `bwrap` and `nsenter` on `PATH`, unprivileged user namespaces enabled, Elixir 1.20 or later, and Erlang/OTP 29 (verified on Bubblewrap 0.13.1, `util-linux` 2.42.4, Elixir 1.20.4, and OTP 29). Confirm your host supports unprivileged Bubblewrap namespaces:

```sh
bwrap --ro-bind / / true && command -v nsenter && echo ok
```

### Install

Add `:pea` and `:pea_env_bubblewrap` to your `mix.exs` dependencies:

```elixir
def deps do
  [
    {:pea, github: "PASDSALT/pea", tag: "v0.1.0"},
    {:pea_env_bubblewrap, github: "PASDSALT/pea_env_bubblewrap", tag: "v0.1.0"}
  ]
end
```

### Run the standalone offline example (no `llama-server` or API keys needed)

From a checkout of this repository, run [examples/offline.exs](examples/offline.exs). It creates a disposable workspace and cache directory in your OS temp folder, runs a `:setup` command inside Bubblewrap, reads and writes files across the mount table, executes a real shell command inside the namespace, verifies session directory cleanup, and starts and stops a Pea session—making no model calls:

```sh
mix deps.get --check-locked
mix run examples/offline.exs
```

### Use in a Pea session

Pass `Pea.Env.Bubblewrap` as the session's `:env`. Both snippets below mount the current working directory (`File.cwd!()`) as the session's writable workspace root and stop the session immediately without making a model call:

```elixir
{:ok, session} =
  Pea.start_session(
    model: Pea.Model.new(Pea.API.LlamaCpp, "qwen3-8b"),
    root: File.cwd!(),
    tools: [Pea.Tool.Read, Pea.Tool.Write, Pea.Tool.Edit, Pea.Tool.Bash],
    env: Pea.Env.Bubblewrap
  )

:ok = Pea.stop_session(session)
```

Pass options—such as `:setup`, `:read_only`, `:read_write`, `:vcs`, or `:network`—as a `{Pea.Env.Bubblewrap, opts}` tuple:

```elixir
{:ok, session} =
  Pea.start_session(
    model: Pea.Model.new(Pea.API.LlamaCpp, "qwen3-8b"),
    root: File.cwd!(),
    env: {Pea.Env.Bubblewrap, setup: "mkdir -p /tmp/work"}
  )

:ok = Pea.stop_session(session)
```

See Pea's [Environments](https://github.com/PASDSALT/pea/blob/v0.1.0/guides/topics/environments.md) and [How to run a session in an env](https://github.com/PASDSALT/pea/blob/v0.1.0/guides/howtos/how-to-run-a-session-in-an-env.md) guides for more on session environments and sharing an env with subagents.

### Run the test suite

From a checkout of this repository, run the offline suite or full quality gate:

```sh
mix test
mix check
```

- `mix test` runs 36 offline tests—both `Pea.Env.ConformanceTest` and driver-specific isolation, mount, file, and process tests using real `bwrap` processes—excluding the 1 opt-in network test.
- `mix check` runs formatting (`format --check-formatted`), strict compilation (`compile --warnings-as-errors`), `credo --strict`, ExDoc (`docs --warnings-as-errors`), `mix test`, and Dialyzer.
- To also run the opt-in network test (37 tests total, verifying `network: true` by connecting to `example.com`):

```sh
mix test --include network
```

## License and dependencies

The MIT License covers Pea.Env.Bubblewrap's original code, tests, examples, and documentation in this repository.

Mix fetches dependencies separately, each under its own license:

- **Runtime:** [pea](https://github.com/PASDSALT/pea) (MIT, pinned at `v0.1.0`) and [nimble_options](https://hex.pm/packages/nimble_options) (Apache 2.0), along with Pea's Hex dependencies.
- **Development and test:** [credo](https://hex.pm/packages/credo) (MIT), [dialyxir](https://hex.pm/packages/dialyxir) (Apache 2.0), and [ex_doc](https://hex.pm/packages/ex_doc) (Apache 2.0).
