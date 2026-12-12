defmodule Alchemsh.Error do
  @moduledoc """
  Raised when an Elixir splice such as `$(cmd)` runs a command that fails.
  """

  defexception [:message, status: 1]
end
