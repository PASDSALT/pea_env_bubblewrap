defmodule Pea.Env.Bubblewrap.Holder do
  @moduledoc false
  # Holds one env's holder `bwrap` on a port, and the env's directory. Stops both when
  # the process that started it exits, or on `stop/1`. SIGKILL on `bwrap` ends its child, PID 1 in the env,
  # through `--die-with-parent`, and the kernel kills the rest of the PID namespace.

  # Tries at reading the holder's child pid, 20 ms apart.
  @tries 100

  @doc """
  Starts `bwrap` with `args` and returns this process and the pid of `bwrap`'s
  child, the `nsenter` target.
  """
  @spec start(Path.t(), [String.t()], Path.t()) :: {:ok, pid(), String.t()} | {:error, String.t()}
  def start(executable, args, dir) do
    caller = self()
    ref = make_ref()
    {pid, monitor} = spawn_monitor(fn -> init(caller, ref, executable, args, dir) end)

    receive do
      {^ref, {:ok, child}} ->
        Process.demonitor(monitor, [:flush])
        {:ok, pid, child}

      {^ref, {:error, text}} ->
        Process.demonitor(monitor, [:flush])
        {:error, text}

      {:DOWN, ^monitor, :process, ^pid, reason} ->
        {:error, "bwrap holder exited: #{Exception.format_exit(reason)}"}
    end
  end

  @doc "Kills the holder and waits until its namespace is gone."
  @spec stop(pid()) :: :ok
  def stop(holder) do
    monitor = Process.monitor(holder)
    send(holder, :stop)

    receive do
      {:DOWN, ^monitor, :process, ^holder, _reason} -> :ok
    after
      5_000 ->
        Process.exit(holder, :kill)
        :ok
    end
  end

  defp init(caller, ref, executable, args, dir) do
    port =
      Port.open({:spawn_executable, executable}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        {:args, args}
      ])

    {:os_pid, bwrap} = Port.info(port, :os_pid)

    case child(bwrap, port, [], @tries) do
      {:ok, child} ->
        caller_monitor = Process.monitor(caller)
        send(caller, {ref, {:ok, child}})
        hold(%{port: port, bwrap: bwrap, child: child, dir: dir, caller_monitor: caller_monitor})

      {:error, text} ->
        _ = File.rm_rf(dir)
        send(caller, {ref, {:error, text}})
    end
  end

  # bwrap's child is PID 1 in the env. The children file ends in a space.
  defp child(bwrap, port, output, tries) do
    receive do
      {^port, {:data, bytes}} ->
        child(bwrap, port, [output, bytes], tries)

      {^port, {:exit_status, status}} ->
        {:error,
         "bwrap exited with status #{status}: #{output |> IO.iodata_to_binary() |> String.trim()}"}
    after
      0 ->
        case File.read("/proc/#{bwrap}/task/#{bwrap}/children") do
          {:ok, text} when text != "" ->
            {:ok, text |> String.split() |> hd()}

          _ when tries > 0 ->
            Process.sleep(20)
            child(bwrap, port, output, tries - 1)

          _ ->
            kill(bwrap)
            {:error, "bwrap holder did not start"}
        end
    end
  end

  defp hold(%{port: port} = state) do
    receive do
      {^port, {:data, _bytes}} ->
        hold(state)

      {^port, {:exit_status, _status}} ->
        remove(state)

      :stop ->
        shutdown(state)

      {:DOWN, monitor, :process, _pid, _reason} when monitor == state.caller_monitor ->
        shutdown(state)
    end
  end

  defp shutdown(%{port: port, bwrap: bwrap, child: child} = state) do
    kill(bwrap)
    gone(child, @tries)

    receive do
      {^port, {:exit_status, _status}} -> :ok
    after
      1_000 -> if Port.info(port), do: Port.close(port)
    end

    remove(state)
  end

  defp remove(%{dir: dir}) do
    _ = File.rm_rf(dir)
    :ok
  end

  defp kill(os_pid) do
    _ = System.cmd("kill", ["-KILL", to_string(os_pid)], stderr_to_stdout: true)
    :ok
  end

  defp gone(_pid, 0), do: :ok

  defp gone(pid, tries) do
    if File.exists?("/proc/#{pid}") do
      Process.sleep(20)
      gone(pid, tries - 1)
    else
      :ok
    end
  end
end
