defmodule Alchemsh.Keys do
  @moduledoc """
  Decode terminal bytes into editor actions.

  Incomplete escape sequences and truncated multi-byte UTF-8 sequences return
  `:more` so the caller can wait for the remaining bytes. Complete unknown
  escape sequences (such as focus events or mouse reports) are consumed as
  `:ignore` so the line editor can never jam.
  """

  def decode_all(bin) when is_binary(bin), do: decode_all(bin, [])

  defp decode_all("", acc), do: {coalesce(Enum.reverse(acc)), ""}

  defp decode_all(bin, acc) do
    case decode(bin) do
      {:ok, action, rest} -> decode_all(rest, [action | acc])
      :more -> {coalesce(Enum.reverse(acc)), bin}
    end
  end

  defp coalesce([]), do: []
  defp coalesce([{:insert, a}, {:insert, b} | rest]), do: coalesce([{:insert, a <> b} | rest])
  defp coalesce([head | rest]), do: [head | coalesce(rest)]

  def decode(""), do: :more
  def decode(<<"\r\n", rest::binary>>), do: {:ok, :enter, rest}
  def decode(<<"\n", rest::binary>>), do: {:ok, :enter, rest}
  def decode(<<"\r", rest::binary>>), do: {:ok, :enter, rest}

  # CSI sequences: ESC [ <params> <intermediates> <final 0x40..0x7E>
  def decode(<<"\e[", rest::binary>>), do: decode_csi(rest)

  # SS3 sequences: ESC O <byte>
  def decode(<<"\eO">>), do: :more
  def decode(<<"\eOA", rest::binary>>), do: {:ok, :up, rest}
  def decode(<<"\eOB", rest::binary>>), do: {:ok, :down, rest}
  def decode(<<"\eOC", rest::binary>>), do: {:ok, :right, rest}
  def decode(<<"\eOD", rest::binary>>), do: {:ok, :left, rest}
  def decode(<<"\eOH", rest::binary>>), do: {:ok, :home, rest}
  def decode(<<"\eOF", rest::binary>>), do: {:ok, :end, rest}
  def decode(<<"\eO", _ch, rest::binary>>), do: {:ok, :ignore, rest}

  # Alt/Meta sequences: ESC <key>
  def decode(<<"\e">>), do: :more
  def decode(<<"\e\r\n", rest::binary>>), do: {:ok, :newline, rest}
  def decode(<<"\e\r", rest::binary>>), do: {:ok, :newline, rest}
  def decode(<<"\e\n", rest::binary>>), do: {:ok, :newline, rest}
  def decode(<<"\eb", rest::binary>>), do: {:ok, :word_left, rest}
  def decode(<<"\eB", rest::binary>>), do: {:ok, :word_left, rest}
  def decode(<<"\ec", rest::binary>>), do: {:ok, :dir_picker, rest}
  def decode(<<"\eC", rest::binary>>), do: {:ok, :dir_picker, rest}
  def decode(<<"\ef", rest::binary>>), do: {:ok, :word_right, rest}
  def decode(<<"\eF", rest::binary>>), do: {:ok, :word_right, rest}
  def decode(<<"\ed", rest::binary>>), do: {:ok, :kill_word_forward, rest}
  def decode(<<"\eD", rest::binary>>), do: {:ok, :kill_word_forward, rest}
  def decode(<<"\e", 127, rest::binary>>), do: {:ok, :kill_word, rest}
  def decode(<<"\e", 8, rest::binary>>), do: {:ok, :kill_word, rest}
  def decode(<<"\e\e", rest::binary>>), do: {:ok, :escape, rest}
  def decode(<<"\e", _ch, rest::binary>>), do: {:ok, :ignore, rest}

  # Control keys
  def decode(<<1, rest::binary>>), do: {:ok, :home, rest}
  def decode(<<2, rest::binary>>), do: {:ok, :left, rest}
  def decode(<<3, rest::binary>>), do: {:ok, :interrupt, rest}
  def decode(<<4, rest::binary>>), do: {:ok, :eof, rest}
  def decode(<<5, rest::binary>>), do: {:ok, :end, rest}
  def decode(<<6, rest::binary>>), do: {:ok, :right, rest}
  def decode(<<7, rest::binary>>), do: {:ok, :cancel, rest}
  def decode(<<8, rest::binary>>), do: {:ok, :backspace, rest}
  def decode(<<9, rest::binary>>), do: {:ok, :tab, rest}
  def decode(<<11, rest::binary>>), do: {:ok, :kill_end, rest}
  def decode(<<12, rest::binary>>), do: {:ok, :clear, rest}
  def decode(<<14, rest::binary>>), do: {:ok, :down, rest}
  def decode(<<15, rest::binary>>), do: {:ok, :toggle_filter, rest}
  def decode(<<16, rest::binary>>), do: {:ok, :up, rest}
  def decode(<<18, rest::binary>>), do: {:ok, :search, rest}
  def decode(<<20, rest::binary>>), do: {:ok, :transpose, rest}
  def decode(<<21, rest::binary>>), do: {:ok, :kill_start, rest}
  def decode(<<23, rest::binary>>), do: {:ok, :kill_word, rest}
  def decode(<<127, rest::binary>>), do: {:ok, :backspace, rest}

  # Printable UTF-8 characters
  def decode(<<ch::utf8, rest::binary>>) when ch >= 32,
    do: {:ok, {:insert, <<ch::utf8>>}, rest}

  # Incomplete multi-byte UTF-8 lead bytes
  def decode(<<first, _::binary>> = bin) when first >= 0xC2 and first <= 0xF4 do
    needed =
      cond do
        first < 0xE0 -> 2
        first < 0xF0 -> 3
        true -> 4
      end

    if byte_size(bin) < needed do
      :more
    else
      <<_bad, rest::binary>> = bin
      {:ok, :ignore, rest}
    end
  end

  def decode(<<_ch, rest::binary>>), do: {:ok, :ignore, rest}

  defp decode_csi(bin), do: scan_csi(bin, 0)

  defp scan_csi(bin, idx) when idx >= byte_size(bin) do
    if idx >= 32, do: {:ok, :ignore, ""}, else: :more
  end

  defp scan_csi(bin, idx) do
    byte = :binary.at(bin, idx)

    cond do
      byte >= 0x40 and byte <= 0x7E ->
        seq = binary_part(bin, 0, idx + 1)
        rest = binary_part(bin, idx + 1, byte_size(bin) - idx - 1)
        {:ok, map_csi(seq), rest}

      idx >= 31 ->
        rest = binary_part(bin, idx + 1, byte_size(bin) - idx - 1)
        {:ok, :ignore, rest}

      true ->
        scan_csi(bin, idx + 1)
    end
  end

  defp map_csi("A"), do: :up
  defp map_csi("B"), do: :down
  defp map_csi("C"), do: :right
  defp map_csi("D"), do: :left
  defp map_csi("H"), do: :home
  defp map_csi("F"), do: :end
  defp map_csi("1~"), do: :home
  defp map_csi("4~"), do: :end
  defp map_csi("7~"), do: :home
  defp map_csi("8~"), do: :end
  defp map_csi("3~"), do: :delete
  defp map_csi("1;5C"), do: :word_right
  defp map_csi("1;3C"), do: :word_right
  defp map_csi("5C"), do: :word_right
  defp map_csi("1;5D"), do: :word_left
  defp map_csi("1;3D"), do: :word_left
  defp map_csi("5D"), do: :word_left
  defp map_csi("3;5~"), do: :kill_word_forward
  defp map_csi("13;2u"), do: :newline
  defp map_csi("13;3u"), do: :newline
  defp map_csi("200~"), do: :paste_start
  defp map_csi("201~"), do: :paste_end
  defp map_csi("Z"), do: :shift_tab

  defp map_csi(seq) do
    cond do
      # Kitty keyboard protocol / CSI-u: `<codepoint>;<mod>u` or `<codepoint>u`
      match = Regex.run(~r/^(\d+)(?:;(\d+))?u$/, seq) ->
        [_, code_s | rest] = match
        code = String.to_integer(code_s)
        mod = case rest, do: ([m] -> String.to_integer(m); _ -> 1)
        map_modified_key(code, mod)

      # xterm modifyOtherKeys: `27;<mod>;<codepoint>~`
      match = Regex.run(~r/^27;(\d+);(\d+)~$/, seq) ->
        [_, mod_s, code_s] = match
        map_modified_key(String.to_integer(code_s), String.to_integer(mod_s))

      true ->
        :ignore
    end
  end

  defp map_modified_key(code, mod) do
    bits = max(mod - 1, 0)
    ctrl? = Bitwise.band(bits, 4) != 0
    alt? = Bitwise.band(bits, 2) != 0
    shift? = Bitwise.band(bits, 1) != 0

    cond do
      ctrl? and not alt? ->
        map_ctrl_code(code)

      alt? and not ctrl? ->
        map_alt_code(code)

      code == 13 and shift? ->
        :newline

      code == 13 ->
        :enter

      code == 27 ->
        :escape

      code == 9 and shift? ->
        :shift_tab

      code == 9 ->
        :tab

      code in [8, 127] ->
        :backspace

      code >= 32 and code <= 0x10FFFF and not ctrl? and not alt? ->
        {:insert, <<code::utf8>>}

      true ->
        :ignore
    end
  end

  defp map_ctrl_code(c) when c in [?a, ?A], do: :home
  defp map_ctrl_code(c) when c in [?b, ?B], do: :left
  defp map_ctrl_code(c) when c in [?c, ?C], do: :interrupt
  defp map_ctrl_code(c) when c in [?d, ?D], do: :eof
  defp map_ctrl_code(c) when c in [?e, ?E], do: :end
  defp map_ctrl_code(c) when c in [?f, ?F], do: :right
  defp map_ctrl_code(c) when c in [?g, ?G], do: :cancel
  defp map_ctrl_code(c) when c in [?h, ?H], do: :backspace
  defp map_ctrl_code(c) when c in [?k, ?K], do: :kill_end
  defp map_ctrl_code(c) when c in [?l, ?L], do: :clear
  defp map_ctrl_code(c) when c in [?n, ?N], do: :down
  defp map_ctrl_code(c) when c in [?o, ?O], do: :toggle_filter
  defp map_ctrl_code(c) when c in [?p, ?P], do: :up
  defp map_ctrl_code(c) when c in [?r, ?R], do: :search
  defp map_ctrl_code(c) when c in [?t, ?T], do: :transpose
  defp map_ctrl_code(c) when c in [?u, ?U], do: :kill_start
  defp map_ctrl_code(c) when c in [?w, ?W], do: :kill_word
  defp map_ctrl_code(_), do: :ignore

  defp map_alt_code(c) when c in [?b, ?B], do: :word_left
  defp map_alt_code(c) when c in [?c, ?C], do: :dir_picker
  defp map_alt_code(c) when c in [?f, ?F], do: :word_right
  defp map_alt_code(c) when c in [?d, ?D], do: :kill_word_forward
  defp map_alt_code(c) when c in [8, 127], do: :kill_word
  defp map_alt_code(13), do: :newline
  defp map_alt_code(_), do: :ignore
end
