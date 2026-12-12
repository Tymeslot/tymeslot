defmodule Tymeslot.Meetings.VideoRoomIntegration do
  @moduledoc """
  Resolves the organiser of a meeting and the video integration its room lives
  on: the lookups both creating a room (`Tymeslot.Meetings.VideoRooms`) and
  building join URLs for one (`Tymeslot.Meetings.VideoRoomJoinUrls`) start
  from.
  """

  require Logger

  alias Tymeslot.Auth.UserQueries
  alias Tymeslot.Integrations.Video
  alias Tymeslot.Integrations.Video.ProviderConfig

  @doc """
  The organiser's user id, looked up by the organiser's email for a meeting
  that stores none.
  """
  @spec organizer_user_id(map()) :: {:ok, integer()} | {:error, :organizer_not_found}
  def organizer_user_id(%{organizer_user_id: nil} = meeting) do
    case UserQueries.get_user_by_email(meeting.organizer_email) do
      {:ok, user} -> {:ok, user.id}
      {:error, :not_found} -> {:error, :organizer_not_found}
    end
  end

  def organizer_user_id(%{organizer_user_id: user_id}), do: {:ok, user_id}

  @doc """
  The provider of the meeting's video integration, owned by `user_id`.

  Pass `refuse_needs_reauth: true` when creating a room: an integration whose
  owner was told to reconnect would refuse the call anyway, so none is made.
  Join URLs for an existing room are still built on such an integration.
  """
  @spec provider_type(map(), integer(), keyword()) ::
          {:ok, atom()}
          | {:error,
             :video_integration_missing
             | :video_integration_inactive
             | :video_integration_needs_reauth
             | :unknown_provider}
  def provider_type(meeting, user_id, opts \\ []) do
    refuse_needs_reauth? = Keyword.get(opts, :refuse_needs_reauth, false)

    case fetch_integration(meeting, user_id) do
      {:ok, %{is_active: false}} ->
        {:error, :video_integration_inactive}

      {:ok, %{needs_reauth: true}} when refuse_needs_reauth? ->
        {:error, :video_integration_needs_reauth}

      # A provider switched off in config keeps serving the integrations
      # already connected to it; only connecting a new one is refused.
      {:ok, integration} ->
        parse_provider(integration.provider)

      {:error, :not_found} ->
        {:error, :video_integration_missing}
    end
  end

  defp fetch_integration(%{video_integration_id: nil}, _user_id), do: {:error, :not_found}

  defp fetch_integration(%{video_integration_id: id}, user_id),
    do: Video.fetch_integration_for_user(id, user_id)

  defp parse_provider(provider) do
    case ProviderConfig.parse_known(provider) do
      {:ok, provider_type} ->
        {:ok, provider_type}

      {:error, :unknown} ->
        Logger.warning("Unknown video provider type", provider: provider)
        {:error, :unknown_provider}
    end
  end
end
