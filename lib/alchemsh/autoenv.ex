defmodule Alchemsh.AutoEnv do
  @moduledoc """
  Security-first project-local auto-environment loader (`.env` and `.alchemsh.exs`).

  Project files are never loaded or executed unless the canonical directory path
  and the current SHA-256 digests of `.env` and `.alchemsh.exs` match an entry
  recorded in `trusted_dirs.json` under the Alchemsh XDG config directory.
  Leaving a trusted project directory restores prior environment variables and
  aliases.
  """

  alias Alchemsh.Context
  alias Alchemsh.Evaluator
  alias Alchemsh.REPL
  alias Alchemsh.Which

  @env_file ".env"
  @exs_file ".alchemsh.exs"
  @trust_filename "trusted_dirs.json"

  @doc """
  Path to `trusted_dirs.json` honoring `XDG_CONFIG_HOME` in `ctx.env`.
  """
  def trust_file(ctx) do
    Path.join(REPL.config_dir(ctx), @trust_filename)
  end

  @doc """
  Return the active auto-environment state map on `ctx`, or `nil`.
  """
  def active(ctx) when is_map(ctx) do
    :maps.get(:autoenv, ctx, nil)
  end

  @doc """
  Trust the current working directory.
  """
  def trust(ctx), do: trust(ctx.cwd, ctx)

  @doc """
  Canonicalize `dir`, record SHA-256 hashes of `.env` and `.alchemsh.exs` in
  `trusted_dirs.json`, and immediately apply via `sync/1`.
  """
  def trust(dir, ctx) when is_binary(dir) do
    canonical = canonical_dir(dir, ctx)

    cond do
      not File.dir?(canonical) ->
        {:error, "trust: #{canonical}: not a directory", ctx}

      true ->
        {env_sha, exs_sha} = dir_hashes(canonical)

        if env_sha == nil and exs_sha == nil do
          {:error, "trust: no #{@env_file} or #{@exs_file} found in #{canonical}", ctx}
        else
          entry = %{
            "env_sha" => env_sha,
            "exs_sha" => exs_sha,
            "trusted_at" => System.os_time(:second)
          }

          trusted = ctx |> load_trusted() |> Map.put(canonical, entry)

          case write_trusted(ctx, trusted) do
            :ok ->
              ctx = sync(ctx)
              {:ok, "trusted #{canonical}", ctx}

            {:error, reason} ->
              {:error, "trust: failed to save trust store: #{:file.format_error(reason)}", ctx}
          end
        end
    end
  end

  def trust(_dir, ctx) do
    {:error, "trust: invalid directory", ctx}
  end

  @doc """
  Remove trust for the current working directory.
  """
  def untrust(ctx), do: untrust(ctx.cwd, ctx)

  @doc """
  Remove `dir` from `trusted_dirs.json` and restore prior environment and aliases
  if `dir` is currently active.
  """
  def untrust(dir, ctx) when is_binary(dir) do
    canonical = canonical_dir(dir, ctx)
    trusted = load_trusted(ctx)

    ctx =
      if Map.has_key?(trusted, canonical) do
        case write_trusted(ctx, Map.delete(trusted, canonical)) do
          :ok -> ctx
          {:error, _reason} -> ctx
        end
      else
        ctx
      end

    ctx =
      case active(ctx) do
        %{dir: ^canonical} -> restore(ctx)
        _ -> ctx
      end

    {:ok, "untrusted #{canonical}", ctx}
  end

  def untrust(_dir, ctx) do
    {:ok, "untrusted", ctx}
  end

  @doc """
  Return a sorted list of trusted directory paths.
  """
  def list_trusted(ctx) do
    ctx
    |> load_trusted()
    |> Map.keys()
    |> Enum.sort()
  end

  @doc """
  Synchronize project auto-environment state with `ctx.cwd`.

  Walks upward from `ctx.cwd` stopping at `$HOME` or `/` to locate the nearest
  directory containing `.env` or `.alchemsh.exs`. Restores prior environment and
  aliases when leaving an active project, and applies trusted project files when
  entering one.
  """
  def sync(ctx, opts \\ []) do
    current_active = active(ctx)
    target = find_project_dir(ctx.cwd, Which.home(ctx))

    case {current_active, target} do
      {nil, nil} ->
        ctx

      {%{}, nil} ->
        restore(ctx)

      {%{dir: active_dir, env_sha: active_env_sha, exs_sha: active_exs_sha}, target_dir} ->
        {env_sha, exs_sha} = dir_hashes(target_dir)

        if active_dir == target_dir and active_env_sha == env_sha and active_exs_sha == exs_sha do
          ctx
        else
          ctx
          |> restore()
          |> maybe_apply(target_dir, env_sha, exs_sha, opts)
        end

      {nil, target_dir} ->
        {env_sha, exs_sha} = dir_hashes(target_dir)
        maybe_apply(ctx, target_dir, env_sha, exs_sha, opts)
    end
  end

  @doc """
  Parse `.env` text into a list of `{key, value}` pairs.

  Supports `KEY=VALUE`, `export KEY=VALUE`, single-quoted values, double-quoted
  values with common escape sequences, blank lines, and `#` comments.
  """
  def parse_dotenv(content) when is_binary(content) do
    content
    |> String.split(~r/\r?\n/)
    |> Enum.reduce([], fn raw_line, acc ->
      case parse_dotenv_line(raw_line) do
        {:ok, pair} -> [pair | acc]
        :skip -> acc
      end
    end)
    |> Enum.reverse()
  end

  defp parse_dotenv_line(raw_line) do
    line = String.trim_leading(raw_line)

    cond do
      line == "" ->
        :skip

      String.starts_with?(line, "#") ->
        :skip

      true ->
        line = strip_export_prefix(line)

        case String.split(line, "=", parts: 2) do
          [raw_key, raw_val] ->
            key = String.trim(raw_key)

            if valid_env_key?(key) do
              {:ok, {key, parse_dotenv_value(raw_val)}}
            else
              :skip
            end

          _ ->
            :skip
        end
    end
  end

  defp strip_export_prefix(line) do
    case Regex.run(~r/^export[ \t]+(.+)$/, line) do
      [_, rest] -> String.trim_leading(rest)
      _ -> line
    end
  end

  defp valid_env_key?(key) do
    Regex.match?(~r/^[A-Za-z_][A-Za-z0-9_]*$/, key)
  end

  defp parse_dotenv_value(raw_val) do
    val = String.trim_leading(raw_val)

    cond do
      String.starts_with?(val, "\"") ->
        val
        |> binary_part(1, byte_size(val) - 1)
        |> parse_double_quoted([])

      String.starts_with?(val, "'") ->
        val
        |> binary_part(1, byte_size(val) - 1)
        |> parse_single_quoted([])

      true ->
        val
        |> strip_inline_comment()
        |> String.trim_trailing()
    end
  end

  defp parse_double_quoted(<<>>, acc), do: IO.iodata_to_binary(Enum.reverse(acc))
  defp parse_double_quoted(<<"\"", _rest::binary>>, acc), do: IO.iodata_to_binary(Enum.reverse(acc))
  defp parse_double_quoted(<<"\\\"", rest::binary>>, acc), do: parse_double_quoted(rest, ["\"" | acc])
  defp parse_double_quoted(<<"\\\\", rest::binary>>, acc), do: parse_double_quoted(rest, ["\\" | acc])
  defp parse_double_quoted(<<"\\n", rest::binary>>, acc), do: parse_double_quoted(rest, ["\n" | acc])
  defp parse_double_quoted(<<"\\r", rest::binary>>, acc), do: parse_double_quoted(rest, ["\r" | acc])
  defp parse_double_quoted(<<"\\t", rest::binary>>, acc), do: parse_double_quoted(rest, ["\t" | acc])

  defp parse_double_quoted(<<ch::utf8, rest::binary>>, acc) do
    parse_double_quoted(rest, [<<ch::utf8>> | acc])
  end

  defp parse_single_quoted(<<>>, acc), do: IO.iodata_to_binary(Enum.reverse(acc))
  defp parse_single_quoted(<<"'", _rest::binary>>, acc), do: IO.iodata_to_binary(Enum.reverse(acc))

  defp parse_single_quoted(<<ch::utf8, rest::binary>>, acc) do
    parse_single_quoted(rest, [<<ch::utf8>> | acc])
  end

  defp strip_inline_comment(val) do
    case Regex.split(~r/[ \t]+#/, val, parts: 2) do
      [before | _] -> before
      _ -> val
    end
  end

  defp maybe_apply(ctx, _dir, nil, nil, _opts), do: ctx

  defp maybe_apply(ctx, dir, env_sha, exs_sha, opts) do
    if trusted_match?(ctx, dir, env_sha, exs_sha) do
      apply_project(ctx, dir, env_sha, exs_sha, opts)
    else
      unless Keyword.get(opts, :quiet, false) do
        IO.puts(:stderr, "alchemsh: untrusted env in #{dir} (run 'trust' to allow)")
      end

      ctx
    end
  end

  defp apply_project(ctx, dir, env_sha, exs_sha, opts) do
    prev_env = ctx.env
    prev_aliases = ctx.aliases

    ctx =
      if env_sha != nil do
        apply_dotenv(ctx, Path.join(dir, @env_file))
      else
        ctx
      end

    ctx =
      if exs_sha != nil do
        apply_exs(ctx, Path.join(dir, @exs_file), opts)
      else
        ctx
      end

    state = %{
      dir: dir,
      env_sha: env_sha,
      exs_sha: exs_sha,
      saved_env: diff_map(prev_env, ctx.env),
      saved_aliases: diff_map(prev_aliases, ctx.aliases)
    }

    Map.put(ctx, :autoenv, state)
  end

  defp apply_dotenv(ctx, path) do
    case File.read(path) do
      {:ok, content} ->
        content
        |> parse_dotenv()
        |> Enum.reduce(ctx, fn {key, value}, acc ->
          Context.put_env(acc, key, value)
        end)

      {:error, _reason} ->
        ctx
    end
  end

  defp apply_exs(ctx, path, opts) do
    case File.read(path) do
      {:ok, source} ->
        os_cwd_before = File.cwd()
        ctx_cwd_before = ctx.cwd

        next_ctx =
          case Evaluator.eval(source, ctx) do
            {:ok, _value, next_ctx} ->
              next_ctx

            {:error, message, next_ctx} ->
              unless Keyword.get(opts, :quiet, false) do
                IO.puts(:stderr, "alchemsh: #{path}: #{message}")
              end

              next_ctx
          end

        if File.cwd() == os_cwd_before and next_ctx.cwd != ctx_cwd_before do
          Alchemsh.commit(%{next_ctx | cwd: ctx_cwd_before})
        else
          next_ctx
        end

      {:error, _reason} ->
        ctx
    end
  end

  defp restore(ctx) do
    case active(ctx) do
      %{saved_env: saved_env, saved_aliases: saved_aliases} ->
        ctx =
          Enum.reduce(saved_env, ctx, fn
            {key, {:ok, prev}}, acc -> Context.put_env(acc, key, prev)
            {key, :unset}, acc -> Context.delete_env(acc, key)
          end)

        aliases =
          Enum.reduce(saved_aliases, ctx.aliases, fn
            {name, {:ok, prev}}, acc -> Map.put(acc, name, prev)
            {name, :unset}, acc -> Map.delete(acc, name)
          end)

        ctx
        |> Map.put(:aliases, aliases)
        |> Map.put(:autoenv, nil)

      _ ->
        Map.put(ctx, :autoenv, nil)
    end
  end

  defp diff_map(before_map, after_map) do
    keys =
      MapSet.union(
        MapSet.new(Map.keys(before_map)),
        MapSet.new(Map.keys(after_map))
      )

    Enum.reduce(keys, %{}, fn key, acc ->
      prev = Map.fetch(before_map, key)
      curr = Map.fetch(after_map, key)

      cond do
        prev == curr -> acc
        prev == :error -> Map.put(acc, key, :unset)
        true -> Map.put(acc, key, prev)
      end
    end)
  end

  defp trusted_match?(ctx, dir, env_sha, exs_sha) do
    case Map.get(load_trusted(ctx), dir) do
      %{"env_sha" => ^env_sha, "exs_sha" => ^exs_sha} -> true
      _ -> false
    end
  end

  defp load_trusted(ctx) do
    path = trust_file(ctx)

    case File.read(path) do
      {:ok, text} ->
        case decode_json(text) do
          {:ok, map} when is_map(map) -> map
          _ -> %{}
        end

      _ ->
        %{}
    end
  end

  defp decode_json(text) do
    {:ok, JSON.decode!(text)}
  rescue
    _ -> :error
  end

  defp write_trusted(ctx, map) do
    path = trust_file(ctx)

    with :ok <- File.mkdir_p(Path.dirname(path)) do
      encoded = JSON.encode!(map) |> IO.iodata_to_binary()
      File.write(path, encoded <> "\n")
    end
  end

  defp canonical_dir(dir, ctx) do
    dir
    |> Which.expand_path(ctx)
    |> Path.expand()
  end

  defp find_project_dir(nil, _home), do: nil
  defp find_project_dir("", _home), do: nil

  defp find_project_dir(cwd, home) do
    dir = Path.expand(cwd)
    stop_home = if is_binary(home) and home != "", do: Path.expand(home), else: nil
    walk_up(dir, stop_home)
  end

  defp walk_up(dir, stop_home) do
    cond do
      dir == "/" or dir == stop_home ->
        nil

      has_autoenv_files?(dir) ->
        dir

      true ->
        parent = Path.dirname(dir)
        if parent == dir, do: nil, else: walk_up(parent, stop_home)
    end
  end

  defp has_autoenv_files?(dir) do
    File.regular?(Path.join(dir, @env_file)) or File.regular?(Path.join(dir, @exs_file))
  end

  defp dir_hashes(dir) do
    {
      file_sha256(Path.join(dir, @env_file)),
      file_sha256(Path.join(dir, @exs_file))
    }
  end

  defp file_sha256(path) do
    if File.regular?(path) do
      case File.read(path) do
        {:ok, content} ->
          :crypto.hash(:sha256, content) |> Base.encode16(case: :lower)

        _ ->
          nil
      end
    else
      nil
    end
  end
end
