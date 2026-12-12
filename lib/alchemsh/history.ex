defmodule Alchemsh.History do
  @moduledoc false

  @max_entries 2_000

  def max_entries, do: @max_entries

  def path(ctx) do
    Path.join(Alchemsh.Which.home(ctx), ".alchemsh_history")
  end

  def load(ctx) do
    case File.read(path(ctx)) do
      {:ok, text} ->
        lines =
          text
          |> String.split("\n")
          |> Enum.reject(&(&1 == ""))
          |> Enum.take(-@max_entries)
          |> Enum.map(&unescape/1)

        %{ctx | history: lines}

      _ ->
        ctx
    end
  end

  def append(ctx, line) when is_binary(line) do
    File.mkdir_p(Path.dirname(path(ctx)))
    File.write(path(ctx), escape(line) <> "\n", [:append])
    ctx
  rescue
    _ -> ctx
  end

  def escape(line) do
    line
    |> String.replace("\\", "\\\\")
    |> String.replace("\n", "\\n")
  end

  def unescape(line) do
    do_unescape(line, [])
  end

  defp do_unescape(<<>>, acc), do: IO.iodata_to_binary(Enum.reverse(acc))
  defp do_unescape(<<"\\n", rest::binary>>, acc), do: do_unescape(rest, ["\n" | acc])
  defp do_unescape(<<"\\\\", rest::binary>>, acc), do: do_unescape(rest, ["\\" | acc])
  defp do_unescape(<<ch::utf8, rest::binary>>, acc), do: do_unescape(rest, [<<ch::utf8>> | acc])
end
