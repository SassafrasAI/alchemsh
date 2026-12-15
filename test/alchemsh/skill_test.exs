defmodule Alchemsh.SkillTest do
  @moduledoc """
  Keeps skills/alchemsh/SKILL.md honest: an agent skill that names helpers or
  builtins that do not exist teaches agents to write broken commands.
  """
  use ExUnit.Case, async: false

  @skill_dir Path.expand("../../skills/alchemsh", __DIR__)
  @skill Path.join(@skill_dir, "SKILL.md")

  setup_all do
    {:ok, text: File.read!(@skill)}
  end

  test "has skill frontmatter and plain ASCII only", %{text: text} do
    assert [_, front] = Regex.run(~r/\A---\n(.*?)\n---\n/s, text)
    assert front =~ ~r/^name: alchemsh$/m
    assert front =~ ~r/^description: /m
    assert String.match?(text, ~r/\A[\x09\x0A\x20-\x7E]*\z/),
           "SKILL.md must be plain ASCII (see AGENTS.md)"
  end

  test "every reference resolves to a file in the repo" do
    refs = Path.wildcard(Path.join([@skill_dir, "references", "*.md"]))
    assert length(refs) >= 4
    for ref <- refs, do: assert(File.regular?(ref), "dangling reference: #{ref}")
  end

  test "every helper call it names is auto-imported", %{text: text} do
    imported =
      [Alchemsh.Helpers, Alchemsh.Sigils]
      |> Enum.flat_map(& &1.__info__(:functions))
      |> Enum.map(fn {name, _arity} -> Atom.to_string(name) end)
      |> MapSet.new()

    # names inside `code spans` written as calls, e.g. `cols()` or `top(n, key)`
    called =
      for [_, span] <- Regex.scan(~r/`([^`\n]+)`/, text),
          [_, name] <- Regex.scan(~r/(?<![\w.:"@#~$])([a-z_][a-z0-9_]*[?!]?)\(/, span),
          # `fn(` and the bash counterexample `function f() {}`
          name not in ~w(fn f),
          uniq: true,
          do: name

    assert called != []
    missing = Enum.reject(called, &MapSet.member?(imported, &1))
    assert missing == [], "SKILL.md names helpers that are not auto-imported: #{inspect(missing)}"
  end

  test "every Alchemsh.* function it names exists", %{text: text} do
    calls =
      for [_, mod, fun] <- Regex.scan(~r/\b(Alchemsh(?:\.[A-Z]\w*)*)\.([a-z_]\w*[?!]?)\b/, text),
          uniq: true,
          do: {Module.concat([mod]), String.to_atom(fun)}

    assert calls != []

    missing =
      Enum.reject(calls, fn {mod, fun} ->
        Code.ensure_loaded?(mod) and Keyword.has_key?(mod.__info__(:functions), fun)
      end)

    assert missing == [], "SKILL.md names functions that do not exist: #{inspect(missing)}"
  end

  test "every builtin it lists is a real builtin", %{text: text} do
    [_, section] = Regex.run(~r/## Builtins\n(.*?)\n## /s, text)

    listed =
      for [_, span] <- Regex.scan(~r/`([^`]+)`/, section),
          word <- String.split(span),
          String.match?(word, ~r/^[a-z][a-z-]*$/),
          word not in ~w(q key on off),
          uniq: true,
          do: word

    builtins = MapSet.new(Alchemsh.Which.builtins())
    # `set` option names, not builtins
    options = ~w(auto_cd starship vi_mode highlight autosuggest git_dirty)
    missing = Enum.reject(listed, &(MapSet.member?(builtins, &1) or &1 in options))
    assert missing == [], "SKILL.md lists builtins that do not exist: #{inspect(missing)}"
  end
end
