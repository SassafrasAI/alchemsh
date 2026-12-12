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
  defp map_csi("200~"), do: :paste_start
  defp map_csi("201~"), do: :paste_end
  defp map_csi("Z"), do: :shift_tab
  defp map_csi(_), do: :ignore
end
