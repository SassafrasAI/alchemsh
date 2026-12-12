defmodule Alchemsh.Evaluator do
  @moduledoc false

  def eval_interruptible(source, ctx, opts \\ []) when is_binary(source) do
    if Keyword.get(opts, :nested, false) or not Alchemsh.Proc.tty?() do
      eval(source, ctx, opts)
    else
      case Alchemsh.Proc.watch_interrupt() do
        :error ->
          eval(source, ctx, opts)

        {:ok, watch_sock} ->
          run_in_worker(source, ctx, opts, watch_sock)
      end
    end
  end

  defp run_in_worker(source, ctx, opts, watch_sock) do
    parent = self()
    tag = make_ref()

    {pid, mon} =
      spawn_monitor(fn ->
        result = eval(source, ctx, opts)
        send(parent, {tag, result})
      end)

    try do
      receive do
        {^tag, result} ->
          Process.demonitor(mon, [:flush])
          commit_result_ctx(result)
          result

        {:DOWN, ^mon, :process, ^pid, reason} ->
          {:error, "evaluation crashed: #{inspect(reason)}", ctx}

        {:tcp, ^watch_sock, <<1::32-big-signed>>} ->
          Process.exit(pid, :kill)
          receive do
            {:DOWN, ^mon, :process, ^pid, _} -> :ok
          after
            200 -> :ok
          end

          Alchemsh.commit(ctx)
          {:interrupted, %{ctx | last_status: 130}}
      end
    after
      Alchemsh.Proc.unwatch_interrupt(watch_sock)
    end
  end

  defp commit_result_ctx({:ok, _value, ctx}), do: Alchemsh.commit(ctx)
  defp commit_result_ctx({:error, _msg, ctx}), do: Alchemsh.commit(ctx)
  defp commit_result_ctx(_), do: :ok

  def eval(source, ctx, opts \\ []) when is_binary(source) do
    ctx = Alchemsh.commit(ctx)
    ctx = if Keyword.get(opts, :imports, true), do: ensure_imports(ctx), else: ctx
    if String.contains?(source, "Mix."), do: Alchemsh.Deps.ensure_mix_loaded()
    Process.put(:alchemsh_status_touched, false)
    Process.delete(:alchemsh_shown)
    source = Alchemsh.Preprocessor.expand(source)

    case Code.string_to_quoted(source) do
      {:ok, quoted} ->
        case eval_quoted(quoted, ctx) do
          {:ok, value, ctx} ->
            ctx = if Process.get(:alchemsh_status_touched), do: ctx, else: %{ctx | last_status: 0}
            shown? = match?({:ok, v} when v === value, Process.delete(:alchemsh_shown))
            ctx = %{ctx | last_shown: shown?}
            {:ok, value, Alchemsh.commit(ctx)}

          other ->
            Process.delete(:alchemsh_shown)
            other
        end

      {:error, error} ->
        {:error, format_parse(error), ctx}
    end
  end

  defp ensure_imports(ctx) do
    ctx
    |> maybe_import("import Alchemsh.Sigils", :sigil_o, 2)
    |> maybe_import("import Alchemsh.Helpers", :from_json, 1)
    |> maybe_import("import IEx.Helpers, only: [h: 1, i: 1]", :h, 1)
  end

  defp maybe_import(ctx, source, name, arity) do
    if Alchemsh.Context.imported?(ctx, name, arity) do
      ctx
    else
      quoted = Code.string_to_quoted!(source)

      case eval_quoted(quoted, ctx) do
        {:ok, _value, ctx} -> ctx
        _ -> ctx
      end
    end
  end

  defp eval_quoted(quoted, ctx) do
    Alchemsh.commit(ctx)

    try do
      {value, binding, env} = :elixir.eval_forms(quoted, ctx.binding, ctx.lexical_env)

      ctx =
        Alchemsh.current()
        |> Map.put(:binding, binding)
        |> Map.put(:lexical_env, env)
        |> Map.put(:last_value, value)

      ctx = Alchemsh.Context.sync_cwd(ctx)
      {:ok, value, Alchemsh.commit(ctx)}
    rescue
      error ->
        {:error, Exception.message(error), Alchemsh.current()}
    catch
      :exit, reason ->
        {:error, "exited: #{inspect(reason)}", Alchemsh.current()}

      kind, reason ->
        {:error, Exception.format(kind, reason), Alchemsh.current()}
    end
  end

  defp format_parse({_meta, message, token}) do
    text = IO.iodata_to_binary(message)

    case token do
      token when token in [nil, ""] -> text
      token -> text <> ": " <> IO.iodata_to_binary(token)
    end
  end

  defp format_parse(other), do: inspect(other)
end
