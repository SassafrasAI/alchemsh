defmodule Alchemsh.Highlight do
  @moduledoc """
  Fast ANSI syntax highlighter for the interactive line editor.

  Preserves exact character text (only inserting ANSI SGR escape sequences)
  so visual cursor geometry matches the plain buffer length.
  """

  alias Alchemsh.Classifier
  alias Alchemsh.Which

  @elixir_keywords MapSet.new(~w(
    def defp defmodule defstruct defimpl defprotocol defmacro defmacrop
    fn do end case cond if unless with for quote unquote receive try rescue
    catch after import alias require use raise throw and or not in when true false nil
  ))

  @reset IO.ANSI.reset()
  @green IO.ANSI.green()
  @red IO.ANSI.red()
  @yellow IO.ANSI.yellow()
  @cyan IO.ANSI.cyan()
  @magenta IO.ANSI.magenta()
  @blue IO.ANSI.blue()
  @faint IO.ANSI.faint()

  @doc """
  Classify and highlight `buffer`. Returns `{mode, highlighted_binary}` where
  `mode` is `:empty`, `:elixir`, or `:shell`.
  """
  def highlight("", _ctx), do: {:empty, ""}

  def highlight(buffer, ctx) when is_binary(buffer) do
    mode =
      case Classifier.classify(buffer, ctx) do
        :empty -> :empty
        :elixir -> :elixir
        {:continue, :elixir} -> :elixir
        :shell -> :shell
        {:continue, :shell} -> :shell
        {:error, _} -> :elixir
      end

    highlighted =
      case mode do
        :shell -> highlight_shell(buffer, ctx)
        :elixir -> highlight_elixir(buffer)
        :empty -> buffer
      end

    {mode, highlighted}
  end

  defp highlight_shell(buffer, ctx) do
    scan_shell(buffer, true, ctx, []) |> IO.iodata_to_binary()
  end

  defp scan_shell(<<>>, _cmd_pos, _ctx, acc), do: Enum.reverse(acc)

  defp scan_shell(<<ch, rest::binary>>, cmd_pos, ctx, acc) when ch in [?\s, ?\t, ?\n] do
    scan_shell(rest, cmd_pos, ctx, [<<ch>> | acc])
  end

  defp scan_shell(<<"#", rest::binary>> = bin, cmd_pos, ctx, acc) do
    if String.starts_with?(bin, "\#{") do
      {group, tail} = take_balanced(rest, ?{, ?}, 0, [])
      token = @cyan <> "#" <> group <> @reset
      scan_shell(tail, false, ctx, [token | acc])
    else
      {comment, tail} = take_until_nl(bin)
      scan_shell(tail, cmd_pos, ctx, [@faint <> comment <> @reset | acc])
    end
  end

  defp scan_shell(<<"'", _::binary>> = bin, _cmd_pos, ctx, acc) do
    {str, tail} = take_quoted(bin, ?')
    scan_shell(tail, false, ctx, [@yellow <> str <> @reset | acc])
  end

  defp scan_shell(<<"\"", _::binary>> = bin, _cmd_pos, ctx, acc) do
    {str, tail} = take_quoted(bin, ?")
    scan_shell(tail, false, ctx, [@yellow <> str <> @reset | acc])
  end

  defp scan_shell(<<"|>", rest::binary>>, _cmd_pos, _ctx, acc) do
    # Everything after `|>` is Elixir
    Enum.reverse([highlight_elixir(rest), @magenta <> "|>" <> @reset | acc])
  end

  defp scan_shell(<<op::binary-size(2), rest::binary>>, _cmd_pos, ctx, acc)
       when op in ["&&", "||"] do
    scan_shell(rest, true, ctx, [@magenta <> op <> @reset | acc])
  end

  defp scan_shell(<<"|", rest::binary>>, _cmd_pos, ctx, acc) do
    if Alchemsh.Parser.elixir_stage?(rest) do
      Enum.reverse([highlight_elixir(rest), @magenta <> "|" <> @reset | acc])
    else
      scan_shell(rest, true, ctx, [@magenta <> "|" <> @reset | acc])
    end
  end

  defp scan_shell(<<";", rest::binary>>, _cmd_pos, ctx, acc) do
    scan_shell(rest, true, ctx, [@magenta <> ";" <> @reset | acc])
  end

  defp scan_shell(<<redir::binary-size(4), rest::binary>>, _cmd_pos, ctx, acc)
       when redir in ["2>&1", "1>&2"] do
    scan_shell(rest, false, ctx, [@magenta <> redir <> @reset | acc])
  end

  defp scan_shell(<<redir::binary-size(3), rest::binary>>, _cmd_pos, ctx, acc)
       when redir in ["&>>", "2>>", ">&2"] do
    scan_shell(rest, false, ctx, [@magenta <> redir <> @reset | acc])
  end

  defp scan_shell(<<redir::binary-size(2), rest::binary>>, _cmd_pos, ctx, acc)
       when redir in [">>", "2>", "&>"] do
    scan_shell(rest, false, ctx, [@magenta <> redir <> @reset | acc])
  end

  defp scan_shell(<<redir, rest::binary>>, _cmd_pos, ctx, acc) when redir in [?>, ?<] do
    scan_shell(rest, false, ctx, [@magenta <> <<redir>> <> @reset | acc])
  end

  defp scan_shell(<<"$(", rest::binary>>, _cmd_pos, ctx, acc) do
    {group, tail} = take_balanced(rest, ?(, ?), 1, ["$("])
    scan_shell(tail, false, ctx, [@cyan <> group <> @reset | acc])
  end

  defp scan_shell(<<"@{", rest::binary>>, _cmd_pos, ctx, acc) do
    {group, tail} = take_balanced(rest, ?{, ?}, 1, ["@{"])
    scan_shell(tail, false, ctx, [@cyan <> group <> @reset | acc])
  end

  defp scan_shell(<<"$", _::binary>> = bin, _cmd_pos, ctx, acc) do
    {word, tail} = take_shell_word(bin, [])
    scan_shell(tail, false, ctx, [@cyan <> word <> @reset | acc])
  end

  defp scan_shell(bin, cmd_pos, ctx, acc) do
    {word, tail} = take_shell_word(bin, [])

    cond do
      cmd_pos and Alchemsh.Text.assignment?(word) ->
        scan_shell(tail, true, ctx, [@cyan <> word <> @reset | acc])

      cmd_pos ->
        valid =
          word in ["input", "lines", "stream"] or
            Which.builtin?(word) or Map.has_key?(ctx.aliases, word) or
            Map.has_key?(ctx.abbrevs, word) or Which.find(word, ctx) != nil or
            (ctx.config.auto_cd and Which.directory?(word, ctx))

        color = if valid, do: @green, else: @red
        scan_shell(tail, false, ctx, [color <> word <> @reset | acc])

      String.starts_with?(word, "-") ->
        scan_shell(tail, false, ctx, [@cyan <> word <> @reset | acc])

      true ->
        scan_shell(tail, false, ctx, [word | acc])
    end
  end

  defp highlight_elixir(buffer) do
    scan_elixir(buffer, []) |> IO.iodata_to_binary()
  end

  defp scan_elixir(<<>>, acc), do: Enum.reverse(acc)

  defp scan_elixir(<<"#", _::binary>> = bin, acc) do
    {comment, tail} = take_until_nl(bin)
    scan_elixir(tail, [@faint <> comment <> @reset | acc])
  end

  defp scan_elixir(<<"\"", _::binary>> = bin, acc) do
    {str, tail} = take_quoted(bin, ?")
    scan_elixir(tail, [@yellow <> str <> @reset | acc])
  end

  defp scan_elixir(<<"'", _::binary>> = bin, acc) do
    {str, tail} = take_quoted(bin, ?')
    scan_elixir(tail, [@yellow <> str <> @reset | acc])
  end

  defp scan_elixir(<<"|>", rest::binary>>, acc) do
    scan_elixir(rest, [@magenta <> "|>" <> @reset | acc])
  end

  defp scan_elixir(<<"$(", rest::binary>>, acc) do
    {group, tail} = take_balanced(rest, ?(, ?), 1, ["$("])
    scan_elixir(tail, [@cyan <> group <> @reset | acc])
  end

  defp scan_elixir(<<"$[", rest::binary>>, acc) do
    {group, tail} = take_balanced(rest, ?[, ?], 1, ["$["])
    scan_elixir(tail, [@cyan <> group <> @reset | acc])
  end

  defp scan_elixir(<<"$", rest::binary>>, acc) do
    {ident, tail} = take_ident(rest, [])

    if ident == "" do
      scan_elixir(rest, ["$" | acc])
    else
      scan_elixir(tail, [@cyan <> "$" <> ident <> @reset | acc])
    end
  end

  defp scan_elixir(<<":", ch, _::binary>> = bin, acc)
       when ch in ?a..?z or ch in ?A..?Z or ch == ?_ do
    <<":", rest::binary>> = bin
    {ident, tail} = take_ident(rest, [])
    scan_elixir(tail, [@cyan <> ":" <> ident <> @reset | acc])
  end

  defp scan_elixir(<<ch, _::binary>> = bin, acc) when ch in ?A..?Z do
    {ident, tail} = take_ident(bin, [])
    scan_elixir(tail, [@blue <> ident <> @reset | acc])
  end

  defp scan_elixir(<<ch, _::binary>> = bin, acc) when ch in ?a..?z or ch == ?_ do
    {ident, tail} = take_ident(bin, [])

    if MapSet.member?(@elixir_keywords, ident) do
      scan_elixir(tail, [@magenta <> ident <> @reset | acc])
    else
      scan_elixir(tail, [ident | acc])
    end
  end

  defp scan_elixir(<<ch::utf8, rest::binary>>, acc) do
    scan_elixir(rest, [<<ch::utf8>> | acc])
  end

  defp take_shell_word(<<>>, acc), do: {IO.iodata_to_binary(Enum.reverse(acc)), ""}

  defp take_shell_word(<<ch, _::binary>> = bin, acc)
       when ch in [?\s, ?\t, ?\n, ?|, ?;, ?&, ?>, ?<, ?', ?"] do
    {IO.iodata_to_binary(Enum.reverse(acc)), bin}
  end

  defp take_shell_word(<<ch::utf8, rest::binary>>, acc) do
    take_shell_word(rest, [<<ch::utf8>> | acc])
  end

  defp take_ident(<<ch, rest::binary>>, acc)
       when ch in ?a..?z or ch in ?A..?Z or ch in ?0..?9 or ch in [?_, ??, ?!] do
    take_ident(rest, [ch | acc])
  end

  defp take_ident(rest, acc), do: {IO.iodata_to_binary(Enum.reverse(acc)), rest}

  defp take_until_nl(bin) do
    case :binary.match(bin, "\n") do
      :nomatch -> {bin, ""}
      {pos, _} -> {binary_part(bin, 0, pos), binary_part(bin, pos, byte_size(bin) - pos)}
    end
  end

  defp take_quoted(<<q, rest::binary>>, q), do: do_take_quoted(rest, q, false, [<<q>>])

  defp do_take_quoted(<<>>, _q, _esc, acc), do: {IO.iodata_to_binary(Enum.reverse(acc)), ""}

  defp do_take_quoted(<<ch::utf8, rest::binary>>, q, true, acc) do
    do_take_quoted(rest, q, false, [<<ch::utf8>> | acc])
  end

  defp do_take_quoted(<<"\\", rest::binary>>, ?", false, acc) do
    do_take_quoted(rest, ?", true, ["\\" | acc])
  end

  defp do_take_quoted(<<ch, rest::binary>>, q, false, acc) when ch == q do
    {IO.iodata_to_binary(Enum.reverse([<<ch>> | acc])), rest}
  end

  defp do_take_quoted(<<ch::utf8, rest::binary>>, q, false, acc) do
    do_take_quoted(rest, q, false, [<<ch::utf8>> | acc])
  end

  defp take_balanced(<<>>, _open, _close, _depth, acc),
    do: {IO.iodata_to_binary(Enum.reverse(acc)), ""}

  defp take_balanced(<<ch, rest::binary>>, open, close, depth, acc) when ch == open do
    take_balanced(rest, open, close, depth + 1, [<<ch>> | acc])
  end

  defp take_balanced(<<ch, rest::binary>>, open, close, depth, acc) when ch == close do
    if depth <= 1 do
      {IO.iodata_to_binary(Enum.reverse([<<ch>> | acc])), rest}
    else
      take_balanced(rest, open, close, depth - 1, [<<ch>> | acc])
    end
  end

  defp take_balanced(<<ch::utf8, rest::binary>>, open, close, depth, acc) do
    take_balanced(rest, open, close, depth, [<<ch::utf8>> | acc])
  end
end
