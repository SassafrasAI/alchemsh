defmodule Alchemsh.History do
  @moduledoc """
  Structured JSONL command history (`~/.alchemsh_history.jsonl`) with backward
  compatibility for legacy line-based `~/.alchemsh_history`, directory frecency
  lookup (`z`), and rich filtering.
  """

  @max_entries 2_000

  def max_entries, do: @max_entries

  def path(ctx) do
    Path.join(Alchemsh.Which.home(ctx), ".alchemsh_history.jsonl")
  end

  def legacy_path(ctx) do
    Path.join(Alchemsh.Which.home(ctx), ".alchemsh_history")
  end

  def load(ctx) do
    cond do
      File.regular?(path(ctx)) ->
        load_jsonl(ctx, path(ctx))

      File.regular?(legacy_path(ctx)) ->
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
    ctx
  rescue
    _ -> ctx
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
        %{ctx | history: cmds, history_meta: metas}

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
