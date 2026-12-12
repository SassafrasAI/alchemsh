defmodule Alchemsh.Suggest do
  @moduledoc """
  Did-you-mean command suggestions using pure-Elixir Damerau-Levenshtein
  edit distance across builtins, aliases, abbreviations, and `$PATH`
  executables.
  """

  alias Alchemsh.Builtins
  alias Alchemsh.Context
  alias Alchemsh.Which

  @default_max 3

  @doc """
  Find up to `opts[:max] || 3` closest known command names for `unknown_cmd`.

  Draws candidates from builtins, aliases, abbreviations, and executable files
  on `$PATH`. Uses Damerau-Levenshtein edit distance (adjacent transpositions
  have cost 1) with a length-based distance threshold:

    * length <= 3: max distance 1
    * length 4..7: max distance 2
    * length >= 8: max distance 3

  Never returns `unknown_cmd` itself or empty strings. Ranks matches by
  `{distance, abs(length_diff), name}`.
  """
  @spec did_you_mean(String.t(), Context.t(), keyword()) :: [String.t()]
  def did_you_mean(unknown_cmd, ctx, opts \\ [])

  def did_you_mean(unknown_cmd, %Context{} = ctx, opts)
      when is_binary(unknown_cmd) and is_list(opts) do
    max_results = Keyword.get(opts, :max, @default_max)

    if unknown_cmd == "" or not is_integer(max_results) or max_results <= 0 do
      []
    else
      target_len = String.length(unknown_cmd)
      limit = max_distance(target_len)
      target_chars = unknown_cmd |> String.to_charlist() |> List.to_tuple()

      ctx
      |> gather_candidates()
      |> Enum.reduce([], fn cand, acc ->
        cond do
          cand == "" or cand == unknown_cmd ->
            acc

          true ->
            cand_len = String.length(cand)
            len_diff = abs(cand_len - target_len)

            if len_diff > limit do
              acc
            else
              cand_chars = cand |> String.to_charlist() |> List.to_tuple()
              dist = damerau_levenshtein_tuples(target_chars, target_len, cand_chars, cand_len)

              if dist > 0 and dist <= limit do
                [{dist, len_diff, cand} | acc]
              else
                acc
              end
            end
        end
      end)
      |> Enum.sort()
      |> Enum.take(max_results)
      |> Enum.map(fn {_dist, _len_diff, name} -> name end)
    end
  end

  def did_you_mean(_unknown_cmd, _ctx, _opts), do: []

  @doc """
  Format a command-not-found suggestion suffix for `unknown_cmd`.

  Returns `""` when no close match exists, `" (did you mean: git?)"` for one
  match, or `" (did you mean: git, gpg, gzip?)"` for multiple matches.
  """
  @spec format_hint(String.t(), Context.t(), keyword()) :: String.t()
  def format_hint(unknown_cmd, ctx, opts \\ []) do
    case did_you_mean(unknown_cmd, ctx, opts) do
      [] -> ""
      matches -> " (did you mean: " <> Enum.join(matches, ", ") <> "?)"
    end
  end

  @doc """
  Compute the Damerau-Levenshtein edit distance between two strings.
  Insertions, deletions, substitutions, and adjacent transpositions each
  have cost 1.
  """
  @spec distance(String.t(), String.t()) :: non_neg_integer()
  def distance(a, b) when is_binary(a) and is_binary(b) do
    cond do
      a == b ->
        0

      a == "" ->
        String.length(b)

      b == "" ->
        String.length(a)

      true ->
        a_list = String.to_charlist(a)
        b_list = String.to_charlist(b)
        damerau_levenshtein_tuples(List.to_tuple(a_list), length(a_list), List.to_tuple(b_list), length(b_list))
    end
  end

  # -- Candidate Collection --

  defp gather_candidates(ctx) do
    builtins = builtin_names()
    aliases = Map.keys(ctx.aliases || %{})
    abbrevs = Map.keys(ctx.abbrevs || %{})
    executables = path_executables(ctx)

    (builtins ++ aliases ++ abbrevs ++ executables)
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.uniq()
  end

  defp builtin_names do
    if Code.ensure_loaded?(Builtins) and function_exported?(Builtins, :names, 0) do
      apply(Builtins, :names, [])
    else
      Which.builtins()
    end
  end

  defp path_executables(ctx) do
    if Code.ensure_loaded?(Which) and function_exported?(Which, :executables, 1) do
      apply(Which, :executables, [ctx])
    else
      scan_path_executables(ctx)
    end
  end

  defp scan_path_executables(ctx) do
    ctx
    |> Context.path()
    |> Enum.flat_map(fn dir ->
      case File.ls(dir) do
        {:ok, entries} ->
          Enum.filter(entries, fn name ->
            not String.starts_with?(name, ".") and Which.executable?(Path.join(dir, name))
          end)

        _ ->
          []
      end
    end)
    |> Enum.uniq()
  end

  # -- Thresholds & Damerau-Levenshtein --

  defp max_distance(len) when len <= 3, do: 1
  defp max_distance(len) when len <= 7, do: 2
  defp max_distance(_len), do: 3

  defp damerau_levenshtein_tuples(_a, 0, _b, n), do: n
  defp damerau_levenshtein_tuples(_a, m, _b, 0), do: m

  defp damerau_levenshtein_tuples(a, m, b, n) do
    max_d = m + n

    d0 =
      Enum.reduce(-1..n, %{}, fn j, acc ->
        acc
        |> Map.put({-1, j}, max_d)
        |> then(fn map -> if j >= 0, do: Map.put(map, {0, j}, j), else: map end)
      end)

    d =
      Enum.reduce(0..m, d0, fn i, acc ->
        acc
        |> Map.put({i, -1}, max_d)
        |> Map.put({i, 0}, i)
      end)

    {final_d, _da} =
      Enum.reduce(1..m, {d, %{}}, fn i, {d_acc, da} ->
        ai = elem(a, i - 1)

        {d_row, _db} =
          Enum.reduce(1..n, {d_acc, 0}, fn j, {d_inner, db} ->
            bj = elem(b, j - 1)
            i1 = Map.get(da, bj, 0)
            j1 = db

            {cost, next_db} =
              if ai == bj do
                {0, j}
              else
                {1, db}
              end

            sub = Map.fetch!(d_inner, {i - 1, j - 1}) + cost
            ins = Map.fetch!(d_inner, {i, j - 1}) + 1
            del = Map.fetch!(d_inner, {i - 1, j}) + 1
            trans = Map.fetch!(d_inner, {i1 - 1, j1 - 1}) + (i - i1 - 1) + 1 + (j - j1 - 1)

            val = min(min(sub, ins), min(del, trans))
            {Map.put(d_inner, {i, j}, val), next_db}
          end)

        {d_row, Map.put(da, ai, i)}
      end)

    Map.fetch!(final_d, {m, n})
  end
end
