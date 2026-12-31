defmodule Tymeslot.Integrations.Video.CustomLinkLengthTest do
  @moduledoc """
  A custom video link either gives its bookings a room or is refused when it
  is saved. What is measured is the link a booking stores, with
  `{{meeting_id}}` filled in, against the meetings columns that hold it.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :integrations
  @moduletag :video

  import Tymeslot.Factory

  alias Tymeslot.Integrations.Video
  alias Tymeslot.Integrations.Video.Rooms
  alias Tymeslot.Integrations.Video.TemplateConfig
  alias Tymeslot.Meetings.VideoRooms

  @limit 1000

  setup do
    %{user: insert(:user)}
  end

  test "the limit is the length of every meetings column that stores the link" do
    columns = ~w(attendee_video_url meeting_url organizer_video_url)

    %{rows: rows} =
      Repo.query!(
        """
        SELECT column_name::text, character_maximum_length::int
        FROM information_schema.columns
        WHERE table_name = 'meetings' AND column_name = ANY($1)
        ORDER BY column_name
        """,
        [columns]
      )

    assert rows == Enum.map(columns, &[&1, TemplateConfig.max_url_length()])
  end

  test "a booking on a link as long as the limit gets the whole link", %{user: user} do
    url = link(@limit)
    assert {:ok, integration} = connect(user, url)

    meeting =
      insert(:meeting,
        organizer_user_id: user.id,
        video_integration_id: integration.id,
        video_room_id: nil
      )

    assert {:ok, _meeting} = VideoRooms.add_video_room_to_meeting(meeting.id)

    assert %{meeting_url: ^url, organizer_video_url: ^url, attendee_video_url: ^url} =
             Repo.reload!(meeting)
  end

  test "a link past the limit is refused when it is connected", %{user: user} do
    assert {:error, message} = connect(user, link(@limit + 1))
    assert message =~ "exceeds maximum length of 1000 characters (got 1001)"
    assert Video.list_integrations(user.id) == []
  end

  # The placeholder is 14 characters and what replaces it 16.
  test "a template link is measured with its placeholder filled in", %{user: user} do
    assert {:ok, integration} = connect(user, link(@limit - 2, "/{{meeting_id}}"))

    assert {:ok, %{room_data: %{meeting_url: meeting_url}}} =
             Rooms.create_meeting_room(user.id,
               integration_id: integration.id,
               meeting_id: "booking-1"
             )

    assert String.length(meeting_url) == @limit

    assert {:error, message} = connect(user, link(@limit - 1, "/{{meeting_id}}"))
    assert message =~ "(got 1001)"
  end

  # The database counts code points, of which this letter is two.
  test "a character of several code points counts as the database counts it", %{user: user} do
    letter = "e\u0301"
    url = link(@limit - 1) <> letter

    assert String.length(url) == @limit
    assert {:error, _message} = connect(user, url)
  end

  describe "an edit" do
    test "onto a link past the limit is refused and keeps the stored one", %{user: user} do
      assert {:ok, integration} = connect(user, "https://meet.example.org/room")

      assert {:error, message} =
               edit(user, integration, %{custom_meeting_url: link(@limit + 1)})

      assert message =~ "exceeds maximum length"

      assert {:ok, %{custom_meeting_url: "https://meet.example.org/room"}} =
               Video.get_integration(user.id, integration.id)
    end

    test "of the name alone is not held up by a stored link past the limit", %{user: user} do
      integration = insert_custom(user, link(@limit + 1))

      assert {:ok, %{name: "Renamed"}} = edit(user, integration, %{name: "Renamed"})
    end
  end

  test "testing a stored link past the limit says it cannot work", %{user: user} do
    integration = insert_custom(user, link(@limit + 1))

    assert {:error, message} = Video.test_connection(user.id, integration.id)
    assert message =~ "exceeds maximum length"
  end

  defp link(length, suffix \\ "") do
    prefix = "https://meet.example.org/"
    padding = length - String.length(prefix) - String.length(suffix)
    prefix <> String.duplicate("a", padding) <> suffix
  end

  defp connect(user, url) do
    Video.create_integration(
      user.id,
      :custom,
      %{"name" => "My room", "custom_meeting_url" => url},
      recent_auth(user.id)
    )
  end

  defp edit(user, integration, attrs),
    do: Video.update_integration(user.id, integration.id, attrs, recent_auth(user.id))

  defp insert_custom(user, url) do
    insert(:video_integration, user: user, provider: "custom", custom_meeting_url: url)
  end
end
