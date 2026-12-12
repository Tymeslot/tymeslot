defmodule Tymeslot.Integrations.Calendar.Exchange.DelegatedMailboxUpdateTest do
  @moduledoc """
  Changing the other people's mailboxes a connected Exchange integration
  lists, through `Calendar.update_exchange_delegated_mailboxes/3`: the new
  list is discovered before anything is stored, so a mailbox the server
  refuses leaves the integration exactly as it was.
  """

  # async: false so `Mox.set_mox_from_context/1` puts the mock in global mode:
  # the discovery runs its HTTP call inside a circuit-breaker process, which
  # holds no Mox allowance of its own.
  use Tymeslot.DataCase, async: false

  import Mox
  import Tymeslot.Factory

  alias Tymeslot.ExchangeFixtures
  alias Tymeslot.Integrations.Calendar
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.EventRole
  alias Tymeslot.Integrations.Calendar.Exchange.Provider
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema
  alias Tymeslot.Integrations.Calendar.Runtime.BookingIntegrationResolver
  alias Tymeslot.Integrations.Calendar.Selection
  alias Tymeslot.Integrations.Calendar.Shared.DiscoveryCache

  @moduletag :integrations
  @moduletag :calendar
  @moduletag sync: :global_state

  setup :verify_on_exit!

  setup do
    DiscoveryCache.clear_all()
    %{user: insert(:user)}
  end

  defp exchange(user, attrs \\ []) do
    insert(
      :calendar_integration,
      Keyword.merge(
        [
          user: user,
          provider: "exchange",
          base_url: "https://mail.example.com/EWS/Exchange.asmx",
          provider_account_email: "sam@example.com",
          calendar_list: [own_calendar()]
        ],
        attrs
      )
    )
  end

  defp own_calendar,
    do: %{
      "id" => "cal-1",
      "path" => "cal-1",
      "name" => "Calendar",
      "selected" => true,
      "primary" => true
    }

  defp alex_calendar(selected?),
    do: %{
      "id" => "alex-cal",
      "path" => "alex-cal",
      "name" => "Calendar",
      "selected" => selected?,
      "owner_address" => "alex@example.com"
    }

  defp cached(integration, calendar_id, role) do
    insert(:provider_calendar_event,
      calendar_integration: integration,
      provider: "exchange",
      provider_calendar_id: calendar_id,
      role: role
    )
  end

  defp stored(integration), do: Repo.get!(CalendarIntegrationSchema, integration.id)

  defp stub_discovery(delegated, names \\ %{}) do
    test_pid = self()

    stub(Tymeslot.HTTPClientMock, :post, fn _url, body, _headers, _opts ->
      send(test_pid, :discovered)

      {:ok,
       %Req.Response{
         status: 200,
         body:
           ExchangeFixtures.discovery_response(
             body,
             ExchangeFixtures.find_folder_response(),
             delegated,
             names
           )
       }}
    end)
  end

  describe "update_exchange_delegated_mailboxes/3" do
    test "stores the list with the calendars it finds, a new one switched off", %{user: user} do
      integration = exchange(user)

      stub_discovery(%{
        "alex@example.com" => ExchangeFixtures.get_folder_response("alex-cal", "Calendar")
      })

      assert {:ok, _updated} =
               Calendar.update_exchange_delegated_mailboxes(user.id, integration.id, [
                 "Alex@Example.com"
               ])

      row = stored(integration)
      assert row.delegated_mailboxes == ["alex@example.com"]

      assert Enum.map(row.calendar_list, &{&1.id, &1.owner_address, &1.selected}) == [
               {"cal-1", nil, true},
               {"alex-cal", "alex@example.com", false}
             ]
    end

    test "drops a removed mailbox's calendar without recording it as gone from the server",
         %{user: user} do
      integration =
        exchange(user,
          delegated_mailboxes: ["alex@example.com"],
          calendar_list: [own_calendar(), alex_calendar(true)]
        )

      stub_discovery(%{})

      assert {:ok, _updated} =
               Calendar.update_exchange_delegated_mailboxes(user.id, integration.id, [])

      row = stored(integration)
      assert row.delegated_mailboxes == []
      assert Enum.map(row.calendar_list, & &1.id) == ["cal-1"]
      # The owner removed it; the "your server stopped listing" notice and
      # email are for calendars that went without them.
      assert row.removed_calendars == []
    end

    # With no other person's mailbox left, the availability read takes the
    # integration's cached rows whole, so the removed mailbox's busy time
    # would block until the next sync.
    test "drops a removed mailbox's cached rows, so its busy time stops blocking at once",
         %{user: user} do
      integration =
        exchange(user,
          delegated_mailboxes: ["alex@example.com"],
          calendar_list: [own_calendar(), alex_calendar(true)]
        )

      own = cached(integration, "mailbox", EventRole.busy_only())
      _alex_busy = cached(integration, "alex-cal", EventRole.busy_only())
      _alex_item = cached(integration, "alex-cal", EventRole.display_only())

      stub_discovery(%{})

      assert {:ok, _updated} =
               Calendar.update_exchange_delegated_mailboxes(user.id, integration.id, [])

      assert Enum.map(Repo.all(ProviderCalendarEventSchema), & &1.id) == [own.id]

      assert {:ok, [event]} =
               Provider.list_events(stored(integration),
                 start_time: DateTime.add(DateTime.utc_now(), -1, :day),
                 end_time: DateTime.add(DateTime.utc_now(), 1, :day)
               )

      assert event.uid == own.uid
    end

    # The login keeps its rights to the removed mailbox, so a nomination left
    # in place would keep booking into that person's calendar.
    test "clears the default booking calendar when it was a removed mailbox's", %{user: user} do
      integration =
        exchange(user,
          delegated_mailboxes: ["alex@example.com"],
          default_booking_calendar_id: "alex-cal",
          calendar_list: [own_calendar(), alex_calendar(true)]
        )

      stub_discovery(%{})

      assert {:ok, _updated} =
               Calendar.update_exchange_delegated_mailboxes(user.id, integration.id, [])

      assert stored(integration).default_booking_calendar_id == nil
    end

    test "keeps a default booking calendar the removal leaves listed", %{user: user} do
      integration =
        exchange(user,
          delegated_mailboxes: ["alex@example.com"],
          default_booking_calendar_id: "cal-1",
          calendar_list: [own_calendar(), alex_calendar(true)]
        )

      stub_discovery(%{})

      assert {:ok, _updated} =
               Calendar.update_exchange_delegated_mailboxes(user.id, integration.id, [])

      assert stored(integration).default_booking_calendar_id == "cal-1"
    end

    test "refuses to remove a mailbox a meeting type books into, naming it", %{user: user} do
      integration =
        exchange(user,
          delegated_mailboxes: ["alex@example.com"],
          default_booking_calendar_id: "alex-cal",
          calendar_list: [own_calendar(), alex_calendar(true)]
        )

      insert(:meeting_type,
        user: user,
        name: "Intro call",
        calendar_integration_id: integration.id,
        target_calendar_id: "alex-cal"
      )

      before = stored(integration)
      stub_discovery(%{})

      assert {:error, {:meeting_types_book_into_removed_mailbox, ["Intro call"]}} =
               Calendar.update_exchange_delegated_mailboxes(user.id, integration.id, [])

      row = stored(integration)
      assert row.delegated_mailboxes == ["alex@example.com"]
      assert row.calendar_list == before.calendar_list
      assert row.default_booking_calendar_id == "alex-cal"
    end

    test "an archived meeting type, which takes no bookings, does not hold a removal back", %{
      user: user
    } do
      integration =
        exchange(user,
          delegated_mailboxes: ["alex@example.com"],
          calendar_list: [own_calendar(), alex_calendar(true)]
        )

      meeting_type =
        insert(:meeting_type,
          user: user,
          is_archived: true,
          calendar_integration_id: integration.id,
          target_calendar_id: "alex-cal"
        )

      stub_discovery(%{})

      assert {:ok, _updated} =
               Calendar.update_exchange_delegated_mailboxes(user.id, integration.id, [])

      assert stored(integration).delegated_mailboxes == []

      # Brought back, or copied, it still names the removed calendar, and
      # the login can usually still write there: its bookings go into the
      # login's own calendar instead.
      booking_client =
        %{meeting_type | is_archived: false}
        |> BookingIntegrationResolver.resolve()
        |> Provider.build_booking_client_config()

      assert booking_client.booking_folder_id == "cal-1"
    end

    test "stores nothing when the server refuses a mailbox", %{user: user} do
      integration = exchange(user)
      before = stored(integration)

      stub_discovery(%{
        "jo@example.com" => ExchangeFixtures.failed_response("GetFolder", "ErrorAccessDenied")
      })

      assert {:error, message} =
               Calendar.update_exchange_delegated_mailboxes(user.id, integration.id, [
                 "jo@example.com"
               ])

      assert message =~ "Tymeslot could not open the calendar of jo@example.com"

      row = stored(integration)
      assert row.delegated_mailboxes == before.delegated_mailboxes
      assert row.calendar_list == before.calendar_list
    end

    test "refuses an invalid address without reaching the server", %{user: user} do
      integration = exchange(user)
      expect(Tymeslot.HTTPClientMock, :post, 0, fn _url, _body, _headers, _opts -> :unused end)

      assert {:error, %Ecto.Changeset{} = changeset} =
               Calendar.update_exchange_delegated_mailboxes(user.id, integration.id, [
                 "not an address"
               ])

      assert Keyword.has_key?(changeset.errors, :delegated_mailboxes)
      assert stored(integration).delegated_mailboxes == []
    end

    test "refuses the login's own mailbox", %{user: user} do
      integration = exchange(user)

      assert {:error, %Ecto.Changeset{} = changeset} =
               Calendar.update_exchange_delegated_mailboxes(user.id, integration.id, [
                 "sam@example.com"
               ])

      assert {"is your own mailbox", _opts} = changeset.errors[:delegated_mailboxes]
    end

    test "refuses another user's integration", %{user: user} do
      integration = exchange(insert(:user))

      assert {:error, :not_found} =
               Calendar.update_exchange_delegated_mailboxes(user.id, integration.id, [
                 "alex@example.com"
               ])

      refute_received :discovered
      assert stored(integration).delegated_mailboxes == []
    end

    test "refuses an integration of another provider", %{user: user} do
      integration = insert(:calendar_integration, user: user, provider: "google")

      assert {:error, :not_exchange} =
               Calendar.update_exchange_delegated_mailboxes(user.id, integration.id, [
                 "alex@example.com"
               ])

      assert stored(integration).delegated_mailboxes == []
    end
  end

  describe "the owner's name on a delegated mailbox's calendar" do
    test "is stored as discovered, and kept when a later lookup finds no one", %{user: user} do
      integration =
        exchange(user,
          delegated_mailboxes: ["alex@example.com"],
          calendar_list: [
            own_calendar(),
            Map.put(alex_calendar(true), "owner_name", "Alex Example")
          ]
        )

      # Alex's lookup finds no one this time; Jo's names her.
      stub_discovery(
        %{
          "alex@example.com" => ExchangeFixtures.get_folder_response("alex-cal", "Calendar"),
          "jo@example.com" => ExchangeFixtures.get_folder_response("jo-cal", "Calendar")
        },
        %{
          "jo@example.com" =>
            ExchangeFixtures.resolve_names_response([{"Jo Example", "jo@example.com"}])
        }
      )

      assert {:ok, _updated} =
               Calendar.update_exchange_delegated_mailboxes(user.id, integration.id, [
                 "alex@example.com",
                 "jo@example.com"
               ])

      assert Enum.map(stored(integration).calendar_list, &{&1.id, &1.owner_name}) == [
               {"cal-1", nil},
               {"alex-cal", "Alex Example"},
               {"jo-cal", "Jo Example"}
             ]
    end

    test "takes a newly resolved name over the stored one", %{user: user} do
      integration =
        exchange(user,
          delegated_mailboxes: ["alex@example.com"],
          calendar_list: [own_calendar(), Map.put(alex_calendar(true), "owner_name", "Alex Old")]
        )

      renamed = Map.put(alex_calendar(true), "owner_name", "Alex New")

      assert {:ok, {_updated, _merged}} =
               Selection.persist_discovered(stored(integration), [own_calendar(), renamed])

      assert Enum.map(stored(integration).calendar_list, & &1.owner_name) == [nil, "Alex New"]
    end
  end

  # A calendar list refresh discovers with the mailboxes the integration
  # listed when it started; it is stored after a change to that list.
  describe "a calendar list refresh that discovered with the list before a change" do
    test "does not bring back the calendar of a mailbox removed meanwhile", %{user: user} do
      integration = exchange(user, delegated_mailboxes: [])
      stale = %{stored(integration) | delegated_mailboxes: ["alex@example.com"]}

      assert {:ok, {_updated, _merged}} =
               Selection.persist_discovered(stale, [own_calendar(), alex_calendar(false)])

      assert Enum.map(stored(integration).calendar_list, & &1.id) == ["cal-1"]
    end

    test "keeps the calendar of a mailbox added meanwhile, without reporting it gone", %{
      user: user
    } do
      integration =
        exchange(user,
          delegated_mailboxes: ["alex@example.com"],
          calendar_list: [own_calendar(), alex_calendar(true)]
        )

      stale = %{stored(integration) | delegated_mailboxes: []}

      assert {:ok, {_updated, _merged}} = Selection.persist_discovered(stale, [own_calendar()])

      row = stored(integration)

      assert Enum.map(row.calendar_list, &{&1.id, &1.selected}) == [
               {"cal-1", true},
               {"alex-cal", true}
             ]

      assert row.removed_calendars == []
    end
  end
end
