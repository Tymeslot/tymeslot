defmodule Tymeslot.Security.SecretKeyBase do
  @moduledoc """
  The application's `secret_key_base` (`SECRET_KEY_BASE` in production), read
  from configuration rather than from the running endpoint.

  The value lives in the endpoint's configuration because Phoenix signs
  sessions and cookies with it, but signed tokens, the ALTCHA secret and the
  legacy encryption key are derived from it too. Reading it here keeps that
  domain code off the web layer, and works while the endpoint is not running,
  such as in a job finishing during shutdown.

  `Phoenix.Token` treats the string exactly as it treats the endpoint's own
  `secret_key_base`, so a token signed through either verifies through the
  other.
  """

  alias Tymeslot.AppEnv

  @doc """
  The configured `secret_key_base`, or `nil` when none is set. Callers apply
  their own minimum length.
  """
  @spec get() :: String.t() | nil
  def get, do: AppEnv.get_env(:tymeslot, TymeslotWeb.Endpoint, [])[:secret_key_base]

  @doc """
  The configured `secret_key_base`; raises `ArgumentError` when none is set.
  """
  @spec fetch!() :: String.t()
  def fetch! do
    case get() do
      base when is_binary(base) and base != "" -> base
      _missing -> raise ArgumentError, "no secret_key_base is configured for TymeslotWeb.Endpoint"
    end
  end
end
