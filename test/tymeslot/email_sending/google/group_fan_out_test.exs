defmodule Tymeslot.EmailSending.Google.GroupFanOutTest do
  @moduledoc """
  A group meeting's emails, one job per seat, through a Google account that
  takes two sends at a time: the email queue's ten workers run the jobs at
  once, so most of them find no free slot, many times over.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :emails
  @moduletag :integration

  import Tymeslot.ConfigTestHelpers
  import Tymeslot.EmailSendingTestHelpers
  import Tymeslot.Test.OAuthProviderStub, only: [stub_provider: 1]

  alias Plug.Conn
  alias Req.Test, as: ReqTest
  alias Tymeslot.Emails.EmailScheduler
  alias Tymeslot.Emails.EmailService
  alias Tymeslot.EmailSending.{Connections, SendingIdentitySchema}
  alias Tymeslot.Infrastructure.Tasks
  alias Tymeslot.Workers.EmailWorker

  @send_path "/gmail/v1/users/me/messages/send"
  @queue_workers 10

  setup :offer_google_sending

  setup do
    with_scoped_config(:tymeslot, email_service_module: EmailService)
    owner = insert(:user)
    identity = saved_google_identity(owner)
    start_time = DateTime.utc_now() |> DateTime.add(7, :day) |> DateTime.truncate(:second)

    meeting =
      insert(:group_meeting,
        organizer_user_id: owner.id,
        capacity: 100,
        start_time: start_time,
        end_time: DateTime.add(start_time, 60, :minute)
      )

    %{identity: identity, meeting: meeting}
  end

  test "every seat gets its email, once, however often its job found no free slot",
       %{meeting: meeting} do
    seats = schedule_reminders(meeting, 30)
    hold_sends()

    {recipients, waits} = drain_with_all_workers()

    assert Enum.sort(recipients) == Enum.sort(seats)

    # Busier than the slots by far, or the test shows nothing.
    assert waits > 2 * length(seats)

    jobs = Repo.all(from(j in Oban.Job, where: j.worker == ^inspect(EmailWorker)))
    assert length(jobs) == length(seats)

    # No job failed on the way, spent an attempt on waiting or was given more.
    assert Enum.reject(jobs, fn job ->
             job.state == "completed" and job.errors == [] and job.attempt == 1 and
               job.max_attempts == 10
           end) == []

    assert Enum.sum_by(jobs, &(&1.meta["slot_waits"] || 0)) == waits
  end

  test "a job that has met a full account longer than any provider outage still sends",
       %{meeting: meeting} do
    [seat] = schedule_reminders(meeting, 1)
    holders = for _slot <- 1..Connections.limit(:google), do: hold_slot(meeting.organizer_user_id)

    for _run <- 1..25, do: assert(%{snoozed: 1, failure: 0, discard: 0} = drain_one())

    refute_received {:provider_request, _method, _path, _params, _authorization}
    Enum.each(holders, &release_slot/1)
    stub_provider(%{@send_path => %{"id" => "message-1"}})

    assert %{success: 1} = drain_one()
    assert_received {:provider_request, "POST", @send_path, _params, _authorization}
    assert [%{state: "completed", errors: []}] = seat_jobs(seat)
  end

  test "Google's own rate limit is waited out as a provider's, not as a taken slot",
       %{meeting: meeting, identity: identity} do
    [seat] = schedule_reminders(meeting, 1)

    stub_provider(%{
      @send_path => fn conn ->
        conn
        |> Conn.put_status(429)
        |> ReqTest.json(%{
          "error" => %{
            "code" => 429,
            "message" => "Too many",
            "errors" => [%{"reason" => "rateLimitExceeded", "message" => "Too many"}]
          }
        })
      end
    })

    for expected_wait <- [60, 120] do
      assert %{snoozed: 1} = drain_one()
      assert [%{state: "scheduled"} = job] = seat_jobs(seat)
      assert_in_delta DateTime.diff(job.scheduled_at, DateTime.utc_now()), expected_wait, 5
      refute Map.has_key?(job.meta, "slot_waits")
    end

    # The eighth snooze after those is the last; then ordinary attempts go.
    for _run <- 3..9, do: assert(%{snoozed: 1} = drain_one())
    assert %{failure: 1} = drain_one()

    assert [%{state: "retryable", errors: [%{"error" => error}]}] = seat_jobs(seat)
    assert error =~ "still rate limited"
    assert Repo.reload!(identity).last_error == nil
    assert %SendingIdentitySchema{enabled: true} = Repo.reload!(identity)
  end

  # One reminder job per seat, as the meeting's reminder dispatches them, and
  # the address each is for.
  defp schedule_reminders(meeting, count) do
    for _seat <- 1..count do
      participant = insert(:participant, meeting: meeting)

      :ok =
        EmailScheduler.schedule_seat_reminder_email(
          meeting.id,
          participant.id,
          1,
          "hours",
          meeting.start_time
        )

      participant.email
    end
  end

  defp seat_jobs(email) do
    Repo.all(
      from(j in Oban.Job,
        join: p in Tymeslot.Meetings.ParticipantSchema,
        on: type(p.id, :string) == fragment("?->>'participant_id'", j.args),
        where: p.email == ^email
      )
    )
  end

  # Google holds each message until the test lets it go.
  defp hold_sends do
    test_pid = self()

    stub_provider(%{
      @send_path => fn conn ->
        %{"raw" => encoded} = Jason.decode!(conn.assigns.raw_body)
        [_line, recipient] = Regex.run(~r/^To: .*?([^\s<"]+@[^\s>]+)>?\r$/m, decode(encoded))
        send(test_pid, {:sending, self(), recipient})

        receive do
          :accept -> ReqTest.json(conn, %{"id" => "message"})
        end
      end
    })
  end

  defp decode(encoded), do: Base.url_decode64!(encoded, padding: false)

  # Rounds of one job for each worker, all at once, until no job is left. The
  # sends of a round are accepted only once its other jobs have been refused,
  # so each round has the slots taken for as long as anybody asks.
  defp drain_with_all_workers(recipients \\ [], waits \\ 0) do
    test_pid = self()

    for _worker <- 1..@queue_workers do
      Tasks.async(Tymeslot.TaskSupervisor, fn -> send(test_pid, {:ran, drain_one()}) end)
    end

    {sending, results} = await_round([], [])
    Enum.each(sending, fn {pid, _recipient} -> send(pid, :accept) end)
    results = results ++ for _send <- sending, do: receive_result()

    recipients = Enum.map(sending, &elem(&1, 1)) ++ recipients
    waits = waits + Enum.sum_by(results, & &1.snoozed)

    if sending == [], do: {recipients, waits}, else: drain_with_all_workers(recipients, waits)
  end

  defp await_round(sending, results) when length(sending) + length(results) == @queue_workers,
    do: {sending, results}

  defp await_round(sending, results) do
    receive do
      {:sending, pid, recipient} -> await_round([{pid, recipient} | sending], results)
      {:ran, result} -> await_round(sending, [result | results])
    after
      10_000 -> flunk("The round's jobs neither sent nor finished")
    end
  end

  defp receive_result do
    assert_receive {:ran, result}, 10_000
    result
  end

  # The next due job, whenever it was snoozed to.
  defp drain_one, do: Oban.drain_queue(queue: :emails, with_limit: 1, with_scheduled: true)

  defp hold_slot(owner_id) do
    test_pid = self()

    holder =
      spawn_link(fn ->
        Connections.with_owner(
          owner_id,
          fn ->
            send(test_pid, {:holding, self()})

            receive do
              :release -> :ok
            end
          end,
          :google
        )
      end)

    assert_receive {:holding, ^holder}
    holder
  end

  defp release_slot(holder) do
    monitor = Process.monitor(holder)
    send(holder, :release)
    assert_receive {:DOWN, ^monitor, :process, ^holder, _reason}
  end
end
