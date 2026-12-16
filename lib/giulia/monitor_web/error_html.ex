defmodule Giulia.MonitorWeb.ErrorHTML do
  @moduledoc "Error pages of the monitor interface: the status message as plain text."

  @doc false
  @spec render(String.t(), map()) :: String.t()
  def render(template, _assigns), do: Phoenix.Controller.status_message_from_template(template)
end
