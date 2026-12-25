defmodule Tymeslot.Integrations.Calendar.Exchange.BookingWriteBackTest do
  @moduledoc """
  The journey the write path exists for: a meeting booked against an Exchange
  mailbox reaches that mailbox, and can then be rescheduled and cancelled
  there.

  Everything between the meeting and the SOAP body is real — the booking client
  resolution, the provider adapter, the event builder, the request builders —
  and only the HTTP boundary is stubbed. The unit tests beside this one pin the
  bodies; what this pins is that a booking actually travels the whole way, and
  that the item id the server assigns comes back and is persisted, since
  without that every later update addresses an item Exchange never issued.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory

  @moduletag :integrations
  @moduletag :calendar
  @moduletag :integration

  alias Ecto.Changeset
  alias Plug.Conn
  alias Req.Test, as: ReqTest
  alias Tymeslot.ExchangeCase
  alias Tymeslot.ExchangeFixtures
  alias Tymeslot.Integrations.Calendar.CalendarEntry
  alias Tymeslot.Integrations.Calendar.Runtime.BookingIntegrationResolver
  alias Tymeslot.Meetings.CalendarEventSync
  alias Tymeslot.Meetings.MeetingQueries
  alias Tymeslot.Repo
  alias Tymeslot.Security.Encryption
  alias Tymeslot.Workers.CalendarEventWorker
  alias Tymeslot.Workers.EmailWorker

  @base_url "https://mail.example.com/EWS/Exchange.asmx"
  @folder_id "AAAAAHWP+wXiGGhNkiDQ+d65ZYgBAAEAAAA="
  @item_id "AAAAAHWP+wXiGGhNkiDQ+d65ZYgHAAEAAAM="

  setup do
    with_scoped_config(:tymeslot, :http_client_module, Tymeslot.Infrastructure.HTTPClient)

    # The suite points `:calendar_module` at a Mox double, which is right for
    # every test that only cares that a sync was *asked for*. This one is about
    # what actually reaches the mailbox, so the real implementation runs and
    # the HTTP boundary is the only thing stubbed.
    #
    # `Calendar.Runtime.Operations` and not `Calendar.Events`: both read this same key,
    # so pointing it at the `Events` facade makes it delegate to itself and
    # spin. `Operations` is what `Events` resolves to when the key is unset,
    # which is the production arrangement.
    with_scoped_config(
      :tymeslot,
      :calendar_module,
      Tymeslot.Integrations.Calendar.Runtime.Operations
    )

    ExchangeCase.reset_breaker(@base_url)

    user = insert(:user)

    integration =
      insert(:calendar_integration,
        user: user,
        provider: "exchange",
        base_url: @base_url,
        username_encrypted: Encryption.encrypt("user@example.com"),
        password_encrypted: Encryption.encrypt("secret"),
        provider_account_email: "user@example.com",
        default_booking_calendar_id: @folder_id,
        calendar_list: [
          %CalendarEntry{id: @folder_id, name: "Calendar", selected: true, read_only: false}
        ]
      )

    insert(:profile, user: user, primary_calendar_integration_id: integration.id)

    meeting =
      insert(:meeting,
        organizer_user_id: user.id,
        title: "Intro call",
        start_time: ~U[2026-10-05 09:00:00Z],
        end_time: ~U[2026-10-05 09:30:00Z]
      )

    %{user: user, integration: integration, meeting: meeting}
  end

  test "a booking is written to the mailbox and its item id persisted", %{
    integration: integration,
    meeting: meeting
  } do
    capture_bodies(create_response())

    assert :ok = CalendarEventSync.create(meeting.id, 1)

    body = sent_create()
    assert body =~ "<m:CreateItem"
    assert body =~ "<t:Subject>Intro call</t:Subject>"
    assert body =~ "<t:Start>2026-10-05T09:00:00Z</t:Start>"
    # The nominated folder, not the mailbox default: a booking landing in the
    # wrong folder is one the organiser's grid may never show.
    assert body =~ ~s(<t:FolderId Id="#{@folder_id}"/>)

    {:ok, reloaded} = MeetingQueries.get_meeting(meeting.id)

    # The whole reason `create_event/2` answers `%{id: _}`. Persisted as a uid
    # instead, every later update would address an item EWS never issued.
    assert reloaded.provider_event_id == @item_id
    assert reloaded.calendar_integration_id == integration.id
  end

  # A domain controller restarting refuses a login it accepts a minute later.
  # The booking still reaches the mailbox, and the mailbox stays a booking
  # target without its owner reconnecting anything.
  test "a booking whose login is refused once is written by the retry", %{
    integration: integration,
    meeting: meeting
  } do
    ReqTest.stub(:tymeslot_http, fn conn -> Conn.resp(conn, 401, "Unauthorized") end)

    job = %{"action" => "create", "meeting_id" => meeting.id}
    assert {:error, :login_refused} = perform_job(CalendarEventWorker, job, attempt: 1)

    refute_enqueued(worker: EmailWorker)
    refute Repo.reload!(integration).needs_reauth
    assert %{id: target} = BookingIntegrationResolver.resolve(meeting.organizer_user_id)
    assert target == integration.id

    capture_bodies(create_response())
    assert :ok = perform_job(CalendarEventWorker, job, attempt: 2)

    assert sent_body() =~ "<m:CreateItem"
    {:ok, reloaded} = MeetingQueries.get_meeting(meeting.id)
    assert reloaded.provider_event_id == @item_id
  end

  # Exchange answers a throttled request in two forms, both naming the wait.
  test "a booking written while the server is busy waits for as long as it asked", %{
    meeting: meeting
  } do
    hint = [{"BackOffMilliseconds", 90_000}]
    job = %{"action" => "create", "meeting_id" => meeting.id}

    ExchangeCase.respond_with(
      500,
      ExchangeCase.fault_envelope("Busy.", code: "ErrorServerBusy", values: hint)
    )

    assert {:snooze, 90} = perform_job(CalendarEventWorker, job)

    ExchangeCase.respond_with(
      200,
      ExchangeFixtures.failed_response("CreateItem", "ErrorServerBusy", hint)
    )

    assert {:snooze, 90} = perform_job(CalendarEventWorker, job)
    refute_enqueued(worker: EmailWorker)
  end

  test "a booking written while the server is busy waits a default time when none is named", %{
    meeting: meeting
  } do
    ExchangeCase.respond_with(500, ExchangeCase.fault_envelope("Busy.", code: "ErrorServerBusy"))

    job = %{"action" => "create", "meeting_id" => meeting.id}
    assert {:snooze, 300} = perform_job(CalendarEventWorker, job)
    refute_enqueued(worker: EmailWorker)
  end

  test "a booking the mailbox may not take is given up on at once and its host told", %{
    meeting: meeting
  } do
    denied = ExchangeFixtures.failed_response("CreateItem", "ErrorAccessDenied")
    ExchangeCase.respond_with(200, denied)

    job = %{"action" => "create", "meeting_id" => meeting.id}
    assert {:discard, "Calendar refused the request"} = perform_job(CalendarEventWorker, job)

    assert_enqueued(
      worker: EmailWorker,
      args: %{
        "action" => "send_calendar_sync_error",
        "meeting_id" => meeting.id,
        "error_reason" => "refused"
      }
    )
  end

  # A server that has lost its sign-in backend refuses a valid login this way.
  test "a booking refused with a bare 403 is retried", %{meeting: meeting} do
    ExchangeCase.respond_with(403, "Forbidden")

    job = %{"action" => "create", "meeting_id" => meeting.id}
    assert {:error, :forbidden} = perform_job(CalendarEventWorker, job, attempt: 1)
    refute_enqueued(worker: EmailWorker)
  end

  test "a reschedule updates the item the create returned", %{meeting: meeting} do
    capture_bodies(create_response())
    assert :ok = CalendarEventSync.create(meeting.id, 1)
    sent_create()

    {:ok, created} = MeetingQueries.get_meeting(meeting.id)

    {:ok, moved} =
      created
      |> Changeset.change(%{
        start_time: ~U[2026-10-06 14:00:00Z],
        end_time: ~U[2026-10-06 14:30:00Z]
      })
      |> Repo.update()

    capture_bodies(ExchangeCase.update_response())

    assert :ok = CalendarEventSync.update(moved.id, 1)

    body = sent_update()
    assert body =~ "<m:UpdateItem"
    assert body =~ ~s(<t:ItemId Id="#{@item_id}"/>)
    assert body =~ "<t:Start>2026-10-06T14:00:00Z</t:Start>"
  end

  test "a cancellation removes the item, and a vanished one is not an error", %{meeting: meeting} do
    capture_bodies(create_response())
    assert :ok = CalendarEventSync.create(meeting.id, 1)
    sent_create()

    # The deletion only runs once the meeting no longer expects an event, which
    # is what cancelling it establishes.
    {:ok, cancelled} = MeetingQueries.get_meeting(meeting.id)

    cancelled
    |> Changeset.change(%{status: :cancelled, cancelled_at: DateTime.utc_now(:second)})
    |> Repo.update!()

    capture_bodies(
      ExchangeCase.soap_envelope("""
      <m:DeleteItemResponse>
        <m:ResponseMessages>
          <m:DeleteItemResponseMessage ResponseClass="Error">
            <m:ResponseCode>ErrorItemNotFound</m:ResponseCode>
          </m:DeleteItemResponseMessage>
        </m:ResponseMessages>
      </m:DeleteItemResponse>
      """)
    )

    # Someone deleted the meeting in Outlook first. Cancelling in Tymeslot must
    # still succeed: the desired end state is already the actual one.
    assert :ok = CalendarEventSync.delete(meeting.id, 1)

    assert sent_body() =~ "<m:DeleteItem"
  end

  # --- Helpers ---

  defp create_response do
    ExchangeCase.response_envelope("CreateItem", """
    <m:Items>
      <t:CalendarItem><t:ItemId Id="#{@item_id}" ChangeKey="CK=="/></t:CalendarItem>
    </m:Items>
    """)
  end

  # Every request's body but a create's search for an item an earlier attempt
  # wrote, which finds none.
  defp capture_bodies(response) do
    test_pid = self()

    ReqTest.stub(:tymeslot_http, fn conn ->
      {:ok, body, conn} = Conn.read_body(conn)
      search? = body =~ "<m:FindItem"
      unless search?, do: send(test_pid, {:request_body, body})

      conn
      |> Conn.put_resp_content_type("text/xml")
      |> Conn.resp(
        200,
        if(search?, do: ExchangeFixtures.empty_find_item_response(), else: response)
      )
    end)
  end

  defp sent_body do
    assert_received {:request_body, body}
    body
  end

  # The UID the server gave the item is read back after the create.
  defp sent_create do
    body = sent_body()
    assert sent_body() =~ "<m:GetItem"
    body
  end

  # An update that carries notes first reads which form the item holds them in.
  defp sent_update do
    assert sent_body() =~ "<m:GetItem"
    sent_body()
  end
end
