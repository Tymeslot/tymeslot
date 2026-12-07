defmodule Tymeslot.Test.AppUrl do
  @moduledoc """
  The app's base URL in tests, for pinning the absolute URLs the code builds.

  It follows `config/test.exs`, which serves the endpoint on `TEST_PORT`
  (4002 by default), rather than calling `TymeslotWeb.Endpoint.url/0`: that is
  what the code under test calls, so an expectation built from it could never
  disagree.
  """

  @doc "The endpoint's scheme, host and port, with no trailing slash."
  @spec app_url() :: String.t()
  def app_url, do: "http://localhost:#{System.get_env("TEST_PORT") || "4002"}"
end
