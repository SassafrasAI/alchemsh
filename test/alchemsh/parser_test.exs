defmodule Alchemsh.ParserTest do
  use ExUnit.Case, async: true

  alias Alchemsh.Parser
  alias Alchemsh.Parser.{Command, ElixirStage}
  alias Alchemsh.Text

  test "splits && and || in order and leaves |> alone" do
    assert {:ok, [{:then, "echo a"}, {:and, "echo b"}, {:or, "echo c"}]} =
             Text.split_and_or("echo a && echo b || echo c")

    assert {:ok, ["echo a", "echo b"]} = Text.split_pipes("echo a | echo b")
    assert {:ok, ["echo a || echo b"]} = Text.split_pipes("echo a || echo b")
    assert {:ok, ["echo hi |> String.trim()"]} = Text.split_pipes("echo hi |> String.trim()")
    assert {"echo hi ", " String.trim()"} = Text.split_elixir_pipe("echo hi |> String.trim()")
  end

  test "parses pipelines, redirects, quotes, and background" do
    assert {:ok, %{background: true, seqs: [{:then, pipeline}]}} = Parser.parse("echo hi &")
    assert [%Command{words: words}] = pipeline.stages
    assert length(words) == 2

    assert {:ok, %{seqs: [{:then, pipeline}]}} = Parser.parse("echo hi | tr a-z A-Z")
    assert length(pipeline.stages) == 2

    assert {:ok, %{seqs: [{:then, pipeline}]}} = Parser.parse("echo hi > out.txt")
    assert [%Command{redirects: [{:out, _}]}] = pipeline.stages

    assert {:ok, %{seqs: [{:then, pipeline}]}} = Parser.parse("echo hi | String.upcase(input)")
    assert [%Command{}, %ElixirStage{source: "String.upcase(input)"}] = pipeline.stages

    assert {:ok, %{seqs: [{:then, pipeline}]}} = Parser.parse(~s/echo "hello world"/)
    assert [%Command{words: [_echo, word]}] = pipeline.stages
    assert word.parts == [{:dquote, "hello world"}]
  end

  test "keeps escaped dollars inside double quotes for later expansion" do
    assert {:ok, %{seqs: [{:then, pipeline}]}} = Parser.parse(~s/echo "\\$HOME"/)
    assert [%Command{words: [_echo, word]}] = pipeline.stages
    assert [{:dquote, "\\$HOME"}] = word.parts
  end

  test "leading assignments stay on the command" do
    assert {:ok, %{seqs: [{:then, pipeline}]}} = Parser.parse("FOO=bar echo hi")
    assert [%Command{assigns: [{"FOO", _}], words: words}] = pipeline.stages
    assert length(words) == 2

    assert {:ok, %{seqs: [{:then, pipeline}]}} = Parser.parse(~s/FOO="hello world" echo hi/)
    assert [%Command{assigns: [{"FOO", _}], words: words}] = pipeline.stages
    assert length(words) == 2
  end

  test "supports semicolons, unquoted substitutions, mid-word #, and quoted &" do
    assert {:ok, [{:then, "echo a"}, {:then, "echo b"}]} = Text.split_and_or("echo a; echo b")

    assert {:ok, %{background: false}} = Parser.parse(~s/echo "a &"/)

    assert {:ok, %{seqs: [{:then, %{stages: [%Command{words: words}]}}]}} =
             Parser.parse("echo $(echo hi)")

    assert length(words) == 2

    assert {:ok, %{seqs: [{:then, %{stages: [%Command{words: words}]}}]}} =
             Parser.parse("echo \#{1 + 2}")

    assert length(words) == 2

    assert {:ok, %{seqs: [{:then, %{stages: [%Command{words: words}]}}]}} =
             Parser.parse("echo foo#bar")

    assert length(words) == 2

    assert :closed = Text.balance(~s/echo "$(echo "hi")"/)

    assert {:ok, [{:then, "ls | lines |> Enum.map(fn x -> y = x; y && true end)"}]} =
             Text.split_and_or("ls | lines |> Enum.map(fn x -> y = x; y && true end)")

    assert {:ok, ["ls", "lines |> Enum.filter(&Regex.match?(~r/a|b/, &1))"]} =
             Text.split_pipes("ls | lines |> Enum.filter(&Regex.match?(~r/a|b/, &1))")
  end
end
