defmodule Alchemsh.Sigils do
  @moduledoc """
  Shell sigils for Elixir lines.

    * `~o(cmd)` captures stdout
    * `~x(cmd)` runs the command in the foreground
    * `~p(cmd)` returns an `Alchemsh.Result`
  """

  def sigil_o(command, _modifiers), do: Alchemsh.capture(to_string(command))
  def sigil_x(command, _modifiers), do: Alchemsh.exec(to_string(command))
  def sigil_p(command, _modifiers), do: Alchemsh.run(to_string(command))
end
