defmodule Pea.Env.Bubblewrap do
  @options [
    network: [
      type: :boolean,
      default: false,
      doc: "Whether commands share the host's network."
    ],
    read_only: [
      type: {:list, :string},
      default: [],
      doc: "Host paths mounted read-only at the same path."
    ],
    read_write: [
      type: {:list, :string},
      default: [],
      doc: "Host paths mounted read-write at the same path."
    ],
    vcs: [
      type: {:in, [:read_only, :read_write]},
      default: :read_only,
      doc: "How `.jj` and `.git` in the root are mounted."
    ],
    env: [
      type: {:map, :string, :string},
      default: %{},
      doc: "Environment variables, over `PATH`, `HOME`, `LANG` and `TERM`."
    ],
    cache_dir: [
      type: :string,
      doc: "Where each env's `/tmp` and `HOME` live on the host. Defaults to `cache_dir/0`."
    ],
    executable: [
      type: :string,
      doc: "The `bwrap` executable. Defaults to `bwrap` on the `PATH`."
    ]
  ]

  @moduledoc """
  Runs a session's commands and file operations in one bubblewrap env per session.

  `start/1` starts a holder `bwrap` with new user, PID, mount, network, IPC, UTS and
  cgroup namespaces. Each command joins it with `nsenter`. Files in `/tmp`,
  processes started with `&`, and `ps` last until the session stops. `stop/1` kills
  the holder and every process in it.

      Pea.start_session(
        model: model,
        root: "/home/me/app",
        tools: [Pea.Tool.Read, Pea.Tool.Write, Pea.Tool.Edit, Pea.Tool.Bash],
        env: {Pea.Env.Bubblewrap, read_only: ["~/.local/share/mise"]}
      )

  ## Mounts

  A command sees these paths. A later row is mounted over an earlier one.

  | Path | Inside |
  | ---- | ------ |
  | `/usr`, `/etc` | read-only from the host |
  | `/bin`, `/lib`, `/lib64`, `/sbin` | the host's symlink, or read-only from the host |
  | `/tmp`, `HOME` | read-write, the env's own, removed at `stop/1` |
  | `/dev`, `/proc` | the env's own |
  | the root | read-write from the host |
  | `.jj` and `.git` in the root | read-only with `vcs: :read_only` |
  | each `:read_only` path | read-only from the host |
  | each `:read_write` path | read-write from the host |

  `/tmp` and `HOME` are directories under `:cache_dir`, one per session.

  ## Files

  `Pea.Env.read/3`, `Pea.Env.write/3`, `Pea.Env.append/3` and `Pea.Env.stat/2` use
  the same mounts. A path in `/tmp` or `HOME` is read and written in the env's own
  directory. A write to a read-only path is `{:error, :erofs}`. A path outside every
  mount is `{:error, :eacces}`.

  ## Network

  The network is off by default. Commands reach only `lo`. With `network: true`,
  commands share the host's network. A `/etc/resolv.conf` that links outside `/etc`
  has its target mounted read-only.

  ## Environment

  Commands see `PATH`, `HOME`, `LANG` and `TERM`, then `:env`. `HOME` is the host's
  home directory path.

  ## Processes

  PID 1 in the env is a bash loop that ignores `TERM`, `INT` and `HUP`. A
  `kill -9 -1` inside kills the env's processes and leaves the env running.
  `Pea.Env.kill/2` kills a command's process group. A process started under
  `setsid` keeps running until `stop/1`.

  ## Options

  #{NimbleOptions.docs(@options)}
  """

  @behaviour Pea.Env

  alias Pea.Env.Bubblewrap.Holder
  alias Pea.Env.Local

  @path "/usr/local/bin:/usr/bin:/bin"

  @top_level ["/bin", "/lib", "/lib64", "/sbin"]

  @vcs [".jj", ".git"]

  # symlinks followed in one path before it is taken as it stands
  @max_links 40

  defstruct [:root, :holder, :pid, :dir, :env, :mounts, network: false]

  @typedoc "One mount, in the order `bwrap` applies them."
  @type mount ::
          {:ro_bind | :ro_bind_try | :bind | :bind_try, source :: Path.t(), dest :: Path.t()}
          | {:symlink, target :: String.t(), dest :: Path.t()}
          | {:dev | :proc, dest :: Path.t()}

  @typedoc "A started env's state."
  @type t :: %__MODULE__{
          root: Path.t(),
          holder: pid(),
          pid: String.t(),
          dir: Path.t(),
          env: [{String.t(), String.t()}],
          mounts: [mount()],
          network: boolean()
        }

  @doc """
  Returns the default `:cache_dir`, `pea_env_bubblewrap` in the user cache.

  `XDG_CACHE_HOME` moves it.
  """
  @spec cache_dir() :: Path.t()
  def cache_dir, do: :filename.basedir(:user_cache, "pea_env_bubblewrap")

  @doc """
  Starts the holder over `:root`.

  Returns `{:error, text}` when `bwrap` is missing, the root is not a directory, or
  the holder exits. Raises `NimbleOptions.ValidationError` for an invalid option.

  ## Examples

      Pea.Env.start({Pea.Env.Bubblewrap, []}, root: "/home/me/app", session_id: "s1")
      #=> {:ok, {Pea.Env.Bubblewrap, %Pea.Env.Bubblewrap{...}}}

      Pea.Env.start({Pea.Env.Bubblewrap, []}, root: "/missing", session_id: "s1")
      #=> {:error, "/missing is not a directory"}
  """
  @impl Pea.Env
  @spec start(keyword()) :: {:ok, t()} | {:error, String.t()}
  def start(opts) when is_list(opts) do
    {base, opts} = Keyword.split(opts, [:root, :session_id])
    opts = NimbleOptions.validate!(opts, @options)
    root = base |> Keyword.fetch!(:root) |> Path.expand()

    with :ok <- directory(root),
         {:ok, executable} <- executable(opts[:executable]),
         {:ok, dir} <- session_dir(opts, Keyword.get(base, :session_id, "env")) do
      home = System.user_home!()
      env = env(home, opts[:env])
      mounts = mounts(root, home, dir, opts)
      args = holder_args(mounts, env, root, opts[:network])

      case Holder.start(executable, args, dir) do
        {:ok, holder, pid} ->
          {:ok,
           %__MODULE__{
             root: root,
             holder: holder,
             pid: pid,
             dir: dir,
             env: env,
             mounts: mounts,
             network: opts[:network]
           }}

        {:error, text} ->
          {:error, text}
      end
    end
  end

  @doc """
  Starts `command` in the env with bash, in `cwd`.

  See `c:Pea.Env.run/3`.
  """
  @impl Pea.Env
  def run(%__MODULE__{} = state, command, cwd) do
    {executable, args} = command(state, "exec 0</dev/null; exec 2>&1; " <> command, cwd)
    Pea.Env.Port.run(executable, args)
  end

  @doc """
  Returns the `nsenter` executable and arguments that run `command` with bash in the
  env, in `cwd`.

  For a caller that opens its own port, such as a codemode runtime that writes to
  the command's stdin. The command's stdin, stdout and stderr are the port's.

  ## Examples

      Pea.Env.Bubblewrap.command(state, "python3 -I kernel.py", "/home/me/app")
      #=> {"/usr/bin/nsenter", ["--target", "41234", "--user", ..., "bash", "-c", "python3 -I kernel.py"]}
  """
  @spec command(t(), String.t(), Path.t()) :: {Path.t(), [String.t()]}
  def command(%__MODULE__{} = state, command, cwd) when is_binary(command) do
    env = Enum.map(state.env, fn {key, value} -> "#{key}=#{value}" end)

    # With network: true the holder keeps the host's network namespace, which a
    # process in the env's user namespace may not join. Commands stay in it.
    net = if state.network, do: [], else: ["--net"]

    args =
      ["--target", state.pid, "--user", "--pid", "--mount"] ++
        net ++
        ["--ipc", "--uts", "--preserve-credentials"] ++
        ["--wdns=#{cwd}", "--", "env", "-i"] ++
        env ++ ["bash", "-c", command]

    {nsenter(), args}
  end

  @doc """
  Kills a command's process group.

  `nsenter` leads a host process group, and the command and its children keep it.
  """
  @impl Pea.Env
  def kill(_state, handle), do: Pea.Env.Port.kill(handle)

  @doc """
  Sends a running command's later messages to `pid`.

  See `c:Pea.Env.handoff/3`.
  """
  @impl Pea.Env
  def handoff(_state, handle, pid), do: Pea.Env.Port.handoff(handle, pid)

  @impl Pea.Env
  def read(state, path, max_bytes) do
    with {:ok, host} <- host(state, path, :read),
         do: Local.read(%{root: state.root}, host, max_bytes)
  end

  @impl Pea.Env
  def write(state, path, contents) do
    with {:ok, host} <- host(state, path, :write),
         do: Local.write(%{root: state.root}, host, contents)
  end

  @impl Pea.Env
  def append(state, path, contents) do
    with {:ok, host} <- host(state, path, :write),
         do: Local.append(%{root: state.root}, host, contents)
  end

  @impl Pea.Env
  def stat(state, path) do
    with {:ok, host} <- host(state, path, :read), do: Local.stat(%{root: state.root}, host)
  end

  @impl Pea.Env
  def root(%__MODULE__{root: root}), do: root

  @doc """
  Kills the holder and every process in the env, and removes its `/tmp` and `HOME`.
  """
  @impl Pea.Env
  def stop(%__MODULE__{holder: holder}), do: Holder.stop(holder)

  ## Start

  defp directory(root) do
    if File.dir?(root), do: :ok, else: {:error, "#{root} is not a directory"}
  end

  defp executable(nil) do
    case System.find_executable("bwrap") do
      nil -> {:error, "bwrap is not on the PATH"}
      path -> {:ok, path}
    end
  end

  defp executable(path) do
    if File.regular?(path), do: {:ok, path}, else: {:error, "#{path} is not a file"}
  end

  defp nsenter, do: System.find_executable("nsenter") || "/usr/bin/nsenter"

  defp session_dir(opts, session_id) do
    suffix = System.unique_integer([:positive])

    dir =
      Path.join([opts[:cache_dir] || cache_dir(), "sessions", "#{slug(session_id)}-#{suffix}"])

    with :ok <- File.mkdir_p(Path.join(dir, "tmp")),
         :ok <- File.mkdir_p(Path.join(dir, "home")) do
      {:ok, dir}
    else
      {:error, reason} -> {:error, "#{dir} could not be made: #{:file.format_error(reason)}"}
    end
  end

  defp slug(id), do: String.replace(id, ~r/[^A-Za-z0-9_.-]/, "_")

  defp env(home, extra) do
    %{"PATH" => @path, "HOME" => home, "LANG" => "C.UTF-8", "TERM" => "dumb"}
    |> Map.merge(extra)
    |> Enum.sort()
  end

  # PID 1 in the env. The kernel drops a signal sent to init from inside its
  # namespace unless init handles it, and the trap ignores TERM, INT and HUP, so
  # `kill -9 -1` and `kill 1` don't end the env. Orphans reparent here, and bash reaps
  # them.
  @init ~s(trap "" TERM INT HUP; while :; do sleep 3600 & wait; done)

  defp holder_args(mounts, env, root, network) do
    Enum.flat_map(mounts, &mount_args/1) ++
      ["--clearenv"] ++
      Enum.flat_map(env, fn {key, value} -> ["--setenv", key, value] end) ++
      ["--unshare-all"] ++
      if(network, do: ["--share-net"], else: []) ++
      ["--die-with-parent", "--new-session", "--chdir", root, "--as-pid-1", "--"] ++
      ["bash", "-c", @init]
  end

  defp mount_args({:ro_bind, source, dest}), do: ["--ro-bind", source, dest]
  defp mount_args({:ro_bind_try, source, dest}), do: ["--ro-bind-try", source, dest]
  defp mount_args({:bind, source, dest}), do: ["--bind", source, dest]
  defp mount_args({:bind_try, source, dest}), do: ["--bind-try", source, dest]
  defp mount_args({:symlink, target, dest}), do: ["--symlink", target, dest]
  defp mount_args({:dev, dest}), do: ["--dev", dest]
  defp mount_args({:proc, dest}), do: ["--proc", dest]

  ## Mounts, broadest first

  defp mounts(root, home, dir, opts) do
    List.flatten([
      {:ro_bind, "/usr", "/usr"},
      Enum.map(@top_level, &top_level/1),
      {:ro_bind, "/etc", "/etc"},
      resolv(opts[:network]),
      {:bind, Path.join(dir, "tmp"), "/tmp"},
      home(home, root, dir),
      {:dev, "/dev"},
      {:proc, "/proc"},
      places(root, &{:bind, &1, &1}),
      vcs(root, opts[:vcs]),
      Enum.map(opts[:read_only], fn path -> places(Path.expand(path), &{:ro_bind_try, &1, &1}) end),
      Enum.map(opts[:read_write], fn path -> places(Path.expand(path), &{:bind_try, &1, &1}) end)
    ])
  end

  defp top_level(dir) do
    case :file.read_link(dir) do
      {:ok, target} -> [{:symlink, to_string(target), dir}]
      {:error, _reason} -> if File.dir?(dir), do: [{:ro_bind, dir, dir}], else: []
    end
  end

  defp resolv(false), do: []

  defp resolv(true) do
    real = real("/etc/resolv.conf")
    if under?(real, "/etc"), do: [], else: [{:ro_bind_try, real, real}]
  end

  # A home inside the root stays the root.
  defp home(home, root, dir) do
    if under?(home, root) or under?(real(home), real(root)),
      do: [],
      else: places(home, &{:bind, Path.join(dir, "home"), &1})
  end

  defp vcs(_root, :read_write), do: []

  defp vcs(root, :read_only) do
    for place <- Enum.uniq([root, real(root)]), dir <- @vcs do
      path = Path.join(place, dir)
      {:ro_bind_try, path, path}
    end
  end

  defp places(path, fun), do: [path, real(path)] |> Enum.uniq() |> Enum.map(fun)

  ## Files

  # The host path behind `path` as the env sees it: symlinks followed through the
  # mounts, then the last mount that covers the result.
  defp host(state, path, mode) do
    ["/" | parts] = Path.split(Path.expand(path))

    with {:ok, resolved} <- follow(state, "/", parts, @max_links) do
      mapped(state, resolved, mode)
    end
  end

  defp follow(_state, dir, [], _links), do: {:ok, dir}
  defp follow(_state, _dir, _parts, 0), do: {:error, :eloop}
  defp follow(state, dir, ["." | rest], links), do: follow(state, dir, rest, links)

  defp follow(state, dir, [".." | rest], links),
    do: follow(state, Path.dirname(dir), rest, links)

  defp follow(state, dir, [part | rest], links) do
    candidate = Path.join(dir, part)

    case link(state, candidate) do
      {:ok, target} ->
        case Path.split(target) do
          ["/" | parts] -> follow(state, "/", parts ++ rest, links - 1)
          parts -> follow(state, dir, parts ++ rest, links - 1)
        end

      :none ->
        follow(state, candidate, rest, links)
    end
  end

  # The target of a symlink at `path` inside the env, or :none.
  defp link(%__MODULE__{mounts: mounts} = state, path) do
    case Enum.filter(mounts, &(mount_dest(&1) == path or covers?(&1, path))) |> List.last() do
      {:symlink, target, ^path} ->
        {:ok, target}

      _other ->
        with {:ok, host} <- mapped(state, path, :read),
             {:ok, target} <- :file.read_link_all(host) do
          {:ok, IO.chardata_to_string(target)}
        else
          _not_a_link -> :none
        end
    end
  end

  defp mount_dest({_kind, _source, dest}), do: dest
  defp mount_dest({_kind, dest}), do: dest

  # The host path behind an env path with no symlinks in it, from the last mount that
  # covers it.
  defp mapped(%__MODULE__{mounts: mounts}, path, mode) do
    found =
      mounts
      |> Enum.filter(&covers?(&1, path))
      |> List.last()

    case found do
      {kind, source, dest} when kind in [:bind, :bind_try] ->
        {:ok, rebase(path, dest, source)}

      {kind, source, dest} when kind in [:ro_bind, :ro_bind_try] ->
        if mode == :read, do: {:ok, rebase(path, dest, source)}, else: {:error, :erofs}

      _other ->
        {:error, :eacces}
    end
  end

  defp covers?({:symlink, _target, _dest}, _path), do: false
  defp covers?({_kind, _source, dest}, path), do: under?(path, dest)
  defp covers?({_kind, _dest}, _path), do: false

  defp rebase(path, dest, source), do: Path.join(source, Path.relative_to(path, dest))

  ## Paths

  # `path` with every symlink followed. A missing component is kept as it is.
  defp real(path) do
    ["/" | parts] = Path.split(Path.expand(path))
    walk(parts, "/", @max_links)
  end

  defp walk([], real, _links), do: real

  defp walk([part | rest], real, links) do
    next = Path.join(real, part)

    case :file.read_link(next) do
      {:ok, target} when links > 0 ->
        ["/" | parts] = Path.split(Path.expand(to_string(target), real))
        walk(parts ++ rest, "/", links - 1)

      _not_a_link ->
        walk(rest, next, links)
    end
  end

  defp under?(path, dir), do: path == dir or String.starts_with?(path, dir <> "/")
end
