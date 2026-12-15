defmodule Tymeslot.EmailSending.WithdrawnAccessRetryTest do
  @moduledoc """
  The promise in `docs/CUSTOM_SENDER.md` (switching it off): an execution that resolved a user's
  sending identity before access was withdrawn fails safely, and its retry
  sends from the platform. Runs the real email worker; access is withdrawn
  between sender resolution and the first credential load, the window a
  queued execution can straddle when an admin switches the setting off or
  the feature checker stops granting the owner `:custom_sender`.

  A checker that fails, rather than refusing, says nothing about the owner's
  plan: their mail waits for a retry and never leaves from the platform.
  """

  # Global config, a named grant counter and Swoosh's shared test process.
  use Tymeslot.DataCase, async: false
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :emails
  @moduletag :integration
  @moduletag sync: [:app_env, :mailbox]

  import ExUnit.CaptureLog
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.EmailSendingTestHelpers

  alias Tymeslot.EmailSending.SendingIdentitySchema
  alias Tymeslot.Test.FakeSmtpRelay
  alias Tymeslot.Workers.EmailWorker

  @identity %{
    "host" => "smtp.example.com",
    "username" => "owner-account",
    "password" => "owner-secret",
    "from_address" => "bookings@owner.example.com",
    "from_name" => "Booking brand"
  }

  # Points the owner's server at a local relay that would accept their
  # credentials, so a send that slipped past the access check would arrive.
  defmodule Destination do
    @moduledoc false
    @behaviour Tymeslot.EmailSending.Destination

    @impl Tymeslot.EmailSending.Destination
    def resolve(_host, _port) do
      {:ok,
       %{
         address: {127, 0, 0, 1},
         port: Application.fetch_env!(:tymeslot, :withdrawn_smtp_test_port)
       }}
    end
  end

  defmodule WithdrawingChecker do
    @moduledoc false
    @behaviour Tymeslot.Features.CheckerBehaviour

    # Grants `:custom_sender` for as many checks as the counter holds, then
    # denies it: access withdrawn after the sender was resolved.
    @impl Tymeslot.Features.CheckerBehaviour
    def check_access(_user_id, :custom_sender) do
      granted? = Agent.get_and_update(__MODULE__, fn left -> {left > 0, max(left - 1, 0)} end)
      if granted?, do: :ok, else: {:error, :insufficient_plan}
    end

    def check_access(_user_id, _feature), do: :ok
  end

  defmodule FailingChecker do
    @moduledoc false
    @behaviour Tymeslot.Features.CheckerBehaviour

    # A checker that cannot answer, as when a subscription lookup times out.
    @impl Tymeslot.Features.CheckerBehaviour
    def check_access(_user_id, :custom_sender), do: {:error, :timeout}
    def check_access(_user_id, _feature), do: :ok
  end

  setup_all do
    %{certificates: FakeSmtpRelay.certificates(~c"smtp.example.com")}
  end

  setup %{certificates: certificates} do
    relay =
      FakeSmtpRelay.start(
        starttls: certificates,
        auth_users: %{"owner-account" => "owner-secret"}
      )

    with_config(:tymeslot,
      custom_sender_enabled: true,
      custom_sender_destination_module: Destination,
      custom_sender_cacertfile: certificates.cacertfile,
      withdrawn_smtp_test_port: relay.port,
      feature_access_checker: WithdrawingChecker,
      email_service_module: Tymeslot.Emails.EmailService,
      email: [from_name: "Platform bookings", from_email: "bookings@platform.example"]
    )

    with_config(:swoosh, shared_test_process: self())

    start_supervised!(%{
      id: WithdrawingChecker,
      start: {Agent, :start_link, [fn -> 1 end, [name: WithdrawingChecker]]}
    })

    owner = insert(:user)
    identity = saved_smtp_settings(owner, @identity, enabled: true)
    %{owner: owner, identity: identity}
  end

  test "a job whose sender was resolved before access was withdrawn retries from the platform",
       %{owner: owner, identity: identity} do
    meeting =
      insert(:meeting,
        organizer_user_id: owner.id,
        organizer_email: owner.email,
        status: :cancelled
      )

    job =
      %{"action" => "send_cancellation_emails", "meeting_id" => meeting.id}
      |> EmailWorker.new()
      |> Oban.insert!()

    # The one grant is spent resolving the owner's identity; every credential
    # load after it is refused, so nothing leaves on either account.
    assert {:error, _reason} = EmailWorker.perform(%{job | attempt: 1})
    refute_received {:email, _email}
    refute_received {:smtp_relay, {:message, _body}}

    assert :ok = EmailWorker.perform(%{job | attempt: 2})
    assert_received {:email, first}
    assert_received {:email, second}

    recipients = for email <- [first, second], {_name, address} <- email.to, do: address
    assert Enum.sort(recipients) == Enum.sort([meeting.organizer_email, meeting.attendee_email])

    for email <- [first, second] do
      assert {_name, "bookings@platform.example"} = email.from
    end

    # The saved identity is kept for when access returns.
    assert Repo.get!(SendingIdentitySchema, identity.id).enabled
  end

  test "a job whose access check fails retries and sends from the owner's server",
       %{owner: owner} do
    meeting =
      insert(:meeting,
        organizer_user_id: owner.id,
        organizer_email: owner.email,
        status: :cancelled
      )

    job =
      %{"action" => "send_cancellation_emails", "meeting_id" => meeting.id}
      |> EmailWorker.new()
      |> Oban.insert!()

    with_config(:tymeslot, :feature_access_checker, FailingChecker)

    capture_log(fn ->
      assert {:error, _reason} = EmailWorker.perform(%{job | attempt: 1})
    end)

    refute_received {:email, _email}
    refute_received {:smtp_relay, {:message, _body}}

    # The checker answers again on the retry: both copies leave through the
    # owner's own server, none from the platform.
    with_config(:tymeslot, :feature_access_checker, WithdrawingChecker)
    Agent.update(WithdrawingChecker, fn _left -> 10 end)

    assert :ok = EmailWorker.perform(%{job | attempt: 2})
    assert_received {:smtp_relay, {:message, _first}}
    assert_received {:smtp_relay, {:message, _second}}
    refute_received {:email, _email}
  end
end
