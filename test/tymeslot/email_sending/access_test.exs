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

  import Tymeslot.AppSettingsEnvHelpers
  import Tymeslot.ConfigTestHelpers

  alias Tymeslot.AppSettings
  alias Tymeslot.EmailSending
  alias Tymeslot.EmailSending.{Sender, SendingIdentitySchema}
  alias Tymeslot.Security.Encryption

  defmodule DenyingChecker do
    @moduledoc false
    @behaviour Tymeslot.Features.CheckerBehaviour

    @impl Tymeslot.Features.CheckerBehaviour
    def check_access(_user_id, :custom_sender), do: {:error, :pro_required}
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
    assert Application.get_env(:tymeslot, :custom_sender_enabled) == true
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
    identity = identity(owner)

    {:ok, _settings} = AppSettings.update(%{custom_sender_enabled: false})
    assert {:ok, %Sender{kind: :platform} = sender} = resolve(owner)
    assert sender == Sender.platform(owner.id)
    assert Repo.get!(SendingIdentitySchema, identity.id).enabled

    {:ok, _settings} = AppSettings.update(%{custom_sender_enabled: true})
    assert {:ok, %Sender{kind: :user_smtp, settings_id: id}} = resolve(owner)
    assert id == identity.id
  end

  test "a checker that denies the feature switches an identity back to the platform", %{
    owner: owner
  } do
    {:ok, _settings} = AppSettings.update(%{custom_sender_enabled: true})
    identity = identity(owner)

    with_config(:tymeslot, :feature_access_checker, DenyingChecker)

    refute EmailSending.available?(owner.id)
    assert {:ok, sender} = resolve(owner)
    assert sender == Sender.platform(owner.id)
    assert Repo.get!(SendingIdentitySchema, identity.id).enabled

    with_config(:tymeslot, :feature_access_checker, Tymeslot.Features.DefaultAccessChecker)
    assert {:ok, %Sender{kind: :user_smtp}} = resolve(owner)
  end

  describe "a sender resolved before access was withdrawn cannot load credentials" do
    setup %{owner: owner} do
      {:ok, _settings} = AppSettings.update(%{custom_sender_enabled: true})
      identity(owner)
      assert {:ok, %Sender{kind: :user_smtp} = sender} = resolve(owner)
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

  defp identity(owner) do
    Repo.insert!(%SendingIdentitySchema{
      user_id: owner.id,
      host: "smtp.customer.example",
      port: 587,
      security: :starttls,
      username_encrypted: Encryption.encrypt("smtp-login-secret"),
      password_encrypted: Encryption.encrypt("smtp-password-secret"),
      from_address: "bookings@customer.example",
      from_name: "Customer bookings",
      enabled: true,
      revision: 1,
      tested_revision: 1,
      tested_at: DateTime.utc_now()
    })
  end
end
