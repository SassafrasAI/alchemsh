defmodule Alchemsh.Proc do
  @moduledoc """
  Execute external commands directly or via `/bin/sh`.

  Captured commands use `System.cmd/3`. On a terminal, `bin/alchemsh` runs the
  `alchemsh_exec` parent helper, which owns the controlling terminal, launches
  commands in their own process groups, and handles job control (`fg`/`bg`).
  """

  alias Alchemsh.Context
  alias Alchemsh.Result

  def run(script, ctx, opts \\ []) do
    mode = Keyword.get(opts, :mode, :foreground)
    command = Keyword.get(opts, :command, script)

    if mode == :capture do
      capture(script, ctx)
    else
      server_run(script, command, ctx, mode)
    end
  end

  def server_available? do
    case System.get_env("ALCHEMSH_SERVER") do
      path when is_binary(path) and path != "" -> true
      _ -> false
    end
  end

  def run_pipeline(stages, ctx, opts \\ []) when is_list(stages) do
    mode = Keyword.get(opts, :mode, :foreground)
    command = Keyword.get(opts, :command, "pipeline")
    opcode = if mode == :background, do: 14, else: 13

    case connect_server() do
      nil ->
        :fallback

      sock ->
        packet = pipeline_request(opcode, stages, ctx)
        first_argv = case stages, do: ([%{argv: a} | _] -> a; _ -> [])
        finish_server_launch(sock, packet, first_argv, command, ctx, mode)
    end
  end

  def run_direct(executable, argv, ctx, opts \\ [])
      when is_binary(executable) and is_list(argv) do
    mode = Keyword.get(opts, :mode, :foreground)
    extra_env = Keyword.get(opts, :env, [])
    command = Keyword.get(opts, :command, Enum.join(argv, " "))

    if mode == :capture do
      capture_direct(executable, argv, extra_env, ctx)
    else
      server_run_direct(executable, argv, extra_env, command, ctx, mode)
    end
  end

  def reap(ctx) do
    receive do
      {port, {:exit_status, status}} when is_port(port) ->
        reap(note_exit(ctx, port, status))

      {:tcp, sock, <<status::32-big-signed>>} ->
        :gen_tcp.close(sock)
        reap(note_exit(ctx, sock, status))

      {:tcp_closed, sock} ->
        reap(note_exit(ctx, sock, 1))

      {:tcp_error, sock, _reason} ->
        reap(note_exit(ctx, sock, 1))

      {:EXIT, _from, _reason} ->
        reap(ctx)
    after
      0 -> ctx
    end
  end

  def note_exit(ctx, port, status) do
    case Enum.find(ctx.jobs, &(&1.port == port)) do
      nil ->
        ctx

      job ->
        state = if status == 148, do: :stopped, else: :done
        IO.puts(:stderr, "[#{job.id}] #{state}  #{one_line(job.command)}")

        jobs =
          Enum.map(ctx.jobs, fn
            %{id: id} = current when id == job.id ->
              %{current | state: state, status: status, port: nil}

            other ->
              other
          end)

        %{ctx | jobs: Enum.reject(jobs, &(&1.state == :done))}
    end
  end

  def adopt(job, ctx, mode) do
    opcode = if mode == :background, do: 4, else: 3

    if job.port do
      :gen_tcp.close(job.port)
      drain_socket_messages(job.port)
    end

    case connect_server() do
      nil ->
        {:error, "job control needs the alchemsh terminal helper", ctx}

      sock ->
        with :ok <- :gen_tcp.send(sock, request(opcode, job.pid || 0, "", ctx)),
             {:ok, <<pid::32-big-signed>>} <- :gen_tcp.recv(sock, 0, :infinity) do
          cond do
            pid < 0 ->
              :gen_tcp.close(sock)
              ctx = %{ctx | jobs: Enum.reject(ctx.jobs, &(&1.id == job.id))}
              {:ok, %Result{status: 0, out: ""}, ctx}

            mode == :background ->
              :inet.setopts(sock, active: true)
              job = %{job | port: sock, state: :running}
              {:ok, %Result{status: 0, out: "[#{job.id}] running  #{job.command}\n"}, replace_job(ctx, job)}

            true ->
              case :gen_tcp.recv(sock, 0, :infinity) do
                {:ok, <<status::32-big-signed>>} ->
                  :gen_tcp.close(sock)
                  finish_wait(job, status, ctx)

                _ ->
                  :gen_tcp.close(sock)
                  {:error, "job helper closed the connection", ctx}
              end
          end
        else
          _ ->
            :gen_tcp.close(sock)
            {:error, "job helper rejected the request", ctx}
        end
    end
  end

  defp server_run(script, command, ctx, mode) do
    opcode = if mode == :background, do: 2, else: 1

    case connect_server() do
      nil ->
        capture(script, ctx)

      sock ->
        finish_server_launch(
          sock,
          request(opcode, 0, script, ctx),
          [shell(), "-c", script],
          command,
          ctx,
          mode
        )
    end
  end

  defp server_run_direct(executable, argv, extra_env, command, ctx, mode) do
    opcode = if mode == :background, do: 9, else: 8

    case connect_server() do
      nil ->
        capture_direct(executable, argv, extra_env, ctx)

      sock ->
        finish_server_launch(
          sock,
          direct_request(opcode, executable, argv, extra_env, ctx),
          argv,
          command,
          ctx,
          mode
        )
    end
  end

  defp finish_server_launch(sock, packet, argv, command, ctx, mode) do
    with :ok <- :gen_tcp.send(sock, packet),
         {:ok, <<pid::32-big-signed>>} <- :gen_tcp.recv(sock, 0, :infinity) do
      cond do
        pid < 0 ->
          :gen_tcp.close(sock)
          {:error, "failed to spawn process", %{ctx | last_status: 127}}

        mode == :background ->
          :inet.setopts(sock, active: true)
          job = %{new_job(ctx, command, nil, sock) | pid: pid, state: :running}

          ctx = %{
            ctx
            | jobs: ctx.jobs ++ [job],
              next_job: ctx.next_job + 1,
              last_status: 0
          }

          out = "[#{job.id}] #{pid}\n"
          {:ok, %Result{status: 0, out: out, streamed: false, argv: argv}, ctx}

        true ->
          case :gen_tcp.recv(sock, 0, :infinity) do
            {:ok, <<status::32-big-signed>>} ->
              :gen_tcp.close(sock)
              job = %{new_job(ctx, command, nil, nil) | pid: pid}
              finish_wait(job, status, ctx)

            _ ->
              :gen_tcp.close(sock)
              {:error, "job helper closed the connection", %{ctx | last_status: 1}}
          end
      end
    else
      _ ->
        :gen_tcp.close(sock)
        {:error, "job helper failed", %{ctx | last_status: 1}}
    end
  end

  defp connect_server do
    case System.get_env("ALCHEMSH_SERVER") do
      path when is_binary(path) and path != "" ->
        opts = [:binary, active: false, packet: 4]

        case :gen_tcp.connect({:local, String.to_charlist(path)}, 0, opts, 2_000) do
          {:ok, sock} -> sock
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp request(opcode, adopt_pid, script, ctx) do
    env = Context.export_env(ctx)

    [
      <<opcode, adopt_pid::32-big-signed>>,
      field(ctx.cwd || File.cwd!()),
      field(shell()),
      field(script || ""),
      <<length(env)::32-big>>
      | Enum.map(env, fn {key, value} -> [field(key), field(value)] end)
    ]
    |> IO.iodata_to_binary()
  end

  defp direct_request(opcode, executable, argv, extra_env, ctx) do
    env = merged_env(ctx, extra_env)

    [
      <<opcode, 0::32-big-signed>>,
      field(ctx.cwd || File.cwd!()),
      field(executable),
      field(""),
      <<length(argv)::32-big>>,
      Enum.map(argv, &field/1),
      <<length(env)::32-big>>,
      Enum.map(env, fn {key, value} -> [field(key), field(value)] end)
    ]
    |> IO.iodata_to_binary()
  end

  defp pipeline_request(opcode, stages, ctx) do
    encoded_stages =
      Enum.map(stages, fn %{exe: exe, argv: argv, redirs: redirs, env: extra_env} ->
        env = merged_env(ctx, extra_env)

        [
          field(exe),
          <<length(argv)::32-big>>,
          Enum.map(argv, &field/1),
          <<length(redirs)::32-big>>,
          Enum.map(redirs, fn {kind_byte, target} -> [<<kind_byte>>, field(target)] end),
          <<length(env)::32-big>>,
          Enum.map(env, fn {key, value} -> [field(key), field(value)] end)
        ]
      end)

    [
      <<opcode>>,
      field(ctx.cwd || File.cwd!()),
      <<length(stages)::32-big>>,
      encoded_stages
    ]
    |> IO.iodata_to_binary()
  end

  defp merged_env(ctx, []), do: Context.export_env(ctx)

  defp merged_env(ctx, extra_env) do
    base = Context.export_env(ctx) |> Map.new()

    extra_env
    |> Enum.reduce(base, fn {k, v}, acc -> Map.put(acc, k, v) end)
    |> Map.to_list()
  end

  defp field(value) do
    value = to_string(value)
    <<byte_size(value)::32-big, value::binary>>
  end

  defp capture(script, ctx) do
    case system_run(script, ctx) do
      {:ok, result} -> {:ok, result, %{ctx | last_status: result.status}}
      {:error, msg} -> {:error, msg, %{ctx | last_status: 127}}
    end
  end

  defp capture_direct(executable, argv, extra_env, ctx) do
    case system_run_direct(executable, argv, extra_env, ctx) do
      {:ok, result} -> {:ok, result, %{ctx | last_status: result.status}}
      {:error, msg} -> {:error, msg, %{ctx | last_status: 127}}
    end
  end

  defp finish_wait(job, status, ctx) do
    argv = [shell(), "-c", job.command]

    cond do
      status == 148 ->
        job = %{job | state: :stopped, port: nil, status: status}

        ctx = %{
          ctx
          | jobs: upsert(ctx, job),
            next_job: max(ctx.next_job, job.id + 1),
            last_status: 148
        }

        message = "[#{job.id}] stopped  #{one_line(job.command)}\n"
        {:ok, %Result{status: 148, out: message, streamed: true, argv: argv}, ctx}

      true ->
        ctx = %{ctx | jobs: Enum.reject(ctx.jobs, &(&1.id == job.id)), last_status: status}
        {:ok, %Result{status: status, out: nil, streamed: true, argv: argv}, ctx}
    end
  end

  defp new_job(ctx, command, _status_path, port) do
    %{
      id: ctx.next_job,
      pid: nil,
      port: port,
      command: one_line(command),
      state: :running,
      status: nil
    }
  end

  defp upsert(ctx, job) do
    if Enum.any?(ctx.jobs, &(&1.id == job.id)) do
      Enum.map(ctx.jobs, fn current -> if current.id == job.id, do: job, else: current end)
    else
      ctx.jobs ++ [job]
    end
  end

  defp replace_job(ctx, job), do: %{ctx | jobs: upsert(ctx, job)}

  defp drain_socket_messages(sock) do
    receive do
      {:tcp, ^sock, _} -> drain_socket_messages(sock)
      {:tcp_closed, ^sock} -> drain_socket_messages(sock)
      {:tcp_error, ^sock, _} -> drain_socket_messages(sock)
    after
      0 -> :ok
    end
  end

  defp system_run(script, ctx) do
    try do
      {out, status} =
        System.cmd(shell(), ["-c", script],
          cd: ctx.cwd || File.cwd!(),
          env: Context.export_env(ctx),
          stderr_to_stdout: false
        )

      {:ok, %Result{status: status, out: out, streamed: false, argv: [shell(), "-c", script]}}
    rescue
      error -> {:error, Exception.message(error)}
    end
  end

  defp system_run_direct(executable, argv, extra_env, ctx) do
    try do
      args = tl(argv)

      {out, status} =
        System.cmd(executable, args,
          cd: ctx.cwd || File.cwd!(),
          env: merged_env(ctx, extra_env),
          stderr_to_stdout: false
        )

      {:ok, %Result{status: status, out: out, streamed: false, argv: argv}}
    rescue
      error -> {:error, Exception.message(error)}
    end
  end

  defp shell do
    System.get_env("ALCHEMSH_SHELL") || "/bin/sh"
  end

  # `:io.columns/0` asks the terminal for its size and waits for a reply.
  # A program that does not answer that query hangs before the first prompt.
  # Opcodes 5..7 handle termios and opcode 10 queries TIOCGWINSZ directly in C.
  @doc false
  def termios(opcode, payload) when opcode in 5..7 and is_binary(payload) do
    case connect_server() do
      nil ->
        :error

      sock ->
        packet = [
          <<opcode, 0::32-big-signed>>,
          field("/"),
          field("/bin/sh"),
          <<byte_size(payload)::32-big, payload::binary>>
        ]

        with :ok <- :gen_tcp.send(sock, packet),
             {:ok, body} <- :gen_tcp.recv(sock, 0, 2_000) do
          :gen_tcp.close(sock)
          {:ok, body}
        else
          _ ->
            :gen_tcp.close(sock)
            :error
        end
    end
  end

  @doc false
  def winsize do
    case connect_server() do
      nil ->
        {24, 80}

      sock ->
        with :ok <- :gen_tcp.send(sock, <<10>>),
             {:ok, <<rows::32-big, cols::32-big>>} <- :gen_tcp.recv(sock, 0, 500) do
          :gen_tcp.close(sock)
          {max(rows, 1), max(cols, 1)}
        else
          _ ->
            :gen_tcp.close(sock)
            {24, 80}
        end
    end
  end

  @doc false
  def open_tty_stream do
    case connect_server() do
      nil ->
        :error

      sock ->
        with :ok <- :gen_tcp.send(sock, <<11>>),
             {:ok, <<2, rows::32-big, cols::32-big>>} <- :gen_tcp.recv(sock, 0, 2_000) do
          {:ok, sock, {max(rows, 1), max(cols, 1)}}
        else
          _ ->
            :gen_tcp.close(sock)
            :error
        end
    end
  end

  @doc false
  def close_tty_stream(sock) do
    :inet.setopts(sock, active: false)
    _ = :gen_tcp.send(sock, <<0>>)
    _ = :gen_tcp.recv(sock, 0, 500)
    :gen_tcp.close(sock)
    drain_socket_messages(sock)
    :ok
  end

  @doc false
  def watch_interrupt do
    case connect_server() do
      nil ->
        :error

      sock ->
        with :ok <- :gen_tcp.send(sock, <<12>>),
             {:ok, <<0::32-big-signed>>} <- :gen_tcp.recv(sock, 0, 1_000) do
          :inet.setopts(sock, active: true)
          {:ok, sock}
        else
          _ ->
            :gen_tcp.close(sock)
            :error
        end
    end
  end

  @doc false
  def unwatch_interrupt(nil), do: :ok

  def unwatch_interrupt(sock) do
    :gen_tcp.close(sock)
    drain_socket_messages(sock)
    :ok
  end

  def tty?, do: isatty(:stdin)

  # Foreground programs stream only when the user can see stdout.
  # `ALCHEMSH_CAPTURE=1` forces the captured path (the test suite sets it).
  def stdout_tty? do
    System.get_env("ALCHEMSH_CAPTURE") != "1" and isatty(:stdout)
  end

  defp isatty(device) do
    :prim_tty.isatty(device) == true
  end

  defp one_line(text) do
    text |> to_string() |> String.split("\n") |> hd() |> String.trim()
  end
end
