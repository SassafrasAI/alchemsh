defmodule Alchemsh.PreprocessorTest do
  use ExUnit.Case, async: true

  alias Alchemsh.Preprocessor

  test "rewrites shell splices and leaves strings alone" do
    assert Preprocessor.expand("x = $HOME") == ~s/x = Alchemsh.get_env("HOME")/
    assert Preprocessor.expand(~s/x = "$HOME"/) == ~s/x = "$HOME"/
    assert Preprocessor.expand("x = $(echo hi)") == ~s/x = Alchemsh.capture("echo hi")/
    assert Preprocessor.expand("x = $(echo $HOME)") == ~s/x = Alchemsh.capture("echo $HOME")/
    assert Preprocessor.expand("x = $[ls]") == ~s/x = Alchemsh.exec("ls")/
    assert Preprocessor.expand("x = `echo hi`") == ~s/x = Alchemsh.capture("echo hi")/
    assert Preprocessor.expand("$FOO = 1") == ~s/Alchemsh.put_env("FOO",  1)/
    assert Preprocessor.expand("# $HOME\n") == "# $HOME\n"
    assert Preprocessor.expand("x = 1") == "x = 1"
  end
end
