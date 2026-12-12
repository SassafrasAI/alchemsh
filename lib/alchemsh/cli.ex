defmodule Alchemsh.CLI do
  @moduledoc false

  alias Alchemsh.Context
  alias Alchemsh.Engine
  alias Alchemsh.REPL

  @version Mix.Project.config()[:version]

  def main(["ssh" | rest]) do
    ctx = Context.new()

    case Alchemsh.SSH.connect(rest, ctx) do
      {:ok, %Alchemsh.Result{status: status, out: out}, _ctx} ->
        if is_binary(out) and out != "", do: IO.write(out)
        System.halt(status)

      {:error, message, ctx} ->
        IO.puts(:stderr, "alchemsh: #{message}")
        System.halt(if(ctx.last_status == 0, do: 1, else: ctx.last_status))
    end
  end

  def main(argv) do
    case parse(argv, %{command: nil, file: nil, interactive: false, rc: true, login: false}) do
      {:help, text} ->
        IO.write(text)
        System.halt(0)

      {:version, text} ->
        IO.puts(text)
        System.halt(0)

      {:error, message} ->
        IO.puts(:stderr, "alchemsh: #{message}")
        System.halt(2)

      opts ->
        ctx = Context.new()
        ctx = if opts.rc, do: REPL.load_rc(ctx), else: ctx
        dispatch(opts, ctx)
    end
  end

  defp dispatch(%{command: command}, ctx) when is_binary(command) do
    finish(Engine.run_source(command, ctx, record: false, print: true))
  end

  defp dispatch(%{file: file}, ctx) when is_binary(file) do
    path = Alchemsh.Which.expand_path(file, ctx)

    case File.read(path) do
      {:ok, source} ->
        finish(Engine.run_source(source, ctx, record: false, print: true))

      {:error, reason} ->
        IO.puts(:stderr, "alchemsh: #{file}: #{:file.format_error(reason)}")
        System.halt(1)
    end
  end

  defp dispatch(%{interactive: true}, ctx) do
    REPL.start(ctx, rc: false)
  end

  defp dispatch(_opts, ctx) do
    if Alchemsh.Proc.tty?() do
      REPL.start(ctx, rc: false)
    else
      source = IO.read(:eof) || ""
      finish(Engine.run_source(source, ctx, record: false, print: true))
    end
  end

  defp finish({:ok, _last, ctx}), do: System.halt(ctx.last_status || 0)
  defp finish({:exit, code, _ctx}), do: System.halt(code)

  defp finish({:error, message, ctx}) do
    IO.puts(:stderr, "alchemsh: #{message}")
    System.halt(if(ctx.last_status == 0, do: 1, else: ctx.last_status))
  end

  defp parse(["-h" | _], _opts), do: {:help, usage()}
  defp parse(["--help" | _], _opts), do: {:help, usage()}
  defp parse(["-v" | _], _opts), do: {:version, "alchemsh #{@version}"}
  defp parse(["--version" | _], _opts), do: {:version, "alchemsh #{@version}"}
  defp parse(["--no-rc" | rest], opts), do: parse(rest, %{opts | rc: false})
  defp parse(["-l" | rest], opts), do: parse(rest, %{opts | login: true})
  defp parse(["--login" | rest], opts), do: parse(rest, %{opts | login: true})
  defp parse(["-i" | rest], opts), do: parse(rest, %{opts | interactive: true})

  defp parse(["-c", command | _rest], opts), do: %{opts | command: command}
  defp parse(["-c"], _opts), do: {:error, "missing command after -c"}
  defp parse(["--" | [file | _]], opts), do: %{opts | file: file}
  defp parse(["--" | _], opts), do: opts
  defp parse(["-" <> flag | _], _opts), do: {:error, "unknown flag -#{flag}\n#{usage()}"}
  defp parse([file | _], opts), do: %{opts | file: file}
  defp parse([], opts), do: opts

  defp usage do
    """
    Usage: alchemsh [options] [file]
           alchemsh ssh [ssh-options] [--no-config] [--bundle out.tar.gz] <host>
      -c command   run one command
      -i           interactive, even if stdin is not a terminal
      -l, --login  act as a login shell
      --no-rc      do not load init.exs or plugins
      -v, --version print version
      -h, --help   show this help
    """
  end
end
