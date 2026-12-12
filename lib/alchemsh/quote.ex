defmodule Alchemsh.Quote do
  @moduledoc false

  @doc """
  Quote `value` for `/bin/sh`, so the shell does not expand or split it.
  """
  def sh(value) do
    "'" <> String.replace(to_string(value), "'", "'\\''") <> "'"
  end
end
