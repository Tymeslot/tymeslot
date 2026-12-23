defmodule Tymeslot.EmailSending do
  @moduledoc """
  User-owned sending identities: an SMTP server, or a connected Google or
  Microsoft account (`Tymeslot.EmailSending.AccountConnection`). A successful
  send to the verified account owner is required before saving and enabling a
  configuration. Booking notifications snapshot the public sender once and load
  credentials separately at delivery.

  A change that could send the owner's mail or credentials elsewhere (a
  server, login or From address, or switching on) needs a recent sign-in
  (`Tymeslot.Auth.RecentAuth`; the browser's `:session_token`), else
  `{:error, :reauthentication_required}` before any network work. A
  display-name edit, switching off and deleting need none: an owner can undo
  at once a change they did not make. Every change but a display-name edit
  also emails the owner (`EmailScheduler.schedule_custom_sender_changed/3`),
  scheduled in the transaction that writes it; a tested save then switched on
  sends one notice, not two.
  """

  @behaviour Tymeslot.Security.EncryptedStorage

  require Logger

  alias Ecto.Changeset
  alias Tymeslot.Auth
  alias Tymeslot.Auth.UserQueries
  alias Tymeslot.Auth.UserSchema
  alias Tymeslot.Clock

  alias Tymeslot.EmailSending.{
    Access,
    AccountProvider,
    Changes,
    CredentialPurge,
    Credentials,
    DeliveryStatus,
    GrantRevocation,
    Sender,
    SendingIdentityQueries,
    SendingIdentitySchema,
    Settings,
    TestMessage
  }

  @type result :: {:ok, Settings.t()} | {:error, term()}
  @type purge_counts :: CredentialPurge.counts()

  @max_id 9_223_372_036_854_775_807
  @max_revision 2_147_483_646
  @public_form_fields [:host, :port, :security, :from_address, :from_name]

  @doc """
  Whether the instance lets users send from their own email server at all:
  the `:custom_sender_enabled` admin setting, pinned by `CUSTOM_SENDER_ENABLED`
  when the operator sets it. The check for boundaries that have no user.
  """
  @spec deployment_enabled?() :: boolean()
  defdelegate deployment_enabled?(), to: Access

  @doc """
  The mail accounts this instance lets users connect to send from: each has a
  switch of its own beside `deployment_enabled?/0`, which this does not check,
  and needs its provider's OAuth app.
  """
  @spec offered_accounts() :: [AccountProvider.method()]
  defdelegate offered_accounts(), to: Access

  @doc """
  Whether `user_id` may send from their own email server: the instance allows
  it and the feature checker grants them `:custom_sender`. When it is false,
  their saved identity is kept but unused; they can still switch it off
  (`disable_settings/2`) or delete it (`delete_settings/2`).
  """
  @spec available?(term()) :: boolean()
  defdelegate available?(user_id), to: Access

  @doc """
  Resolves a scheduling resource's authoritative owner to a credential-free sender.

  An attached sender is reused only for the same owner, preserving one identity
  across an execution's recipient copies. Callers must establish the owner as
  `:organizer_user_id` from their loaded resource or trusted snapshot, never
  the recipient. Poll and payment handlers map their host ID to this key.

  A resource whose `:organizer_user_id` is `nil` has no owner (meetings
  without an organizer exist) and sends from the platform. While the feature
  is on, a resource without the key, or with an owner who no longer exists,
  is refused with `{:error, :owner_not_found}`, so a caller that never
  established the owner cannot bypass the owner's own server.

  An owner whose instance or plan does not allow their own server, or whose
  instance does not offer the method they chose, sends from the platform. When the feature checker fails for an owner with an enabled
  identity, the result is `{:error, :feature_access_checker_failed}`: that
  says nothing about their plan, so their mail waits rather than leaving from
  the platform.
  """
  @spec resolve_booking_sender(map()) :: {:ok, Sender.t()} | {:error, atom()}
  def resolve_booking_sender(resource) when is_map(resource) do
    owner_id = Map.get(resource, :organizer_user_id)

    case Map.get(resource, :email_sender) do
      %Sender{owner_id: ^owner_id, kind: kind} = sender
      when kind in [:platform, :custom_sender] ->
        {:ok, sender}

      nil ->
        if deployment_enabled?(),
          do: resolve_owner_sender(Map.fetch(resource, :organizer_user_id)),
          else: {:ok, Sender.platform(owner_id)}

      _invalid_or_foreign ->
        {:error, :invalid_sender}
    end
  end

  def resolve_booking_sender(_resource), do: {:error, :invalid_sender}

  @doc """
  Loads credentials only for the exact enabled and tested sender version.

  A configuration changed or removed after rendering fails closed. It cannot
  redirect a remaining recipient copy through another account or From address.
  The returned runtime map must never be persisted, logged or put in an email.
  """
  @spec delivery_credentials(Sender.t()) :: {:ok, map()} | {:error, atom()}
  def delivery_credentials(
        %Sender{kind: :custom_sender, owner_id: owner_id, settings_id: id, revision: revision} =
          sender
      )
      when is_integer(owner_id) and owner_id > 0 and owner_id <= @max_id and
             is_integer(id) and id > 0 and id <= @max_id and
             is_integer(revision) and revision > 0 and revision <= @max_revision do
    with :ok <- Access.require_available(owner_id),
         %SendingIdentitySchema{} = settings <-
           SendingIdentityQueries.get_for_user(sender.owner_id),
         true <- current_sender?(settings, sender),
         :ok <- Access.require_method(settings.method),
         :ok <- tested?(settings) do
      Credentials.load(settings)
    else
      nil -> {:error, :settings_changed}
      false -> {:error, :settings_changed}
      {:error, _reason} = error -> error
    end
  end

  def delivery_credentials(_sender), do: {:error, :invalid_sender}

  defp resolve_owner_sender({:ok, nil}), do: {:ok, Sender.platform(nil)}

  defp resolve_owner_sender({:ok, owner_id})
       when is_integer(owner_id) and owner_id > 0 and owner_id <= @max_id do
    case Auth.get_user(owner_id) do
      {:ok, _owner} -> owner_sender(owner_id)
      {:error, :not_found} -> {:error, :owner_not_found}
    end
  end

  defp resolve_owner_sender(_missing_or_invalid), do: {:error, :owner_not_found}

  # Withdrawn access sends from the platform and leaves the saved identity
  # untouched, so it is used again, as it was, once access returns.
  defp owner_sender(owner_id) do
    with true <- deployment_enabled?(),
         %SendingIdentitySchema{enabled: true} = settings <-
           SendingIdentityQueries.get_for_user(owner_id),
         true <- Access.method_available?(settings.method),
         :ok <- Access.check(owner_id),
         :ok <- tested?(settings) do
      {:ok, Sender.from_settings(settings)}
    else
      {:error, _reason} = error -> error
      _switched_off_missing_disabled_or_refused -> {:ok, Sender.platform(owner_id)}
    end
  end

  defp current_sender?(settings, sender) do
    settings.enabled and settings.id == sender.settings_id and
      settings.revision == sender.revision and settings.from_name == sender.from_name and
      settings.from_address == sender.from_address
  end

  @doc """
  Whether the owner has acknowledged how custom sending works, read from the
  stored account so a stale struct can neither claim nor miss one.
  """
  @spec acknowledged?(UserSchema.t()) :: boolean()
  def acknowledged?(user) do
    with {:ok, user_id} <- Access.owner_id(user),
         {:ok, current} <- Auth.get_user(user_id) do
      Access.acknowledged?(current)
    else
      _error -> false
    end
  end

  @doc """
  Records the owner's acknowledgement, required before the first test and
  save. Keeps the first acknowledgement time; it outlives a deleted identity.
  """
  @spec acknowledge(UserSchema.t()) :: {:ok, UserSchema.t()} | {:error, term()}
  def acknowledge(user) do
    with {:ok, user_id} <- Access.owner_id(user),
         :ok <- Access.require_available(user_id),
         {:ok, acknowledged} <- UserQueries.stamp_custom_sender_acknowledged(user_id) do
      {:ok, acknowledged}
    else
      {:error, :not_found} -> {:error, :invalid_user}
      error -> error
    end
  end

  @doc "The owner's saved settings, with every credential omitted."
  @spec get_settings(UserSchema.t()) :: result()
  def get_settings(user) do
    with {:ok, user_id} <- Access.owner_id(user),
         %SendingIdentitySchema{} = settings <- SendingIdentityQueries.get_for_user(user_id) do
      {:ok, Settings.from_schema(settings)}
    else
      nil -> {:error, :not_found}
      error -> error
    end
  end

  @doc """
  Validates editable settings for the owner without contacting an SMTP server.

  The returned changeset preserves public form values and validation errors,
  but removes plaintext and encrypted credentials from its data, changes and
  parameters. It is a presentation value, never a persistence changeset.
  """
  @spec change_settings(UserSchema.t(), map()) :: {:ok, Changeset.t()} | {:error, term()}
  def change_settings(user, attrs) when is_map(attrs) do
    with {:ok, user_id} <- Access.owner_id(user) do
      settings =
        SendingIdentityQueries.get_for_user(user_id) || %SendingIdentitySchema{user_id: user_id}

      {:ok, settings |> SendingIdentitySchema.changeset(attrs) |> redact_form()}
    end
  end

  def change_settings(_user, _attrs), do: {:error, :invalid_settings}

  @doc """
  Tests the candidate against the verified owner's address, then saves the
  tested revision. New settings are disabled; replacements retain activation.
  A failed test or stale revision leaves the saved configuration intact.
  Refused with `{:error, :not_acknowledged}`, before any network work, until
  the owner has acknowledged how custom sending works (`acknowledge/1`).

  Any change but a display-name edit needs a recent sign-in (see the
  moduledoc), checked before the candidate is tested.

  `expected_version` is `:new` for a first configuration and `{id, revision}`
  for an existing one, so deleted settings cannot be replaced by a stale form. Stored credentials
  are reused when their edit fields are blank. Client-supplied lifecycle and
  ownership fields are never cast.

  Test and booking sends share a node-local owner connection reservation; a
  test that finds none free, or whose owner has spent their test budget, is
  refused with `{:error, :rate_limited}` before opening another socket.
  """
  @spec test_and_save_settings(UserSchema.t(), map(), :new | Settings.version(), keyword()) ::
          result()
  def test_and_save_settings(user, attrs, expected_version, opts \\ [])

  def test_and_save_settings(user, attrs, expected_version, opts) when is_map(attrs) do
    with {:ok, owner} <- Access.acknowledged_owner(user),
         :ok <- valid_version(expected_version),
         {:ok, settings} <- load_revision(owner.id, expected_version),
         changeset = SendingIdentitySchema.changeset(settings, attrs),
         change = Changes.saved_change(settings, changeset),
         :ok <- Changes.require_recent_auth(change, owner.id, opts),
         {:ok, candidate} <- Changeset.apply_action(changeset, :validate),
         {:ok, credentials} <- Credentials.load(candidate),
         {:ok, _receipt} <- TestMessage.deliver(owner, candidate, credentials),
         {:ok, saved} <- Changes.save_tested(settings, changeset) do
      {:ok, Settings.from_schema(saved)}
    else
      {:error, %Changeset{} = invalid} -> {:error, redact_form(invalid)}
      error -> error
    end
  end

  def test_and_save_settings(_user, _attrs, _revision, _opts), do: {:error, :invalid_settings}

  @doc """
  Enables only the owner's current tested revision. Testing needs the owner's
  acknowledgement (`acknowledge/1`), so enabling asks for none of its own.
  Switching a disabled identity on needs a recent sign-in (see the
  moduledoc). A connected account's access is renewed first when it has run
  out, over the network, so its caller should not hold up a page meanwhile.
  """
  @spec enable_settings(UserSchema.t(), Settings.version(), keyword()) :: result()
  def enable_settings(user, expected_version, opts \\ []) do
    with {:ok, owner} <- Access.verified_owner(user),
         :ok <- valid_version(expected_version),
         {:ok, settings} <- load_existing_revision(owner.id, expected_version),
         :ok <- Access.require_method(settings.method),
         change = Changes.lifecycle_change(settings, true),
         :ok <- Changes.require_recent_auth(change, owner.id, opts),
         :ok <- tested?(settings),
         {:ok, _credentials} <- Credentials.load(settings),
         {:ok, saved} <- Changes.set_enabled(settings, true) do
      {:ok, Settings.from_schema(saved)}
    else
      {:error, %Changeset{} = invalid} -> {:error, redact_form(invalid)}
      error -> error
    end
  end

  @doc "Disables the owner's current revision even while the feature is turned off."
  @spec disable_settings(UserSchema.t(), Settings.version()) :: result()
  def disable_settings(user, expected_version) do
    with {:ok, user_id} <- Access.owner_id(user),
         :ok <- valid_version(expected_version),
         {:ok, settings} <- load_existing_revision(user_id, expected_version),
         {:ok, saved} <- Changes.set_enabled(settings, false) do
      {:ok, Settings.from_schema(saved)}
    else
      {:error, %Changeset{} = invalid} -> {:error, redact_form(invalid)}
      error -> error
    end
  end

  @doc """
  Deletes the owner's current configuration, including encrypted credentials.
  The access a Google account gave is withdrawn too, unless another connection
  relies on it (`Tymeslot.EmailSending.GrantRevocation`).
  """
  @spec delete_settings(UserSchema.t(), Settings.version()) :: :ok | {:error, term()}
  def delete_settings(user, expected_version) do
    with {:ok, user_id} <- Access.owner_id(user),
         :ok <- valid_version(expected_version) do
      delete_version(user_id, expected_version)
    end
  end

  @doc """
  Withdraws the access of the connected account of a user whose own account is
  being deleted, before the deletion removes its tokens.
  """
  @spec revoke_grant_for_deleted_account(pos_integer()) :: :ok | {:error, term()}
  defdelegate revoke_grant_for_deleted_account(user_id),
    to: GrantRevocation,
    as: :revoke_for_deleted_account

  @doc """
  Removes every stored custom sender credential, for an operator responding
  to a suspected leak; see `Tymeslot.EmailSending.CredentialPurge`.
  """
  @spec purge_all_credentials(keyword()) ::
          {:ok, purge_counts()}
  def purge_all_credentials(opts \\ []), do: CredentialPurge.run(opts, @max_revision + 1)

  @doc """
  Best-effort account status for an exact selected sending revision.

  Call with the sanitized transport result before applying ambiguous-timeout
  policy. Status reporting never changes the delivery result, increments the
  configuration revision, or exposes an exception/provider reply. Missing,
  disabled, foreign and edited configurations cannot be updated by old sends.
  """
  @spec record_delivery_outcome(Sender.t(), term()) :: :ok
  def record_delivery_outcome(
        %Sender{kind: :custom_sender, owner_id: owner_id, settings_id: id, revision: revision} =
          sender,
        result
      )
      when is_integer(owner_id) and owner_id > 0 and owner_id <= @max_id and
             is_integer(id) and id > 0 and id <= @max_id and
             is_integer(revision) and revision > 0 and revision <= @max_revision do
    case DeliveryStatus.outcome(result) do
      :healthy -> SendingIdentityQueries.clear_failure(sender)
      {:failure, code} -> DeliveryStatus.record_failure(sender, code, Clock.utc_now())
      :token_rejected -> SendingIdentityQueries.expire_access_token(sender)
      :ignore -> :ok
    end
  rescue
    _error ->
      Logger.warning("Custom sender delivery status unavailable")
      :ok
  catch
    _kind, _reason ->
      Logger.warning("Custom sender delivery status terminated")
      :ok
  end

  def record_delivery_outcome(_sender, _result), do: :ok

  @impl Tymeslot.Security.EncryptedStorage
  @doc "The ciphertext columns included in key rotation and key reports."
  @spec encrypted_storage() :: Tymeslot.Security.EncryptedStorage.table()
  def encrypted_storage do
    {SendingIdentitySchema.__schema__(:source), SendingIdentitySchema.encrypted_storage_columns()}
  end

  defp valid_version(:new), do: :ok

  defp valid_version({id, revision})
       when is_integer(id) and id > 0 and id <= @max_id and
              is_integer(revision) and revision > 0 and revision <= @max_revision,
       do: :ok

  defp valid_version(_version), do: {:error, :invalid_version}

  defp delete_version(user_id, {id, revision}), do: Changes.delete(user_id, id, revision)

  defp delete_version(_user_id, :new), do: {:error, :not_found}

  defp load_revision(user_id, expected_version) do
    case {SendingIdentityQueries.get_for_user(user_id), expected_version} do
      {nil, :new} ->
        {:ok, %SendingIdentitySchema{user_id: user_id}}

      {%SendingIdentitySchema{id: id, revision: revision} = settings, {id, revision}} ->
        {:ok, settings}

      _missing_or_changed ->
        {:error, :stale}
    end
  end

  defp load_existing_revision(_user_id, :new), do: {:error, :not_found}
  defp load_existing_revision(user_id, version), do: load_revision(user_id, version)

  defp tested?(%SendingIdentitySchema{
         revision: revision,
         tested_revision: revision,
         tested_at: %DateTime{}
       }),
       do: :ok

  defp tested?(_settings), do: {:error, :not_tested}

  # Validation must run against the real row so blank credentials retain their
  # existing meaning. Only the outward presentation copy loses secret fields.
  defp redact_form(%Changeset{} = changeset) do
    public_keys = Enum.map(@public_form_fields, &Atom.to_string/1)

    data = %{
      changeset.data
      | username: nil,
        password: nil,
        username_encrypted: nil,
        password_encrypted: nil,
        access_token_encrypted: nil,
        refresh_token_encrypted: nil,
        last_error: DeliveryStatus.sanitize(changeset.data.last_error)
    }

    %{
      changeset
      | data: data,
        changes: Map.take(changeset.changes, @public_form_fields),
        params: if(changeset.params, do: Map.take(changeset.params, public_keys))
    }
  end
end
