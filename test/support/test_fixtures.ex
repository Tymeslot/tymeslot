defmodule Tymeslot.TestFixtures do
  @moduledoc """
  Test fixtures for creating complex test data scenarios.
  """

  import Tymeslot.Factory
  alias Tymeslot.Auth.{UserQueries, UserSessionQueries}
  alias Tymeslot.Profiles.ProfileQueries
  alias Tymeslot.Security.Token

  @doc """
  Creates a meeting with all associated data.
  """
  @spec create_meeting_fixture(map()) :: term()
  def create_meeting_fixture(attrs \\ %{}) do
    # Handle legacy scheduled_at parameter
    start_time =
      Map.get(
        attrs,
        :scheduled_at,
        Map.get(
          attrs,
          :start_time,
          DateTime.truncate(DateTime.add(DateTime.utc_now(), 1, :day), :second)
        )
      )

    duration = Map.get(attrs, :duration_minutes, Map.get(attrs, :duration, 30))
    end_time = Map.get(attrs, :end_time, DateTime.add(start_time, duration, :minute))

    defaults = %{
      attendee_email: "test@example.com",
      attendee_name: "Test User",
      attendee_message: "Looking forward to our meeting",
      duration: duration,
      start_time: start_time,
      end_time: end_time,
      status: :confirmed,
      video_room_id: "test-room",
      organizer_video_url: "https://test.mirotalk.com/join/test-room?role=organizer",
      attendee_video_url: "https://test.mirotalk.com/join/test-room?role=attendee",
      video_room_enabled: true
    }

    # Remove legacy fields before merging
    attrs = attrs |> Map.delete(:scheduled_at) |> Map.delete(:duration_minutes)
    attrs = Map.merge(defaults, Map.new(attrs))
    insert(:meeting, attrs)
  end

  @doc """
  Creates a test user with default attributes.
  """
  @spec create_user_fixture(map()) :: term()
  def create_user_fixture(attrs \\ %{}) do
    defaults = %{
      email: "user#{System.unique_integer([:positive])}@example.com",
      password: "Password123!",
      password_confirmation: "Password123!",
      name: "Test User",
      verified_at: DateTime.utc_now()
    }

    attrs = Map.merge(defaults, Map.new(attrs))

    {:ok, user} = UserQueries.create_user(attrs)

    # A freshly created user never has a profile yet, so insert one directly
    {:ok, _profile} = ProfileQueries.insert_profile(user.id)

    user
  end

  @doc """
  Creates a test user session.
  """
  @spec create_session_fixture(term()) :: {term(), binary()}
  def create_session_fixture(user) do
    token = Token.generate()
    expires_at = DateTime.add(DateTime.utc_now(), 72, :hour)

    {:ok, session} = UserSessionQueries.create_session(user.id, token, expires_at)
    {session, token}
  end
end
