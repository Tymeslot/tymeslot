defmodule Tymeslot.EmailSendingTest.Destination do
  @moduledoc "Maps a logical public relay to this module's loopback TLS fixture."

  @doc "Returns the test relay endpoint without adding a user-controlled bypass."
  @spec resolve(String.t(), pos_integer()) ::
          {:ok, %{address: :inet.ip_address(), port: pos_integer()}}
  def resolve(host, _port) when host in ["smtp.example.com", "smtp.example.net"] do
    {:ok,
     %{address: {127, 0, 0, 1}, port: Application.fetch_env!(:tymeslot, :smtp_domain_test_port)}}
  end
end

defmodule Tymeslot.EmailSendingTest do
  @moduledoc "Exercises owner scoping and the tested SMTP configuration lifecycle."
  use Tymeslot.DataCase, async: false

  @moduletag :emails
  @moduletag :integration
  @moduletag sync: :app_env

  import Tymeslot.ConfigTestHelpers
  import Tymeslot.EmailSendingTestHelpers, only: [custom_sender_owner: 1]

  @server_changed "must be entered again for the new server"

  alias Ecto.Changeset
  alias Tymeslot.EmailSending
  alias Tymeslot.EmailSending.{Sender, SendingIdentityQueries, SendingIdentitySchema, Settings}
  alias Tymeslot.Security.RateLimiter
  alias Tymeslot.Test.FakeSmtpRelay

  setup_all do
    %{certs: FakeSmtpRelay.certificates(~c"smtp.example.com")}
  end

  setup %{certs: certs} do
    relay = FakeSmtpRelay.start(starttls: certs)

    with_config(:tymeslot,
      custom_sender_enabled: true,
      custom_sender_destination_module: Tymeslot.EmailSendingTest.Destination,
      custom_sender_cacertfile: certs.cacertfile,
      smtp_domain_test_port: relay.port
    )

    %{user: custom_sender_owner(verified_at: DateTime.utc_now(:second))}
  end

  defp attrs do
    %{
      host: "smtp.example.com",
      port: 587,
      security: :starttls,
      username: "smtp-user",
      password: "smtp-secret",
      from_address: "booking@example.com",
      from_name: "My appointments"
    }
  end

  defp save(user), do: EmailSending.test_and_save_settings(user, attrs(), :new, recent_auth(user))

  test "sends a real TLS/authenticated test to its owner and saves a disabled tested revision", %{
    user: user
  } do
    assert {:ok, settings} = save(user)
    refute settings.enabled
    assert settings.revision == 1
    assert settings.tested_revision == 1
    assert %DateTime{} = settings.tested_at
    assert settings.credentials_configured
    assert_received {:smtp_relay, {:message, message}}
    assert message =~ user.email
    assert message =~ "booking@example.com"
    refute inspect(settings) =~ "smtp-secret"
    refute Map.has_key?(Map.from_struct(settings), :password_encrypted)

    persisted = SendingIdentityQueries.get_for_user(user.id)
    assert SendingIdentitySchema.decrypt_credential(persisted, :password) == {:ok, "smtp-secret"}
    assert persisted.password == nil
  end

  test "never accepts a submitted owner, test recipient, or activation", %{user: user} do
    other = insert(:user)

    attrs =
      Map.merge(attrs(), %{
        user_id: other.id,
        recipient: other.email,
        enabled: true,
        tested_revision: 50,
        revision: 50
      })

    assert {:ok, settings} =
             EmailSending.test_and_save_settings(user, attrs, :new, recent_auth(user))

    refute settings.enabled
    assert settings.revision == 1
    assert SendingIdentityQueries.get_for_user(other.id) == nil
    assert_received {:smtp_relay, {:message, message}}
    assert message =~ user.email
    refute message =~ other.email
  end

  test "ordinary reads are owner scoped and credential free", %{user: user} do
    assert {:ok, settings} = save(user)
    assert {:ok, ^settings} = EmailSending.get_settings(user)
    assert {:error, :not_found} = EmailSending.get_settings(insert(:user))
  end

  test "gates testing and activation before network access when disabled", %{user: user} do
    with_config(:tymeslot, custom_sender_enabled: false)
    assert {:error, :feature_disabled} = save(user)

    assert {:error, :feature_disabled} =
             EmailSending.enable_settings(user, {1, 1}, recent_auth(user))

    assert SendingIdentityQueries.get_for_user(user.id) == nil
    refute_received {:smtp_relay, :ehlo}
  end

  describe "acknowledgement" do
    setup do
      %{newcomer: insert(:user, verified_at: DateTime.utc_now(:second))}
    end

    test "test and save is refused without an acknowledgement", %{newcomer: newcomer} do
      assert {:error, :not_acknowledged} = save(newcomer)
      assert SendingIdentityQueries.get_for_user(newcomer.id) == nil
      refute_received {:smtp_relay, :ehlo}
      # The refusal spends nothing from the owner's test budget.
      assert :ok = RateLimiter.consume(:custom_sender_test, newcomer.id, 5)
    end

    test "an acknowledgement claimed only by a stale struct is refused", %{newcomer: newcomer} do
      stale = %{newcomer | custom_sender_acknowledged_at: DateTime.utc_now()}
      refute EmailSending.acknowledged?(stale)
      assert {:error, :not_acknowledged} = save(stale)
      refute_received {:smtp_relay, :ehlo}
    end

    test "acknowledging is stored once and then allows test and save", %{newcomer: newcomer} do
      refute EmailSending.acknowledged?(newcomer)

      assert {:ok, %{custom_sender_acknowledged_at: %DateTime{} = first}} =
               EmailSending.acknowledge(newcomer)

      assert EmailSending.acknowledged?(newcomer)
      assert {:ok, again} = EmailSending.acknowledge(newcomer)
      assert again.custom_sender_acknowledged_at == first

      assert {:ok, _settings} = save(newcomer)
      assert_received {:smtp_relay, {:message, _message}}
    end

    test "acknowledging is refused while the feature is unavailable", %{newcomer: newcomer} do
      with_config(:tymeslot, custom_sender_enabled: false)
      assert {:error, :feature_disabled} = EmailSending.acknowledge(newcomer)
      refute EmailSending.acknowledged?(newcomer)
    end

    test "acknowledging requires a stored account" do
      assert {:error, :invalid_user} = EmailSending.acknowledge(%{id: 1})
      assert {:error, :invalid_user} = EmailSending.acknowledge(build(:user, id: 9_999_999))
    end
  end

  test "a verified account is required before test sends", %{user: user} do
    assert {:error, :unverified_user} = save(%{user | verified_at: nil})
    refute_received {:smtp_relay, :ehlo}
  end

  test "charges test attempts to the owner before opening an SMTP connection", %{user: user} do
    assert :ok = RateLimiter.consume(:custom_sender_test, user.id, 5)
    assert {:error, :rate_limited} = save(user)
    assert SendingIdentityQueries.get_for_user(user.id) == nil
    refute_received {:smtp_relay, :ehlo}
  end

  test "invalid inputs and revisions fail without connecting", %{user: user} do
    assert {:error, :invalid_user} = EmailSending.get_settings(%{id: user.id})

    assert {:error, :invalid_version} =
             EmailSending.test_and_save_settings(user, attrs(), "0", recent_auth(user))

    assert {:error, %Changeset{}} =
             EmailSending.test_and_save_settings(
               user,
               Map.put(attrs(), :host, "127.0.0.1"),
               :new,
               recent_auth(user)
             )

    assert {:error, :invalid_settings} =
             EmailSending.test_and_save_settings(user, nil, :new, recent_auth(user))

    refute_received {:smtp_relay, :ehlo}
  end

  test "malformed UTF-8 settings return validation errors without contacting SMTP", %{user: user} do
    for field <- [:host, :from_address, :from_name, :username, :password] do
      assert {:error, %Changeset{} = changeset} =
               EmailSending.test_and_save_settings(
                 user,
                 Map.put(attrs(), field, <<255>>),
                 :new,
                 recent_auth(user)
               )

      assert "must be valid UTF-8" in Map.fetch!(errors_on(changeset), field)
    end

    assert SendingIdentityQueries.get_for_user(user.id) == nil
    refute_received {:smtp_relay, :ehlo}
  end

  test "activation requires test evidence and retains that evidence over lifecycle edits", %{
    user: user
  } do
    assert {:ok, settings} = save(user)

    assert {:ok, enabled} =
             EmailSending.enable_settings(user, Settings.version(settings), recent_auth(user))

    assert enabled.enabled
    assert enabled.revision == 2
    assert enabled.tested_revision == 2
    assert {:error, :stale} = EmailSending.disable_settings(user, Settings.version(settings))
    assert {:ok, disabled} = EmailSending.disable_settings(user, Settings.version(enabled))
    refute disabled.enabled
    assert disabled.tested_revision == disabled.revision
  end

  test "editing a disabled or active identity retains blank passwords and replaces only a tested payload",
       %{user: user} do
    assert {:ok, settings} = save(user)

    assert {:ok, active} =
             EmailSending.enable_settings(user, Settings.version(settings), recent_auth(user))

    assert {:ok, changed} =
             EmailSending.test_and_save_settings(
               user,
               %{from_name: "New sender", password: "", username: ""},
               Settings.version(active),
               recent_auth(user)
             )

    assert changed.enabled
    assert changed.from_name == "New sender"
    assert changed.tested_revision == changed.revision

    assert SendingIdentitySchema.decrypt_credential(
             SendingIdentityQueries.get_for_user(user.id),
             :password
           ) == {:ok, "smtp-secret"}
  end

  test "a saved configuration without a successful test cannot be enabled", %{user: user} do
    changeset =
      %SendingIdentitySchema{user_id: user.id}
      |> SendingIdentitySchema.changeset(attrs())
      |> SendingIdentitySchema.encrypt_credentials()

    assert {:ok, untested} = SendingIdentityQueries.insert(changeset)

    assert {:error, :not_tested} =
             EmailSending.enable_settings(
               user,
               {untested.id, untested.revision},
               recent_auth(user)
             )

    refute SendingIdentityQueries.get_for_user(user.id).enabled
  end

  test "a stale test candidate cannot replace current settings", %{user: user} do
    assert {:ok, settings} = save(user)

    assert {:ok, enabled} =
             EmailSending.enable_settings(user, Settings.version(settings), recent_auth(user))

    assert {:error, :stale} =
             EmailSending.test_and_save_settings(
               user,
               %{password: "replacement"},
               Settings.version(settings),
               recent_auth(user)
             )

    assert {:ok, ^enabled} = EmailSending.get_settings(user)
  end

  test "the write boundary rejects a candidate tested before a concurrent lifecycle edit", %{
    user: user
  } do
    assert {:ok, settings} = save(user)
    before_test = SendingIdentityQueries.get_for_user(user.id)
    assert {:ok, disabled} = EmailSending.disable_settings(user, Settings.version(settings))

    candidate =
      before_test
      |> SendingIdentitySchema.changeset(%{from_name: "Stale candidate"})
      |> Changeset.change(tested_revision: before_test.revision + 1)

    assert {:error, :stale} = SendingIdentityQueries.update(candidate)
    assert {:ok, ^disabled} = EmailSending.get_settings(user)
  end

  test "a form for a deleted configuration cannot affect its replacement", %{user: user} do
    assert {:ok, original} = save(user)
    original_version = Settings.version(original)
    assert :ok = EmailSending.delete_settings(user, original_version)
    assert {:ok, replacement} = save(user)
    assert replacement.id != original.id
    assert replacement.revision == original.revision
    assert_received {:smtp_relay, {:message, _first_test}}
    assert_received {:smtp_relay, {:message, _replacement_test}}

    assert {:error, :stale} =
             EmailSending.enable_settings(user, original_version, recent_auth(user))

    assert {:error, :stale} = EmailSending.disable_settings(user, original_version)
    assert {:error, :stale} = EmailSending.delete_settings(user, original_version)

    assert {:error, :stale} =
             EmailSending.test_and_save_settings(
               user,
               %{password: "stale-secret"},
               original_version,
               recent_auth(user)
             )

    assert {:ok, ^replacement} = EmailSending.get_settings(user)
    refute_received {:smtp_relay, {:message, _unexpected_test}}
  end

  test "failed SMTP authentication leaves an active configuration intact", %{
    user: user,
    certs: certs
  } do
    assert {:ok, settings} = save(user)

    assert {:ok, enabled} =
             EmailSending.enable_settings(user, Settings.version(settings), recent_auth(user))

    relay = FakeSmtpRelay.start(starttls: certs, auth: :reject)
    with_config(:tymeslot, smtp_domain_test_port: relay.port)

    assert {:error, :authentication_failed} =
             EmailSending.test_and_save_settings(
               user,
               %{password: "replacement"},
               Settings.version(enabled),
               recent_auth(user)
             )

    assert {:ok, ^enabled} = EmailSending.get_settings(user)

    assert SendingIdentitySchema.decrypt_credential(
             SendingIdentityQueries.get_for_user(user.id),
             :password
           ) == {:ok, "smtp-secret"}
  end

  test "unavailable encryption keys fail closed before testing or overwriting", %{user: user} do
    assert {:ok, settings} = save(user)

    Repo.update_all(from(s in SendingIdentitySchema, where: s.user_id == ^user.id),
      set: [password_encrypted: :crypto.strong_rand_bytes(80)]
    )

    assert {:error, :credentials_unavailable} =
             EmailSending.test_and_save_settings(
               user,
               %{from_name: "New sender"},
               Settings.version(settings),
               recent_auth(user)
             )

    assert {:error, :credentials_unavailable} =
             EmailSending.enable_settings(user, Settings.version(settings), recent_auth(user))
  end

  test "test and save never sends stored credentials to a new host", %{user: user} do
    assert {:ok, settings} = save(user)
    assert_received {:smtp_relay, {:auth, _mechanism}}

    # A relay that would accept any login for the new host, so stored
    # credentials sent there would authenticate and be saved.
    moved = FakeSmtpRelay.certificates(~c"smtp.example.net")
    relay = FakeSmtpRelay.start(starttls: moved)

    with_config(:tymeslot,
      custom_sender_cacertfile: moved.cacertfile,
      smtp_domain_test_port: relay.port
    )

    assert {:error, %Changeset{} = changeset} =
             EmailSending.test_and_save_settings(
               user,
               %{host: "smtp.example.net", username: "", password: ""},
               Settings.version(settings),
               recent_auth(user)
             )

    assert %{username: [@server_changed], password: [@server_changed]} = errors_on(changeset)
    refute_received {:smtp_relay, {:auth, _mechanism}}
    assert SendingIdentityQueries.get_for_user(user.id).host == "smtp.example.com"
  end

  test "a ciphertext moved to another user's row does not decrypt", %{user: user} do
    other = custom_sender_owner(verified_at: DateTime.utc_now(:second))
    attacker_attrs = %{attrs() | password: "attacker-secret"}

    assert {:ok, _victim} = save(user)

    assert {:ok, saved} =
             EmailSending.test_and_save_settings(other, attacker_attrs, :new, recent_auth(other))

    assert {:ok, _enabled} =
             EmailSending.enable_settings(other, Settings.version(saved), recent_auth(other))

    sender = Sender.from_settings(SendingIdentityQueries.get_for_user(other.id))
    assert {:ok, %{password: "attacker-secret"}} = EmailSending.delivery_credentials(sender)

    stolen = SendingIdentityQueries.get_for_user(user.id).password_encrypted

    Repo.update_all(from(s in SendingIdentitySchema, where: s.user_id == ^other.id),
      set: [password_encrypted: stolen]
    )

    assert {:error, :credentials_unavailable} = EmailSending.delivery_credentials(sender)
  end

  describe "recent sign-in" do
    test "a first save is refused without one, before any connection", %{user: user} do
      stale = recent_session_token(user)
      age_sessions(user)

      for opts <- [[], [session_token: stale]] do
        assert EmailSending.test_and_save_settings(user, attrs(), :new, opts) ==
                 {:error, :reauthentication_required}
      end

      assert {:error, :not_found} = EmailSending.get_settings(user)
      refute_received {:smtp_relay, _event}
    end

    test "another account's fresh session is no proof", %{user: user} do
      other = custom_sender_owner(verified_at: DateTime.utc_now(:second))

      assert EmailSending.test_and_save_settings(user, attrs(), :new, recent_auth(other)) ==
               {:error, :reauthentication_required}

      assert {:error, :not_found} = EmailSending.get_settings(user)
    end

    test "a new server is refused once the window has passed, leaving the saved one",
         %{user: user} do
      assert {:ok, settings} = save(user)
      auth = recent_auth(user)
      age_sessions(user)

      assert EmailSending.test_and_save_settings(
               user,
               %{host: "smtp.example.net", password: "other-secret"},
               Settings.version(settings),
               auth
             ) == {:error, :reauthentication_required}

      assert {:ok, %{host: "smtp.example.com", revision: 1}} = EmailSending.get_settings(user)
    end

    test "a display-name-only edit needs none", %{user: user} do
      assert {:ok, settings} = save(user)
      age_sessions(user)

      assert {:ok, %{from_name: "Front desk"}} =
               EmailSending.test_and_save_settings(
                 user,
                 %{from_name: "Front desk", password: "", username: ""},
                 Settings.version(settings)
               )
    end

    test "switching on needs one; switching off and deleting do not", %{user: user} do
      assert {:ok, settings} = save(user)
      auth = recent_auth(user)
      age_sessions(user)

      assert EmailSending.enable_settings(user, Settings.version(settings), auth) ==
               {:error, :reauthentication_required}

      assert {:ok, %{enabled: false}} = EmailSending.get_settings(user)

      assert {:ok, %{enabled: true} = enabled} =
               EmailSending.enable_settings(user, Settings.version(settings), recent_auth(user))

      age_sessions(user)
      assert {:ok, disabled} = EmailSending.disable_settings(user, Settings.version(enabled))
      refute disabled.enabled
      assert :ok = EmailSending.delete_settings(user, Settings.version(disabled))
      assert {:error, :not_found} = EmailSending.get_settings(user)
    end
  end

  test "disable and delete remain available when the feature is disabled", %{user: user} do
    assert {:ok, settings} = save(user)
    with_config(:tymeslot, custom_sender_enabled: false)
    assert {:ok, disabled} = EmailSending.disable_settings(user, Settings.version(settings))
    assert :ok = EmailSending.delete_settings(user, Settings.version(disabled))
    assert {:error, :not_found} = EmailSending.get_settings(user)
  end

  test "deleting another account's revision cannot remove the owner's settings", %{user: user} do
    assert {:ok, settings} = save(user)

    assert {:error, :stale} =
             EmailSending.delete_settings(insert(:user), Settings.version(settings))

    assert {:ok, ^settings} = EmailSending.get_settings(user)
  end

  test "deleting a user cascades to the SMTP credentials", %{user: user} do
    assert {:ok, _settings} = save(user)
    Repo.delete!(user)
    assert SendingIdentityQueries.get_for_user(user.id) == nil
  end

  test "database enforces one configuration per owner", %{user: user} do
    assert {:ok, _settings} = save(user)

    changeset =
      %SendingIdentitySchema{user_id: user.id}
      |> SendingIdentitySchema.changeset(attrs())
      |> SendingIdentitySchema.encrypt_credentials()

    assert {:error, :stale} = SendingIdentityQueries.insert(changeset)
  end
end
