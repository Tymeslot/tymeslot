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
    do: %{"id" => "cal-1", "path" => "cal-1", "name" => "Calendar", "selected" => true}

  defp alex_calendar(selected?),
    do: %{
      "id" => "alex-cal",
      "path" => "alex-cal",
      "name" => "Calendar",
      "selected" => selected?,
      "owner_address" => "alex@example.com"
    }

  defp stored(integration), do: Repo.get!(CalendarIntegrationSchema, integration.id)

  defp stub_discovery(delegated) do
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
             delegated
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
end
