defmodule Pea.Env.BubblewrapTest do
  use ExUnit.Case, async: true

  alias Pea.Env.Bubblewrap

  # A cache of its own, so stop/1's check sees only this module's sessions.
  @cache Path.join(System.tmp_dir!(), "pea_env_bubblewrap_conformance")

  use Pea.Env.ConformanceTest,
    env: {Bubblewrap, cache_dir: @cache},
    leftovers: &__MODULE__.sessions/0

  @spec sessions() :: [String.t()]
  def sessions do
    case File.ls(Path.join(@cache, "sessions")) do
      {:ok, names} -> names
      {:error, :enoent} -> []
    end
  end
end

defmodule Pea.Env.BubblewrapDriverTest do
  use ExUnit.Case, async: true

  alias Pea.Env
  alias Pea.Env.Bubblewrap
  alias Pea.Env.ConformanceTest

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} do
    dir = Path.expand(tmp_dir)
    root = Path.join(dir, "root")
    File.mkdir_p!(root)
    {:ok, dir: dir, root: root}
  end

  defp start!(root, opts \\ []) do
    {:ok, env} = Env.start({Bubblewrap, opts}, root: root, session_id: "s1")
    on_exit(fn -> Env.stop(env) end)
    env
  end

  defp sh(env, command), do: ConformanceTest.sh(env, command)

  describe "start" do
    test "a root that is not a directory is an error", %{dir: dir} do
      missing = Path.join(dir, "missing")

      assert Env.start(Bubblewrap, root: missing, session_id: "s1") ==
               {:error, "#{missing} is not a directory"}
    end

    test "a missing executable is an error", %{root: root} do
      assert Env.start({Bubblewrap, executable: "/no/such/bwrap"}, root: root, session_id: "s1") ==
               {:error, "/no/such/bwrap is not a file"}
    end

    test "an unknown option raises", %{root: root} do
      assert_raise NimbleOptions.ValidationError, fn ->
        Env.start({Bubblewrap, image: "alpine"}, root: root, session_id: "s1")
      end
    end

    test "/tmp and HOME live under :cache_dir and go at stop", %{dir: dir, root: root} do
      cache = Path.join(dir, "cache")
      env = start!(root, cache_dir: cache)
      {:ok, :created} = Env.write(env, "/tmp/x", "x")

      assert [session] = File.ls!(Path.join(cache, "sessions"))
      assert File.read!(Path.join([cache, "sessions", session, "tmp", "x"])) == "x"

      :ok = Env.stop(env)
      assert File.ls!(Path.join(cache, "sessions")) == []
    end
  end

  describe "isolation" do
    test "the network is off and only lo exists", %{root: root} do
      env = start!(root)

      assert {status, _out} = sh(env, "timeout 5 bash -c 'exec 3<>/dev/tcp/1.1.1.1/80'")
      assert status != 0

      assert sh(env, "ls /sys/class/net 2>/dev/null || grep -o '^ *[a-z0-9]*:' /proc/net/dev")
             |> elem(1) =~ "lo"

      refute sh(env, "cat /proc/net/dev") |> elem(1) =~ ~r/^\s*(eth|en|wl)/m
    end

    @tag :network
    test "network: true reaches the internet", %{root: root} do
      env = start!(root, network: true)

      assert {0, _} = sh(env, "timeout 5 bash -c 'exec 3<>/dev/tcp/example.com/80'")
    end

    test "ps sees only the env's processes", %{root: root} do
      env = start!(root)

      {0, out} = sh(env, "ps -eo pid= | wc -l")
      assert String.to_integer(String.trim(out)) < 10
    end

    test "HOME holds none of the host's files", %{root: root} do
      env = start!(root)
      home = System.user_home!()

      expected =
        case Path.split(Path.relative_to(root, home)) do
          ["/" | _] -> ""
          [top | _] -> top <> "\n"
        end

      assert sh(env, ~s(ls -A "$HOME")) == {0, expected}
      assert {status, _} = sh(env, "ls $HOME/.ssh")
      assert status != 0
    end

    test "kill -9 -1 inside leaves the env running", %{root: root} do
      env = start!(root)

      sh(env, "kill -9 -1")
      assert sh(env, "echo alive") == {0, "alive\n"}
    end

    test "the env stops when the process that started it exits", %{root: root} do
      parent = self()

      starter =
        spawn(fn ->
          {:ok, env} =
            Env.start({Bubblewrap, cache_dir: Path.join(root, "../cache")},
              root: root,
              session_id: "s1"
            )

          send(parent, {:env, env})
          Process.sleep(:infinity)
        end)

      assert_receive {:env, {Bubblewrap, %{pid: pid}}}, 2_000
      assert File.exists?("/proc/#{pid}")

      Process.exit(starter, :kill)
      Process.sleep(500)
      refute File.exists?("/proc/#{pid}")
      assert File.ls!(Path.join(root, "../cache/sessions")) == []
    end
  end

  describe "command/3" do
    test "runs a command in the env on the caller's own port, with stdin", %{root: root} do
      env = start!(root)
      {Bubblewrap, state} = env
      {:ok, :created} = Env.write(env, "/tmp/mark", "in env\n")

      {executable, args} =
        Bubblewrap.command(state, "cat /tmp/mark; read line; echo got $line", root)

      port = Port.open({:spawn_executable, executable}, [:binary, :exit_status, {:args, args}])
      Port.command(port, "hi\n")

      assert_receive {^port, {:data, "in env\n" <> _}}, 2_000
      assert_receive {^port, {:exit_status, 0}}, 2_000
    end
  end

  describe "mounts and files" do
    test ".jj and .git are read-only by default, read-write with vcs: :read_write",
         %{root: root} do
      File.mkdir_p!(Path.join(root, ".git"))
      File.write!(Path.join(root, ".git/HEAD"), "old\n")
      env = start!(root)

      assert {status, _} = sh(env, "echo new > .git/HEAD")
      assert status != 0
      assert Env.write(env, ".git/HEAD", "new\n") == {:error, :erofs}
      assert Env.read(env, ".git/HEAD") == {:ok, "old\n"}

      rw = start!(root, vcs: :read_write)
      assert Env.write(rw, ".git/HEAD", "new\n") == {:ok, :replaced}
    end

    test ":read_only and :read_write paths", %{dir: dir, root: root} do
      ro = Path.join(dir, "ro")
      rw = Path.join(dir, "rw")
      File.mkdir_p!(ro)
      File.mkdir_p!(rw)
      File.write!(Path.join(ro, "f"), "ro\n")
      env = start!(root, read_only: [ro], read_write: [rw])

      assert sh(env, "cat #{ro}/f") == {0, "ro\n"}
      assert Env.read(env, Path.join(ro, "f")) == {:ok, "ro\n"}
      assert Env.write(env, Path.join(ro, "f"), "x") == {:error, :erofs}

      assert {0, ""} = sh(env, "echo rw > #{rw}/f")
      assert File.read!(Path.join(rw, "f")) == "rw\n"
      assert Env.write(env, Path.join(rw, "g"), "g") == {:ok, :created}
    end

    test "a path outside every mount is refused", %{root: root} do
      env = start!(root)

      assert Env.read(env, "/var/log/pea-test") == {:error, :eacces}
      assert Env.write(env, "/var/pea-test", "x") == {:error, :eacces}
    end

    test "a host path under HOME is the env's HOME, not the host's", %{dir: dir, root: root} do
      outside = Path.join(dir, "outside")
      File.mkdir_p!(outside)
      File.write!(Path.join(outside, "secret"), "s")
      env = start!(root)

      assert Env.read(env, Path.join(outside, "secret")) == {:error, :enoent}
      assert {status, _} = sh(env, "cat #{outside}/secret")
      assert status != 0

      assert Env.write(env, Path.join(outside, "new"), "x") == {:ok, :created}
      refute File.exists?(Path.join(outside, "new"))
    end

    test "a symlink is followed as the env sees it", %{dir: dir, root: root} do
      outside = Path.join(dir, "outside")
      File.mkdir_p!(outside)
      File.write!(Path.join(outside, "secret"), "s")
      File.ln_s!(Path.join(outside, "secret"), Path.join(root, "leak"))
      File.ln_s!("/tmp/note", Path.join(root, "to_tmp"))
      env = start!(root)

      assert Env.read(env, "leak") == {:error, :enoent}
      assert {status, _} = sh(env, "cat leak")
      assert status != 0

      {:ok, :created} = Env.write(env, "/tmp/note", "in tmp\n")
      assert Env.read(env, "to_tmp") == {:ok, "in tmp\n"}
      assert sh(env, "cat to_tmp") == {0, "in tmp\n"}
    end

    test "system files are readable and not writable", %{root: root} do
      env = start!(root)

      assert {:ok, _bytes} = Env.read(env, "/etc/passwd")

      assert Env.write(env, "/etc/pea-test", "x") == {:error, :erofs}
      assert {:ok, %{type: :regular}} = Env.stat(env, "/bin/bash")
    end
  end
end
