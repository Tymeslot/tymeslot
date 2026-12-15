defmodule Tymeslot.Integrations.Video.IntegrationLookup do
  @moduledoc """
  Fetches a user's video integration in the two-outcome shape
  `{:ok, integration} | {:error, :not_found}`.

  An owned integration whose credentials no longer decrypt is flagged for
  reauthentication (`Tymeslot.Integrations.Shared.ReauthHandling.flag/3`) and
  reported as not found, so callers never handle a row they cannot use.

  Lives below `Tymeslot.Integrations.Video` so that the modules the context
  is built on can look an integration up without calling back up into it.
  """

  alias Tymeslot.Integrations.Shared.ReauthHandling
  alias Tymeslot.Integrations.Video.VideoIntegrationQueries
  alias Tymeslot.Integrations.Video.VideoIntegrationSchema

  @doc """
  The video integration `id` owned by `user_id`, disconnected
  (soft-deleted) ones included.
  """
  @spec fetch_integration_for_user(integer(), integer()) ::
          {:ok, VideoIntegrationSchema.t()} | {:error, :not_found}
  def fetch_integration_for_user(id, user_id),
    do: flag_unreadable(VideoIntegrationQueries.get_for_user(id, user_id))

  @doc """
  As `fetch_integration_for_user/2`, but a disconnected (soft-deleted)
  integration is not found. For what the owner does, as against background
  cleanup.
  """
  @spec fetch_live_integration_for_user(integer(), integer()) ::
          {:ok, VideoIntegrationSchema.t()} | {:error, :not_found}
  def fetch_live_integration_for_user(id, user_id),
    do: flag_unreadable(VideoIntegrationQueries.get_live_for_user(id, user_id))

  defp flag_unreadable({:error, :requires_reencryption, stale}) do
    ReauthHandling.flag(:video, stale)
    {:error, :not_found}
  end

  defp flag_unreadable(lookup), do: lookup
end
