defmodule Giulia.Daemon.KnownHost do
  @moduledoc """
  Whether a request names this daemon by a host it is known by.

  Comparing `Origin` with `Host` does not stop DNS rebinding: a page whose own
  domain name is made to resolve to the daemon's address sends that name in
  both. The attack needs a domain name, so a request by IP address is accepted,
  as is one by `localhost`. Any other name must be in `GIULIA_ALLOWED_HOSTS`,
  separated by commas.
  """

  @doc "Whether `host`, a `Host` header without its port, is one of this daemon's."
  @spec known?(String.t()) :: boolean()
  def known?(host) do
    host = String.downcase(host)
    host == "localhost" or ip?(host) or host in allowed()
  end

  @doc "What a request refused for its host is told."
  @spec refusal() :: String.t()
  def refusal do
    "refused: unknown host name; use localhost or an IP address, " <>
      "or add the name to GIULIA_ALLOWED_HOSTS"
  end

  defp ip?(host) do
    address = host |> String.trim_leading("[") |> String.trim_trailing("]")
    match?({:ok, _}, address |> :binary.bin_to_list() |> :inet.parse_strict_address())
  end

  defp allowed do
    "GIULIA_ALLOWED_HOSTS"
    |> System.get_env("")
    |> String.downcase()
    |> String.split([",", " "], trim: true)
  end
end
