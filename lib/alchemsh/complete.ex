defmodule Alchemsh.Complete do
  @moduledoc false

  alias Alchemsh.Context
  alias Alchemsh.Which

  @path_cache_key :alchemsh_complete_path_cache
  @path_cache_ttl_ms 5_000

  def candidates(buffer, cursor, ctx) when is_binary(buffer) and is_integer(cursor) do
    {head, _tail} = String.split_at(buffer, cursor)
    {prefix, token} = split_token(head)

    shell =
      if command_position?(prefix) do
        commands(token, ctx)
      else
        files(token, ctx)
      end

    (shell ++ elixir(head, token, ctx))
    |> Enum.filter(&String.starts_with?(&1, token))
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp command_position?(prefix) do
    trimmed = String.trim(prefix)

    trimmed == "" or
      String.ends_with?(trimmed, ["|", "&&", "||", ";", "$("]) or
      trimmed in ["sudo", "command", "which", "type"]
  end

  defp commands(token, ctx) do
    base = Which.builtins() ++ Map.keys(ctx.aliases)

    names =
      if token == "" do
        base
      else
        base ++ path_names(ctx)
      end

    Enum.filter(names, &String.starts_with?(&1, token))
  end

  defp path_names(ctx) do
    dirs = Context.path(ctx)
    now = System.monotonic_time(:millisecond)

    case Process.get(@path_cache_key) do
      {^dirs, expires_at, cached} when expires_at > now ->
        cached

      _ ->
        names =
          dirs
          |> Enum.flat_map(fn dir ->
            case File.ls(dir) do
              {:ok, list} -> Enum.reject(list, &String.starts_with?(&1, "."))
              _ -> []
            end
          end)
          |> Enum.uniq()

        Process.put(@path_cache_key, {dirs, now + @path_cache_ttl_ms, names})
        names
    end
  end

  defp files(token, ctx) do
    expanded =
      case token do
        "" -> ctx.cwd
        "~" -> Which.home(ctx)
        other -> Which.expand_path(other, ctx)
      end

    {dir, base, typed_dir} =
      cond do
        token == "" ->
          {ctx.cwd, "", ""}

        String.ends_with?(token, "/") ->
          {expanded, "", token}

        true ->
          {Path.dirname(expanded), Path.basename(expanded), parent_token(token)}
      end

    case File.ls(dir) do
      {:ok, names} ->
        names
        |> Enum.filter(&String.starts_with?(&1, base))
        |> Enum.reject(&(base == "" and String.starts_with?(&1, ".")))
        |> Enum.map(fn name ->
          absolute = Path.join(dir, name)
          shown = typed_dir <> name
          if File.dir?(absolute), do: shown <> "/", else: shown
        end)

      _ ->
        []
    end
  end

  defp parent_token(token) do
    case Regex.run(~r/^(.*\/)/, token) do
      [_, dir] -> dir
      _ -> ""
    end
  end

  defp elixir(head, token, ctx) do
    case Code.Fragment.cursor_context(head) do
      {:alias, name} ->
        partial = to_string(name)
        lead = token_lead(token, partial)
        modules(partial) |> Enum.map(&(lead <> &1))

      {:local_or_var, name} ->
        partial = to_string(name)
        lead = token_lead(token, partial)

        ctx.binding
        |> Keyword.keys()
        |> Enum.map(&Atom.to_string/1)
        |> Enum.filter(&String.starts_with?(&1, partial))
        |> Enum.map(&(lead <> &1))

      {:dot, {:alias, mod}, name} ->
        partial = to_string(name)
        lead = token_lead(token, partial)
        exports(mod, partial) |> Enum.map(&(lead <> &1))

      _ ->
        []
    end
  rescue
    _ -> []
  end

  defp token_lead(token, partial) do
    t_len = byte_size(token)
    p_len = byte_size(partial)

    if p_len <= t_len and binary_part(token, t_len - p_len, p_len) == partial do
      binary_part(token, 0, t_len - p_len)
    else
      ""
    end
  end

  defp modules(prefix) do
    :code.all_loaded()
    |> Enum.map(fn {mod, _} -> inspect(mod) end)
    |> Enum.filter(&String.starts_with?(&1, prefix))
  end

  defp exports(mod, prefix) do
    module =
      mod
      |> to_string()
      |> String.split(".")
      |> Module.concat()

    if Code.ensure_loaded?(module) do
      module.__info__(:functions)
      |> Enum.map(fn {name, _arity} -> Atom.to_string(name) end)
      |> Enum.uniq()
      |> Enum.filter(&String.starts_with?(&1, prefix))
    else
      []
    end
  rescue
    _ -> []
  end

  defp split_token(head) do
    case Regex.run(~r/^(.*\s)?(\S*)$/s, head) do
      [_, prefix, token] -> {prefix, token}
      _ -> {"", head}
    end
  end
end
