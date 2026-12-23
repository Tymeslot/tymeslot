defmodule TymeslotWeb.BookerChangesWebTest do
  @moduledoc """
  The public cancel and reschedule pages of a booking whose meeting type
  leaves changes to the host: the visitor is sent to the host's page and
  asked to contact them, while a booking that could not be changed anyway
  still says why.
  """

  use TymeslotWeb.LiveCase, async: true

  @moduletag :meeting_types
  @moduletag :live

  import Tymeslot.Factory
  import Tymeslot.MeetingTestHelpers

  alias TymeslotWeb.Themes.Core.MeetingManagement

  setup do
    username = "host-#{System.unique_integer([:positive])}"
    %{user: user} = create_user_with_profile(%{username: username})
    meeting_type = insert(:meeting_type, user: user, allow_booker_changes: false)

    meeting =
      insert_meeting_for_user(user, %{meeting_type_id: meeting_type.id, status: :confirmed})

    %{user: user, username: username, meeting: meeting}
  end

  for action <- ["cancel", "reschedule"] do
    test "the #{action} page asks the visitor to contact the host", ctx do
      assert {:error, {:redirect, %{to: to, flash: flash}}} =
               live(
                 build_conn(),
                 "/#{ctx.username}/meeting/#{ctx.meeting.uid}/#{unquote(action)}"
               )

      assert to == "/#{ctx.username}"
      assert flash["error"] =~ "please contact the host"
    end
  end

  test "a booking already cancelled says so first", ctx do
    meeting =
      insert_meeting_for_user(ctx.user, %{
        meeting_type_id: ctx.meeting.meeting_type_id,
        status: :cancelled
      })

    assert MeetingManagement.validate_and_load_meeting(meeting.uid, :cancel, ctx.user.id) ==
             {:error, :already_cancelled}
  end
end
