defmodule Alchemsh.Parsers do
  @moduledoc """
  Structured text and binary parsers for shell pipeline output.

  All functions accept either a binary string or an `%Alchemsh.Result{}` struct.
  """

  alias Alchemsh.Result

  @doc """
  Format binary data as a canonical plain-ASCII hex and ASCII dump.

  ## Options

    * `:limit` - maximum number of bytes to display, or `:infinity` (default: `512`).
      When truncated, appends a final line `"... (N more bytes)"`.
    * `:width` - bytes per line (default: `16`).
  """
  @spec hexdump(binary() | Result.t(), keyword()) :: String.t()
  def hexdump(data, opts \\ []) do
    bin = extract_binary(data)
    limit = Keyword.get(opts, :limit, 512)
    width = Keyword.get(opts, :width, 16)

    if not (is_integer(width) and width > 0) do
      raise ArgumentError, "width must be a positive integer, got: #{inspect(width)}"
    end

    {slice, remaining} = slice_for_limit(bin, limit)

    lines =
      slice
      |> chunk_bytes(0, width, [])
      |> Enum.map(fn {offset, chunk} -> format_hex_line(offset, chunk, width) end)

    lines =
      if remaining > 0 do
        lines ++ ["... (#{remaining} more bytes)"]
      else
        lines
      end

    Enum.join(lines, "\n")
  end

  @doc """
  Parse newline-delimited JSON (JSONL / NDJSON) into a list of decoded terms.

  Blank and whitespace-only lines are skipped. Uses Elixir's stdlib `JSON.decode!/1`.
  """
  @spec jsonl(binary() | Result.t()) :: [term()]
  def jsonl(input) do
    input
    |> extract_binary()
    |> String.split(["\r\n", "\n"])
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.map(&JSON.decode!/1)
  end

  @doc """
  Parse RFC-4180 CSV (or delimited text such as TSV).

  Handles quoted fields, embedded delimiters, embedded newlines inside quotes,
  escaped `""` double quotes, and both `\\r\\n` and `\\n` line endings.

  ## Options

    * `:headers` - when `true` (default), uses the first row as map keys and
      returns a list of maps. When `false`, returns a list of row lists.
    * `:delimiter` - single-character binary field separator (default: `","`).
  """
  @spec csv(binary() | Result.t(), keyword()) :: [map()] | [[String.t()]]
  def csv(input, opts \\ []) do
    text = extract_binary(input)
    headers? = Keyword.get(opts, :headers, true)
    delimiter = Keyword.get(opts, :delimiter, ",")

    if not (is_binary(delimiter) and byte_size(delimiter) > 0) do
      raise ArgumentError, "delimiter must be a non-empty binary, got: #{inspect(delimiter)}"
    end

    rows = parse_row_start(text, [], delimiter, byte_size(delimiter))

    if headers? do
      case rows do
        [] -> []
        [headers | data_rows] -> Enum.map(data_rows, &row_to_map(headers, &1))
      end
    else
      rows
    end
  end

  @doc """
  Parse `KEY=VALUE` or `Key: Value` lines into a string-keyed map.

  Skips blank lines and lines starting with `#`. Strips matching surrounding
  single or double quotes from values.

  ## Options

    * `:sep` - `:auto` (default) detects `=` vs `:` per line, preferring `=`
      when it appears before `:` (or when `:` is absent), or an explicit binary
      separator such as `"="` or `":"`.
  """
  @spec kv(binary() | Result.t(), keyword()) :: %{optional(String.t()) => String.t()}
  def kv(input, opts \\ []) do
    sep = Keyword.get(opts, :sep, :auto)

    input
    |> extract_binary()
    |> String.split(["\r\n", "\n"])
    |> Enum.reduce(%{}, fn line, acc ->
      trimmed = String.trim(line)

      cond do
        trimmed == "" or String.starts_with?(trimmed, "#") ->
          acc

        true ->
          case split_kv_line(trimmed, sep) do
            {key, val} when key != "" -> Map.put(acc, key, strip_matching_quotes(val))
            _ -> acc
          end
      end
    end)
  end

  @doc """
  Match each non-empty line against `regex` and collect captures.

  When `regex` defines named captures, returns a list of capture maps from
  `Regex.named_captures/2`. Otherwise returns a list of positional capture
  lists from `Regex.run(regex, line, capture: :all_but_first)`. Non-matching
  lines are ignored.
  """
  @spec regex_table(binary() | Result.t(), Regex.t()) :: [map()] | [[String.t()]]
  def regex_table(input, %Regex{} = regex) do
    lines =
      input
      |> extract_binary()
      |> String.split(["\r\n", "\n"])
      |> Enum.reject(&(String.trim(&1) == ""))

    if Regex.names(regex) != [] do
      Enum.flat_map(lines, fn line ->
        case Regex.named_captures(regex, line) do
          map when is_map(map) and map_size(map) > 0 -> [map]
          _ -> []
        end
      end)
    else
      Enum.flat_map(lines, fn line ->
        case Regex.run(regex, line, capture: :all_but_first) do
          nil -> []
          captures -> [captures]
        end
      end)
    end
  end

  # -- Input extraction --

  defp extract_binary(%Result{out: nil}), do: ""
  defp extract_binary(%Result{out: out}) when is_binary(out), do: out
  defp extract_binary(data) when is_binary(data), do: data

  # -- Hexdump helpers --

  defp slice_for_limit(bin, :infinity), do: {bin, 0}

  defp slice_for_limit(bin, limit) when is_integer(limit) and limit >= 0 do
    total = byte_size(bin)

    if total > limit do
      {binary_part(bin, 0, limit), total - limit}
    else
      {bin, 0}
    end
  end

  defp slice_for_limit(_bin, limit) do
    raise ArgumentError,
          "limit must be a non-negative integer or :infinity, got: #{inspect(limit)}"
  end

  defp chunk_bytes(<<>>, _offset, _width, acc), do: Enum.reverse(acc)

  defp chunk_bytes(bin, offset, width, acc) when byte_size(bin) >= width do
    <<chunk::binary-size(^width), rest::binary>> = bin
    chunk_bytes(rest, offset + width, width, [{offset, chunk} | acc])
  end

  defp chunk_bytes(bin, offset, _width, acc) do
    Enum.reverse([{offset, bin} | acc])
  end

  defp format_hex_line(offset, chunk, width) do
    offset_str =
      offset
      |> Integer.to_string(16)
      |> String.downcase()
      |> String.pad_leading(8, "0")

    bytes = :binary.bin_to_list(chunk)
    hex_part = format_hex_bytes(bytes, width)
    ascii_part = format_ascii_bytes(bytes)

    "#{offset_str}  #{hex_part}  |#{ascii_part}|"
  end

  defp format_hex_bytes(bytes, width) do
    hex_slots = Enum.map(bytes, &byte_to_hex/1) ++ List.duplicate("  ", width - length(bytes))
    half = div(width, 2)

    if half > 0 do
      {left, right} = Enum.split(hex_slots, half)
      Enum.join(left, " ") <> "  " <> Enum.join(right, " ")
    else
      Enum.join(hex_slots, " ")
    end
  end

  defp byte_to_hex(byte) do
    byte
    |> Integer.to_string(16)
    |> String.downcase()
    |> String.pad_leading(2, "0")
  end

  defp format_ascii_bytes(bytes) do
    bytes
    |> Enum.map(fn
      b when b >= 32 and b <= 126 -> b
      _ -> ?.
    end)
    |> IO.iodata_to_binary()
  end

  # -- CSV RFC-4180 parser --

  defp parse_row_start(<<>>, rows, _delim, _dsize), do: Enum.reverse(rows)

  defp parse_row_start(<<"\r\n", rest::binary>>, rows, delim, dsize) do
    parse_row_start(rest, rows, delim, dsize)
  end

  defp parse_row_start(<<"\n", rest::binary>>, rows, delim, dsize) do
    parse_row_start(rest, rows, delim, dsize)
  end

  defp parse_row_start(bin, rows, delim, dsize) do
    parse_field_start(bin, [], rows, delim, dsize)
  end

  defp parse_field_start(<<>>, row, rows, _delim, _dsize) do
    Enum.reverse([Enum.reverse(["" | row]) | rows])
  end

  defp parse_field_start(<<"\r\n", rest::binary>>, row, rows, delim, dsize) do
    parse_row_start(rest, [Enum.reverse(["" | row]) | rows], delim, dsize)
  end

  defp parse_field_start(<<"\n", rest::binary>>, row, rows, delim, dsize) do
    parse_row_start(rest, [Enum.reverse(["" | row]) | rows], delim, dsize)
  end

  defp parse_field_start(<<"\"", rest::binary>>, row, rows, delim, dsize) do
    parse_quoted(rest, [], row, rows, delim, dsize)
  end

  defp parse_field_start(bin, row, rows, delim, dsize) do
    case bin do
      <<^delim::binary-size(^dsize), rest::binary>> ->
        parse_field_start(rest, ["" | row], rows, delim, dsize)

      _ ->
        parse_unquoted(bin, [], row, rows, delim, dsize)
    end
  end

  defp parse_quoted(<<"\"\"", rest::binary>>, acc, row, rows, delim, dsize) do
    parse_quoted(rest, [?" | acc], row, rows, delim, dsize)
  end

  defp parse_quoted(<<"\"", rest::binary>>, acc, row, rows, delim, dsize) do
    field = acc |> Enum.reverse() |> IO.iodata_to_binary()
    parse_after_quote(rest, [field | row], rows, delim, dsize)
  end

  defp parse_quoted(<<>>, acc, row, rows, _delim, _dsize) do
    field = acc |> Enum.reverse() |> IO.iodata_to_binary()
    Enum.reverse([Enum.reverse([field | row]) | rows])
  end

  defp parse_quoted(<<c, rest::binary>>, acc, row, rows, delim, dsize) do
    parse_quoted(rest, [c | acc], row, rows, delim, dsize)
  end

  defp parse_after_quote(<<>>, row, rows, _delim, _dsize) do
    Enum.reverse([Enum.reverse(row) | rows])
  end

  defp parse_after_quote(<<"\r\n", rest::binary>>, row, rows, delim, dsize) do
    parse_row_start(rest, [Enum.reverse(row) | rows], delim, dsize)
  end

  defp parse_after_quote(<<"\n", rest::binary>>, row, rows, delim, dsize) do
    parse_row_start(rest, [Enum.reverse(row) | rows], delim, dsize)
  end

  defp parse_after_quote(bin, row, rows, delim, dsize) do
    case bin do
      <<^delim::binary-size(^dsize), rest::binary>> ->
        parse_field_start(rest, row, rows, delim, dsize)

      <<_c, rest::binary>> ->
        parse_after_quote(rest, row, rows, delim, dsize)
    end
  end

  defp parse_unquoted(<<>>, acc, row, rows, _delim, _dsize) do
    field = acc |> Enum.reverse() |> IO.iodata_to_binary()
    Enum.reverse([Enum.reverse([field | row]) | rows])
  end

  defp parse_unquoted(<<"\r\n", rest::binary>>, acc, row, rows, delim, dsize) do
    field = acc |> Enum.reverse() |> IO.iodata_to_binary()
    parse_row_start(rest, [Enum.reverse([field | row]) | rows], delim, dsize)
  end

  defp parse_unquoted(<<"\n", rest::binary>>, acc, row, rows, delim, dsize) do
    field = acc |> Enum.reverse() |> IO.iodata_to_binary()
    parse_row_start(rest, [Enum.reverse([field | row]) | rows], delim, dsize)
  end

  defp parse_unquoted(bin, acc, row, rows, delim, dsize) do
    case bin do
      <<^delim::binary-size(^dsize), rest::binary>> ->
        field = acc |> Enum.reverse() |> IO.iodata_to_binary()
        parse_field_start(rest, [field | row], rows, delim, dsize)

      <<c, rest::binary>> ->
        parse_unquoted(rest, [c | acc], row, rows, delim, dsize)
    end
  end

  defp row_to_map(headers, row), do: do_row_to_map(headers, row, %{})

  defp do_row_to_map([], _row, acc), do: acc
  defp do_row_to_map([h | hs], [v | vs], acc), do: do_row_to_map(hs, vs, Map.put(acc, h, v))
  defp do_row_to_map([h | hs], [], acc), do: do_row_to_map(hs, [], Map.put(acc, h, ""))

  # -- KV helpers --

  defp split_kv_line(line, :auto) do
    eq = :binary.match(line, "=")
    colon = :binary.match(line, ":")

    case {eq, colon} do
      {:nomatch, :nomatch} -> :nomatch
      {{_, _}, :nomatch} -> split_kv_line(line, "=")
      {:nomatch, {_, _}} -> split_kv_line(line, ":")
      {{eq_pos, _}, {colon_pos, _}} when eq_pos < colon_pos -> split_kv_line(line, "=")
      _ -> split_kv_line(line, ":")
    end
  end

  defp split_kv_line(line, sep) when is_binary(sep) and sep != "" do
    case String.split(line, sep, parts: 2) do
      [raw_key, raw_val] -> {String.trim(raw_key), String.trim(raw_val)}
      _ -> :nomatch
    end
  end

  defp strip_matching_quotes(val) when byte_size(val) >= 2 do
    first = :binary.first(val)
    last = :binary.last(val)

    if (first == ?" and last == ?") or (first == ?' and last == ?') do
      binary_part(val, 1, byte_size(val) - 2)
    else
      val
    end
  end

  defp strip_matching_quotes(val), do: val
end
