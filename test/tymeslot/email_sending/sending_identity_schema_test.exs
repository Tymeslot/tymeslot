defmodule Tymeslot.EmailSending.SendingIdentitySchemaTest do
  @moduledoc "Validates user SMTP inputs and the persistence boundary for secrets."
  use Tymeslot.DataCase, async: true

  @moduletag :emails
  @moduletag :schema

  @server_changed "must be entered again for the new server"

  alias Ecto.Changeset
  alias Tymeslot.EmailSending.SendingIdentitySchema
  alias Tymeslot.Security.Encryption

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

  test "normalizes a public hostname and accepts required STARTTLS" do
    changeset =
      SendingIdentitySchema.changeset(
        %SendingIdentitySchema{},
        Map.put(attrs(), :host, " SMTP.EXAMPLE.COM ")
      )

    assert changeset.valid?
    assert Changeset.get_field(changeset, :host) == "smtp.example.com"
  end

  test "accepts implicit TLS on 465 and refuses mismatched transport or other ports" do
    assert SendingIdentitySchema.changeset(
             %SendingIdentitySchema{},
             Map.merge(attrs(), %{port: 465, security: :implicit_tls})
           ).valid?

    for invalid <- [%{port: 465}, %{security: :implicit_tls}, %{port: 25}, %{security: "none"}] do
      changeset =
        SendingIdentitySchema.changeset(%SendingIdentitySchema{}, Map.merge(attrs(), invalid))

      refute changeset.valid?
    end
  end

  test "refuses internal hosts, IP literals, URLs and malformed names before DNS" do
    for host <- [
          "localhost",
          "smtp.local",
          "smtp.lan",
          "smtp.internal",
          "host.home.arpa",
          "127.0.0.1",
          "8.8.8.8",
          "[::1]",
          "https://smtp.example.com",
          "smtp.example.com:587",
          "smtp.example.com/path",
          "user@smtp.example.com",
          "smtp..example.com"
        ] do
      changeset =
        SendingIdentitySchema.changeset(%SendingIdentitySchema{}, Map.put(attrs(), :host, host))

      assert %{host: [_host_error | _host_errors]} = errors_on(changeset), host
    end
  end

  test "refuses header controls and credential control characters" do
    for field <- [:from_address, :from_name, :username, :password] do
      value = Map.fetch!(attrs(), field) <> "\r\nBcc: other@example.com"

      changeset =
        SendingIdentitySchema.changeset(
          %SendingIdentitySchema{},
          Map.put(attrs(), field, value)
        )

      assert Map.has_key?(errors_on(changeset), field)
    end
  end

  test "rejects trailing header controls before trimming whitespace" do
    for {field, value} <- [
          host: "smtp.example.com",
          from_address: "booking@example.com",
          from_name: "Sender"
        ] do
      changeset =
        SendingIdentitySchema.changeset(
          %SendingIdentitySchema{},
          Map.put(attrs(), field, value <> "\r\n")
        )

      assert Map.has_key?(errors_on(changeset), field)
    end
  end

  test "requires a mailbox instead of a display-name header" do
    changeset =
      SendingIdentitySchema.changeset(
        %SendingIdentitySchema{},
        Map.put(attrs(), :from_address, "Someone <booking@example.com>")
      )

    assert %{from_address: [_address_error | _address_errors]} = errors_on(changeset)
  end

  test "rejects malformed UTF-8 before normalizing or validating string fields" do
    for field <- [:host, :from_address, :from_name, :username, :password] do
      changeset =
        SendingIdentitySchema.changeset(
          %SendingIdentitySchema{},
          Map.put(attrs(), field, <<255>>)
        )

      refute changeset.valid?
      assert "must be valid UTF-8" in Map.fetch!(errors_on(changeset), field)
      refute Map.has_key?(changeset.changes, field)
    end
  end

  test "requires both initial credentials" do
    changeset =
      SendingIdentitySchema.changeset(
        %SendingIdentitySchema{},
        Map.drop(attrs(), [:username, :password])
      )

    assert %{username: ["can't be blank"], password: ["can't be blank"]} = errors_on(changeset)
  end

  test "does not permit assigning ownership, activation or test evidence" do
    attrs =
      Map.merge(attrs(), %{
        user_id: 99,
        enabled: true,
        revision: 20,
        tested_revision: 20,
        tested_at: DateTime.utc_now()
      })

    changeset = SendingIdentitySchema.changeset(%SendingIdentitySchema{user_id: 7}, attrs)
    settings = Changeset.apply_changes(changeset)

    assert settings.user_id == 7
    refute settings.enabled
    assert settings.revision == 1
    assert settings.tested_revision == nil
    assert settings.tested_at == nil
  end

  test "encrypts secrets and removes virtual plaintext before insertion" do
    changeset =
      %SendingIdentitySchema{user_id: 7}
      |> SendingIdentitySchema.changeset(attrs())
      |> SendingIdentitySchema.encrypt_credentials()

    settings = Changeset.apply_changes(changeset)

    assert SendingIdentitySchema.decrypt_credential(settings, :username) == {:ok, "smtp-user"}
    assert SendingIdentitySchema.decrypt_credential(settings, :password) == {:ok, "smtp-secret"}
    assert settings.username == nil
    assert settings.password == nil
    refute inspect(changeset) =~ "smtp-secret"
  end

  test "blank credential edits preserve ciphertext" do
    settings = stored_settings()

    changeset =
      settings
      |> SendingIdentitySchema.changeset(%{username: "", password: ""})
      |> SendingIdentitySchema.encrypt_credentials()

    saved = Changeset.apply_changes(changeset)

    assert changeset.valid?
    assert saved.username_encrypted == settings.username_encrypted
    assert saved.password_encrypted == settings.password_encrypted
  end

  test "changing the host requires new credentials" do
    changeset =
      SendingIdentitySchema.changeset(stored_settings(), %{
        host: "smtp.elsewhere.example",
        username: "",
        password: ""
      })

    assert %{username: [@server_changed], password: [@server_changed]} =
             errors_on(changeset)
  end

  test "changing the port requires new credentials" do
    changeset =
      SendingIdentitySchema.changeset(stored_settings(), %{port: 465, security: :implicit_tls})

    assert %{username: [@server_changed], password: [@server_changed]} =
             errors_on(changeset)
  end

  test "a host change with new credentials stores only the new ones" do
    settings = stored_settings()

    saved =
      settings
      |> SendingIdentitySchema.changeset(%{
        host: "smtp.elsewhere.example",
        username: "new-user",
        password: "new-secret"
      })
      |> SendingIdentitySchema.encrypt_credentials()
      |> Changeset.apply_changes()

    assert SendingIdentitySchema.decrypt_credential(saved, :username) == {:ok, "new-user"}
    assert SendingIdentitySchema.decrypt_credential(saved, :password) == {:ok, "new-secret"}
  end

  test "a display-name edit keeps the stored credentials" do
    settings = stored_settings()

    changeset =
      settings
      |> SendingIdentitySchema.changeset(%{from_name: "Renamed bookings"})
      |> SendingIdentitySchema.encrypt_credentials()

    saved = Changeset.apply_changes(changeset)

    assert changeset.valid?
    assert saved.from_name == "Renamed bookings"
    assert saved.username_encrypted == settings.username_encrypted
    assert saved.password_encrypted == settings.password_encrypted
  end

  test "binds each credential to its owner, server and field" do
    saved = stored_settings()

    assert Encryption.decrypt_with_status(
             saved.password_encrypted,
             "user_sending_identities:password:7:587:smtp.example.com"
           ) == {:ok, "smtp-secret"}

    assert {:error, :requires_reencryption} =
             Encryption.decrypt_with_status(saved.password_encrypted)

    for context <- [
          "user_sending_identities:username:7:587:smtp.example.com",
          "user_sending_identities:password:8:587:smtp.example.com",
          "user_sending_identities:password:7:465:smtp.example.com",
          "user_sending_identities:password:7:587:relay.attacker.example",
          "user_sending_identities:password:7"
        ] do
      assert {:error, :requires_reencryption} =
               Encryption.decrypt_with_status(saved.password_encrypted, context)
    end
  end

  test "a host rewritten underneath the stored ciphertexts no longer opens them" do
    rewritten = %{stored_settings() | host: "relay.attacker.example"}

    assert SendingIdentitySchema.decrypt_credential(rewritten, :username) ==
             {:error, :requires_reencryption}

    assert SendingIdentitySchema.decrypt_credential(rewritten, :password) ==
             {:error, :requires_reencryption}
  end

  test "a port rewritten underneath the stored ciphertexts no longer opens them" do
    rewritten = %{stored_settings() | port: 465, security: :implicit_tls}

    assert SendingIdentitySchema.decrypt_credential(rewritten, :username) ==
             {:error, :requires_reencryption}

    assert SendingIdentitySchema.decrypt_credential(rewritten, :password) ==
             {:error, :requires_reencryption}
  end

  test "a port change with new credentials binds them to the new port" do
    saved =
      stored_settings()
      |> SendingIdentitySchema.changeset(%{
        port: 465,
        security: :implicit_tls,
        username: "new-user",
        password: "new-secret"
      })
      |> SendingIdentitySchema.encrypt_credentials()
      |> Changeset.apply_changes()

    assert SendingIdentitySchema.decrypt_credential(saved, :username) == {:ok, "new-user"}
    assert SendingIdentitySchema.decrypt_credential(saved, :password) == {:ok, "new-secret"}

    assert {:error, :requires_reencryption} =
             SendingIdentitySchema.decrypt_credential(%{saved | port: 587}, :password)
  end

  # A persisted identity of user 7 with both ciphertexts stored.
  defp stored_settings do
    %SendingIdentitySchema{id: 1, user_id: 7}
    |> SendingIdentitySchema.changeset(attrs())
    |> SendingIdentitySchema.encrypt_credentials()
    |> Changeset.apply_changes()
  end

  test "bounds fields by storage bytes" do
    changeset =
      SendingIdentitySchema.changeset(
        %SendingIdentitySchema{},
        Map.merge(attrs(), %{
          from_name: String.duplicate("é", 128),
          username: String.duplicate("u", 1025),
          password: String.duplicate("p", 4097)
        })
      )

    assert %{
             from_name: [_name_error | _name_errors],
             username: [_username_error | _username_errors],
             password: [_password_error | _password_errors]
           } = errors_on(changeset)
  end
end
