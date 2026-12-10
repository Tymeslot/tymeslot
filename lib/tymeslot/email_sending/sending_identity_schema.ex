defmodule Tymeslot.EmailSending.SendingIdentitySchema do
  @moduledoc """
  One SMTP identity owned by a user. Submitted attributes cannot change
  ownership, activation, revision, or evidence that a test succeeded.
  """

  use Ecto.Schema
  use Gettext, backend: TymeslotWeb.Gettext

  import Ecto.Changeset

  alias Tymeslot.ChangesetValidators.Email
  alias Tymeslot.EmailSending.Destination
  alias Tymeslot.Security.Encryption

  @type t :: %__MODULE__{}
  @fields [:host, :port, :security, :username, :password, :from_address, :from_name]
  @credential_fields [username: :username_encrypted, password: :password_encrypted]
  @controls ~r/[\x00-\x1f\x7f]/u

  schema "user_sending_identities" do
    belongs_to(:user, Tymeslot.Auth.UserSchema)
    field(:host, :string)
    field(:port, :integer)
    field(:security, Ecto.Enum, values: [:implicit_tls, :starttls])
    field(:username_encrypted, :binary, redact: true)
    field(:password_encrypted, :binary, redact: true)
    field(:username, :string, virtual: true, redact: true)
    field(:password, :string, virtual: true, redact: true)
    field(:from_address, :string)
    field(:from_name, :string)
    field(:enabled, :boolean, default: false)
    field(:revision, :integer, default: 1)
    field(:tested_revision, :integer)
    field(:tested_at, :utc_datetime_usec)
    field(:last_error, :string)
    field(:last_failed_at, :utc_datetime_usec)
    field(:failing_notified_at, :utc_datetime_usec)
    field(:failing_notice_owed, :boolean, default: false)
    timestamps(type: :utc_datetime_usec)
  end

  @doc "The fields an owner edits: the server, the credentials and the From identity."
  @spec fields() :: [atom()]
  def fields, do: @fields

  @doc "Validates editable settings, retaining stored secrets for blank edits."
  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(settings, attrs) do
    settings
    |> cast(attrs, @fields)
    |> validate_encoding()
    |> validate_controls()
    |> update_change(:host, &(&1 |> String.trim() |> String.downcase()))
    |> update_change(:from_address, &String.trim/1)
    |> update_change(:from_name, &String.trim/1)
    |> validate_required([:host, :port, :security, :from_address, :from_name])
    |> validate_length(:host, max: 253, count: :bytes)
    |> validate_length(:from_name, max: 255, count: :bytes)
    |> validate_length(:username, max: 1024, count: :bytes)
    |> validate_length(:password, max: 4096, count: :bytes)
    |> validate_inclusion(:port, [465, 587])
    |> validate_security()
    |> Email.validate_email(:from_address)
    |> validate_host()
    |> clear_credentials_on_server_change()
    |> require_credential(:username, :username_encrypted)
    |> require_credential(:password, :password_encrypted)
    |> unique_constraint(:user_id)
    |> foreign_key_constraint(:user_id)
  end

  @doc """
  Encrypts valid credential changes immediately before persistence, each
  bound to its owner, server and field (`credential_context/2`).
  """
  @spec encrypt_credentials(Ecto.Changeset.t()) :: Ecto.Changeset.t()
  def encrypt_credentials(%Ecto.Changeset{valid?: true} = changeset) do
    server = %{
      user_id: get_field(changeset, :user_id),
      host: get_field(changeset, :host),
      port: get_field(changeset, :port)
    }

    Enum.reduce(@credential_fields, changeset, fn {plain, encrypted}, acc ->
      case fetch_change(acc, plain) do
        {:ok, value} ->
          ciphertext = Encryption.encrypt(value, credential_context(server, plain))
          acc |> put_change(encrypted, ciphertext) |> delete_change(plain)

        :error ->
          acc
      end
    end)
  end

  def encrypt_credentials(changeset), do: changeset

  @doc """
  Decrypts a stored credential (`:username` or `:password`) under the row's
  owner and server. A ciphertext moved from another user's row or the other
  column, or left behind when the row's host or port changed underneath it,
  reports `{:error, :requires_reencryption}`.
  """
  @spec decrypt_credential(t(), :username | :password) ::
          {:ok, binary() | nil} | {:error, :requires_reencryption}
  def decrypt_credential(%__MODULE__{} = settings, field) do
    encrypted = Keyword.fetch!(@credential_fields, field)

    Encryption.decrypt_with_status(
      Map.fetch!(settings, encrypted),
      credential_context(settings, field)
    )
  end

  @doc """
  The encryption context binding a credential to its owner, its server and
  its field. Bound to the user rather than the row, which has no id yet when
  a new identity's credentials are encrypted; a user owns one identity. The
  host and port are bound so that a row whose server was rewritten in place
  cannot hand its credentials to the new server. The host comes last, so the
  context stays unambiguous whatever characters it holds.
  """
  @spec credential_context(
          %{
            required(:user_id) => pos_integer(),
            required(:host) => String.t(),
            required(:port) => pos_integer(),
            optional(atom()) => any()
          },
          :username | :password
        ) :: String.t()
  def credential_context(%{user_id: user_id, host: host, port: port}, field)
      when is_integer(user_id) and user_id > 0 and is_binary(host) and host != "" and
             is_integer(port) and port > 0 and field in [:username, :password],
      do: "user_sending_identities:#{field}:#{user_id}:#{port}:#{host}"

  @doc """
  The ciphertext columns as the rotation sweep reads them: each with the row
  fields and function computing its context.
  """
  @spec encrypted_storage_columns() :: [Tymeslot.Security.EncryptedStorage.column()]
  def encrypted_storage_columns do
    for {plain, encrypted} <- @credential_fields do
      {encrypted, {[:user_id, :host, :port], &credential_context(&1, plain)}}
    end
  end

  # Credentials belong to the server they were entered for. A host or port
  # change drops the stored ciphertexts so the new server only ever receives
  # credentials submitted with it. `security` follows `port`.
  defp clear_credentials_on_server_change(changeset) do
    if changed?(changeset, :host) or changed?(changeset, :port) do
      changeset
      |> force_change(:username_encrypted, nil)
      |> force_change(:password_encrypted, nil)
    else
      changeset
    end
  end

  # A stored ciphertext that is no longer in the changeset was cleared by a
  # server change, so the error says why the field is needed again.
  defp require_credential(changeset, plain, encrypted) do
    cond do
      get_field(changeset, encrypted) ->
        changeset

      Map.fetch!(changeset.data, encrypted) ->
        validate_required(changeset, [plain],
          message: dgettext_noop("errors", "must be entered again for the new server")
        )

      true ->
        validate_required(changeset, [plain])
    end
  end

  defp validate_security(changeset) do
    case {get_field(changeset, :port), get_field(changeset, :security)} do
      {465, :implicit_tls} ->
        changeset

      {587, :starttls} ->
        changeset

      {port, security} when port in [465, 587] and not is_nil(security) ->
        add_error(
          changeset,
          :security,
          dgettext_noop("errors", "must match the selected SMTP port")
        )

      _missing_or_invalid ->
        changeset
    end
  end

  defp validate_controls(changeset) do
    Enum.reduce([:host, :username, :password, :from_address, :from_name], changeset, fn field,
                                                                                        acc ->
      validate_change(acc, field, fn _field, value ->
        if Regex.match?(@controls, value),
          do: [{field, dgettext_noop("errors", "must not contain control characters")}],
          else: []
      end)
    end)
  end

  # Ecto accepts binaries for string fields without checking their encoding.
  # Remove invalid changes before normalization and Unicode validators run;
  # the error still makes the candidate unusable even when an old value exists.
  defp validate_encoding(changeset) do
    Enum.reduce([:host, :username, :password, :from_address, :from_name], changeset, fn field,
                                                                                        acc ->
      case fetch_change(acc, field) do
        {:ok, value} when is_binary(value) ->
          if String.valid?(value) do
            acc
          else
            acc
            |> delete_change(field)
            |> add_error(field, dgettext_noop("errors", "must be valid UTF-8"))
          end

        _unchanged_or_not_binary ->
          acc
      end
    end)
  end

  defp validate_host(changeset) do
    validate_change(changeset, :host, fn _field, host ->
      if Destination.valid_host?(host),
        do: [],
        else: [host: dgettext_noop("errors", "must be a public SMTP hostname")]
    end)
  end
end
