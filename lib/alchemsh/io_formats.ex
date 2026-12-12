defmodule Alchemsh.IOFormats do
  @moduledoc """
  Zero-dependency structured I/O formats and system clipboard integration.

  Provides:

    * TOML parser and encoder (`parse_toml/1`, `encode_toml/1`)
    * RFC-4180 CSV/TSV encoder (`to_csv/2`)
    * Auto-format file `open/1,2` and `save/2,3`
    * System clipboard integration (`detect_clipboard/1`, `clip/1,2`, `paste/0,1`)
  """

  alias Alchemsh.Error
  alias Alchemsh.Helpers
  alias Alchemsh.Parsers
  alias Alchemsh.Result
  alias Alchemsh.Which

  @default_clipboard_backends [:wayland, :macos, :xclip, :xsel, :wayland_fallback]

  @iso_offset_datetime_re ~r/\A\d{4}-\d{2}-\d{2}[Tt ]\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:[Zz]|[+-]\d{2}:\d{2})\z/
  @iso_local_datetime_re ~r/\A\d{4}-\d{2}-\d{2}[Tt ]\d{2}:\d{2}:\d{2}(?:\.\d+)?\z/
  @iso_local_date_re ~r/\A\d{4}-\d{2}-\d{2}\z/
  @iso_local_time_re ~r/\A\d{2}:\d{2}:\d{2}(?:\.\d+)?\z/
  @bare_key_re ~r/\A[A-Za-z0-9_-]+\z/

  # ---------------------------------------------------------------------------
  # 1. TOML Parser & Encoder
  # ---------------------------------------------------------------------------

  @doc """
  Parse a TOML document (binary or `%Alchemsh.Result{}`) into a string-keyed map.

  Supports comments, `[section]` and nested `[a.b.c]` tables, dotted keys,
  `[[array_of_tables]]` and nested `[[a.b]]`, basic/literal/multiline strings
  with escapes, booleans, decimal/hex/octal/binary integers with underscores,
  floats, ISO dates/datetimes (kept as strings), multiline arrays with trailing
  commas, and inline tables.
  """
  @spec parse_toml(binary() | Result.t()) :: map()
  def parse_toml(%Result{out: nil}), do: %{}
  def parse_toml(%Result{out: out}) when is_binary(out), do: parse_toml(out)

  def parse_toml(text) when is_binary(text) do
    cleaned = strip_bom(text)
    parse_toml_loop(cleaned, %{}, [])
  end

  @doc """
  Serialize a map into TOML text.

  Emits scalar and regular array entries first, followed by `[section]` tables
  and `[[array_of_tables]]` blocks. Keys are sorted alphabetically for
  deterministic output.
  """
  @spec encode_toml(map()) :: String.t()
  def encode_toml(map) when is_map(map) and not is_struct(map) do
    blocks = encode_toml_table(map, [], true)

    case blocks do
      [] -> ""
      _ -> Enum.join(blocks, "\n\n") <> "\n"
    end
  end

  # ---------------------------------------------------------------------------
  # 2. RFC-4180 CSV Encoder
  # ---------------------------------------------------------------------------

  @doc """
  Encode a list of maps or a list of row lists into RFC-4180 CSV (or TSV).

  ## Options

    * `:delimiter` - non-empty field separator string (default: `","`).
    * `:headers` - list of header names to control column order (or prepend for
      list-of-lists), or `false` to omit the header row for maps. Defaults to
      all unique map keys sorted alphabetically.
    * `:line_ending` - row separator (default: `"\\n"`).
  """
  @spec to_csv([map()] | [[term()]], keyword()) :: String.t()
  def to_csv(rows, opts \\ []) when is_list(rows) do
    delimiter = Keyword.get(opts, :delimiter, ",")
    headers_opt = Keyword.get(opts, :headers, :auto)
    line_ending = Keyword.get(opts, :line_ending, "\n")

    if not (is_binary(delimiter) and byte_size(delimiter) > 0) do
      raise ArgumentError, "delimiter must be a non-empty binary, got: #{inspect(delimiter)}"
    end

    encoded_rows =
      case rows do
        [] ->
          if is_list(headers_opt) and headers_opt != [] do
            [encode_csv_row(Enum.map(headers_opt, &to_string/1), delimiter)]
          else
            []
          end

        [%{} | _] ->
          encode_csv_maps(rows, headers_opt, delimiter)

        _ ->
          encode_csv_lists(rows, headers_opt, delimiter)
      end

    case encoded_rows do
      [] -> ""
      list -> Enum.join(list, line_ending) <> line_ending
    end
  end

  # ---------------------------------------------------------------------------
  # 3. Auto-format open/1,2 and save/2,3
  # ---------------------------------------------------------------------------

  @doc """
  Open and decode a file based on `:format` option, extension, or basename.

  Paths are expanded relative to `Alchemsh.current().cwd` via
  `Alchemsh.Which.expand_path/2`.

  Supported formats:

    * `.json` (`:json`) -> `JSON.decode!/1`
    * `.jsonl` / `.ndjson` (`:jsonl` / `:ndjson`) -> `Alchemsh.Parsers.jsonl/1`
    * `.csv` (`:csv`) -> `Alchemsh.Parsers.csv/2`
    * `.tsv` (`:tsv`) -> `Alchemsh.Parsers.csv/2` with `delimiter: "\\t"`
    * `.toml` (`:toml`) -> `parse_toml/1`
    * `.env` / `.properties` / `.ini` or basename `"os-release"` / `".env"`
      (`:env` / `:kv` / `:properties` / `:ini`) -> `Alchemsh.Parsers.kv/2`
    * anything else (`:raw` / `:text` / `:binary`) -> raw binary contents
  """
  @spec open(String.t(), keyword()) :: term()
  def open(path, opts \\ []) when is_binary(path) do
    ctx = Alchemsh.current()
    full_path = Which.expand_path(path, ctx)
    content = File.read!(full_path)
    format = detect_format(full_path, opts)
    parse_opts = Keyword.delete(opts, :format)

    case format do
      :json -> JSON.decode!(content)
      :jsonl -> Parsers.jsonl(content)
      :csv -> Parsers.csv(content, parse_opts)
      :tsv -> Parsers.csv(content, Keyword.put_new(parse_opts, :delimiter, "\t"))
      :toml -> parse_toml(content)
      :kv -> Parsers.kv(content, parse_opts)
      :raw -> content
    end
  end

  @doc """
  Encode `data` and write it to `path` based on `:format` option or extension.

  Paths are expanded relative to `Alchemsh.current().cwd` via
  `Alchemsh.Which.expand_path/2`.

  ## Options

    * `:format` - override auto-detected format (`:json`, `:jsonl`, `:csv`,
      `:tsv`, `:toml`, `:env`, `:kv`, `:raw`).
    * `:mkdir` - when `true`, creates parent directories with `File.mkdir_p!/1`
      before writing (default: `false`).
    * Additional options are forwarded to the format encoder (e.g. `:headers`,
      `:delimiter` for CSV/TSV).
  """
  @spec save(term(), String.t(), keyword()) :: :ok
  def save(data, path, opts \\ []) when is_binary(path) do
    ctx = Alchemsh.current()
    full_path = Which.expand_path(path, ctx)
    format = detect_format(full_path, opts)
    encode_opts = opts |> Keyword.delete(:format) |> Keyword.delete(:mkdir)

    content =
      case format do
        :json ->
          (JSON.encode!(data) |> IO.iodata_to_binary()) <> "\n"

        :jsonl ->
          encode_jsonl(data)

        :csv ->
          to_csv(data, encode_opts)

        :tsv ->
          to_csv(data, Keyword.put_new(encode_opts, :delimiter, "\t"))

        :toml ->
          encode_toml(data)

        :kv ->
          encode_env(data)

        :raw ->
          if is_binary(data), do: data, else: inspect(data, pretty: true) <> "\n"
      end

    if Keyword.get(opts, :mkdir, false) do
      full_path |> Path.dirname() |> File.mkdir_p!()
    end

    File.write!(full_path, content)
    :ok
  end

  # ---------------------------------------------------------------------------
  # 4. System Clipboard (detect_clipboard/1, clip/1,2, paste/0,1)
  # ---------------------------------------------------------------------------

  @doc """
  Detect an available system clipboard backend on `PATH`.

  Checks in order:

    1. `:wayland` - `WAYLAND_DISPLAY` set + `wl-copy`/`wl-paste`
    2. `:macos` - `pbcopy`/`pbpaste`
    3. `:xclip` - `xclip` (`-selection clipboard`)
    4. `:xsel` - `xsel` (`--clipboard --input` / `--output`)
    5. `:wayland_fallback` - `wl-copy`/`wl-paste` even without `WAYLAND_DISPLAY`

  ## Options

    * `:backends` - list of backend atoms (or custom backend maps) to check in
      order. Pass `[]` to simulate no clipboard backend.
    * `:path` - list of directories or colon-separated PATH string to search
      instead of the current `PATH` environment variable.
    * `:wayland_display` - override `WAYLAND_DISPLAY` for testing.
  """
  @spec detect_clipboard(keyword()) ::
          {:ok,
           %{
             backend: atom(),
             copy: {String.t(), [String.t()]},
             paste: {String.t(), [String.t()]}
           }}
          | :error
  def detect_clipboard(opts \\ []) do
    backends = Keyword.get(opts, :backends, @default_clipboard_backends)
    path_dirs = resolve_path_dirs(opts)
    wayland_display = resolve_wayland_display(opts)

    result =
      Enum.find_value(backends, fn spec ->
        probe_backend(spec, path_dirs, wayland_display)
      end)

    case result do
      nil -> :error
      found -> {:ok, found}
    end
  end

  @doc """
  Copy `data` to the system clipboard and return `data` unchanged.

  Formatting rules:

    * binary -> as-is
    * `%Alchemsh.Result{}` -> stdout binary
    * list of maps -> `Alchemsh.Helpers.table/1`
    * map (non-struct) -> `JSON.encode!/1`
    * other terms -> `to_string/1` when safe, otherwise `inspect/1`

  Pipes bytes to the detected clipboard utility via `Port.open/2` with stdin
  cleanly closed. Raises `Alchemsh.Error` if no clipboard tool is available or
  if the copy command exits non-zero.
  """
  @spec clip(term(), keyword()) :: term()
  def clip(data, opts \\ []) do
    case detect_clipboard(opts) do
      :error ->
        raise Error,
          message:
            "no clipboard utility found on PATH (tried wl-copy/wl-paste, pbcopy/pbpaste, xclip, xsel)"

      {:ok, %{copy: {exe, args}}} ->
        text = format_clipboard_data(data)
        pipe_to_clipboard!(exe, args, text, opts)
        data
    end
  end

  @doc """
  Read text from the system clipboard via `System.cmd/3`.

  ## Options

    * `:trim` - strip trailing newline(s) when `true` (default: `false`,
      preserving exact clipboard content).
    * `:backends`, `:path`, `:wayland_display` - forwarded to `detect_clipboard/1`.
  """
  @spec paste(keyword()) :: String.t()
  def paste(opts \\ []) do
    trim? = Keyword.get(opts, :trim, false)

    case detect_clipboard(opts) do
      :error ->
        raise Error,
          message:
            "no clipboard utility found on PATH (tried wl-copy/wl-paste, pbcopy/pbpaste, xclip, xsel)"

      {:ok, %{paste: {exe, args}}} ->
        case System.cmd(exe, args, stderr_to_stdout: false) do
          {out, 0} ->
            if trim? do
              String.replace(out, ~r/(\r?\n)+\z/, "")
            else
              out
            end

          {out, status} ->
            raise Error,
              message: "clipboard paste failed (exit #{status}): #{String.trim(out)}",
              status: status
        end
    end
  end

  # ===========================================================================
  # Private: TOML Parser
  # ===========================================================================

  defp strip_bom(<<0xEF, 0xBB, 0xBF, rest::binary>>), do: rest
  defp strip_bom(bin), do: bin

  defp parse_toml_loop(bin, root, current_path) do
    case skip_ws_comments_newlines(bin) do
      <<>> ->
        root

      <<"[[", rest::binary>> ->
        {keys, rest} = parse_dotted_key(skip_hws(rest))
        rest = skip_hws(rest)

        case rest do
          <<"]]", after_hdr::binary>> ->
            after_line = expect_line_end(after_hdr)
            {root, new_path} = append_array_of_tables(root, keys)
            parse_toml_loop(after_line, root, new_path)

          _ ->
            raise Error, message: "invalid TOML array-of-tables header near: #{preview(rest)}"
        end

      <<"[", rest::binary>> ->
        {keys, rest} = parse_dotted_key(skip_hws(rest))
        rest = skip_hws(rest)

        case rest do
          <<"]", after_hdr::binary>> ->
            after_line = expect_line_end(after_hdr)
            {root, new_path} = ensure_table_path(root, keys)
            parse_toml_loop(after_line, root, new_path)

          _ ->
            raise Error, message: "invalid TOML table header near: #{preview(rest)}"
        end

      other ->
        {keys, rest} = parse_dotted_key(other)
        rest = skip_hws(rest)

        case rest do
          <<"=", after_eq::binary>> ->
            {val, after_val} = parse_value(skip_hws(after_eq))
            after_line = expect_line_end(after_val)
            root = put_at_exact_path(root, current_path, keys, val)
            parse_toml_loop(after_line, root, current_path)

          _ ->
            raise Error, message: "expected '=' after TOML key near: #{preview(rest)}"
        end
    end
  end

  defp skip_hws(<<" ", rest::binary>>), do: skip_hws(rest)
  defp skip_hws(<<"\t", rest::binary>>), do: skip_hws(rest)
  defp skip_hws(bin), do: bin

  defp skip_comment(<<>>), do: <<>>
  defp skip_comment(<<"\r\n", rest::binary>>), do: rest
  defp skip_comment(<<"\n", rest::binary>>), do: rest
  defp skip_comment(<<_c, rest::binary>>), do: skip_comment(rest)

  defp skip_ws_comments_newlines(<<" ", rest::binary>>), do: skip_ws_comments_newlines(rest)
  defp skip_ws_comments_newlines(<<"\t", rest::binary>>), do: skip_ws_comments_newlines(rest)
  defp skip_ws_comments_newlines(<<"\r\n", rest::binary>>), do: skip_ws_comments_newlines(rest)
  defp skip_ws_comments_newlines(<<"\n", rest::binary>>), do: skip_ws_comments_newlines(rest)

  defp skip_ws_comments_newlines(<<"#", rest::binary>>) do
    rest |> skip_comment() |> skip_ws_comments_newlines()
  end

  defp skip_ws_comments_newlines(bin), do: bin

  defp expect_line_end(bin) do
    case skip_hws(bin) do
      <<>> -> <<>>
      <<"\r\n", rest::binary>> -> rest
      <<"\n", rest::binary>> -> rest
      <<"#", rest::binary>> -> skip_comment(rest)
      other -> raise Error, message: "unexpected trailing content in TOML near: #{preview(other)}"
    end
  end

  # -- Keys --

  defp parse_dotted_key(bin) do
    {first, rest} = parse_single_key(bin)
    parse_dotted_key_rest(rest, [first])
  end

  defp parse_dotted_key_rest(bin, acc) do
    case skip_hws(bin) do
      <<".", rest::binary>> ->
        {next_key, after_key} = parse_single_key(skip_hws(rest))
        parse_dotted_key_rest(after_key, [next_key | acc])

      other ->
        {Enum.reverse(acc), other}
    end
  end

  defp parse_single_key(<<"\"", rest::binary>>), do: parse_basic_string(rest, [])
  defp parse_single_key(<<"'", rest::binary>>), do: parse_literal_string(rest, [])
  defp parse_single_key(bin), do: parse_bare_key(bin, [])

  defp parse_bare_key(<<c, rest::binary>>, acc)
       when (c >= ?a and c <= ?z) or (c >= ?A and c <= ?Z) or (c >= ?0 and c <= ?9) or c == ?_ or
              c == ?- do
    parse_bare_key(rest, [c | acc])
  end

  defp parse_bare_key(rest, []) do
    raise Error, message: "expected TOML key near: #{preview(rest)}"
  end

  defp parse_bare_key(rest, acc) do
    {acc |> Enum.reverse() |> IO.iodata_to_binary(), rest}
  end

  # -- Values --

  defp parse_value(<<"\"\"\"", rest::binary>>) do
    rest = trim_leading_newline(rest)
    parse_ml_basic_string(rest, [])
  end

  defp parse_value(<<"\"", rest::binary>>) do
    parse_basic_string(rest, [])
  end

  defp parse_value(<<"'''", rest::binary>>) do
    rest = trim_leading_newline(rest)
    parse_ml_literal_string(rest, [])
  end

  defp parse_value(<<"'", rest::binary>>) do
    parse_literal_string(rest, [])
  end

  defp parse_value(<<"[", rest::binary>>) do
    parse_array(rest, [])
  end

  defp parse_value(<<"{", rest::binary>>) do
    parse_inline_table(rest, %{})
  end

  defp parse_value(bin) do
    parse_scalar(bin)
  end

  defp trim_leading_newline(<<"\r\n", rest::binary>>), do: rest
  defp trim_leading_newline(<<"\n", rest::binary>>), do: rest
  defp trim_leading_newline(bin), do: bin

  # Basic single-line string "..."
  defp parse_basic_string(<<"\"", rest::binary>>, acc) do
    {acc |> Enum.reverse() |> IO.iodata_to_binary(), rest}
  end

  defp parse_basic_string(<<"\\", rest::binary>>, acc) do
    {unescaped, after_esc} = parse_escape(rest)
    parse_basic_string(after_esc, [unescaped | acc])
  end

  defp parse_basic_string(<<"\n", _::binary>>, _acc) do
    raise Error, message: "unterminated TOML basic string before newline"
  end

  defp parse_basic_string(<<"\r\n", _::binary>>, _acc) do
    raise Error, message: "unterminated TOML basic string before newline"
  end

  defp parse_basic_string(<<>>, _acc) do
    raise Error, message: "unterminated TOML basic string at end of input"
  end

  defp parse_basic_string(<<c, rest::binary>>, acc) do
    parse_basic_string(rest, [c | acc])
  end

  # Multiline basic string """..."""
  defp parse_ml_basic_string(<<"\"\"\"\"\"", rest::binary>>, acc) do
    {[?", ?" | acc] |> Enum.reverse() |> IO.iodata_to_binary(), rest}
  end

  defp parse_ml_basic_string(<<"\"\"\"\"", rest::binary>>, acc) do
    {[?" | acc] |> Enum.reverse() |> IO.iodata_to_binary(), rest}
  end

  defp parse_ml_basic_string(<<"\"\"\"", rest::binary>>, acc) do
    {acc |> Enum.reverse() |> IO.iodata_to_binary(), rest}
  end

  defp parse_ml_basic_string(<<"\\", rest::binary>>, acc) do
    case skip_line_ending_backslash(rest) do
      {:trimmed, after_ws} ->
        parse_ml_basic_string(after_ws, acc)

      :not_line_ending ->
        {unescaped, after_esc} = parse_escape(rest)
        parse_ml_basic_string(after_esc, [unescaped | acc])
    end
  end

  defp parse_ml_basic_string(<<>>, _acc) do
    raise Error, message: "unterminated TOML multiline basic string at end of input"
  end

  defp parse_ml_basic_string(<<c, rest::binary>>, acc) do
    parse_ml_basic_string(rest, [c | acc])
  end

  defp skip_line_ending_backslash(bin) do
    case skip_hws(bin) do
      <<"\r\n", rest::binary>> -> {:trimmed, skip_all_ws(rest)}
      <<"\n", rest::binary>> -> {:trimmed, skip_all_ws(rest)}
      _ -> :not_line_ending
    end
  end

  defp skip_all_ws(<<" ", rest::binary>>), do: skip_all_ws(rest)
  defp skip_all_ws(<<"\t", rest::binary>>), do: skip_all_ws(rest)
  defp skip_all_ws(<<"\r", rest::binary>>), do: skip_all_ws(rest)
  defp skip_all_ws(<<"\n", rest::binary>>), do: skip_all_ws(rest)
  defp skip_all_ws(bin), do: bin

  defp parse_escape(<<"b", rest::binary>>), do: {<<0x08>>, rest}
  defp parse_escape(<<"t", rest::binary>>), do: {"\t", rest}
  defp parse_escape(<<"n", rest::binary>>), do: {"\n", rest}
  defp parse_escape(<<"f", rest::binary>>), do: {<<0x0C>>, rest}
  defp parse_escape(<<"r", rest::binary>>), do: {"\r", rest}
  defp parse_escape(<<"\"", rest::binary>>), do: {"\"", rest}
  defp parse_escape(<<"\\", rest::binary>>), do: {"\\", rest}

  defp parse_escape(<<"u", hex::binary-size(4), rest::binary>>) do
    {decode_unicode_escape(hex), rest}
  end

  defp parse_escape(<<"U", hex::binary-size(8), rest::binary>>) do
    {decode_unicode_escape(hex), rest}
  end

  defp parse_escape(other) do
    raise Error, message: "invalid TOML string escape near: #{preview(other)}"
  end

  defp decode_unicode_escape(hex) do
    case Integer.parse(hex, 16) do
      {cp, ""} when cp >= 0 and cp <= 0x10FFFF and not (cp >= 0xD800 and cp <= 0xDFFF) ->
        <<cp::utf8>>

      _ ->
        raise Error, message: "invalid TOML unicode escape: #{hex}"
    end
  end

  # Literal single-line string '...'
  defp parse_literal_string(<<"'", rest::binary>>, acc) do
    {acc |> Enum.reverse() |> IO.iodata_to_binary(), rest}
  end

  defp parse_literal_string(<<"\n", _::binary>>, _acc) do
    raise Error, message: "unterminated TOML literal string before newline"
  end

  defp parse_literal_string(<<"\r\n", _::binary>>, _acc) do
    raise Error, message: "unterminated TOML literal string before newline"
  end

  defp parse_literal_string(<<>>, _acc) do
    raise Error, message: "unterminated TOML literal string at end of input"
  end

  defp parse_literal_string(<<c, rest::binary>>, acc) do
    parse_literal_string(rest, [c | acc])
  end

  # Multiline literal string '''...'''
  defp parse_ml_literal_string(<<"'''''", rest::binary>>, acc) do
    {[?', ?' | acc] |> Enum.reverse() |> IO.iodata_to_binary(), rest}
  end

  defp parse_ml_literal_string(<<"''''", rest::binary>>, acc) do
    {[?' | acc] |> Enum.reverse() |> IO.iodata_to_binary(), rest}
  end

  defp parse_ml_literal_string(<<"'''", rest::binary>>, acc) do
    {acc |> Enum.reverse() |> IO.iodata_to_binary(), rest}
  end

  defp parse_ml_literal_string(<<>>, _acc) do
    raise Error, message: "unterminated TOML multiline literal string at end of input"
  end

  defp parse_ml_literal_string(<<c, rest::binary>>, acc) do
    parse_ml_literal_string(rest, [c | acc])
  end

  # Arrays [...]
  defp parse_array(bin, acc) do
    case skip_ws_comments_newlines(bin) do
      <<"]", rest::binary>> ->
        {Enum.reverse(acc), rest}

      <<>> ->
        raise Error, message: "unterminated TOML array at end of input"

      other ->
        {val, after_val} = parse_value(other)

        case skip_ws_comments_newlines(after_val) do
          <<",", rest::binary>> ->
            parse_array(rest, [val | acc])

          <<"]", rest::binary>> ->
            {Enum.reverse([val | acc]), rest}

          bad ->
            raise Error, message: "expected ',' or ']' in TOML array near: #{preview(bad)}"
        end
    end
  end

  # Inline tables {...}
  defp parse_inline_table(bin, acc) do
    case skip_ws_comments_newlines(bin) do
      <<"}", rest::binary>> ->
        {acc, rest}

      <<>> ->
        raise Error, message: "unterminated TOML inline table at end of input"

      other ->
        {keys, after_key} = parse_dotted_key(other)
        after_key = skip_hws(after_key)

        case after_key do
          <<"=", after_eq::binary>> ->
            {val, after_val} = parse_value(skip_hws(after_eq))
            updated = put_nested_map(acc, keys, val)

            case skip_ws_comments_newlines(after_val) do
              <<",", rest::binary>> ->
                parse_inline_table(rest, updated)

              <<"}", rest::binary>> ->
                {updated, rest}

              bad ->
                raise Error,
                  message: "expected ',' or '}' in TOML inline table near: #{preview(bad)}"
            end

          bad ->
            raise Error,
              message: "expected '=' in TOML inline table near: #{preview(bad)}"
        end
    end
  end

  # Scalars: booleans, ISO dates/datetimes/times, integers, floats
  defp parse_scalar(bin) do
    {token, rest} = take_bare_token(bin, [])

    if token == "" do
      raise Error, message: "expected TOML value near: #{preview(bin)}"
    end

    # Support RFC 3339 datetimes with a space separator: "1979-05-27 07:32:00Z"
    {token, rest} = maybe_consume_space_time(token, rest)

    {decode_scalar(token), rest}
  end

  defp take_bare_token(<<>>, acc), do: {acc |> Enum.reverse() |> IO.iodata_to_binary(), <<>>}

  defp take_bare_token(<<c, _::binary>> = bin, acc)
       when c in [?\s, ?\t, ?\r, ?\n, ?#, ?,, ?], ?}] do
    {acc |> Enum.reverse() |> IO.iodata_to_binary(), bin}
  end

  defp take_bare_token(<<c, rest::binary>>, acc) do
    take_bare_token(rest, [c | acc])
  end

  defp maybe_consume_space_time(token, <<" ", d1, d2, ":", d3, d4, _::binary>> = rest)
       when d1 in ?0..?9 and d2 in ?0..?9 and d3 in ?0..?9 and d4 in ?0..?9 do
    if Regex.match?(@iso_local_date_re, token) do
      <<" ", time_start::binary>> = rest
      {time_part, after_time} = take_bare_token(time_start, [])
      {token <> " " <> time_part, after_time}
    else
      {token, rest}
    end
  end

  defp maybe_consume_space_time(token, rest), do: {token, rest}

  defp decode_scalar("true"), do: true
  defp decode_scalar("false"), do: false

  defp decode_scalar(token) when token in ["inf", "+inf", "-inf", "nan", "+nan", "-nan"] do
    token
  end

  defp decode_scalar(token) do
    cond do
      Regex.match?(@iso_offset_datetime_re, token) or
        Regex.match?(@iso_local_datetime_re, token) or
        Regex.match?(@iso_local_date_re, token) or
          Regex.match?(@iso_local_time_re, token) ->
        token

      String.starts_with?(token, "0x") ->
        parse_based_int!(binary_part(token, 2, byte_size(token) - 2), 16, token)

      String.starts_with?(token, "0o") ->
        parse_based_int!(binary_part(token, 2, byte_size(token) - 2), 8, token)

      String.starts_with?(token, "0b") ->
        parse_based_int!(binary_part(token, 2, byte_size(token) - 2), 2, token)

      String.contains?(token, [".", "e", "E"]) ->
        parse_toml_float!(token)

      true ->
        parse_toml_int!(token)
    end
  end

  defp parse_based_int!(digits, base, original) do
    cleaned = String.replace(digits, "_", "")

    case Integer.parse(cleaned, base) do
      {num, ""} -> num
      _ -> raise Error, message: "invalid TOML integer: #{original}"
    end
  end

  defp parse_toml_int!(token) do
    cleaned = String.replace(token, "_", "")

    case Integer.parse(cleaned, 10) do
      {num, ""} -> num
      _ -> raise Error, message: "invalid TOML value: #{token}"
    end
  end

  defp parse_toml_float!(token) do
    cleaned =
      token
      |> String.replace("_", "")
      |> String.trim_leading("+")

    normalized =
      if not String.contains?(cleaned, ".") and String.contains?(cleaned, ["e", "E"]) do
        String.replace(cleaned, ~r/[eE]/, ".0e", global: false)
      else
        cleaned
      end

    case Float.parse(normalized) do
      {num, ""} -> num
      _ -> raise Error, message: "invalid TOML float: #{token}"
    end
  end

  # -- Table & Path Navigation --

  defp ensure_table_path(root, keys) do
    walk_table_path(root, keys, [])
  end

  defp walk_table_path(current, [last], rev_path) when is_map(current) do
    case Map.get(current, last) do
      nil ->
        {Map.put(current, last, %{}), Enum.reverse([{:key, last} | rev_path])}

      existing when is_map(existing) ->
        {current, Enum.reverse([{:key, last} | rev_path])}

      other ->
        raise Error,
          message: "cannot redefine TOML key #{inspect(last)} as table (current: #{inspect(other)})"
    end
  end

  defp walk_table_path(current, [head | tail], rev_path) when is_map(current) do
    case Map.get(current, head) do
      nil ->
        {child, exact_path} = walk_table_path(%{}, tail, [{:key, head} | rev_path])
        {Map.put(current, head, child), exact_path}

      existing when is_map(existing) ->
        {child, exact_path} = walk_table_path(existing, tail, [{:key, head} | rev_path])
        {Map.put(current, head, child), exact_path}

      existing when is_list(existing) and existing != [] ->
        idx = length(existing) - 1
        elem = Enum.at(existing, idx)

        if is_map(elem) do
          {updated_elem, exact_path} =
            walk_table_path(elem, tail, [{:idx, idx}, {:key, head} | rev_path])

          {Map.put(current, head, List.replace_at(existing, idx, updated_elem)), exact_path}
        else
          raise Error, message: "cannot index non-table array under TOML key #{inspect(head)}"
        end

      other ->
        raise Error,
          message: "cannot traverse through non-table TOML key #{inspect(head)}: #{inspect(other)}"
    end
  end

  defp append_array_of_tables(root, keys) do
    walk_array_of_tables(root, keys, [])
  end

  defp walk_array_of_tables(current, [last], rev_path) when is_map(current) do
    case Map.get(current, last) do
      nil ->
        {Map.put(current, last, [%{}]), Enum.reverse([{:idx, 0}, {:key, last} | rev_path])}

      existing when is_list(existing) ->
        idx = length(existing)

        {Map.put(current, last, existing ++ [%{}]),
         Enum.reverse([{:idx, idx}, {:key, last} | rev_path])}

      other ->
        raise Error,
          message:
            "cannot redefine TOML key #{inspect(last)} as array of tables (current: #{inspect(other)})"
    end
  end

  defp walk_array_of_tables(current, [head | tail], rev_path) when is_map(current) do
    case Map.get(current, head) do
      nil ->
        {child, exact_path} = walk_array_of_tables(%{}, tail, [{:key, head} | rev_path])
        {Map.put(current, head, child), exact_path}

      existing when is_map(existing) ->
        {child, exact_path} = walk_array_of_tables(existing, tail, [{:key, head} | rev_path])
        {Map.put(current, head, child), exact_path}

      existing when is_list(existing) and existing != [] ->
        idx = length(existing) - 1
        elem = Enum.at(existing, idx)

        if is_map(elem) do
          {updated_elem, exact_path} =
            walk_array_of_tables(elem, tail, [{:idx, idx}, {:key, head} | rev_path])

          {Map.put(current, head, List.replace_at(existing, idx, updated_elem)), exact_path}
        else
          raise Error, message: "cannot index non-table array under TOML key #{inspect(head)}"
        end

      other ->
        raise Error,
          message: "cannot traverse through non-table TOML key #{inspect(head)}: #{inspect(other)}"
    end
  end

  defp put_at_exact_path(node, [], keys, val) when is_map(node) do
    put_nested_map(node, keys, val)
  end

  defp put_at_exact_path(node, [{:key, k} | rest], keys, val) when is_map(node) do
    child = Map.fetch!(node, k)
    Map.put(node, k, put_at_exact_path(child, rest, keys, val))
  end

  defp put_at_exact_path(list, [{:idx, idx} | rest], keys, val) when is_list(list) do
    elem = Enum.at(list, idx)
    List.replace_at(list, idx, put_at_exact_path(elem, rest, keys, val))
  end

  defp put_nested_map(map, [last], val) when is_map(map) do
    Map.put(map, last, val)
  end

  defp put_nested_map(map, [head | tail], val) when is_map(map) do
    sub =
      case Map.get(map, head) do
        nil -> %{}
        existing when is_map(existing) -> existing
        other -> raise Error, message: "cannot assign dotted key under non-map #{inspect(head)}: #{inspect(other)}"
      end

    Map.put(map, head, put_nested_map(sub, tail, val))
  end

  defp preview(bin) when byte_size(bin) > 32, do: inspect(binary_part(bin, 0, 32))
  defp preview(bin), do: inspect(bin)

  # ===========================================================================
  # Private: TOML Encoder
  # ===========================================================================

  defp encode_toml_table(map, path, is_root?) do
    entries =
      map
      |> Enum.reject(fn {_k, v} -> is_nil(v) end)
      |> Enum.map(fn {k, v} -> {to_string(k), v} end)
      |> Enum.sort_by(&elem(&1, 0))

    {scalars, tables, aots} = classify_toml_entries(entries, [], [], [])

    header_block =
      cond do
        is_root? ->
          if scalars == [] do
            []
          else
            [Enum.map_join(scalars, "\n", fn {k, v} -> "#{format_toml_key(k)} = #{encode_toml_value(v)}" end)]
          end

        scalars != [] or (tables == [] and aots == []) ->
          header = "[#{format_toml_path(path)}]"
          lines = Enum.map(scalars, fn {k, v} -> "#{format_toml_key(k)} = #{encode_toml_value(v)}" end)
          [Enum.join([header | lines], "\n")]

        true ->
          []
      end

    table_blocks =
      Enum.flat_map(tables, fn {k, submap} ->
        encode_toml_table(submap, path ++ [k], false)
      end)

    aot_blocks =
      Enum.flat_map(aots, fn {k, items} ->
        item_path = path ++ [k]

        Enum.flat_map(items, fn item ->
          encode_toml_aot_item(item, item_path)
        end)
      end)

    header_block ++ table_blocks ++ aot_blocks
  end

  defp encode_toml_aot_item(map, path) do
    entries =
      map
      |> Enum.reject(fn {_k, v} -> is_nil(v) end)
      |> Enum.map(fn {k, v} -> {to_string(k), v} end)
      |> Enum.sort_by(&elem(&1, 0))

    {scalars, tables, aots} = classify_toml_entries(entries, [], [], [])

    header = "[[#{format_toml_path(path)}]]"
    lines = Enum.map(scalars, fn {k, v} -> "#{format_toml_key(k)} = #{encode_toml_value(v)}" end)
    own_block = [Enum.join([header | lines], "\n")]

    table_blocks =
      Enum.flat_map(tables, fn {k, submap} ->
        encode_toml_table(submap, path ++ [k], false)
      end)

    aot_blocks =
      Enum.flat_map(aots, fn {k, items} ->
        item_path = path ++ [k]
        Enum.flat_map(items, &encode_toml_aot_item(&1, item_path))
      end)

    own_block ++ table_blocks ++ aot_blocks
  end

  defp classify_toml_entries([], scalars, tables, aots) do
    {Enum.reverse(scalars), Enum.reverse(tables), Enum.reverse(aots)}
  end

  defp classify_toml_entries([{k, v} | rest], scalars, tables, aots) do
    cond do
      plain_map?(v) ->
        classify_toml_entries(rest, scalars, [{k, v} | tables], aots)

      array_of_tables?(v) ->
        classify_toml_entries(rest, scalars, tables, [{k, v} | aots])

      true ->
        classify_toml_entries(rest, [{k, v} | scalars], tables, aots)
    end
  end

  defp plain_map?(v), do: is_map(v) and not is_struct(v)

  defp array_of_tables?(v) when is_list(v) and v != [] do
    Enum.all?(v, &plain_map?/1)
  end

  defp array_of_tables?(_), do: false

  defp format_toml_path(segments) do
    Enum.map_join(segments, ".", &format_toml_key/1)
  end

  defp format_toml_key(key) do
    if Regex.match?(@bare_key_re, key) do
      key
    else
      encode_toml_string(key)
    end
  end

  defp encode_toml_value(true), do: "true"
  defp encode_toml_value(false), do: "false"
  defp encode_toml_value(n) when is_integer(n), do: Integer.to_string(n)
  defp encode_toml_value(f) when is_float(f), do: Float.to_string(f)
  defp encode_toml_value(s) when is_binary(s), do: encode_toml_string(s)
  defp encode_toml_value(%Date{} = d), do: Date.to_iso8601(d)
  defp encode_toml_value(%Time{} = t), do: Time.to_iso8601(t)
  defp encode_toml_value(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
  defp encode_toml_value(%NaiveDateTime{} = ndt), do: NaiveDateTime.to_iso8601(ndt)
  defp encode_toml_value(a) when is_atom(a), do: encode_toml_string(Atom.to_string(a))

  defp encode_toml_value(list) when is_list(list) do
    inner = Enum.map_join(list, ", ", &encode_toml_value/1)
    "[#{inner}]"
  end

  defp encode_toml_value(map) when is_map(map) do
    inner =
      map
      |> Enum.reject(fn {_k, v} -> is_nil(v) end)
      |> Enum.map(fn {k, v} -> {to_string(k), v} end)
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map_join(", ", fn {k, v} -> "#{format_toml_key(k)} = #{encode_toml_value(v)}" end)

    "{#{inner}}"
  end

  defp encode_toml_string(str) do
    escaped = escape_toml_chars(str, [])
    "\"#{escaped}\""
  end

  defp escape_toml_chars(<<>>, acc), do: acc |> Enum.reverse() |> IO.iodata_to_binary()
  defp escape_toml_chars(<<"\\", rest::binary>>, acc), do: escape_toml_chars(rest, ["\\\\" | acc])
  defp escape_toml_chars(<<"\"", rest::binary>>, acc), do: escape_toml_chars(rest, ["\\\"" | acc])
  defp escape_toml_chars(<<0x08, rest::binary>>, acc), do: escape_toml_chars(rest, ["\\b" | acc])
  defp escape_toml_chars(<<"\t", rest::binary>>, acc), do: escape_toml_chars(rest, ["\\t" | acc])
  defp escape_toml_chars(<<"\n", rest::binary>>, acc), do: escape_toml_chars(rest, ["\\n" | acc])
  defp escape_toml_chars(<<0x0C, rest::binary>>, acc), do: escape_toml_chars(rest, ["\\f" | acc])
  defp escape_toml_chars(<<"\r", rest::binary>>, acc), do: escape_toml_chars(rest, ["\\r" | acc])

  defp escape_toml_chars(<<c, rest::binary>>, acc) when c < 0x20 or c == 0x7F do
    hex = c |> Integer.to_string(16) |> String.pad_leading(4, "0")
    escape_toml_chars(rest, ["\\u" <> hex | acc])
  end

  defp escape_toml_chars(<<c::utf8, rest::binary>>, acc) do
    escape_toml_chars(rest, [<<c::utf8>> | acc])
  end

  # ===========================================================================
  # Private: CSV Encoder
  # ===========================================================================

  defp encode_csv_maps(rows, headers_opt, delimiter) do
    {headers, include_header?} =
      case headers_opt do
        false ->
          {collect_sorted_headers(rows), false}

        list when is_list(list) ->
          {list, true}

        _ ->
          {collect_sorted_headers(rows), true}
      end

    data_lines =
      Enum.map(rows, fn row ->
        cells = Enum.map(headers, fn h -> row |> fetch_csv_field(h) |> format_csv_cell() end)
        encode_csv_row(cells, delimiter)
      end)

    if include_header? do
      header_line = headers |> Enum.map(&to_string/1) |> encode_csv_row(delimiter)
      [header_line | data_lines]
    else
      data_lines
    end
  end

  defp encode_csv_lists(rows, headers_opt, delimiter) do
    data_lines =
      Enum.map(rows, fn
        row when is_list(row) ->
          row |> Enum.map(&format_csv_cell/1) |> encode_csv_row(delimiter)

        row when is_tuple(row) ->
          row |> Tuple.to_list() |> Enum.map(&format_csv_cell/1) |> encode_csv_row(delimiter)

        other ->
          encode_csv_row([format_csv_cell(other)], delimiter)
      end)

    if is_list(headers_opt) and headers_opt != [] do
      header_line = headers_opt |> Enum.map(&to_string/1) |> encode_csv_row(delimiter)
      [header_line | data_lines]
    else
      data_lines
    end
  end

  defp collect_sorted_headers(rows) do
    rows
    |> Enum.flat_map(&Map.keys/1)
    |> Enum.uniq_by(&to_string/1)
    |> Enum.sort_by(&to_string/1)
  end

  defp fetch_csv_field(row, key) do
    case Map.fetch(row, key) do
      {:ok, val} ->
        val

      :error when is_atom(key) ->
        Map.get(row, Atom.to_string(key), "")

      :error when is_binary(key) ->
        try do
          Map.get(row, String.to_existing_atom(key), "")
        rescue
          ArgumentError -> ""
        end

      :error ->
        ""
    end
  end

  defp format_csv_cell(nil), do: ""
  defp format_csv_cell(v) when is_binary(v), do: v
  defp format_csv_cell(v) when is_number(v) or is_atom(v), do: to_string(v)
  defp format_csv_cell(v), do: inspect(v)

  defp encode_csv_row(cells, delimiter) do
    Enum.map_join(cells, delimiter, &quote_csv_field(&1, delimiter))
  end

  defp quote_csv_field(field, delimiter) do
    if String.contains?(field, [delimiter, "\"", "\r", "\n"]) do
      "\"" <> String.replace(field, "\"", "\"\"") <> "\""
    else
      field
    end
  end

  # ===========================================================================
  # Private: Format Detection & Encoders for open/save
  # ===========================================================================

  defp detect_format(full_path, opts) do
    case Keyword.fetch(opts, :format) do
      {:ok, fmt} ->
        normalize_format(fmt)

      :error ->
        basename = full_path |> Path.basename() |> String.downcase()
        ext = full_path |> Path.extname() |> String.downcase()

        cond do
          basename in ["os-release", ".env"] -> :kv
          ext == ".json" -> :json
          ext in [".jsonl", ".ndjson"] -> :jsonl
          ext == ".csv" -> :csv
          ext == ".tsv" -> :tsv
          ext == ".toml" -> :toml
          ext in [".env", ".properties", ".ini"] -> :kv
          true -> :raw
        end
    end
  end

  defp normalize_format(fmt) when is_binary(fmt) do
    fmt
    |> String.trim_leading(".")
    |> String.downcase()
    |> case do
      "json" -> :json
      "jsonl" -> :jsonl
      "ndjson" -> :jsonl
      "csv" -> :csv
      "tsv" -> :tsv
      "toml" -> :toml
      "env" -> :kv
      "kv" -> :kv
      "properties" -> :kv
      "ini" -> :kv
      _ -> :raw
    end
  end

  defp normalize_format(fmt) when is_atom(fmt) do
    case fmt do
      :json -> :json
      :jsonl -> :jsonl
      :ndjson -> :jsonl
      :csv -> :csv
      :tsv -> :tsv
      :toml -> :toml
      f when f in [:env, :kv, :properties, :ini] -> :kv
      _ -> :raw
    end
  end

  defp encode_jsonl(data) do
    lines =
      data
      |> Enum.map(fn item -> item |> JSON.encode!() |> IO.iodata_to_binary() end)

    case lines do
      [] -> ""
      _ -> Enum.join(lines, "\n") <> "\n"
    end
  end

  defp encode_env(data) when is_map(data) do
    lines =
      data
      |> Enum.map(fn {k, v} -> {to_string(k), format_env_value(v)} end)
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map(fn {k, v} -> "#{k}=#{v}" end)

    case lines do
      [] -> ""
      _ -> Enum.join(lines, "\n") <> "\n"
    end
  end

  defp encode_env(data) when is_list(data) do
    data |> Map.new() |> encode_env()
  end

  defp format_env_value(nil), do: ""

  defp format_env_value(val) do
    str = if is_binary(val), do: val, else: to_string(val)

    cond do
      str == "" ->
        ""

      needs_env_quotes?(str) ->
        if not String.contains?(str, "\"") do
          "\"#{str}\""
        else
          if not String.contains?(str, "'") do
            "'#{str}'"
          else
            "\"#{String.replace(str, "\"", "\\\"")}\""
          end
        end

      true ->
        str
    end
  end

  defp needs_env_quotes?(str) do
    String.trim(str) != str or String.contains?(str, [" ", "\t", "#", "\"", "'", "\n", "\r"])
  end

  # ===========================================================================
  # Private: System Clipboard
  # ===========================================================================

  defp resolve_path_dirs(opts) do
    case Keyword.fetch(opts, :path) do
      {:ok, dirs} when is_list(dirs) ->
        dirs

      {:ok, bin} when is_binary(bin) ->
        Alchemsh.Context.split_path(bin)

      :error ->
        case System.get_env("PATH") do
          bin when is_binary(bin) -> Alchemsh.Context.split_path(bin)
          _ -> Alchemsh.Context.path(Alchemsh.current())
        end
    end
  end

  defp resolve_wayland_display(opts) do
    case Keyword.fetch(opts, :wayland_display) do
      {:ok, val} -> val
      :error -> System.get_env("WAYLAND_DISPLAY")
    end
  end

  defp find_exe(name, path_dirs) do
    Enum.find_value(path_dirs, fn dir ->
      candidate = Path.join(dir, name)
      if Which.executable?(candidate), do: candidate
    end)
  end

  defp probe_backend(:wayland, path_dirs, wayland_display) do
    if is_binary(wayland_display) and wayland_display != "" do
      with copy when is_binary(copy) <- find_exe("wl-copy", path_dirs),
           paste when is_binary(paste) <- find_exe("wl-paste", path_dirs) do
        %{backend: :wayland, copy: {copy, []}, paste: {paste, ["--no-newline"]}}
      else
        _ -> nil
      end
    else
      nil
    end
  end

  defp probe_backend(:macos, path_dirs, _wayland_display) do
    with copy when is_binary(copy) <- find_exe("pbcopy", path_dirs),
         paste when is_binary(paste) <- find_exe("pbpaste", path_dirs) do
      %{backend: :macos, copy: {copy, []}, paste: {paste, []}}
    else
      _ -> nil
    end
  end

  defp probe_backend(:xclip, path_dirs, _wayland_display) do
    case find_exe("xclip", path_dirs) do
      exe when is_binary(exe) ->
        %{
          backend: :xclip,
          copy: {exe, ["-selection", "clipboard"]},
          paste: {exe, ["-selection", "clipboard", "-o"]}
        }

      _ ->
        nil
    end
  end

  defp probe_backend(:xsel, path_dirs, _wayland_display) do
    case find_exe("xsel", path_dirs) do
      exe when is_binary(exe) ->
        %{
          backend: :xsel,
          copy: {exe, ["--clipboard", "--input"]},
          paste: {exe, ["--clipboard", "--output"]}
        }

      _ ->
        nil
    end
  end

  defp probe_backend(:wayland_fallback, path_dirs, _wayland_display) do
    with copy when is_binary(copy) <- find_exe("wl-copy", path_dirs),
         paste when is_binary(paste) <- find_exe("wl-paste", path_dirs) do
      %{backend: :wayland, copy: {copy, []}, paste: {paste, ["--no-newline"]}}
    else
      _ -> nil
    end
  end

  defp probe_backend(%{copy: {_, _}, paste: {_, _}} = custom, _path_dirs, _wayland_display) do
    Map.put_new(custom, :backend, :custom)
  end

  defp probe_backend(_other, _path_dirs, _wayland_display), do: nil

  defp format_clipboard_data(data) when is_binary(data), do: data
  defp format_clipboard_data(%Result{out: nil}), do: ""
  defp format_clipboard_data(%Result{out: out}) when is_binary(out), do: out
  defp format_clipboard_data([%{} | _] = rows), do: Helpers.table(rows)

  defp format_clipboard_data(map) when is_map(map) and not is_struct(map) do
    map |> JSON.encode!() |> IO.iodata_to_binary()
  end

  defp format_clipboard_data(list) when is_list(list), do: inspect(list)

  defp format_clipboard_data(other) do
    if String.Chars.impl_for(other) do
      to_string(other)
    else
      inspect(other)
    end
  end

  defp pipe_to_clipboard!(exe, args, text, opts) do
    timeout = Keyword.get(opts, :timeout, 5_000)
    tmp_base = Path.join(System.tmp_dir!(), "alchemsh_clip_#{System.unique_integer([:positive, :monotonic])}")
    in_path = tmp_base <> ".in"
    err_path = tmp_base <> ".err"

    try do
      File.write!(in_path, text)
      File.chmod(in_path, 0o600)

      env = [
        {~c"ALCHEMSH_CLIP_IN", String.to_charlist(in_path)},
        {~c"ALCHEMSH_CLIP_ERR", String.to_charlist(err_path)}
      ]

      port =
        Port.open(
          {:spawn_executable, "/bin/sh"},
          [
            :binary,
            :exit_status,
            args: [
              "-c",
              "exec \"$@\" < \"$ALCHEMSH_CLIP_IN\" >/dev/null 2>\"$ALCHEMSH_CLIP_ERR\"",
              "--",
              exe | args
            ],
            env: env
          ]
        )

      case wait_for_port_exit(port, timeout) do
        {:ok, 0} ->
          :ok

        {:ok, status} ->
          err_msg =
            case File.read(err_path) do
              {:ok, msg} -> String.trim(msg)
              _ -> ""
            end

          raise Error,
            message: "clipboard copy failed (exit #{status}): #{err_msg}",
            status: status

        :timeout ->
          try do
            Port.close(port)
          catch
            _, _ -> :ok
          end

          raise Error, message: "clipboard copy timed out after #{timeout}ms"
      end
    after
      File.rm(in_path)
      File.rm(err_path)
    end
  end

  defp wait_for_port_exit(port, timeout) do
    receive do
      {^port, {:data, _chunk}} ->
        wait_for_port_exit(port, timeout)

      {^port, {:exit_status, status}} ->
        {:ok, status}
    after
      timeout ->
        :timeout
    end
  end
end
