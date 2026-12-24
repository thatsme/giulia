defmodule Giulia.Projects.Token do
  @moduledoc """
  An access token on its way to the token file or to Git.

  Wrapped so that it does not appear by accident: inspecting it, as crash
  reports and logs do with every value they show, hides the token, and it can
  be neither interpolated into a string nor encoded as JSON. Only the
  functions that need the text take it out.
  """

  @derive {Inspect, except: [:value]}
  @enforce_keys [:value]
  defstruct [:value]

  @type t :: %__MODULE__{value: String.t()}

  # Real tokens are longer. The lower limit keeps the output filter of
  # Giulia.Projects.Git from replacing ordinary words.
  @accepted ~r/\A[!-~]{20,1000}\z/

  @doc "Wrap `text`. A refusal never repeats what was given."
  @spec new(term()) :: {:ok, t()} | {:error, {:invalid, String.t()}}
  def new(text) do
    if is_binary(text) and text =~ @accepted,
      do: {:ok, %__MODULE__{value: text}},
      else: {:error, {:invalid, "a token is 20 to 1000 characters without spaces"}}
  end
end
