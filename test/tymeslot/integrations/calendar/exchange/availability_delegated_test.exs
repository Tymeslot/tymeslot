defmodule Tymeslot.Integrations.Calendar.Exchange.AvailabilityDelegatedTest do
  @moduledoc """
  Pins which mailboxes `Exchange.Provider.list_busy_intervals/2` asks: the
  login's own, always, and each other person's mailbox whose calendar the
  owner selected and set to block, once per address; and how a failure is
  named, and kept to its mailbox by `read_busy_intervals/2`.

  The stubs answer by the address in the request body, so an interval in the
  answer proves which mailbox was asked for it.
  """

  use Tymeslot.ExchangeCase, async: true

  @moduletag :integrations
  @moduletag :calendar

  alias Tymeslot.ExchangeFixtures
  alias Tymeslot.Integrations.Calendar.CalendarEntry
  alias Tymeslot.Integrations.Calendar.Exchange.Provider

  @own "room@example.com"
  @alex "alex@example.com"

  @busy %{
    @own => [{"2026-09-01T09:00:00Z", "2026-09-01T10:00:00Z"}],
    @alex => [{"2026-09-01T11:00:00Z", "2026-09-01T12:00:00Z"}]
  }

  describe "list_busy_intervals/2 with delegated mailboxes" do
    test "a blocking delegated mailbox adds its busy times" do
      stub_mailboxes(%{})

      assert {:ok, intervals} =
               Provider.list_busy_intervals(config_with([alex_calendar()]), range())

      # Alex's interval is tagged with his calendar, so it is cached apart
      # from the login's own and blocks only while that calendar does.
      assert intervals
             |> Enum.map(&{&1.start_at, &1.end_at, Map.get(&1, :calendar_id)})
             |> Enum.sort() == [
               {~U[2026-09-01 09:00:00Z], ~U[2026-09-01 10:00:00Z], nil},
               {~U[2026-09-01 11:00:00Z], ~U[2026-09-01 12:00:00Z], "alex-cal"}
             ]

      assert Enum.sort(asked()) == [@alex, @own]
    end

    test "a delegated mailbox that does not block is not asked" do
      stub_mailboxes(%{})

      assert {:ok, [interval]} =
               Provider.list_busy_intervals(
                 config_with([alex_calendar(blocks_availability: false)]),
                 range()
               )

      assert interval.start_at == ~U[2026-09-01 09:00:00Z]
      assert asked() == [@own]
    end

    test "a delegated mailbox that is not selected is not asked" do
      stub_mailboxes(%{})

      assert {:ok, [interval]} =
               Provider.list_busy_intervals(
                 config_with([alex_calendar(selected: false)]),
                 range()
               )

      assert interval.start_at == ~U[2026-09-01 09:00:00Z]
      assert asked() == [@own]
    end

    test "the own mailbox is asked whatever its own calendars are set to" do
      # The own read stands for the whole mailbox and never consults the list,
      # so a main calendar switched off or missing cannot drop its busy time.
      stub_mailboxes(%{})

      own_main = %CalendarEntry{id: "own-cal", name: "Calendar", primary: true, selected: false}

      assert {:ok, [interval]} = Provider.list_busy_intervals(config_with([own_main]), range())

      assert interval.start_at == ~U[2026-09-01 09:00:00Z]
      assert asked() == [@own]
    end

    # A fault or an unreadable answer is the server's, not the mailbox's, so
    # it is passed on as the login's own read would pass it on.
    test "a delegated mailbox's failure fails availability" do
      stub_mailboxes(%{@alex => fault_envelope("The mailbox could not be opened.")})

      assert {:error, {:soap_fault, "The mailbox could not be opened."}} =
               Provider.list_busy_intervals(config_with([alex_calendar()]), range())

      assert Enum.sort(asked()) == [@alex, @own]
    end

    test "a delegated mailbox's empty answer fails availability rather than reading as free" do
      stub_mailboxes(%{@alex => ExchangeFixtures.empty_availability_response()})

      assert {:error, :no_response_code} =
               Provider.list_busy_intervals(config_with([alex_calendar()]), range())
    end

    test "a server error on a delegated mailbox keeps the meaning it has for the login's own" do
      stub_mailboxes(%{@alex => {503, "Service Unavailable"}})

      assert {:error, :server_error} =
               Provider.list_busy_intervals(config_with([alex_calendar()]), range())
    end

    test "a delegated mailbox the login may not read is named as refused" do
      stub_mailboxes(%{
        @alex => ExchangeFixtures.refused_availability_response("ErrorNoFreeBusyAccess")
      })

      assert {:error, {:delegated_mailbox_unreachable, @alex, :permission}} =
               Provider.list_busy_intervals(config_with([alex_calendar()]), range())
    end

    test "a delegated mailbox the server does not have is named as missing" do
      stub_mailboxes(%{
        @alex => ExchangeFixtures.refused_availability_response("ErrorMailRecipientNotFound")
      })

      assert {:error, {:delegated_mailbox_unreachable, @alex, :not_found}} =
               Provider.list_busy_intervals(config_with([alex_calendar()]), range())
    end

    test "the own mailbox's failure is not attributed to a delegated one" do
      stub_mailboxes(%{@own => ExchangeFixtures.empty_availability_response()})

      assert {:error, :no_response_code} =
               Provider.list_busy_intervals(config_with([alex_calendar()]), range())

      assert asked() == [@own]
    end

    test "the same address listed twice is asked once" do
      stub_mailboxes(%{})

      calendars = [
        alex_calendar(),
        alex_calendar(id: "alex-cal-renamed", name: "Alex (renamed)")
      ]

      assert {:ok, intervals} = Provider.list_busy_intervals(config_with(calendars), range())

      assert intervals |> Enum.map(&Map.get(&1, :calendar_id)) |> Enum.sort(:desc) == [
               "alex-cal",
               nil
             ]

      assert Enum.sort(asked()) == [@alex, @own]
    end
  end

  describe "read_busy_intervals/2" do
    test "answers each mailbox on its own, so a refused one leaves the login's busy time" do
      stub_mailboxes(%{
        @alex => ExchangeFixtures.refused_availability_response("ErrorNoFreeBusyAccess")
      })

      assert {:ok,
              [
                {"mailbox", {:ok, [own]}},
                {"alex-cal", {:error, {:delegated_mailbox_unreachable, @alex, :permission}}}
              ]} = Provider.read_busy_intervals(config_with([alex_calendar()]), range())

      assert own.start_at == ~U[2026-09-01 09:00:00Z]
    end

    test "fails as a whole when the login's own read fails" do
      stub_mailboxes(%{@own => {503, "Service Unavailable"}})

      assert {:error, :server_error} =
               Provider.read_busy_intervals(config_with([alex_calendar()]), range())

      assert @alex not in asked()
    end
  end

  defp config_with(calendar_list),
    do: config(provider_account_email: @own, calendar_list: calendar_list)

  defp alex_calendar(overrides \\ []) do
    struct!(
      %CalendarEntry{
        id: "alex-cal",
        name: "Calendar",
        owner_address: @alex,
        selected: true,
        blocks_availability: true
      },
      overrides
    )
  end

  # Answers each `GetUserAvailability` by the mailbox it names: `overrides`
  # where it has an answer for that address (a body, or `{status, body}`),
  # else the mailbox's busy hour. Every address asked is reported to the test
  # process.
  defp stub_mailboxes(overrides) do
    test_pid = self()

    ReqTest.stub(:tymeslot_http, fn conn ->
      {:ok, body, conn} = Conn.read_body(conn)
      [_match, address] = Regex.run(~r|<t:Address>([^<]+)</t:Address>|, body)
      send(test_pid, {:asked, address})

      {status, response} =
        case Map.get(overrides, address) do
          nil -> {200, ExchangeFixtures.availability_response(Map.fetch!(@busy, address))}
          {status, body} -> {status, body}
          body -> {200, body}
        end

      conn
      |> Conn.put_resp_content_type("text/xml")
      |> Conn.resp(status, response)
    end)
  end

  defp asked, do: asked([])

  defp asked(acc) do
    receive do
      {:asked, address} -> asked([address | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp range, do: [start_time: ~U[2026-09-01 00:00:00Z], end_time: ~U[2026-09-08 00:00:00Z]]
end
