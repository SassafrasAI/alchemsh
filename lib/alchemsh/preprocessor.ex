defmodule Alchemsh.Preprocessor do
  @moduledoc """
  Rewrites shell splices inside Elixir source.

  Outside strings, sigils, and comments:

    * `$NAME` and `${NAME}` become `Alchemsh.get_env/1`
    * `$NAME = expr` becomes `Alchemsh.put_env/2`
    * `$(cmd)` and `` `cmd` `` become `Alchemsh.capture/1`
    * `$[cmd]` becomes `Alchemsh.exec/1`

  Command text is copied literally. `$HOME` inside `$(echo $HOME)` is expanded
  by the shell when that command runs, not here.
  """

  def expand(source) when is_binary(source) do
    if String.contains?(source, "$") or String.contains?(source, "`") do
      IO.iodata_to_binary(scan(source, [:code], false, 0, []))
    else
      source
    end
  end

  defp scan(<<>>, _stack, false, _nest, acc), do: Enum.reverse(acc)
  defp scan(<<>>, _stack, true, _nest, acc), do: Enum.reverse([")" | acc])

  defp scan(input, [:code | under] = stack, assign, nest, acc) do
    cond do
      String.starts_with?(input, "}") and interpolating?(under) ->
        scan(drop(input, 1), under, assign, nest, ["}" | acc])

      String.starts_with?(input, "?") ->
        {lit, rest} = take_char_literal(input)
        scan(rest, stack, assign, nest, [lit | acc])

      String.starts_with?(input, "$(") ->
        {cmd, rest} = take_balanced(drop(input, 2), ?(, ?))
        scan(rest, stack, assign, nest, [call("capture", cmd) | acc])

      String.starts_with?(input, "$[") ->
        {cmd, rest} = take_balanced(drop(input, 2), ?[, ?])
        scan(rest, stack, assign, nest, [call("exec", cmd) | acc])

      String.starts_with?(input, "${") ->
        {name, rest} = braced_name(input)
        emit_name(name, rest, stack, assign, nest, acc)

      String.starts_with?(input, "`") ->
        {cmd, rest} = take_until(drop(input, 1), ?`)
        scan(rest, stack, assign, nest, [call("capture", cmd) | acc])

      match?({_, _}, bare_name(input)) ->
        {name, rest} = bare_name(input)
        emit_name(name, rest, stack, assign, nest, acc)

      String.starts_with?(input, "#") ->
        {comment, rest} = take_line(input)
        scan(rest, stack, false, nest, [comment | acc])

      String.starts_with?(input, "\"\"\"") ->
        scan(drop(input, 3), [{:heredoc, ?", true} | stack], assign, nest, ["\"\"\"" | acc])

      String.starts_with?(input, "'''") ->
        scan(drop(input, 3), [{:heredoc, ?', false} | stack], assign, nest, ["'''" | acc])

      String.starts_with?(input, "\"") ->
        scan(drop(input, 1), [{:str, ?", true} | stack], assign, nest, ["\"" | acc])

      String.starts_with?(input, "'") ->
        scan(drop(input, 1), [{:str, ?', false} | stack], assign, nest, ["'" | acc])

      match?({:ok, _, _, _}, open_sigil(input)) ->
        {:ok, head, delim, interp} = open_sigil(input)

        scan(drop(input, byte_size(head)), [{:sigil, delim, interp} | stack], assign, nest, [
          head | acc
        ])

      true ->
        <<ch::utf8, rest::binary>> = input
        {nest, assign, prefix} = bump(ch, nest, assign)
        scan(rest, stack, assign, nest, [<<ch::utf8>>, prefix | acc])
    end
  end

  defp scan(<<"\n", rest::binary>>, [:line | stack], _assign, nest, acc) do
    scan(rest, stack, false, nest, ["\n" | acc])
  end

  defp scan(<<ch::utf8, rest::binary>>, [:line | _] = stack, assign, nest, acc) do
    scan(rest, stack, assign, nest, [<<ch::utf8>> | acc])
  end

  defp scan(input, [{:str, quote, interp} | stack] = full, assign, nest, acc) do
    cond do
      String.starts_with?(input, "\\") and byte_size(input) > 1 ->
        <<_, ch::utf8, rest::binary>> = input
        scan(rest, full, assign, nest, [<<ch::utf8>>, "\\" | acc])

      String.starts_with?(input, <<quote>>) ->
        scan(drop(input, 1), stack, assign, nest, [<<quote>> | acc])

      interp and String.starts_with?(input, "\#{") ->
        scan(drop(input, 2), [:code | full], assign, nest, ["\#{" | acc])

      true ->
        <<ch::utf8, rest::binary>> = input
        scan(rest, full, assign, nest, [<<ch::utf8>> | acc])
    end
  end

  defp scan(input, [{:heredoc, quote, interp} | stack] = full, assign, nest, acc) do
    closer = <<quote, quote, quote>>

    cond do
      String.starts_with?(input, closer) ->
        scan(drop(input, 3), stack, assign, nest, [closer | acc])

      interp and String.starts_with?(input, "\#{") ->
        scan(drop(input, 2), [:code | full], assign, nest, ["\#{" | acc])

      true ->
        <<ch::utf8, rest::binary>> = input
        scan(rest, full, assign, nest, [<<ch::utf8>> | acc])
    end
  end

  defp scan(input, [{:sigil, delim, interp} | stack] = full, assign, nest, acc) do
    cond do
      String.starts_with?(input, <<delim>>) ->
        scan(drop(input, 1), stack, assign, nest, [<<delim>> | acc])

      interp and String.starts_with?(input, "\#{") ->
        scan(drop(input, 2), [:code | full], assign, nest, ["\#{" | acc])

      String.starts_with?(input, "\\") and byte_size(input) > 1 ->
        <<_, ch::utf8, rest::binary>> = input
        scan(rest, full, assign, nest, [<<ch::utf8>>, "\\" | acc])

      true ->
        <<ch::utf8, rest::binary>> = input
        scan(rest, full, assign, nest, [<<ch::utf8>> | acc])
    end
  end

  defp scan(<<ch::utf8, rest::binary>>, stack, assign, nest, acc) do
    scan(rest, stack, assign, nest, [<<ch::utf8>> | acc])
  end

  defp interpolating?([{:str, _, _} | _]), do: true
  defp interpolating?([{:heredoc, _, _} | _]), do: true
  defp interpolating?([{:sigil, _, _} | _]), do: true
  defp interpolating?(_), do: false

  defp emit_name(name, rest, stack, assign, nest, acc) do
    if name != "" and nest == 0 and assign?(rest) do
      rest = drop_assign(rest)
      scan(rest, stack, true, nest, [["Alchemsh.put_env(", inspect(name), ", "] | acc])
    else
      scan(rest, stack, assign, nest, [["Alchemsh.get_env(", inspect(name), ")"] | acc])
    end
  end

  defp bump(ch, nest, assign) do
    nest =
      case ch do
        c when c in [?(, ?[, ?{] -> nest + 1
        c when c in [?), ?], ?}] -> max(nest - 1, 0)
        _ -> nest
      end

    if assign and nest == 0 and ch in [?\n, ?;] do
      {nest, false, ")"}
    else
      {nest, assign, []}
    end
  end

  defp bare_name(<<"$", rest::binary>>) do
    case take_ident(rest) do
      {"", _} -> :no
      {name, rest} -> {name, rest}
    end
  end

  defp bare_name(_), do: :no

  defp braced_name(<<"${", rest::binary>>) do
    {name, rest} = take_ident(rest)
    rest = if String.starts_with?(rest, "}"), do: drop(rest, 1), else: rest
    {name, rest}
  end

  defp take_ident(bin), do: take_ident(bin, [])

  defp take_ident(<<ch, rest::binary>>, acc)
       when ch in ?A..?Z or ch in ?a..?z or ch in ?0..?9 or ch == ?_ do
    take_ident(rest, [ch | acc])
  end

  defp take_ident(rest, acc), do: {IO.iodata_to_binary(Enum.reverse(acc)), rest}

  defp assign?(rest) do
    rest = String.trim_leading(rest)
    String.starts_with?(rest, "=") and not String.starts_with?(rest, "==")
  end

  defp drop_assign(rest) do
    "=" <> rest = String.trim_leading(rest)
    rest
  end

  defp take_line(input) do
    case :binary.match(input, "\n") do
      :nomatch -> {input, ""}
      {pos, _} -> {binary_part(input, 0, pos), binary_part(input, pos, byte_size(input) - pos)}
    end
  end

  defp take_char_literal(<<"?", "\\", ch::utf8, rest::binary>>), do: {<<"?\\", ch::utf8>>, rest}
  defp take_char_literal(<<"?", ch::utf8, rest::binary>>), do: {<<"?", ch::utf8>>, rest}
  defp take_char_literal(other), do: {"?", drop(other, 1)}

  defp call(fun, cmd), do: ["Alchemsh.", fun, "(", inspect(cmd), ")"]

  defp drop(bin, n), do: binary_part(bin, n, byte_size(bin) - n)

  defp take_until(input, stop), do: take_until(input, stop, false, [])

  defp take_until(<<>>, _stop, _esc, acc), do: {IO.iodata_to_binary(Enum.reverse(acc)), ""}

  defp take_until(<<"\\", ch::utf8, rest::binary>>, stop, false, acc) do
    take_until(rest, stop, false, [<<ch::utf8>>, "\\" | acc])
  end

  defp take_until(<<ch, rest::binary>>, stop, false, acc) when ch == stop do
    {IO.iodata_to_binary(Enum.reverse(acc)), rest}
  end

  defp take_until(<<ch::utf8, rest::binary>>, stop, false, acc) do
    take_until(rest, stop, false, [<<ch::utf8>> | acc])
  end

  defp take_balanced(input, open, close),
    do: take_balanced(input, open, close, 1, :code, false, [])

  defp take_balanced(<<>>, _o, _c, _d, _m, _e, acc),
    do: {IO.iodata_to_binary(Enum.reverse(acc)), ""}

  defp take_balanced(<<ch::utf8, rest::binary>>, open, close, depth, mode, true, acc) do
    take_balanced(rest, open, close, depth, mode, false, [<<ch::utf8>> | acc])
  end

  defp take_balanced(<<"\\", rest::binary>>, open, close, depth, mode, false, acc)
       when mode != ?' do
    take_balanced(rest, open, close, depth, mode, true, ["\\" | acc])
  end

  defp take_balanced(<<ch, rest::binary>>, open, close, depth, :code, false, acc)
       when ch == close do
    if depth == 1 do
      {IO.iodata_to_binary(Enum.reverse(acc)), rest}
    else
      take_balanced(rest, open, close, depth - 1, :code, false, [<<ch>> | acc])
    end
  end

  defp take_balanced(<<ch, rest::binary>>, open, close, depth, :code, false, acc)
       when ch == open do
    take_balanced(rest, open, close, depth + 1, :code, false, [<<ch>> | acc])
  end

  defp take_balanced(<<ch, rest::binary>>, open, close, depth, :code, false, acc)
       when ch in [?', ?"] do
    take_balanced(rest, open, close, depth, ch, false, [<<ch>> | acc])
  end

  defp take_balanced(<<ch, rest::binary>>, open, close, depth, mode, false, acc)
       when mode in [?', ?"] and ch == mode do
    take_balanced(rest, open, close, depth, :code, false, [<<ch>> | acc])
  end

  defp take_balanced(<<ch::utf8, rest::binary>>, open, close, depth, mode, false, acc) do
    take_balanced(rest, open, close, depth, mode, false, [<<ch::utf8>> | acc])
  end

  defp open_sigil(<<"~", rest::binary>> = input) do
    {name, after_name} = take_sigil_name(rest)

    case after_name do
      <<delim, _::binary>> when name != "" ->
        head_len = byte_size(input) - byte_size(after_name) + 1
        {:ok, binary_part(input, 0, head_len), pair(delim), name == String.downcase(name)}

      _ ->
        :no
    end
  end

  defp open_sigil(_), do: :no

  defp take_sigil_name(bin), do: take_sigil_name(bin, [])

  defp take_sigil_name(<<ch, rest::binary>>, acc) when ch in ?A..?Z or ch in ?a..?z do
    take_sigil_name(rest, [ch | acc])
  end

  defp take_sigil_name(rest, acc), do: {IO.iodata_to_binary(Enum.reverse(acc)), rest}

  defp pair(?(), do: ?)
  defp pair(?[), do: ?]
  defp pair(?{), do: ?}
  defp pair(?<), do: ?>
  defp pair(ch), do: ch
end
