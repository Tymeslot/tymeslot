defmodule Tymeslot.EmailSending.GuestNoticeRoutingTest do
  @moduledoc """
  Exercises the booking series, email verification and lapsed reschedule
  request jobs, guest copies and organiser copies, against the organiser's
  authenticated SMTP account.

  Only DNS endpoints and CA trust are replaced. The real worker, ownership
  lookup, templates, delivery claims, TLS and AUTH run across the full boundary.
  """

  use Tymeslot.DataCase, async: false
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag sync: :app_env

  import Tymeslot.ConfigTestHelpers
  import Tymeslot.SeatVerificationHelpers, only: [held_seat: 2]

  alias Tymeslot.Clock
  alias Tymeslot.EmailSending.SendingIdentitySchema
  alias Tymeslot.EmailSendingTestHelpers
  alias Tymeslot.Test.FakeSmtpRelay
  alias Tymeslot.Workers.EmailWorker

  @moduletag :emails
  @moduletag :integration

  @from "bookings@owner.example.com"

  defmodule Destination do
    @moduledoc false
    @behaviour Tymeslot.EmailSending.Destination

    @impl Tymeslot.EmailSending.Destination
    def resolve(_host, _port) do
      {:ok,
       %{
         address: {127, 0, 0, 1},
         port: Application.fetch_env!(:tymeslot, :guest_notice_smtp_test_port)
       }}
    end
  end

  setup_all do
    %{certificates: FakeSmtpRelay.certificates(~c"smtp.example.com")}
  end

  setup %{certificates: certificates} do
    with_config(:tymeslot,
      custom_sender_enabled: true,
      user_smtp_destination_module: Destination,
      user_smtp_cacertfile: certificates.cacertfile,
      email_service_module: Tymeslot.Emails.EmailService
    )

    owner = EmailSendingTestHelpers.custom_sender_owner()
    insert(:profile, user: owner)
    settings(owner)
    %{owner: owner}
  end

  describe "a booking series" do
    test "its confirmation reaches the booker and the organiser from the organiser's address",
         context do
      series = series(context.owner)
      use_relay(context.certificates)

      assert :ok = run(job(%{"action" => "send_series_confirmation", "series_id" => series.id}))

      bodies = [message(), message()]
      assert Enum.all?(bodies, &from?(&1, @from))
      assert Enum.any?(bodies, &(&1 =~ series.attendee_email))
      assert Enum.any?(bodies, &(&1 =~ context.owner.email))
      refute_received {:smtp_relay, {:message, _more}}
    end

    test "a retry writes only the copy the organiser's server refused", context do
      series = series(context.owner)
      job = job(%{"action" => "send_series_confirmation", "series_id" => series.id})

      use_relay(context.certificates,
        rcpt_replies: %{series.attendee_email => "451 4.3.0 Temporary mailbox failure"}
      )

      assert {:error, _reason} = run(job)
      first = message()
      assert from?(first, @from)
      assert first =~ context.owner.email
      refute_received {:smtp_relay, {:message, _more}}

      use_relay(context.certificates)
      assert :ok = run(job, 2)
      second = message()
      assert from?(second, @from)
      assert second =~ series.attendee_email
      refute_received {:smtp_relay, {:message, _more}}
    end

    test "a declined request's answer reaches the booker from the organiser's address",
         context do
      series = series(context.owner, status: :cancelled, approval_declined_at: Clock.utc_now())
      use_relay(context.certificates)

      assert :ok =
               run(
                 job(%{
                   "action" => "send_series_request_outcome",
                   "series_id" => series.id,
                   "variant" => "declined",
                   "relevant_until" => nil
                 })
               )

      body = message()
      assert from?(body, @from)
      assert body =~ series.attendee_email
      refute_received {:smtp_relay, {:message, _more}}
    end
  end

  test "a held booking's verification link comes from the organiser's address", context do
    meeting =
      meeting(context.owner,
        status: :awaiting_verification,
        verification_deadline_at: DateTime.add(Clock.utc_now(), 20, :minute)
      )

    use_relay(context.certificates)

    assert :ok =
             run(
               job(%{"action" => "send_booking_email_verification", "meeting_id" => meeting.id})
             )

    body = message()
    assert from?(body, @from)
    assert body =~ meeting.attendee_email
  end

  test "a held seat's verification link comes from the organiser's address", context do
    slot =
      insert(:group_meeting,
        status: :awaiting_verification,
        verification_deadline_at: DateTime.add(Clock.utc_now(), 30, :minute),
        organizer_user_id: context.owner.id,
        organizer_email: context.owner.email,
        capacity: 3,
        video_integration_id: nil
      )

    seat = held_seat(slot, "seat-holder@example.com")
    use_relay(context.certificates)

    assert :ok =
             run(
               job(%{
                 "action" => "send_seat_email_verification",
                 "meeting_id" => slot.id,
                 "participant_id" => seat.id
               })
             )

    body = message()
    assert from?(body, @from)
    assert body =~ seat.email
  end

  test "a lapsed reschedule request is announced from the organiser's address", context do
    meeting =
      meeting(context.owner,
        status: :expired,
        reschedule_requested_at: DateTime.add(Clock.utc_now(), -8, :day)
      )

    use_relay(context.certificates)

    assert :ok =
             run(
               job(%{
                 "action" => "send_reschedule_request_lapsed",
                 "meeting_id" => meeting.id,
                 "relevant_until" => nil
               })
             )

    body = message()
    assert from?(body, @from)
    assert body =~ meeting.attendee_email
  end

  test "the organiser's notice of an unanswered reschedule request comes from their address",
       context do
    meeting =
      meeting(context.owner,
        status: :expired,
        reschedule_requested_at: DateTime.add(Clock.utc_now(), -8, :day)
      )

    use_relay(context.certificates)

    assert :ok =
             run(
               job(%{
                 "action" => "send_reschedule_request_unanswered",
                 "meeting_id" => meeting.id,
                 "relevant_until" => nil
               })
             )

    body = message()
    assert from?(body, @from)
    assert body =~ context.owner.email
  end

  defp settings(owner) do
    settings =
      struct!(
        %SendingIdentitySchema{
          user_id: owner.id,
          host: "smtp.example.com",
          port: 587,
          security: :starttls,
          from_address: @from,
          from_name: "Booking brand",
          enabled: true,
          revision: 1,
          tested_revision: 1,
          tested_at: Clock.utc_now()
        },
        EmailSendingTestHelpers.encrypted_credentials(owner.id, "owner-account", "owner-secret")
      )

    Repo.insert!(settings)
  end

  defp series(owner, meeting_attributes \\ []) do
    series =
      insert(:booking_series,
        organizer_user: owner,
        attendee_email: "series-booker@example.com"
      )

    for position <- 1..2 do
      start = DateTime.add(Clock.utc_now(), position * 7, :day)

      meeting(
        owner,
        [
          series_id: series.id,
          series_position: position,
          attendee_email: series.attendee_email,
          start_time: start,
          end_time: DateTime.add(start, 30, :minute)
        ] ++ meeting_attributes
      )
    end

    series
  end

  defp meeting(owner, attributes),
    do:
      insert(
        :meeting,
        Keyword.merge([organizer_user_id: owner.id, organizer_email: owner.email], attributes)
      )

  defp job(args), do: args |> EmailWorker.new() |> Oban.insert!()

  defp run(job, attempt \\ 1), do: EmailWorker.perform(%{job | attempt: attempt})

  defp use_relay(certificates, options \\ []) do
    options =
      options
      |> Keyword.put_new(:auth_users, %{"owner-account" => "owner-secret"})
      |> Keyword.put(:starttls, certificates)

    relay = FakeSmtpRelay.start(options)
    with_config(:tymeslot, guest_notice_smtp_test_port: relay.port)
  end

  defp message do
    assert_receive {:smtp_relay, {:message, body}}, 2_000
    body
  end

  defp from?(body, address), do: body =~ ~r/^From:.*#{Regex.escape(address)}/m
end
