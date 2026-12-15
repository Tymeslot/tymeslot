defmodule Tymeslot.EmailSending.AccessTest do
  @moduledoc """
  Who may send from their own email server: the instance admin setting
  `:custom_sender_enabled` (pinned by `CUSTOM_SENDER_ENABLED` when the operator
  sets it), then the feature checker's verdict on `:custom_sender` for the
  owner. Withdrawn access sends from the platform and keeps the saved identity.
  """

  # Mutates the global Application env (admin settings, feature checker).
  use Tymeslot.DataCase, async: false

  @moduletag :emails
  @moduletag :integration
  @moduletag sync: :app_env

  import ExUnit.CaptureLog
  import Tymeslot.AppSettingsEnvHelpers
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.EmailSendingTestHelpers

  alias Tymeslot.AppSettings
  alias Tymeslot.EmailSending
  alias Tymeslot.EmailSending.{Sender, SendingIdentitySchema}

  @identity %{
    "host" => "smtp.customer.example",
    "username" => "smtp-login-secret",
    "password" => "smtp-password-secret",
    "from_address" => "bookings@customer.example",
    "from_name" => "Customer bookings"
  }

  defmodule DenyingChecker do
    @moduledoc false
    @behaviour Tymeslot.Features.CheckerBehaviour

    @impl Tymeslot.Features.CheckerBehaviour
    def check_access(_user_id, :custom_sender), do: {:error, :insufficient_plan}
    def check_access(_user_id, _feature), do: :ok
  end

  # A checker that cannot answer, as when a subscription lookup times out.
  defmodule FailingChecker do
    @moduledoc false
    @behaviour Tymeslot.Features.CheckerBehaviour

    @impl Tymeslot.Features.CheckerBehaviour
    def check_access(_user_id, :custom_sender), do: {:error, :timeout}
    def check_access(_user_id, _feature), do: :ok
  end

  setup :restore_app_settings_env

  setup do
    with_config(:tymeslot,
      email: [from_name: "Platform bookings", from_email: "bookings@platform.example"]
    )

    AppSettings.load!()
    %{owner: insert(:user)}
  end

  test "the admin setting controls availability", %{owner: owner} do
    {:ok, _settings} = AppSettings.update(%{custom_sender_enabled: false})
    refute EmailSending.available?(owner.id)
    refute EmailSending.deployment_enabled?()

    {:ok, _settings} = AppSettings.update(%{custom_sender_enabled: true})
    assert EmailSending.available?(owner.id)
    assert EmailSending.deployment_enabled?()
  end

  test "an env pin overrides the admin setting", %{owner: owner} do
    {:ok, _settings} = AppSettings.update(%{custom_sender_enabled: false})

    # What config/runtime.exs produces when the operator sets
    # CUSTOM_SENDER_ENABLED=true, followed by the boot-time load.
    Application.put_env(:tymeslot, :custom_sender_enabled, true)
    pin_setting(:custom_sender_enabled, "CUSTOM_SENDER_ENABLED")
    AppSettings.load!()

    assert EmailSending.available?(owner.id)

    assert {:error, {:pinned, :custom_sender_enabled, "CUSTOM_SENDER_ENABLED"}} =
             AppSettings.update(%{custom_sender_enabled: false})

    assert EmailSending.available?(owner.id)

    assert AppSettings.effective_values()[:custom_sender_enabled].env_var ==
             "CUSTOM_SENDER_ENABLED"
  end

  test "switching the setting off sends from the platform and keeps saved identities", %{
    owner: owner
  } do
    {:ok, _settings} = AppSettings.update(%{custom_sender_enabled: true})
    identity = saved_smtp_settings(owner, @identity, enabled: true)

    {:ok, _settings} = AppSettings.update(%{custom_sender_enabled: false})
    assert {:ok, %Sender{kind: :platform} = sender} = resolve(owner)
    assert sender == Sender.platform(owner.id)
    assert Repo.get!(SendingIdentitySchema, identity.id).enabled

    {:ok, _settings} = AppSettings.update(%{custom_sender_enabled: true})
    assert {:ok, %Sender{kind: :custom_sender, settings_id: id}} = resolve(owner)
    assert id == identity.id
  end

  test "a checker that denies the feature switches an identity back to the platform", %{
    owner: owner
  } do
    {:ok, _settings} = AppSettings.update(%{custom_sender_enabled: true})
    identity = saved_smtp_settings(owner, @identity, enabled: true)

    with_config(:tymeslot, :feature_access_checker, DenyingChecker)

    refute EmailSending.available?(owner.id)
    assert {:ok, sender} = resolve(owner)
    assert sender == Sender.platform(owner.id)
    assert Repo.get!(SendingIdentitySchema, identity.id).enabled

    with_config(:tymeslot, :feature_access_checker, Tymeslot.Features.DefaultAccessChecker)
    assert {:ok, %Sender{kind: :custom_sender}} = resolve(owner)
  end

  test "a checker that fails keeps an enabled identity off the platform", %{owner: owner} do
    {:ok, _settings} = AppSettings.update(%{custom_sender_enabled: true})
    identity = saved_smtp_settings(owner, @identity, enabled: true)

    with_config(:tymeslot, :feature_access_checker, FailingChecker)

    capture_log(fn ->
      refute EmailSending.available?(owner.id)
      assert {:error, :feature_access_checker_failed} = resolve(owner)
    end)

    assert Repo.get!(SendingIdentitySchema, identity.id).enabled
  end

  test "a checker that fails leaves an owner without an identity on the platform", %{
    owner: owner
  } do
    {:ok, _settings} = AppSettings.update(%{custom_sender_enabled: true})
    with_config(:tymeslot, :feature_access_checker, FailingChecker)

    assert {:ok, sender} = resolve(owner)
    assert sender == Sender.platform(owner.id)
  end

  describe "a sender resolved before access was withdrawn cannot load credentials" do
    setup %{owner: owner} do
      {:ok, _settings} = AppSettings.update(%{custom_sender_enabled: true})
      saved_smtp_settings(owner, @identity, enabled: true)
      assert {:ok, %Sender{kind: :custom_sender} = sender} = resolve(owner)
      assert {:ok, _credentials} = EmailSending.delivery_credentials(sender)
      %{sender: sender}
    end

    test "when the admin switches the setting off", %{sender: sender} do
      {:ok, _settings} = AppSettings.update(%{custom_sender_enabled: false})

      assert {:error, :feature_disabled} = EmailSending.delivery_credentials(sender)
    end

    test "when the checker stops granting the feature to the owner", %{sender: sender} do
      with_config(:tymeslot, :feature_access_checker, DenyingChecker)

      assert {:error, :feature_disabled} = EmailSending.delivery_credentials(sender)
    end
  end

  defp resolve(owner), do: EmailSending.resolve_booking_sender(%{organizer_user_id: owner.id})
end
