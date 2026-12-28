defmodule Giulia.Advisories.Severity do
  @moduledoc """
  The severity of an advisory, from its CVSS vectors.

  Advisories carry vectors, not scores. An advisory without a vector that can
  be scored is `"unscored"`: no value is assumed for it. When it has several,
  the highest score counts and every vector is kept.
  """

  @type t :: %{
          rating: String.t(),
          score: number() | nil,
          vectors: [%{vector: String.t(), score: number() | nil}]
        }

  @doc "The severity given by `vectors`."
  @spec of([String.t()]) :: t()
  def of(vectors) do
    scored = vectors |> Enum.uniq() |> Enum.map(&scored/1)

    case scored |> Enum.reject(&is_nil(&1.score)) |> Enum.max_by(& &1.score, fn -> nil end) do
      nil ->
        %{rating: "unscored", score: nil, vectors: scored}

      %{vector: vector, score: score} ->
        %{rating: to_string(:cvss.rating(vector)), score: score, vectors: scored}
    end
  end

  defp scored(vector) do
    case :cvss.parse(vector) do
      {:ok, parsed} -> %{vector: vector, score: :cvss.score(parsed)}
      {:error, _reason} -> %{vector: vector, score: nil}
    end
  end
end
