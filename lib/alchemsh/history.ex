defmodule Alchemsh.History do
  @moduledoc """
  Structured JSONL command history (`~/.alchemsh_history.jsonl`) with backward
  compatibility for legacy line-based `~/.alchemsh_history`, directory frecency
  lookup (`z`), and rich filtering.
  """

  @max_entries 2_000

  def max_entries, do: @max_entries

  @doc """
  History file: `$ALCHEMSH_HISTFILE` when set (like bash `HISTFILE`; `~` and
  relative paths resolve against `$HOME`, never the cwd), else
  `~/.alchemsh_history.jsonl`.
  """
  def path(ctx) do
    home = Alchemsh.Which.home(ctx)

    case custom_path(ctx) do
      nil -> Path.join(home, ".alchemsh_history.jsonl")
      "~" <> rest -> Path.expand(Path.join(home, rest))
      file -> Path.expand(file, home)
    end
  end

  def legacy_path(ctx) do
    Path.join(Alchemsh.Which.home(ctx), ".alchemsh_history")
  end

  defp custom_path(ctx) do
    case Alchemsh.Context.get_env(ctx, "ALCHEMSH_HISTFILE") do
      file when is_binary(file) and file != "" -> file
      _ -> nil
    end
  end

  def load(ctx) do
    cond do
      File.regular?(path(ctx)) ->
        load_jsonl(ctx, path(ctx))

      # a custom history file never falls back to the user's legacy file
      is_nil(custom_path(ctx)) and File.regular?(legacy_path(ctx)) ->
        load_legacy(ctx, legacy_path(ctx))

      true ->
        ctx
    end
  end

  def append(ctx, line, meta \\ %{}) when is_binary(line) do
    entry = %{
      "ts" => Map.get(meta, :ts, System.os_time(:second)),
      "cwd" => Map.get(meta, :cwd, ctx.cwd || ""),
      "cmd" => line,
      "status" => Map.get(meta, :status, ctx.last_status || 0),
      "ms" => Map.get(meta, :ms, ctx.last_duration_ms || 0)
    }

    p = path(ctx)
    File.mkdir_p(Path.dirname(p))
    encoded = JSON.encode!(entry) |> IO.iodata_to_binary()
    File.write(p, encoded <> "\n", [:append])
    offset = file_size(p)
    %{ctx | history_offset: offset}
  rescue
    _ -> ctx
  end

  @doc """
  Incrementally merge history entries written to `history.jsonl` by other live
  alchemsh sessions since `ctx.history_offset`.
  """
  def sync(ctx) do
    file = path(ctx)

    case File.stat(file) do
      {:ok, %File.Stat{size: size}} when size > ctx.history_offset ->
        read_delta(ctx, file, ctx.history_offset, size)

      {:ok, %File.Stat{size: size}} when size < ctx.history_offset ->
        load_jsonl(ctx, file)

      _ ->
        ctx
    end
  rescue
    _ -> ctx
  end

  defp read_delta(ctx, file, offset, size) do
    case :file.open(String.to_charlist(file), [:read, :binary, :raw]) do
      {:ok, dev} ->
        try do
          case :file.pread(dev, offset, size - offset) do
            {:ok, chunk} ->
              new_metas =
                chunk
                |> String.split("\n")
                |> Enum.reject(&(&1 == ""))
                |> Enum.flat_map(fn raw ->
                  case decode_line(raw) do
                    {:ok, %{"cmd" => cmd} = map} when is_binary(cmd) -> [map]
                    _ -> []
                  end
                end)

              merge_delta(ctx, new_metas, size)

            _ ->
              %{ctx | history_offset: size}
          end
        after
          :file.close(dev)
        end

      _ ->
        ctx
    end
  end

  defp merge_delta(ctx, [], size), do: %{ctx | history_offset: size}

  defp merge_delta(ctx, new_metas, size) do
    existing_last = List.last(ctx.history_meta)

    fresh =
      case new_metas do
        [first | rest] when first == existing_last -> rest
        other -> other
      end

    if fresh == [] do
      %{ctx | history_offset: size}
    else
      metas = (ctx.history_meta ++ fresh) |> Enum.take(-@max_entries)
      cmds = (ctx.history ++ Enum.map(fresh, & &1["cmd"])) |> Enum.take(-@max_entries)
      %{ctx | history: cmds, history_meta: metas, history_offset: size}
    end
  end

  defp file_size(file) do
    case File.stat(file) do
      {:ok, %File.Stat{size: size}} -> size
      _ -> 0
    end
  end

  @doc """
  Rank directories by frecency from history metadata matching `query`.
  """
  def top_dirs(ctx, query \\ "") do
    q = String.downcase(query)
    now = System.os_time(:second)

    ctx.history_meta
    |> Enum.reduce(%{}, fn entry, acc ->
      dir = entry["cwd"] || ""

      if dir != "" and File.dir?(dir) and
           (q == "" or String.contains?(String.downcase(dir), q)) do
        age_hours = max((now - (entry["ts"] || now)) / 3600.0, 0.1)
        weight = 1.0 / :math.sqrt(age_hours)
        Map.update(acc, dir, weight, &(&1 + weight))
      else
        acc
      end
    end)
    |> Enum.sort_by(fn {_dir, score} -> -score end)
    |> Enum.map(&elem(&1, 0))
  end

  def escape(line) do
    line
    |> String.replace("\\", "\\\\")
    |> String.replace("\n", "\\n")
  end

  def unescape(line) do
    do_unescape(line, [])
  end

  defp load_jsonl(ctx, file) do
    case File.read(file) do
      {:ok, text} ->
        metas =
          text
          |> String.split("\n")
          |> Enum.reject(&(&1 == ""))
          |> Enum.take(-@max_entries)
          |> Enum.flat_map(fn raw ->
            case decode_line(raw) do
              {:ok, %{"cmd" => cmd} = map} when is_binary(cmd) -> [map]
              _ -> []
            end
          end)

        cmds = Enum.map(metas, & &1["cmd"])
        %{ctx | history: cmds, history_meta: metas, history_offset: byte_size(text)}

      _ ->
        ctx
    end
  end

  defp load_legacy(ctx, file) do
    case File.read(file) do
      {:ok, text} ->
        lines =
          text
          |> String.split("\n")
          |> Enum.reject(&(&1 == ""))
          |> Enum.take(-@max_entries)
          |> Enum.map(&unescape/1)

        metas = Enum.map(lines, &%{"cmd" => &1, "cwd" => "", "ts" => 0, "status" => 0, "ms" => 0})
        %{ctx | history: lines, history_meta: metas}

      _ ->
        ctx
    end
  end

  defp decode_line(raw) do
    {:ok, JSON.decode!(raw)}
  rescue
    _ -> :error
  end

  defp do_unescape(<<>>, acc), do: IO.iodata_to_binary(Enum.reverse(acc))
  defp do_unescape(<<"\\n", rest::binary>>, acc), do: do_unescape(rest, ["\n" | acc])
  defp do_unescape(<<"\\\\", rest::binary>>, acc), do: do_unescape(rest, ["\\" | acc])
  defp do_unescape(<<ch::utf8, rest::binary>>, acc), do: do_unescape(rest, [<<ch::utf8>> | acc])
end
