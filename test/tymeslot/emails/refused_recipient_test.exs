defmodule Tymeslot.Emails.RefusedRecipientTest do
  @moduledoc """
  One address the mail provider refuses must not hold up everybody else's
  email, which all leaves through one circuit breaker. Email jobs run through
  the real mail adapters, against a scripted provider API or SMTP relay.
  """

  # async: false: the mailer's adapter and HTTP client are global
  # configuration, and the email circuit breaker is shared.
  use Tymeslot.DataCase, async: false
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :emails
  @moduletag :mailer
  @moduletag :integration
  @moduletag sync: [:app_env, :breaker]

  import ExUnit.CaptureLog
  import Tymeslot.ConfigTestHelpers

  alias Ecto.Changeset
  alias Tymeslot.Auth.UserSchema
  alias Tymeslot.Infrastructure.CircuitBreaker
  alias Tymeslot.Infrastructure.CircuitBreakerSupervisor
  alias Tymeslot.Mailer.SMTPConfig
  alias Tymeslot.Meetings.GuestQueries
  alias Tymeslot.Meetings.Guests
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Security.RateLimit
  alias Tymeslot.Test.FakeSmtpRelay
  alias Tymeslot.Workers.EmailWorker
  alias Tymeslot.Workers.EmailWorker.AdminAlertScheduler

  @refused "refused@example.com"
  @refused_addresses [@refused | for(n <- 1..3, do: "refused.#{n}@example.com")]
  @outage {500, %{"message" => "failed to queue messages"}}

  @adapters %{
    sendgrid: [adapter: Swoosh.Adapters.Sendgrid, api_key: "key"],
    mailgun: [adapter: Swoosh.Adapters.Mailgun, api_key: "key", domain: "mg.example.com"],
    ahasend: [adapter: Swoosh.Adapters.AhaSend, api_key: "key", account_id: "account"]
  }

  defmodule ProviderApi do
    @moduledoc false
    @behaviour Swoosh.ApiClient

    @impl Swoosh.ApiClient
    def init, do: :ok

    # Answers with `:refused_recipient_reply` for the refused addresses, and
    # accepts the rest with a body every adapter reads.
    @impl Swoosh.ApiClient
    def post(_url, _headers, _body, %{to: [{_name, address}]}) do
      if String.starts_with?(address, "refused") do
        case Application.fetch_env!(:tymeslot, :refused_recipient_reply) do
          {:error, _reason} = error -> error
          {status, body} -> {:ok, status, [], Jason.encode!(body)}
        end
      else
        send(Application.fetch_env!(:tymeslot, :refused_recipient_test), {:accepted, address})
        {:ok, 200, [], ~s({"id":"message"})}
      end
    end
  end

  setup do
    setup_config(:tymeslot, :email_service_module, Tymeslot.Emails.EmailService)
    setup_config(:tymeslot, :refused_recipient_test, self())
    setup_config(:swoosh, :api_client, ProviderApi)

    breaker = CircuitBreakerSupervisor.email_breaker_name()
    CircuitBreaker.reset(breaker)
    on_exit(fn -> CircuitBreaker.reset(breaker) end)

    %{breaker: breaker, job: job_for(@refused), other_job: job_for("other@example.net")}
  end

  for {provider, reply} <- [
        sendgrid:
          {400,
           %{
             "errors" => [
               %{
                 "message" => "Does not contain a valid address.",
                 "field" => "personalizations.0.to.0.email",
                 "help" => nil
               }
             ]
           }},
        mailgun:
          {400,
           %{"message" => "'to' parameter is not a valid address. please check documentation"}},
        ahasend:
          {400,
           %{
             "message" =>
               "refused@example.com: the message could not be rendered: unknown function: nosuch"
           }}
      ] do
    test "an address #{provider} refuses is retried while other email goes out", context do
      setup_config(:tymeslot, Tymeslot.Mailer, @adapters[unquote(provider)])
      setup_config(:tymeslot, :refused_recipient_reply, unquote(Macro.escape(reply)))

      for attempt <- 1..4, do: assert({:error, _reason} = run(context.job, attempt))

      assert :ok = run(context.other_job, 1)
      assert_received {:accepted, "other@example.net"}
    end

    test "a sender #{provider} refuses holds email back, as every message would meet it",
         context do
      setup_config(:tymeslot, Tymeslot.Mailer, @adapters[unquote(provider)])

      setup_config(:tymeslot, :refused_recipient_reply, {
        400,
        %{
          "message" => "'from' parameter is not a valid address",
          "errors" => [%{"message" => "Not a valid address.", "field" => "from.email"}]
        }
      })

      for job <- refused_jobs(), do: assert({:snooze, _seconds} = run(job, 1))

      assert {:snooze, _seconds} = run(context.other_job, 1)
      refute_received {:accepted, _address}
    end
  end

  test "an unknown user an SMTP relay names without a status does not hold up other email",
       context do
    use_relay("550 No such user here")

    for attempt <- 1..4, do: assert({:error, _reason} = run(context.job, attempt))

    assert :ok = run(context.other_job, 1)
  end

  test "a mailbox an SMTP relay puts off is waited for while other email goes out", context do
    use_relay("452 4.2.2 Mailbox full")

    for snoozed <- 0..3 do
      assert {:snooze, _seconds} = run(%{context.job | meta: %{"snoozed" => snoozed}}, 1)
    end

    assert CircuitBreaker.status(context.breaker).failure_count == 0
    assert :ok = run(context.other_job, 1)
    assert_received {:smtp_relay, {:message, _data}}
  end

  test "a full mailbox an SMTP relay refuses outright does not hold up other email", context do
    use_relay("552 5.2.2 Mailbox full")

    for attempt <- 1..4, do: assert({:error, _reason} = run(context.job, attempt))

    assert :ok = run(context.other_job, 1)
  end

  # Greylisting and sender policy share 4.7.1, and a relay closing down says 421.
  for reply <- ["451 4.7.1 Try again later", "421 4.2.1 Service shutting down"] do
    test "a relay answering #{reply} still opens the breaker", context do
      use_relay(unquote(reply))

      for job <- refused_jobs(), do: assert({:snooze, _seconds} = run(job, 1))

      assert CircuitBreaker.status(context.breaker).status == :open
      assert {:snooze, _seconds} = run(context.other_job, 1)
    end
  end

  # A booker's or a host's own address, refused in words an outage uses too.
  describe "one address the provider refuses like an outage" do
    setup do
      setup_config(:tymeslot, Tymeslot.Mailer, @adapters[:ahasend])
      setup_config(:tymeslot, :refused_recipient_reply, @outage)
    end

    test "does not hold up other email, however many emails it is due", context do
      user = Repo.get!(UserSchema, context.job.args["user_id"])
      jobs = [context.job, job_to(user), job_to(user), job_to(user)]

      for job <- jobs, do: assert({:snooze, _seconds} = run(job, 1))

      assert %{status: :closed, failure_count: 1} = CircuitBreaker.status(context.breaker)
      assert :ok = run(context.other_job, 1)
      assert_received {:accepted, "other@example.net"}
    end

    test "opens the breaker with two others, as an outage would", context do
      for job <- refused_jobs(), do: assert({:snooze, _seconds} = run(job, 1))

      assert CircuitBreaker.status(context.breaker).status == :open
      assert {:snooze, _seconds} = run(context.other_job, 1)
    end

    # Their own schedule lasts most of a day, and the wait would cut it short.
    test "leaves an admin alert to its own retry schedule", _context do
      args = AdminAlertScheduler.build_args(@refused, "payments", :error, "It broke", %{})

      assert {:error, _reason} = run(insert_job(args), 1)
    end

    test "opens the breaker by itself when the provider cannot be reached", context do
      setup_config(:tymeslot, :refused_recipient_reply, {:error, :econnrefused})

      for attempt <- 1..3, do: assert({:error, _reason} = run(context.job, attempt))

      assert CircuitBreaker.status(context.breaker).status == :open
    end
  end

  # One booking's emails go to two addresses, too few to open the breaker, so
  # their own job has to outlast the outage.
  describe "one booking's confirmation while the provider answers every email with an error" do
    setup do
      setup_config(:tymeslot, Tymeslot.Mailer, @adapters[:ahasend])
      setup_config(:tymeslot, :refused_recipient_reply, @outage)

      meeting =
        insert(:meeting,
          status: :confirmed,
          start_time: DateTime.add(DateTime.utc_now(:second), 1, :day),
          end_time: DateTime.add(DateTime.utc_now(:second), 25, :hour),
          organizer_email: "refused.host@example.com",
          attendee_email: "refused.booker@example.com",
          organizer_email_sent: false,
          attendee_email_sent: false
        )

      job = insert_job(%{"action" => "send_confirmation_emails", "meeting_id" => meeting.id})
      %{meeting: meeting, confirmation: job}
    end

    test "goes out once an outage of ten minutes is over", context do
      assert {:ok, elapsed} = run_through_outage(context.confirmation, 600)
      assert elapsed in 600..1_800

      assert %{organizer_email_sent: true, attendee_email_sent: true} =
               Repo.reload!(context.meeting)

      assert CircuitBreaker.status(context.breaker).status == :closed
    end

    test "is given up after about an hour, having asked the provider only a few times",
         context do
      assert {{:discard, _reason}, elapsed} = run_through_outage(context.confirmation, :infinity)
      assert elapsed in 3_000..4_500
      assert Repo.reload!(context.confirmation).meta["doubt_waits"] in 4..8
    end
  end

  # AhaSend answers a suppressed address as it answers during an outage, so
  # the breaker counts it, once a run of the job.
  describe "a guest whose address the provider refuses like an outage" do
    for action <- [
          "send_confirmation_emails",
          "send_guest_invitations",
          "send_reminder_emails",
          "send_reschedule_emails",
          "send_cancellation_emails"
        ] do
      test "is given up without ever opening the breaker (#{action})", context do
        setup_config(:tymeslot, Tymeslot.Mailer, @adapters[:ahasend])
        setup_config(:tymeslot, :refused_recipient_reply, @outage)
        job = guest_job(unquote(action))

        assert {:discard, _reason} = run_until_done(job, context.breaker)

        assert :ok = run(context.other_job, 1)
        assert_received {:accepted, "other@example.net"}
      end
    end

    test "gets no reminder once the meeting has started", context do
      setup_config(:tymeslot, Tymeslot.Mailer, @adapters[:ahasend])
      setup_config(:tymeslot, :refused_recipient_reply, @outage)
      job = guest_job("send_reminder_emails")

      assert {:snooze, _seconds} = run(job, 1)

      MeetingSchema
      |> Repo.get!(job.args["meeting_id"])
      |> Changeset.change(start_time: DateTime.add(DateTime.utc_now(:second), -1, :minute))
      |> Repo.update!()

      CircuitBreaker.reset(context.breaker)
      assert {:discard, "Meeting already started"} = run(Repo.reload!(job), 1)
      assert CircuitBreaker.status(context.breaker).failure_count == 0
    end
  end

  describe "several guests one job writes to" do
    @refused_guests ["refused@example.com", "refused.too@example.com", "refused.3@example.com"]

    setup do
      setup_config(:tymeslot, Tymeslot.Mailer, @adapters[:ahasend])
      setup_config(:tymeslot, :refused_recipient_reply, @outage)
    end

    for action <- ["send_guest_invitations", "send_event_update_notification"] do
      test "whom the provider all refuses like an outage never open the breaker (#{action})",
           context do
        job = guest_job(unquote(action), @refused_guests)

        assert {:discard, _reason} = run_until_done(job, context.breaker)

        assert :ok = run(context.other_job, 1)
        assert_received {:accepted, "other@example.net"}
      end
    end

    test "open the breaker when other jobs meet the outage too", context do
      jobs =
        for n <- 1..3,
            do:
              guest_job("send_guest_invitations", ["refused.#{n}.a@x.org", "refused.#{n}.b@x.org"])

      for job <- jobs, do: assert({:snooze, _seconds} = run(job, 1))

      assert CircuitBreaker.status(context.breaker).status == :open
    end

    # The booker's failing copy has the job retry within the breaker's window,
    # guests included.
    test "never open the breaker beside a booker refused like an outage", context do
      job = guest_job("send_confirmation_emails", @refused_guests)

      MeetingSchema
      |> Repo.get!(job.args["meeting_id"])
      |> Changeset.change(attendee_email: "refused.booker@example.com")
      |> Repo.update!()

      for attempt <- 1..4, do: run(Repo.reload!(job), attempt)

      assert %{status: :closed, failure_count: 2} = CircuitBreaker.status(context.breaker)
      assert :ok = run(context.other_job, 1)
    end

    test "open the breaker by themselves when the provider cannot be reached", context do
      setup_config(:tymeslot, :refused_recipient_reply, {:error, :econnrefused})
      job = guest_job("send_guest_invitations", @refused_guests)

      assert {:snooze, _seconds} = run(job, 1)

      assert CircuitBreaker.status(context.breaker).status == :open
    end
  end

  describe "a job for one address somebody gave" do
    setup do
      setup_config(:tymeslot, Tymeslot.Mailer, @adapters[:ahasend])
    end

    for action <- [
          "send_poll_invitation",
          "send_poll_participant_link",
          "send_poll_vote_receipt",
          "send_calendar_invitation"
        ] do
      test "gives it up without opening the breaker when refused like an outage (#{action})",
           context do
        setup_config(:tymeslot, :refused_recipient_reply, @outage)
        job = single_guest_job(unquote(action))

        assert {:discard, _reason} = run_until_done(job, context.breaker)

        assert :ok = run(context.other_job, 1)
      end

      test "is retried at once when the provider cannot be reached (#{action})", _context do
        setup_config(:tymeslot, :refused_recipient_reply, {:error, :econnrefused})

        assert {:error, _reason} = run(single_guest_job(unquote(action)), 1)
      end
    end
  end

  # Runs the job as Oban would from the start of an outage of `outage` seconds:
  # again after the wait it asked for, or its own backoff, until it is done.
  # Answers its result and how long that took.
  defp run_through_outage(job, outage, attempt \\ 1, elapsed \\ 0) do
    if elapsed >= outage and outage != :infinity,
      do: setup_config(:tymeslot, :refused_recipient_reply, {200, %{"id" => "message"}})

    case run(Repo.reload!(job), attempt) do
      {:snooze, seconds} ->
        breaker = CircuitBreakerSupervisor.email_breaker_name()

        if seconds * 1_000 > CircuitBreaker.status(breaker).config.time_window,
          do: let_window_pass(breaker)

        run_through_outage(job, outage, attempt, elapsed + seconds)

      {:error, _reason} when attempt < job.max_attempts ->
        wait = EmailWorker.backoff(%{job | attempt: attempt})
        run_through_outage(job, outage, attempt + 1, elapsed + wait)

      outcome ->
        {outcome, elapsed}
    end
  end

  # Runs the job as Oban would, each run after the wait the last one asked
  # for. The wait must outlast the breaker's window, and a run may count one
  # failure in it.
  defp run_until_done(job, breaker) do
    window_seconds = div(CircuitBreaker.status(breaker).config.time_window, 1_000)

    case run(Repo.reload!(job), 1) do
      {:snooze, seconds} ->
        assert %{status: :closed, failure_count: 1} = CircuitBreaker.status(breaker)
        assert seconds > window_seconds
        let_window_pass(breaker)
        run_until_done(job, breaker)

      outcome ->
        assert %{status: :closed, failure_count: 1} = CircuitBreaker.status(breaker)
        outcome
    end
  end

  # Neither the breaker nor the per-address count remembers a failure for longer
  # than the breaker's window. One the failures opened stays open.
  defp let_window_pass(breaker) do
    if CircuitBreaker.status(breaker).status == :closed, do: CircuitBreaker.reset(breaker)
    RateLimit.clear_all()
  end

  defp single_guest_job("send_calendar_invitation" = action) do
    user = insert(:user)

    insert_job(%{
      "action" => action,
      "user_id" => user.id,
      "attendee_email" => @refused,
      "event_title" => "Sync",
      "event_uid" => "evt-invitation",
      "event_start_at" => "2030-10-29T15:00:00Z",
      "event_end_at" => "2030-10-29T16:00:00Z"
    })
  end

  defp single_guest_job(action) do
    user = insert(:user)
    insert(:profile, user: user, username: "refused-recipient-#{user.id}")
    poll = insert(:poll, status: :open, user: user)
    participant = insert(:poll_participant, poll: poll, email: @refused)

    insert_job(%{"action" => action, "participant_id" => participant.id})
  end

  defp insert_job(args), do: args |> EmailWorker.new() |> Oban.insert!()

  defp guest_job(action, guests \\ [@refused])

  defp guest_job("send_event_update_notification" = action, guests) do
    user = insert(:user)
    integration = insert(:calendar_integration, user: user)

    event =
      insert(:provider_calendar_event,
        calendar_integration: integration,
        summary: "New title",
        start_at: ~U[2030-04-10 14:00:00.000000Z],
        end_at: ~U[2030-04-10 15:00:00.000000Z]
      )

    insert_job(%{
      "action" => action,
      "user_id" => user.id,
      "integration_id" => integration.id,
      "event_uid" => event.uid,
      "attendee_emails" => guests,
      "before_title" => "Old title",
      "before_location" => nil,
      "before_description" => nil,
      "before_start_at" => "2030-04-10T14:00:00Z",
      "before_end_at" => "2030-04-10T15:00:00Z"
    })
  end

  defp guest_job(action, addresses) do
    start_time = DateTime.add(DateTime.utc_now(:second), 1, :day)
    status = if action == "send_cancellation_emails", do: :cancelled, else: :confirmed
    announced? = action != "send_confirmation_emails"

    meeting =
      insert(:meeting,
        status: status,
        start_time: start_time,
        end_time: DateTime.add(start_time, 1, :hour),
        first_announced_at: DateTime.utc_now(:second),
        organizer_email_sent: announced?,
        attendee_email_sent: announced?
      )

    {:ok, guests} = Guests.create_for_meeting(meeting.id, addresses)

    if action not in ["send_confirmation_emails", "send_guest_invitations"],
      do: Enum.each(guests, &GuestQueries.mark_confirmation_sent(&1, DateTime.utc_now(:second)))

    %{"action" => action, "meeting_id" => meeting.id}
    |> Map.merge(extra_args(action, meeting, guests))
    |> insert_job()
  end

  defp extra_args("send_guest_invitations", _meeting, guests),
    do: %{"guest_ids" => Enum.map(guests, & &1.id)}

  defp extra_args("send_reminder_emails", meeting, _guests) do
    %{
      "reminder_value" => 24,
      "reminder_unit" => "hours",
      "relevant_until" => DateTime.to_iso8601(meeting.start_time)
    }
  end

  defp extra_args("send_reschedule_emails", meeting, _guests) do
    %{
      "rescheduled_to" => DateTime.to_iso8601(meeting.start_time),
      "status" => "confirmed",
      "original" => %{
        "start_time" => DateTime.to_iso8601(DateTime.add(meeting.start_time, -1, :day)),
        "end_time" => DateTime.to_iso8601(DateTime.add(meeting.end_time, -1, :day)),
        "attendee_video_url" => nil
      }
    }
  end

  defp extra_args(_action, _meeting, _guests), do: %{}

  defp use_relay(refusal) do
    relay = FakeSmtpRelay.start(rcpt_replies: Map.new(@refused_addresses, &{&1, refusal}))

    setup_config(
      :tymeslot,
      Tymeslot.Mailer,
      SMTPConfig.build(host: "localhost", port: relay.port, username: "user", password: "pass")
    )
  end

  defp refused_jobs,
    do: for(address <- tl(@refused_addresses), do: job_for(address))

  defp job_for(address), do: job_to(insert(:user, email: address))

  defp job_to(user) do
    %{"action" => "send_no_password_to_reset", "user_id" => user.id}
    |> EmailWorker.new()
    |> Oban.insert!()
  end

  defp run(job, attempt) do
    capture_log(fn -> send(self(), {:result, EmailWorker.perform(%{job | attempt: attempt})}) end)
    assert_received {:result, result}
    result
  end
end
