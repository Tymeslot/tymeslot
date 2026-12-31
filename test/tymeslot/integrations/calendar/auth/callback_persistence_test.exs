defmodule Tymeslot.Integrations.Calendar.CallbackPersistenceTest do
  use Tymeslot.DataCase, async: true

  @moduletag :integrations

  use Oban.Testing, repo: Tymeslot.Repo

  import Mox
  import Tymeslot.Factory

  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.CallbackPersistence
  alias Tymeslot.Test.TelemetryCapture
  alias Tymeslot.Workers.IntegrationHealthWorker

  setup :verify_on_exit!

  defp tokens(account_id) do
    %{
      access_token: "new-access",
      refresh_token: "new-refresh",
      expires_at: DateTime.add(DateTime.utc_now(:second), 3600, :second),
      scope: "calendar",
      provider_account_id: account_id,
      provider_account_email: account_id && "#{account_id}@example.com"
    }
  end

  defp listed, do: [%{"id" => "cal1", "name" => "Primary", "selected" => true}]

  test "creates an integration for a new account and discovers its calendars" do
    user = insert(:user)
    insert(:profile, user: user)

    expect(OutlookCalendarAPIMock, :list_calendars, fn _integration ->
      {:ok, [%{"id" => "cal1", "name" => "Calendar", "isDefaultCalendar" => true}]}
    end)

    assert {:ok, integration} =
             CallbackPersistence.upsert("outlook", user.id, nil, tokens("oid-1"))

    assert %{provider: "outlook", name: "Outlook Calendar", is_active: true} = integration
    assert integration.provider_account_id == "oid-1"
    assert [%{id: "cal1", name: "Calendar", primary: true}] = integration.calendar_list
  end

  test "a new OAuth account is reported as a connected calendar, not a reconnect" do
    user = insert(:user)
    insert(:profile, user: user)

    ref =
      TelemetryCapture.attach([
        [:tymeslot, :calendar, :connected],
        [:tymeslot, :integration, :reconnected]
      ])

    expect(OutlookCalendarAPIMock, :list_calendars, fn _integration ->
      {:ok, [%{"id" => "cal1", "name" => "Calendar", "isDefaultCalendar" => true}]}
    end)

    assert {:ok, _integration} =
             CallbackPersistence.upsert("outlook", user.id, nil, tokens("oid-9"))

    assert_received {[:tymeslot, :calendar, :connected], ^ref, %{count: 1},
                     %{provider: "outlook"}}

    refute_received {[:tymeslot, :integration, :reconnected], ^ref, _, _}
  end

  test "an account that is already connected is a reconnect, not a new connection" do
    user = insert(:user)

    insert(:calendar_integration,
      user: user,
      provider: "google",
      provider_account_id: "sub-7",
      oauth_scope: "calendar",
      calendar_list: listed()
    )

    ref =
      TelemetryCapture.attach([
        [:tymeslot, :calendar, :connected],
        [:tymeslot, :integration, :reconnected]
      ])

    assert {:ok, _integration} =
             CallbackPersistence.upsert("google", user.id, nil, tokens("sub-7"))

    assert_received {[:tymeslot, :integration, :reconnected], ^ref, %{count: 1},
                     %{kind: :calendar, provider: :google}}

    refute_received {[:tymeslot, :calendar, :connected], ^ref, _, _}
  end

  test "reconnects the integration already connected to the account" do
    user = insert(:user)

    existing =
      insert(:calendar_integration,
        user: user,
        provider: "google",
        provider_account_id: "sub-1",
        oauth_scope: "calendar",
        calendar_list: listed()
      )

    assert {:ok, %{id: id} = reconnected} =
             CallbackPersistence.upsert("google", user.id, nil, tokens("sub-1"))

    assert id == existing.id

    assert CalendarIntegrationSchema.decrypt_oauth_tokens(reconnected).access_token ==
             "new-access"
  end

  # The reconnect a paused integration's own "Reconnect" button starts: both
  # providers reactivate it, as connecting means wanting it active.
  test "reactivates a paused integration reconnected by id, for either provider" do
    user = insert(:user)

    for provider <- ["google", "outlook"] do
      paused =
        insert(:calendar_integration,
          user: user,
          provider: provider,
          provider_account_id: "#{provider}-account",
          oauth_scope: "calendar",
          is_active: false,
          calendar_list: listed()
        )

      assert {:ok, %{id: id, is_active: true}} =
               CallbackPersistence.upsert(
                 provider,
                 user.id,
                 paused.id,
                 tokens("#{provider}-account")
               )

      assert id == paused.id
    end
  end

  test "refuses a reconnect whose tokens belong to another account" do
    user = insert(:user)

    existing =
      insert(:calendar_integration,
        user: user,
        provider: "google",
        provider_account_id: "sub-1",
        oauth_scope: "calendar",
        calendar_list: listed()
      )

    assert {:error, _message} =
             CallbackPersistence.upsert("google", user.id, existing.id, tokens("sub-2"))

    assert CalendarIntegrationSchema.decrypt_oauth_tokens(Repo.reload!(existing)).access_token !=
             "new-access"
  end

  test "refuses a reconnect of another user's integration" do
    other = insert(:calendar_integration, provider: "google", calendar_list: listed())

    assert {:error, "Integration not found"} =
             CallbackPersistence.upsert("google", insert(:user).id, other.id, tokens(nil))
  end

  test "will not guess which integration an unidentified account belongs to" do
    user = insert(:user)
    insert(:calendar_integration, user: user, provider: "outlook", calendar_list: listed())

    assert {:error, "Could not identify your Outlook account." <> _rest} =
             CallbackPersistence.upsert("outlook", user.id, nil, tokens(nil))
  end

  # A reconnect proves the grant: the health streak behind any auto-pause
  # starts again, and a probe confirms the recovery straight away.
  test "resets the health of the integration it reconnects" do
    user = insert(:user)

    existing =
      insert(:calendar_integration,
        user: user,
        provider: "google",
        provider_account_id: "sub-1",
        oauth_scope: "calendar",
        calendar_list: listed()
      )

    assert {:ok, _reconnected} =
             CallbackPersistence.upsert("google", user.id, nil, tokens("sub-1"))

    assert_enqueued(
      worker: IntegrationHealthWorker,
      args: %{"type" => "calendar", "integration_id" => existing.id}
    )
  end

  # Out of use for a while, so its calendar list is read afresh even though
  # it still holds one.
  test "rediscovers the calendars of an integration it reactivates" do
    user = insert(:user)

    paused =
      insert(:calendar_integration,
        user: user,
        provider: "outlook",
        provider_account_id: "oid-paused",
        is_active: false,
        calendar_list: listed()
      )

    expect(OutlookCalendarAPIMock, :list_calendars, fn _integration ->
      {:ok, [%{"id" => "cal2", "name" => "Work", "isDefaultCalendar" => true}]}
    end)

    assert {:ok, %{id: id, is_active: true} = reactivated} =
             CallbackPersistence.upsert("outlook", user.id, nil, tokens("oid-paused"))

    assert id == paused.id
    assert Enum.map(reactivated.calendar_list, & &1.id) == ["cal2"]
  end

  describe "a reconnect of an integration that already lists its calendars" do
    @old_scope "https://graph.microsoft.com/Calendars.ReadWrite offline_access"
    @wider_scope @old_scope <> " https://graph.microsoft.com/Calendars.ReadWrite.Shared"

    defp listed_outlook(user, scope) do
      insert(:calendar_integration,
        user: user,
        provider: "outlook",
        provider_account_id: "oid-listed",
        oauth_scope: scope,
        calendar_list: [
          %{"id" => "own-default", "name" => "Calendar", "selected" => true},
          %{"id" => "own-projects", "name" => "Projects", "selected" => false}
        ]
      )
    end

    defp selection(integration),
      do: Map.new(integration.calendar_list, &{&1.id, &1.selected})

    # Every choice here differs from what a fresh discovery would give
    # (the default calendar selected, every other one not, all blocking), so
    # a callback that replaced the list rather than merging it fails.
    test "an upgrade that widens the scope lists the newly reachable calendars and keeps the host's choices" do
      user = insert(:user)

      existing =
        insert(:calendar_integration,
          user: user,
          provider: "outlook",
          provider_account_id: "oid-listed",
          oauth_scope: @old_scope,
          default_booking_calendar_id: "own-projects",
          calendar_list: [
            %{"id" => "own-default", "name" => "Calendar", "selected" => false},
            %{
              "id" => "own-projects",
              "name" => "Projects",
              "selected" => true,
              "blocks_availability" => false
            }
          ]
        )

      meeting_type =
        insert(:meeting_type,
          user: user,
          calendar_integration_id: existing.id,
          target_calendar_id: "own-projects"
        )

      expect(OutlookCalendarAPIMock, :list_calendars, fn _integration ->
        {:ok,
         [
           %{
             "id" => "own-default",
             "name" => "Calendar",
             "canEdit" => true,
             "isDefaultCalendar" => true,
             "owner" => %{"name" => "Host", "address" => "oid-listed@example.com"}
           },
           %{
             "id" => "own-projects",
             "name" => "Projects",
             "canEdit" => true,
             "owner" => %{"name" => "Host", "address" => "oid-listed@example.com"}
           },
           %{
             "id" => "alex-shared",
             "name" => "Calendar",
             "canEdit" => true,
             "owner" => %{"name" => "Alex Smith", "address" => "alex@example.com"}
           }
         ]}
      end)

      assert {:ok, %{id: id}} =
               CallbackPersistence.upsert(
                 "outlook",
                 user.id,
                 existing.id,
                 %{tokens("oid-listed") | scope: @wider_scope}
               )

      assert id == existing.id

      stored = Repo.reload!(existing)
      assert stored.oauth_scope == @wider_scope

      assert selection(stored) == %{
               "own-default" => false,
               "own-projects" => true,
               "alex-shared" => false
             }

      assert Map.new(stored.calendar_list, &{&1.id, &1.blocks_availability}) == %{
               "own-default" => true,
               "own-projects" => false,
               # Another person's newly listed calendar never starts blocking
               # until the host chooses it.
               "alex-shared" => false
             }

      assert stored.default_booking_calendar_id == "own-projects"

      assert %{calendar_integration_id: ^id, target_calendar_id: "own-projects"} =
               Repo.reload!(meeting_type)

      assert %{owner_name: "Alex Smith"} =
               Enum.find(stored.calendar_list, &(&1.id == "alex-shared"))
    end

    test "a reconnect with the same scope does not rediscover, however the scope is ordered" do
      user = insert(:user)
      existing = listed_outlook(user, @old_scope)

      # No expectation: a call to the mock would fail the test.
      reordered = "offline_access   https://graph.microsoft.com/Calendars.ReadWrite"

      assert {:ok, _reconnected} =
               CallbackPersistence.upsert(
                 "outlook",
                 user.id,
                 existing.id,
                 %{tokens("oid-listed") | scope: reordered}
               )

      assert selection(Repo.reload!(existing)) == %{
               "own-default" => true,
               "own-projects" => false
             }
    end

    test "a stored scope of nil counts as changed" do
      user = insert(:user)
      existing = listed_outlook(user, nil)

      expect(OutlookCalendarAPIMock, :list_calendars, fn _integration ->
        {:ok,
         [
           %{"id" => "own-default", "name" => "Calendar", "canEdit" => true},
           %{"id" => "extra", "name" => "Extra", "canEdit" => true}
         ]}
      end)

      assert {:ok, _reconnected} =
               CallbackPersistence.upsert(
                 "outlook",
                 user.id,
                 existing.id,
                 %{tokens("oid-listed") | scope: @old_scope}
               )

      assert %{"extra" => false} = Map.take(selection(Repo.reload!(existing)), ["extra"])
    end

    test "a failed rediscovery after an upgrade still completes the reconnect" do
      user = insert(:user)
      existing = listed_outlook(user, @old_scope)

      expect(OutlookCalendarAPIMock, :list_calendars, fn _integration ->
        {:error, :server_error, "Graph answered 500"}
      end)

      assert {:ok, %{id: id}} =
               CallbackPersistence.upsert(
                 "outlook",
                 user.id,
                 existing.id,
                 %{tokens("oid-listed") | scope: @wider_scope}
               )

      assert id == existing.id

      stored = Repo.reload!(existing)
      assert stored.oauth_scope == @wider_scope

      assert CalendarIntegrationSchema.decrypt_oauth_tokens(stored).access_token == "new-access"
      assert selection(stored) == %{"own-default" => true, "own-projects" => false}
    end
  end
end
