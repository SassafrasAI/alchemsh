defmodule Alchemsh.SuggestTest do
  use ExUnit.Case, async: true

  alias Alchemsh.Context
  alias Alchemsh.Suggest

  setup do
    tmp_dir =
      Path.join(
        System.tmp_dir!(),
        "alchemsh_suggest_#{System.unique_integer([:positive, :monotonic])}"
      )

    File.mkdir_p!(tmp_dir)

    on_exit(fn -> File.rm_rf!(tmp_dir) end)

    {:ok, tmp_dir: tmp_dir}
  end

  defp make_bin(dir, name, mode \\ 0o755) do
    path = Path.join(dir, name)
    File.write!(path, "#!/bin/sh\nexit 0\n")
    File.chmod!(path, mode)
    path
  end

  defp build_ctx(tmp_dir, opts \\ []) do
    bins = Keyword.get(opts, :bins, [])
    Enum.each(bins, &make_bin(tmp_dir, &1))

    ctx =
      Context.new(
        cwd: tmp_dir,
        env: %{"PATH" => [tmp_dir], "HOME" => tmp_dir}
      )

    %{
      ctx
      | aliases: Keyword.get(opts, :aliases, %{}),
        abbrevs: Keyword.get(opts, :abbrevs, %{})
    }
  end

  describe "distance/2 (Damerau-Levenshtein)" do
    test "handles identity, empty strings, insertions, deletions, substitutions" do
      assert Suggest.distance("git", "git") == 0
      assert Suggest.distance("", "") == 0
      assert Suggest.distance("", "abc") == 3
      assert Suggest.distance("abc", "") == 3
      assert Suggest.distance("git", "gits") == 1
      assert Suggest.distance("cd..", "cd") == 2
      assert Suggest.distance("git", "got") == 1
    end

    test "counts adjacent transpositions as distance 1" do
      assert Suggest.distance("gti", "git") == 1
      assert Suggest.distance("sl", "ls") == 1
      assert Suggest.distance("pytohn3", "python3") == 1
      assert Suggest.distance("ehco", "echo") == 1
    end

    test "handles true Damerau-Levenshtein unrestricted edits" do
      assert Suggest.distance("ca", "abc") == 2
    end
  end

  describe "did_you_mean/3" do
    test "suggests adjacent transpositions from PATH executables", %{tmp_dir: tmp_dir} do
      ctx = build_ctx(tmp_dir, bins: ["git", "ls", "python3", "grep", "curl"])

      assert Suggest.did_you_mean("gti", ctx) == ["git"]
      assert Suggest.did_you_mean("sl", ctx) == ["ls"]
      assert Suggest.did_you_mean("pytohn3", ctx) == ["python3"]
    end

    test "suggests builtins, aliases, and abbreviations", %{tmp_dir: tmp_dir} do
      ctx =
        build_ctx(tmp_dir,
          bins: ["echo"],
          aliases: %{"ll" => {:cmd, "ls -la"}, "deploy-prod" => {:cmd, "mix release"}},
          abbrevs: %{"gco" => "git checkout", "kube" => "kubectl"}
        )

      assert "cd" in Suggest.did_you_mean("cd..", ctx)
      assert "history" in Suggest.did_you_mean("hsitory", ctx)
      assert "deploy-prod" in Suggest.did_you_mean("delpoy-prod", ctx)
      assert "gco" in Suggest.did_you_mean("goc", ctx)
      assert "kube" in Suggest.did_you_mean("kbe", ctx)
    end

    test "ignores non-executable files and dotfiles in PATH", %{tmp_dir: tmp_dir} do
      make_bin(tmp_dir, "git", 0o755)
      make_bin(tmp_dir, "gat", 0o644)
      make_bin(tmp_dir, ".git", 0o755)

      ctx = build_ctx(tmp_dir)
      assert Suggest.did_you_mean("gti", ctx) == ["git"]
    end

    test "applies dynamic length-based distance thresholds", %{tmp_dir: tmp_dir} do
      ctx =
        build_ctx(tmp_dir,
          bins: [
            "abc",
            "xyz",
            "alpha",
            "bravo",
            "abcdefgh",
            "abcde123",
            "zzzzzzzz"
          ]
        )

      # Length <= 3: max distance 1 (abx -> abc is 1; axx -> abc is 2 -> rejected).
      assert Suggest.did_you_mean("abx", ctx) == ["abc"]
      assert Suggest.did_you_mean("axx", ctx) == []

      # Length 4..7: max distance 2 (alpxx -> alpha is 2; axxxx -> alpha is 4 -> rejected).
      assert Suggest.did_you_mean("alpxx", ctx) == ["alpha"]
      assert Suggest.did_you_mean("alxxx", ctx) == []

      # Length >= 8: max distance 3 (abcdexxx -> abcdefgh is 3; abcdxxxx -> 4 -> rejected).
      assert "abcdefgh" in Suggest.did_you_mean("abcdexxx", ctx)
      refute "abcdefgh" in Suggest.did_you_mean("abcdxxxx", ctx)
    end

    test "never suggests exact match or empty string and deduplicates sources", %{tmp_dir: tmp_dir} do
      ctx =
        build_ctx(tmp_dir,
          bins: ["git"],
          aliases: %{"git" => {:cmd, "git"}},
          abbrevs: %{"git" => "git"}
        )

      assert Suggest.did_you_mean("", ctx) == []
      refute "git" in Suggest.did_you_mean("git", ctx)
      assert Suggest.did_you_mean("gti", ctx) == ["git"]
    end

    test "ranks by {distance, abs(len_diff), name} and respects max option", %{tmp_dir: tmp_dir} do
      # Query "gita" (len 4, max_dist 2):
      # - "gitb": dist 1, len_diff 0
      # - "gits": dist 1, len_diff 0
      # - "git": dist 1, len_diff 1
      # - "gitaa": dist 1, len_diff 1
      # - "gxxa": dist 2, len_diff 0
      ctx = build_ctx(tmp_dir, bins: ["gitb", "gitaa", "git", "gits", "gxxa"])

      assert Suggest.did_you_mean("gita", ctx, max: 5) == ["gitb", "gits", "git", "gitaa", "gxxa"]
      assert Suggest.did_you_mean("gita", ctx) == ["gitb", "gits", "git"]
      assert Suggest.did_you_mean("gita", ctx, max: 2) == ["gitb", "gits"]
      assert Suggest.did_you_mean("gita", ctx, max: 0) == []
    end
  end

  describe "format_hint/3" do
    test "formats empty, single, and multiple suggestions", %{tmp_dir: tmp_dir} do
      dir_empty = Path.join(tmp_dir, "empty")
      dir_one = Path.join(tmp_dir, "one")
      dir_many = Path.join(tmp_dir, "many")
      Enum.each([dir_empty, dir_one, dir_many], &File.mkdir_p!/1)

      ctx_empty = build_ctx(dir_empty, bins: ["zzzzzzzz"])
      assert Suggest.format_hint("gti", ctx_empty) == ""

      ctx_one = build_ctx(dir_one, bins: ["git"])
      assert Suggest.format_hint("gti", ctx_one) == " (did you mean: git?)"

      ctx_many = build_ctx(dir_many, bins: ["git", "pip", "gzip"])
      assert Suggest.format_hint("gip", ctx_many) == " (did you mean: git, pip, gzip?)"
    end
  end
end
