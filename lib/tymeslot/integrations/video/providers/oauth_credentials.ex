defmodule Tymeslot.Integrations.Video.Providers.OAuthCredentials do
  @moduledoc """
  The config shared by every video provider authenticated with a bearer
  access token and a refresh token.

  Zoom and Google Meet use it as is; Teams differs, because it also threads a
  tenant and a Microsoft user id, and keeps its own. A provider whose
  credentials are exactly an OAuth pair delegates here rather than restating
  the shape.
  """

  @doc """
  The config a provider's API calls read, built from the stored integration and
  its decrypted credentials.
  """
  @spec build_config(map(), map(), keyword()) :: map()
  def build_config(integration, decrypted, _opts) do
    %{
      access_token: decrypted.access_token,
      refresh_token: decrypted.refresh_token,
      token_expires_at: integration.token_expires_at,
      oauth_scope: integration.oauth_scope,
      integration_id: integration.id,
      user_id: integration.user_id
    }
  end
end
