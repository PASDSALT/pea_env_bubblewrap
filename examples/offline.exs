base =
  Path.join(System.tmp_dir!(), "pea-demo-#{System.pid()}-#{System.system_time(:microsecond)}")

File.mkdir!(base)

try do
  root = Path.join(base, "work")
  File.mkdir!(root)
  cache = Path.join(base, "cache")
  driver = {Pea.Env.Bubblewrap, cache_dir: cache, setup: "printf hello > /tmp/greeting"}
  {:ok, env} = Pea.Env.start(driver, root: root, session_id: "demo")

  try do
    {:ok, "hello"} = Pea.Env.read(env, "/tmp/greeting")
    {:ok, :created} = Pea.Env.write(env, "input.txt", " Pea")
    {:ok, ref, handle} = Pea.Env.run(env, "cat /tmp/greeting input.txt > result.txt")

    receive do
      {:pea_env, ^ref, {:exit, 0}} -> :ok
      {:pea_env, ^ref, {:exit, status}} -> raise "command exited with #{inspect(status)}"
    after
      5000 ->
        Pea.Env.kill(env, handle)
        raise "command timed out"
    end

    "hello Pea" = File.read!(Path.join(root, "result.txt"))
  after
    Pea.Env.stop(env)
  end

  [] = File.ls!(Path.join(cache, "sessions"))
  model = Pea.Model.new(Pea.API.LocalMessages, "qwen3-8b")
  {:ok, session} = Pea.start_session(model: model, root: root, env: driver)
  :ok = Pea.stop_session(session)
  [] = File.ls!(Path.join(cache, "sessions"))
  IO.puts("Bubblewrap setup, command, file access and session cleanup passed")
after
  File.rm_rf!(base)
end
