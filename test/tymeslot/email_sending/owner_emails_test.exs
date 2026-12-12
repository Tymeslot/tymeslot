defmodule Tymeslot.EmailSending.OwnerEmailsTest do
  @moduledoc """
  The owner hears about a custom sender that starts failing, and about every
  change to it but a display-name edit.

  Failures are driven through `Delivery.deliver/2` against a real TLS relay
  that refuses AUTH; only DNS and CA trust are replaced.
  """

  use Tymeslot.DataCase, async: false
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :emails
  @moduletag :integration
  @moduletag sync: [:app_env, :mailbox, :breaker]

  import Tymeslot.Test.DirectEmailSends

  setup :allow_direct_sends

  import Mox
  import Tymeslot.AvailabilityTestHelpers
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Test.ClockHelpers

  alias Swoosh.Email
  alias Tymeslot.Bookings.Create
  alias Tymeslot.Clock
  alias Tymeslot.Emails.Delivery
  alias Tymeslot.EmailSending
  alias Tymeslot.EmailSending.{Breakers, Sender, SendingIdentitySchema, Settings}
  alias Tymeslot.EmailSendingTestHelpers
  alias Tymeslot.Infrastructure.CircuitBreaker
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Test.FakeSmtpRelay
  alias Tymeslot.TestMocks
  alias Tymeslot.Workers.EmailWorker

  @now ~U[2026-11-13 09:00:00.000000Z]

  defmodule Destination do
    @moduledoc false
    @behaviour Tymeslot.EmailSending.Destination

    @impl Tymeslot.EmailSending.Destination
    def resolve(_host, _port) do
      {:ok,
       %{address: {127, 0, 0, 1}, port: Application.fetch_env!(:tymeslot, :owner_emails_port)}}
    end
  end

  setup_all do
    %{certificates: FakeSmtpRelay.certificates(~c"smtp.example.com")}
  end

  setup %{certificates: certificates} do
    with_config(:tymeslot,
      custom_sender_enabled: true,
      custom_sender_destination_module: Destination,
      custom_sender_cacertfile: certificates.cacertfile
    )

    freeze_clock(@now)
    owner = EmailSendingTestHelpers.custom_sender_owner(verified_at: @now)

    settings =
      EmailSendingTestHelpers.saved_smtp_settings(
        owner,
        %{
          "host" => "smtp.example.com",
          "username" => "smtp-login",
          "password" => "smtp-secret",
          "from_address" => "bookings@example.com",
          "from_name" => "Booking brand"
        },
        enabled: true
      )

    %{owner: owner, settings: settings, sender: Sender.from_settings(settings)}
  end

  describe "a failing custom sender" do
    test "the first failure of a healthy identity emails the owner once", context do
      use_relay(context.certificates, auth: :reject)

      assert {:error, :authentication_failed} = deliver(context.sender)

      assert [job] = failing_jobs()

      assert job.args == %{
               "action" => "send_custom_sender_failing",
               "user_id" => context.owner.id,
               "category" => "authentication_failed"
             }

      assert {:error, :authentication_failed} = deliver(context.sender)
      assert length(failing_jobs()) == 1

      # Still failing a day later: the same state, so still no second email.
      freeze_clock(DateTime.add(@now, 25, :hour))
      fail(context)
      assert length(failing_jobs()) == 1
    end

    test "a success then a new failure emails again, but not within 24 hours", context do
      fail(context)
      assert length(failing_jobs()) == 1

      succeed(context)
      freeze_clock(DateTime.add(@now, 23, :hour))
      fail(context)
      assert Repo.reload!(context.settings).last_error == "authentication_failed"
      assert length(failing_jobs()) == 1

      succeed(context)
      freeze_clock(DateTime.add(@now, 24, :hour))
      fail(context)
      assert length(failing_jobs()) == 2
    end

    test "a notice held back by the 24-hour window is sent once the window passes", context do
      fail(context)
      assert length(failing_jobs()) == 1

      succeed(context)
      freeze_clock(DateTime.add(@now, 1, :hour))
      fail(context)
      assert length(failing_jobs()) == 1

      # Never recovered: the held-back notice goes out once the window passes.
      freeze_clock(DateTime.add(@now, 25, :hour))
      fail(context)
      assert length(failing_jobs()) == 2

      freeze_clock(DateTime.add(@now, 26, :hour))
      fail(context)
      freeze_clock(DateTime.add(@now, 50, :hour))
      fail(context)
      assert length(failing_jobs()) == 2
    end

    test "a success settles a held-back notice", context do
      fail(context)
      succeed(context)
      freeze_clock(DateTime.add(@now, 1, :hour))
      fail(context)
      assert Repo.reload!(context.settings).failing_notice_owed

      succeed(context)
      refute Repo.reload!(context.settings).failing_notice_owed
      assert length(failing_jobs()) == 1
    end
  end

  describe "a changed custom sender" do
    test "saving new credentials emails the owner", context do
      use_relay(context.certificates)

      assert {:ok, _saved} =
               EmailSending.test_and_save_settings(
                 context.owner,
                 %{username: "new-login", password: "new-secret"},
                 version(context.settings),
                 recent_auth(context.owner)
               )

      assert changes(context.owner) == ["updated"]
    end

    test "saving a first custom sender emails the owner", context do
      use_relay(context.certificates)
      owner = EmailSendingTestHelpers.custom_sender_owner(verified_at: @now)

      assert {:ok, _saved} =
               EmailSending.test_and_save_settings(
                 owner,
                 %{
                   host: "smtp.example.com",
                   port: 587,
                   security: :starttls,
                   username: "login",
                   password: "secret",
                   from_address: "hello@example.com",
                   from_name: "Hello"
                 },
                 :new,
                 recent_auth(owner)
               )

      assert changes(owner) == ["added"]
    end

    test "setting up a first custom sender and switching it on emails the owner once",
         context do
      use_relay(context.certificates)
      owner = EmailSendingTestHelpers.custom_sender_owner(verified_at: @now)

      assert {:ok, saved} =
               EmailSending.test_and_save_settings(
                 owner,
                 first_sender(),
                 :new,
                 recent_auth(owner)
               )

      refute saved.enabled

      assert {:ok, enabled} =
               EmailSending.enable_settings(owner, Settings.version(saved), recent_auth(owner))

      assert enabled.enabled

      assert changes(owner) == ["added"]
    end

    test "switching a sender on after its held notice went out emails the owner again",
         context do
      use_relay(context.certificates)
      owner = EmailSendingTestHelpers.custom_sender_owner(verified_at: @now)

      assert {:ok, saved} =
               EmailSending.test_and_save_settings(
                 owner,
                 first_sender(),
                 :new,
                 recent_auth(owner)
               )

      stub_with(Tymeslot.EmailServiceMock, Tymeslot.Emails.EmailService)

      assert %{success: 1} =
               Oban.drain_queue(queue: :emails, with_scheduled: true, with_safety: false)

      assert_received {:email, %Email{subject: "Your email sending settings were changed"}}
      assert changes(owner) == []

      assert {:ok, _enabled} =
               EmailSending.enable_settings(owner, Settings.version(saved), recent_auth(owner))

      assert changes(owner) == ["enabled"]
    end

    test "switching custom sending off and on emails the owner each time", context do
      assert {:ok, disabled} =
               EmailSending.disable_settings(context.owner, version(context.settings))

      assert {:ok, _enabled} =
               EmailSending.enable_settings(
                 context.owner,
                 {disabled.id, disabled.revision},
                 recent_auth(context.owner)
               )

      assert changes(context.owner) == ["disabled", "enabled"]
    end

    test "moving to a new server emails the owner", context do
      moved = FakeSmtpRelay.certificates(~c"smtp.example.net")
      with_config(:tymeslot, custom_sender_cacertfile: moved.cacertfile)
      use_relay(moved)

      assert {:ok, saved} =
               EmailSending.test_and_save_settings(
                 context.owner,
                 %{host: "smtp.example.net", username: "smtp-login", password: "smtp-secret"},
                 version(context.settings),
                 recent_auth(context.owner)
               )

      assert saved.host == "smtp.example.net"
      assert changes(context.owner) == ["updated"]
    end

    test "a new From address emails the owner", context do
      use_relay(context.certificates)

      assert {:ok, saved} =
               EmailSending.test_and_save_settings(
                 context.owner,
                 %{from_address: "hello@example.com"},
                 version(context.settings),
                 recent_auth(context.owner)
               )

      assert saved.from_address == "hello@example.com"
      assert changes(context.owner) == ["updated"]
    end

    test "deleting the identity emails the owner", context do
      assert :ok = EmailSending.delete_settings(context.owner, version(context.settings))
      assert changes(context.owner) == ["deleted"]
    end

    test "a display-name-only edit sends nothing", context do
      use_relay(context.certificates)

      assert {:ok, saved} =
               EmailSending.test_and_save_settings(
                 context.owner,
                 %{from_name: "Renamed brand"},
                 version(context.settings),
                 recent_auth(context.owner)
               )

      assert saved.from_name == "Renamed brand"
      assert changes(context.owner) == []
    end

    test "a stale change commits nothing and emails no one", context do
      assert {:error, :stale} =
               EmailSending.delete_settings(
                 context.owner,
                 {context.settings.id, context.settings.revision + 1}
               )

      assert Repo.reload(context.settings)
      assert changes(context.owner) == []
    end
  end

  describe "the organiser's journey" do
    setup do
      TestMocks.setup_calendar_mocks()

      stub(Tymeslot.CalendarMock, :get_events_for_range_fresh, fn _user, _from, _to ->
        {:ok, []}
      end)

      with_config(:tymeslot, email_service_module: Tymeslot.Emails.EmailService)
      Application.put_env(:swoosh, :shared_test_process, self())
      on_exit(fn -> Application.delete_env(:swoosh, :shared_test_process) end)
    end

    test "a broken custom sender alerts the organiser while the booking still records",
         context do
      use_relay(context.certificates, auth: :reject)
      owner = context.owner
      profile = insert(:profile, user: owner, timezone: "Etc/UTC")
      open_schedule_for(profile)
      meeting_type = insert(:meeting_type, user: owner, duration_minutes: 30, is_active: true)

      assert {:ok, meeting} =
               Create.execute(
                 %{
                   date: Date.add(Clock.utc_today(), 1),
                   time: "14:00",
                   duration: "30min",
                   user_timezone: "Etc/UTC",
                   organizer_user_id: owner.id,
                   meeting_type_id: meeting_type.id
                 },
                 %{"name" => "Guest", "email" => "guest@example.net", "message" => ""}
               )

      confirmation = %{"action" => "send_confirmation_emails", "meeting_id" => meeting.id}
      assert_enqueued(worker: EmailWorker, args: confirmation)
      assert {:error, _reason} = perform_job(EmailWorker, confirmation)

      assert %MeetingSchema{attendee_email_sent: false} = Repo.get!(MeetingSchema, meeting.id)
      refute_received {:smtp_relay, {:message, _body}}
      refute_received {:email, _platform_copy}

      assert [failing] = failing_jobs()
      assert :ok = perform_job(EmailWorker, failing.args)

      assert_received {:email, alert}
      assert alert.to == [{owner.name || owner.email, owner.email}]
      assert alert.subject == "Your booking emails are not being sent"
      refute_received {:email, _another}
    end
  end

  defp fail(context) do
    use_relay(context.certificates, auth: :reject)
    assert {:error, :authentication_failed} = deliver(context.sender)
    CircuitBreaker.reset(Breakers.name(context.sender))
  end

  defp succeed(context) do
    use_relay(context.certificates)
    assert {:ok, :accepted} = deliver(context.sender)
    assert Repo.reload!(context.settings).last_error == nil
  end

  defp deliver(sender) do
    sender
    |> email()
    |> Delivery.deliver(sender: sender)
  end

  defp failing_jobs,
    do: all_enqueued(worker: EmailWorker, args: %{"action" => "send_custom_sender_failing"})

  defp changes(owner) do
    [
      worker: EmailWorker,
      args: %{"action" => "send_custom_sender_changed", "user_id" => owner.id}
    ]
    |> all_enqueued()
    |> Enum.sort_by(& &1.id)
    |> Enum.map(& &1.args["change"])
  end

  defp version(%SendingIdentitySchema{id: id, revision: revision}), do: {id, revision}

  defp first_sender do
    %{
      host: "smtp.example.com",
      port: 587,
      security: :starttls,
      username: "login",
      password: "secret",
      from_address: "hello@example.com",
      from_name: "Hello"
    }
  end

  defp email(sender) do
    Email.new()
    |> Email.from({sender.from_name, sender.from_address})
    |> Email.to("attendee@example.net")
    |> Email.subject("Booking delivery")
    |> Email.text_body("Your booking details.")
  end

  defp use_relay(certificates, options \\ []) do
    relay = FakeSmtpRelay.start(Keyword.put(options, :starttls, certificates))
    with_config(:tymeslot, owner_emails_port: relay.port)
  end
end
