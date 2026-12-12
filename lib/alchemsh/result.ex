defmodule Alchemsh.Result do
  @moduledoc """
  The outcome of a pipeline.

  `status` is the exit code. `out` is captured stdout, or `nil` when the
  command wrote straight to the terminal. Zero means success.
  """

  defstruct status: 0, out: nil, argv: [], streamed: false

  @type t :: %__MODULE__{
          status: non_neg_integer,
          out: String.t() | nil,
          argv: [String.t()],
          streamed: boolean
        }

  def ok?(%__MODULE__{status: 0}), do: true
  def ok?(%__MODULE__{}), do: false
  def ok?(status) when is_integer(status), do: status == 0

  def lines(%__MODULE__{out: nil}), do: []

  def lines(%__MODULE__{out: out}) do
    out |> String.split("\n") |> drop_trailing_blank()
  end

  defp drop_trailing_blank([]), do: []
  defp drop_trailing_blank([""]), do: []

  defp drop_trailing_blank(lines),
    do: if(List.last(lines) == "", do: Enum.drop(lines, -1), else: lines)
end

defimpl String.Chars, for: Alchemsh.Result do
  def to_string(%Alchemsh.Result{out: nil}), do: ""
  def to_string(%Alchemsh.Result{out: out}), do: out
end
