defmodule Tymeslot.AccountLimits.AccountTotalsTest do
  @moduledoc """
  Each create path refuses a new record once the account holds its total of
  that kind, writes nothing, and says why; records the account has tidied
  away (archived, finished, revoked) never count. The totals are lowered per
  test through scoped config.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :security
  @moduletag :meeting_types
  @moduletag :polls
  @moduletag :integrations

  import Mox
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Test.ClockHelpers

  alias Tymeslot.AccountLimits.AccountTotals
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.CallbackPersistence
  alias Tymeslot.Integrations.Calendar.Creation
  alias Tymeslot.Integrations.Calendar.Management
  alias Tymeslot.Integrations.Video
  alias Tymeslot.Integrations.Video.VideoIntegrationQueries
  alias Tymeslot.Integrations.Video.VideoIntegrationSchema
  alias Tymeslot.Invitations
  alias Tymeslot.Invitations.InvitationSchema
  alias Tymeslot.MeetingTypes
  alias Tymeslot.MeetingTypes.MeetingTypeSchema
  alias Tymeslot.Polls
  alias Tymeslot.Polls.PollSchema
  alias Tymeslot.Repo

  setup :verify_on_exit!

  defp cap(kind, maximum), do: with_scoped_config(:tymeslot, :account_totals, [{kind, maximum}])

  defp count(schema, user), do: Repo.aggregate(where(schema, user_id: ^user.id), :count)

  describe "meeting types" do
    setup do
      cap(:meeting_types, 2)
      user = insert(:user)
      {:ok, user: user}
    end

    defp new_type(user, name),
      do: MeetingTypes.create_meeting_type(%{name: name, duration_minutes: 30, user_id: user.id})

    test "create_meeting_type/2 refuses the one past the total and writes nothing", %{
      user: user
    } do
      assert {:ok, _first} = new_type(user, "First")
      assert {:ok, _second} = new_type(user, "Second")

      assert new_type(user, "Third") == {:error, {:total_reached, :meeting_types}}
      assert count(MeetingTypeSchema, user) == 2

      assert AccountTotals.message({:total_reached, :meeting_types}) ==
               "An account can have at most 2 meeting types, and you have reached that. " <>
                 "Delete some to create another."
    end

    test "an account above a lowered total is refused with the maximum, not its own count", %{
      user: user
    } do
      insert_list(3, :meeting_type, user: user)
      cap(:meeting_types, 1)

      assert new_type(user, "Fourth") == {:error, {:total_reached, :meeting_types}}
      assert count(MeetingTypeSchema, user) == 3

      message = AccountTotals.message({:total_reached, :meeting_types})
      assert message =~ "at most 1 meeting type,"
      assert message =~ "Delete some"
      refute message =~ "3"
    end

    test "duplicating a type is refused at the total as well", %{user: user} do
      insert(:meeting_type, user: user, name: "First")
      source = insert(:meeting_type, user: user, name: "Second")

      assert MeetingTypes.duplicate_meeting_type(source) ==
               {:error, {:total_reached, :meeting_types}}

      assert count(MeetingTypeSchema, user) == 2
    end

    test "archived types leave room for a new one", %{user: user} do
      insert(:meeting_type, user: user, name: "Old", is_archived: true)
      insert(:meeting_type, user: user, name: "Current")

      assert {:ok, %MeetingTypeSchema{name: "New"}} = new_type(user, "New")
    end

    test "another account's types do not count", %{user: user} do
      insert_list(2, :meeting_type, user: insert(:user))

      assert {:ok, _type} = new_type(user, "Mine")
    end
  end

  describe "polls" do
    setup do
      user = insert(:user)
      insert(:profile, user: user, username: "totals-host-#{user.id}")
      insert(:calendar_integration, user: user, provider: "debug")
      future = DateTime.utc_now() |> DateTime.add(2, :day) |> DateTime.truncate(:second)
      {:ok, user: user, future: future}
    end

    defp poll_attrs(future, slots \\ :one) do
      %{
        title: "Team sync",
        duration_minutes: 30,
        timezone: "Etc/UTC",
        slots: if(slots == :none, do: [], else: [%{start_time: future}])
      }
    end

    test "create_poll/2 and create_draft/2 refuse past the total of drafts and open polls", %{
      user: user,
      future: future
    } do
      cap(:open_polls, 2)
      insert(:poll, user: user, status: :open)
      insert(:poll, user: user, status: :draft)

      assert Polls.create_poll(user.id, poll_attrs(future)) ==
               {:error, {:total_reached, :open_polls}}

      assert Polls.create_draft(user.id, poll_attrs(future, :none)) ==
               {:error, {:total_reached, :open_polls}}

      assert count(PollSchema, user) == 2
    end

    test "confirmed and cancelled polls leave room for a new one", %{user: user, future: future} do
      cap(:open_polls, 1)
      insert(:poll, user: user, status: :confirmed, confirmed_at: DateTime.utc_now(:second))
      insert(:poll, user: user, status: :cancelled)

      assert {:ok, %PollSchema{status: :open}} = Polls.create_poll(user.id, poll_attrs(future))
    end

    test "a burst of new polls is refused once the rate limit is spent", %{user: user} do
      for _n <- 1..20 do
        assert {:ok, %PollSchema{status: :draft}} =
                 Polls.create_draft(user.id, poll_attrs(nil, :none))
      end

      assert {:error, {:throttled, message}} = Polls.create_draft(user.id, poll_attrs(nil, :none))
      assert message =~ "You've reached the limit of 20 new polls per"
      assert count(PollSchema, user) == 20
    end

    test "a submission refused before the limit spends none of it", %{user: user} do
      for _n <- 1..25 do
        assert {:error, :slot_in_past} =
                 Polls.create_draft(user.id, %{
                   title: "Late",
                   duration_minutes: 30,
                   timezone: "Etc/UTC",
                   slots: [%{start_time: DateTime.add(DateTime.utc_now(), -1, :day)}]
                 })
      end

      assert {:ok, _draft} = Polls.create_draft(user.id, poll_attrs(nil, :none))
    end
  end

  describe "calendar integrations" do
    setup do
      cap(:calendar_integrations, 1)
      user = insert(:user)
      insert(:profile, user: user)
      {:ok, user: user}
    end

    test "every create path's insert refuses past the total and writes nothing", %{user: user} do
      insert(:calendar_integration, user: user, provider: "debug")

      attrs = %{user_id: user.id, name: "Second", provider: "debug", base_url: "https://x.test"}

      assert Management.insert_integration(attrs) ==
               {:error, {:total_reached, :calendar_integrations}}

      assert count(CalendarIntegrationSchema, user) == 1
    end

    test "a form submission is refused before it probes the server it names", %{user: user} do
      insert(:calendar_integration, user: user, provider: "debug")

      params = %{
        "name" => "Work",
        "provider" => "caldav",
        "url" => "https://caldav.example.com",
        "username" => "ada",
        "password" => "secret",
        "calendar_paths" => "/calendars/ada/work"
      }

      assert Creation.create_with_validation(user.id, params, recent_auth(user.id)) ==
               {:error, {:total_reached, :calendar_integrations}}

      assert count(CalendarIntegrationSchema, user) == 1
    end

    test "an OAuth callback for a new account is refused, and a reconnect is not", %{
      user: user
    } do
      existing =
        insert(:calendar_integration,
          user: user,
          provider: "google",
          provider_account_id: "sub-1",
          oauth_scope: "calendar",
          calendar_list: [%{"id" => "cal1", "name" => "Primary", "selected" => true}]
        )

      assert CallbackPersistence.upsert("google", user.id, nil, oauth_tokens("sub-2")) ==
               {:error, {:total_reached, :calendar_integrations}}

      assert {:ok, %{id: id}} =
               CallbackPersistence.upsert("google", user.id, nil, oauth_tokens("sub-1"))

      assert id == existing.id
      assert count(CalendarIntegrationSchema, user) == 1
    end
  end

  describe "video integrations" do
    setup do
      cap(:video_integrations, 1)
      {:ok, user: insert(:user)}
    end

    test "an integration awaiting purge after a disconnect does not count", %{user: user} do
      gone = insert(:video_integration, user: user)
      {:ok, _soft} = VideoIntegrationQueries.soft_delete(gone)
      assert count(VideoIntegrationSchema, user) == 1
      assert VideoIntegrationQueries.count_for_user(user.id) == 0

      attrs = %{"name" => "Room", "custom_meeting_url" => "https://meet.jit.si/room"}

      assert {:ok, _created} =
               Video.create_integration(user.id, :custom, attrs, recent_auth(user.id))

      other = %{"name" => "Other", "custom_meeting_url" => "https://meet.jit.si/other"}

      assert Video.create_integration(user.id, :custom, other, recent_auth(user.id)) ==
               {:error, {:total_reached, :video_integrations}}
    end

    test "connecting another account by hand is refused and writes nothing", %{user: user} do
      insert(:video_integration, user: user)
      attrs = %{"name" => "Room", "custom_meeting_url" => "https://meet.jit.si/room"}

      assert Video.create_integration(user.id, :custom, attrs, recent_auth(user.id)) ==
               {:error, {:total_reached, :video_integrations}}

      assert count(VideoIntegrationSchema, user) == 1
    end

    test "an OAuth callback for a new account is refused, and a reconnect is not", %{
      user: user
    } do
      zoom = insert(:zoom_video_integration, user: user, provider_account_id: "zoom-1")

      tokens = %{
        access_token: "fresh-access-token",
        refresh_token: "fresh-refresh-token",
        token_expires_at: DateTime.add(DateTime.utc_now(), 3600, :second),
        is_active: true
      }

      assert Video.match_or_create_oauth_integration(
               user.id,
               "zoom",
               "Zoom",
               "zoom-2",
               nil,
               Map.put(tokens, :provider_account_id, "zoom-2")
             ) == {:error, {:total_reached, :video_integrations}}

      assert {:ok, %{id: id}} =
               Video.match_or_create_oauth_integration(
                 user.id,
                 "zoom",
                 "Zoom",
                 "zoom-1",
                 nil,
                 Map.put(tokens, :provider_account_id, "zoom-1")
               )

      assert id == zoom.id
      assert count(VideoIntegrationSchema, user) == 1
    end
  end

  describe "invitation links" do
    setup do
      cap(:invitations, 2)
      user = insert(:user)
      type = insert(:meeting_type, user: user, invitation_only: true)
      {:ok, user: user, type: type}
    end

    test "create/3 refuses past the total of unused links and writes nothing", %{
      user: user,
      type: type
    } do
      other_type = insert(:meeting_type, user: user, invitation_only: true)
      assert {:ok, _first} = Invitations.create(user.id, type, %{})
      assert {:ok, _second} = Invitations.create(user.id, other_type, %{})

      assert Invitations.create(user.id, type, %{}) == {:error, {:total_reached, :invitations}}
      assert count(InvitationSchema, user) == 2
    end

    test "revoked, expired and booked links leave room for new ones", %{user: user, type: type} do
      {:ok, revoked} = Invitations.create(user.id, type, %{})
      {:ok, _revoked} = Invitations.revoke(user.id, revoked.id)

      {:ok, booked} = Invitations.create(user.id, type, %{})
      insert(:meeting, organizer_user: user, status: :confirmed, invitation_id: booked.id)

      expires_at = DateTime.add(DateTime.utc_now(:second), 1, :hour)
      {:ok, _expiring} = Invitations.create(user.id, type, %{expires_at: expires_at})
      {:ok, _open} = Invitations.create(user.id, type, %{})

      assert Invitations.create(user.id, type, %{}) == {:error, {:total_reached, :invitations}}

      freeze_clock(DateTime.add(expires_at, 1, :minute))

      assert {:ok, _invitation} = Invitations.create(user.id, type, %{})
    end

    test "reopen/2 refuses a revoked link at the total and leaves it revoked", %{
      user: user,
      type: type
    } do
      {:ok, revoked} = Invitations.create(user.id, type, %{})
      {:ok, _revoked} = Invitations.revoke(user.id, revoked.id)
      {:ok, _first} = Invitations.create(user.id, type, %{})
      {:ok, _second} = Invitations.create(user.id, type, %{})

      assert Invitations.reopen(user.id, revoked.id) == {:error, {:total_reached, :invitations}}
      assert %{revoked_at: %DateTime{}, reopened_at: nil} = Repo.reload!(revoked)
    end

    test "reopen/2 reopens a revoked link while there is room", %{user: user, type: type} do
      {:ok, revoked} = Invitations.create(user.id, type, %{})
      {:ok, _revoked} = Invitations.revoke(user.id, revoked.id)
      {:ok, _first} = Invitations.create(user.id, type, %{})

      assert {:ok, %{revoked_at: nil}} = Invitations.reopen(user.id, revoked.id)
    end
  end

  test "a total set to nil is no total" do
    with_scoped_config(:tymeslot, :account_totals, meeting_types: nil)

    assert AccountTotals.check(:meeting_types, insert(:user).id) == :ok
  end

  defp oauth_tokens(account_id) do
    %{
      access_token: "new-access",
      refresh_token: "new-refresh",
      expires_at: DateTime.add(DateTime.utc_now(:second), 3600, :second),
      scope: "calendar",
      provider_account_id: account_id,
      provider_account_email: "#{account_id}@example.com"
    }
  end
end
