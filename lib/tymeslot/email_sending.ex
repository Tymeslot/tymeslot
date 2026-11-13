defmodule Tymeslot.EmailSending do
  @moduledoc """
  User-owned SMTP identities. A successful send to the verified account owner
  is required before saving and enabling a configuration. Booking notifications
  snapshot the public sender once and load credentials separately at delivery.

  Saving asks for no re-authentication, so every committed change except a
  display-name edit emails the owner (`EmailScheduler.schedule_custom_sender_changed/2`),
  scheduled in the transaction that writes it.
  """

  use Gettext, backend: TymeslotWeb.Gettext

  @behaviour Tymeslot.Security.EncryptedStorage

  require Logger

  alias Ecto.Changeset
  alias Swoosh.Email
  alias Tymeslot.Auth
  alias Tymeslot.Auth.UserQueries
  alias Tymeslot.Auth.UserSchema
  alias Tymeslot.Clock
  alias Tymeslot.Emails.EmailScheduler

  alias Tymeslot.EmailSending.{
    Connections,
    DeliveryStatus,
    Sender,
    SendingIdentityQueries,
    SendingIdentitySchema,
    Settings,
    Transport
  }

  alias Tymeslot.Features
  alias Tymeslot.Repo
  alias Tymeslot.Security.RateLimiter

  @type result :: {:ok, Settings.t()} | {:error, term()}
  @max_id 9_223_372_036_854_775_807
  @max_revision 2_147_483_646
  @purge_batch_size 500
  # One batch's update and notice inserts take well under a second; the bound
  # only stops a lock wait from hanging the incident command.
  @purge_batch_timeout_ms 60_000
  @public_form_fields [:host, :port, :security, :from_address, :from_name]
  # Edits the owner is not emailed about: the display name cannot redirect
  # mail or credentials anywhere. Every other field notifies, including any
  # added to the schema later, so a new field cannot change silently.
  @silent_fields [:from_name]

  @doc """
  Whether the instance lets users send from their own email server at all:
  the `:custom_sender_enabled` admin setting, pinned by `CUSTOM_SENDER_ENABLED`
  when the operator sets it. The check for boundaries that have no user.
  """
  @spec deployment_enabled?() :: boolean()
  def deployment_enabled?,
    do: Application.get_env(:tymeslot, :custom_sender_enabled, false) == true

  @doc """
  Whether `user_id` may send from their own email server: the instance allows
  it and the feature checker grants them `:custom_sender`. When it is false,
  their saved identity is kept but unused, and nothing about it is shown.
  """
  @spec available?(term()) :: boolean()
  def available?(user_id) when is_integer(user_id) and user_id > 0 do
    deployment_enabled?() and Features.check_access(user_id, :custom_sender) == :ok
  end

  def available?(_user_id), do: false

  @doc """
  Resolves a scheduling resource's authoritative owner to a credential-free sender.

  An attached sender is reused only for the same owner, preserving one identity
  across an execution's recipient copies. Legacy callers without an owner can
  use the platform only while the feature is off. Callers must establish the
  owner as `:organizer_user_id` from their loaded resource or trusted snapshot,
  never the recipient. Poll and payment handlers map their host ID to this key.
  """
  @spec resolve_booking_sender(map()) :: {:ok, Sender.t()} | {:error, atom()}
  def resolve_booking_sender(resource) when is_map(resource) do
    owner_id = Map.get(resource, :organizer_user_id)

    case Map.get(resource, :email_sender) do
      %Sender{owner_id: ^owner_id, kind: kind} = sender when kind in [:platform, :user_smtp] ->
        {:ok, sender}

      nil ->
        resolve_owner_sender(owner_id)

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
        %Sender{kind: :user_smtp, owner_id: owner_id, settings_id: id, revision: revision} =
          sender
      )
      when is_integer(owner_id) and owner_id > 0 and owner_id <= @max_id and
             is_integer(id) and id > 0 and id <= @max_id and
             is_integer(revision) and revision > 0 and revision <= @max_revision do
    with :ok <- require_available(owner_id),
         %SendingIdentitySchema{} = settings <-
           SendingIdentityQueries.get_for_user(sender.owner_id),
         true <- current_sender?(settings, sender),
         :ok <- tested?(settings) do
      transport_credentials(settings)
    else
      nil -> {:error, :settings_changed}
      false -> {:error, :settings_changed}
      {:error, _reason} = error -> error
    end
  end

  def delivery_credentials(_sender), do: {:error, :invalid_sender}

  defp resolve_owner_sender(owner_id) do
    cond do
      not deployment_enabled?() ->
        {:ok, Sender.platform(owner_id)}

      not (is_integer(owner_id) and owner_id > 0 and owner_id <= @max_id) ->
        {:error, :owner_not_found}

      true ->
        case Auth.get_user(owner_id) do
          {:ok, _owner} -> owner_sender(owner_id)
          {:error, :not_found} -> {:error, :owner_not_found}
        end
    end
  end

  # Withdrawn access sends from the platform and leaves the saved identity
  # untouched, so it is used again, as it was, once access returns.
  defp owner_sender(owner_id) do
    with true <- available?(owner_id),
         %SendingIdentitySchema{enabled: true} = settings <-
           SendingIdentityQueries.get_for_user(owner_id),
         :ok <- tested?(settings) do
      {:ok, Sender.from_settings(settings)}
    else
      {:error, _reason} = error -> error
      _unavailable_missing_or_disabled -> {:ok, Sender.platform(owner_id)}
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
    with {:ok, user_id} <- owner_id(user),
         {:ok, current} <- Auth.get_user(user_id) do
      acknowledged_owner?(current)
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
    with {:ok, user_id} <- owner_id(user),
         :ok <- require_available(user_id),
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
    with {:ok, user_id} <- owner_id(user),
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
    with {:ok, user_id} <- owner_id(user) do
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

  `expected_version` is `:new` for a first configuration and `{id, revision}`
  for an existing one, so deleted settings cannot be replaced by a stale form. Stored credentials
  are reused when their edit fields are blank. Client-supplied lifecycle and
  ownership fields are never cast.

  Test and booking sends share a node-local owner connection reservation;
  contention returns `{:error, :rate_limited}` before opening another socket.
  """
  @spec test_and_save_settings(UserSchema.t(), map(), :new | Settings.version()) :: result()
  def test_and_save_settings(user, attrs, expected_version) when is_map(attrs) do
    with {:ok, user_id} <- verified_owner_id(user),
         :ok <- require_available(user_id),
         {:ok, user} <- current_verified_owner(user_id),
         :ok <- require_acknowledged(user),
         :ok <- valid_version(expected_version),
         {:ok, settings} <- load_revision(user_id, expected_version),
         changeset = SendingIdentitySchema.changeset(settings, attrs),
         {:ok, candidate} <- Changeset.apply_action(changeset, :validate),
         {:ok, _receipt} <- test_candidate(user, candidate),
         {:ok, saved} <-
           with_change_notice(user_id, saved_change(settings, changeset), fn ->
             persist_tested(settings, changeset)
           end) do
      {:ok, Settings.from_schema(saved)}
    else
      {:error, %Changeset{} = invalid} -> {:error, redact_form(invalid)}
      error -> error
    end
  end

  def test_and_save_settings(_user, _attrs, _revision), do: {:error, :invalid_settings}

  @doc """
  Enables only the owner's current tested revision. Testing needs the owner's
  acknowledgement (`acknowledge/1`), so enabling asks for none of its own.
  """
  @spec enable_settings(UserSchema.t(), Settings.version()) :: result()
  def enable_settings(user, expected_version) do
    with {:ok, user_id} <- verified_owner_id(user),
         :ok <- require_available(user_id),
         {:ok, _current_user} <- current_verified_owner(user_id),
         :ok <- valid_version(expected_version),
         {:ok, settings} <- load_existing_revision(user_id, expected_version),
         :ok <- tested?(settings),
         {:ok, _credentials} <- transport_credentials(settings),
         {:ok, saved} <- set_enabled(settings, true) do
      {:ok, Settings.from_schema(saved)}
    else
      {:error, %Changeset{} = invalid} -> {:error, redact_form(invalid)}
      error -> error
    end
  end

  @doc "Disables the owner's current revision even while the feature is turned off."
  @spec disable_settings(UserSchema.t(), Settings.version()) :: result()
  def disable_settings(user, expected_version) do
    with {:ok, user_id} <- owner_id(user),
         :ok <- valid_version(expected_version),
         {:ok, settings} <- load_existing_revision(user_id, expected_version),
         {:ok, saved} <- set_enabled(settings, false) do
      {:ok, Settings.from_schema(saved)}
    else
      {:error, %Changeset{} = invalid} -> {:error, redact_form(invalid)}
      error -> error
    end
  end

  @doc "Deletes the owner's current configuration, including encrypted credentials."
  @spec delete_settings(UserSchema.t(), Settings.version()) :: :ok | {:error, term()}
  def delete_settings(user, expected_version) do
    with {:ok, user_id} <- owner_id(user),
         :ok <- valid_version(expected_version) do
      delete_version(user_id, expected_version)
    end
  end

  @doc """
  Removes every stored custom sender credential, for an operator responding
  to a suspected leak. A release runs it on the live node through
  `Tymeslot.Release.purge_custom_sender_credentials/1`, which also prints
  the counts.

  In batches of #{@purge_batch_size}, each identity still holding a credential
  (or enabled) is disabled, loses both credentials and its test evidence, and
  moves to a new revision, so an in-flight send holding the old sender fails
  `delivery_credentials/1` instead of using credentials it already loaded.
  Rows are kept: the owner's host and From values stay for setting up again.
  Each batch commits with its owners' `"purged"` notices, so no owner is
  purged without being told. Already-purged identities are skipped, so a
  re-run purges and emails only what was saved since.

  `notify: false` sends no emails, for a trial run on a copy of the data.
  A batch that fails raises and rolls back alone; earlier batches stay
  purged, and running it again picks up where it stopped.
  """
  @spec purge_all_credentials(keyword()) ::
          {:ok, %{purged: non_neg_integer(), notified: non_neg_integer()}}
  def purge_all_credentials(opts \\ []) do
    notify? = Keyword.get(opts, :notify, true)
    counts = purge_from(0, notify?, %{purged: 0, notified: 0})

    Logger.info("Custom sender credentials purged",
      purged: counts.purged,
      notified: counts.notified
    )

    {:ok, counts}
  end

  defp purge_from(after_id, notify?, counts) do
    {:ok, purged} =
      Repo.transaction(fn -> purge_batch(after_id, notify?) end, timeout: @purge_batch_timeout_ms)

    case List.last(purged) do
      nil ->
        counts

      {last_id, _user_id} ->
        notified = if notify?, do: length(purged), else: 0

        purge_from(last_id, notify?, %{
          purged: counts.purged + length(purged),
          notified: counts.notified + notified
        })
    end
  end

  defp purge_batch(after_id, notify?) do
    purged =
      SendingIdentityQueries.purge_credentials_batch(
        after_id,
        @purge_batch_size,
        @max_revision + 1
      )

    if notify? and purged != [],
      do: EmailScheduler.schedule_custom_sender_purged(Enum.map(purged, &elem(&1, 1)))

    purged
  end

  @doc """
  Best-effort account status for an exact selected sending revision.

  Call with the sanitized transport result before applying ambiguous-timeout
  policy. Status reporting never changes the delivery result, increments the
  configuration revision, or exposes an exception/provider reply. Missing,
  disabled, foreign and edited configurations cannot be updated by old sends.
  """
  @spec record_delivery_outcome(Sender.t(), term()) :: :ok
  def record_delivery_outcome(
        %Sender{kind: :user_smtp, owner_id: owner_id, settings_id: id, revision: revision} =
          sender,
        result
      )
      when is_integer(owner_id) and owner_id > 0 and owner_id <= @max_id and
             is_integer(id) and id > 0 and id <= @max_id and
             is_integer(revision) and revision > 0 and revision <= @max_revision do
    case DeliveryStatus.outcome(result) do
      :healthy -> SendingIdentityQueries.clear_failure(sender)
      {:failure, code} -> DeliveryStatus.record_failure(sender, code, Clock.utc_now())
      :ignore -> :ok
    end
  rescue
    _error ->
      Logger.warning("User SMTP delivery status unavailable")
      :ok
  catch
    _kind, _reason ->
      Logger.warning("User SMTP delivery status terminated")
      :ok
  end

  def record_delivery_outcome(_sender, _result), do: :ok

  @impl Tymeslot.Security.EncryptedStorage
  @doc "The SMTP ciphertext columns included in key rotation and key reports."
  @spec encrypted_storage() :: Tymeslot.Security.EncryptedStorage.table()
  def encrypted_storage do
    {SendingIdentitySchema.__schema__(:source), SendingIdentitySchema.encrypted_storage_columns()}
  end

  defp owner_id(%UserSchema{id: id}) when is_integer(id) and id > 0 and id <= @max_id,
    do: {:ok, id}

  defp owner_id(_user), do: {:error, :invalid_user}

  defp verified_owner_id(%UserSchema{verified_at: %DateTime{}, email: email} = user)
       when is_binary(email) and email != "",
       do: owner_id(user)

  defp verified_owner_id(_user), do: {:error, :unverified_user}

  # A LiveView may outlive an account email/verification change in another tab.
  # Resolve the test recipient from the current account, never the stale socket.
  defp current_verified_owner(user_id) do
    with {:ok, current} <- Auth.get_user(user_id),
         {:ok, ^user_id} <- verified_owner_id(current) do
      {:ok, current}
    else
      {:error, :not_found} -> {:error, :invalid_user}
      error -> error
    end
  end

  defp require_available(user_id) do
    if available?(user_id), do: :ok, else: {:error, :feature_disabled}
  end

  # `user` is the freshly loaded account, so the stored acknowledgement decides.
  defp require_acknowledged(user) do
    if acknowledged_owner?(user), do: :ok, else: {:error, :not_acknowledged}
  end

  defp acknowledged_owner?(%UserSchema{custom_sender_acknowledged_at: %DateTime{}}), do: true
  defp acknowledged_owner?(%UserSchema{}), do: false

  defp valid_version(:new), do: :ok

  defp valid_version({id, revision})
       when is_integer(id) and id > 0 and id <= @max_id and
              is_integer(revision) and revision > 0 and revision <= @max_revision,
       do: :ok

  defp valid_version(_version), do: {:error, :invalid_version}

  defp delete_version(user_id, {id, revision}) do
    with_change_notice(user_id, "deleted", fn ->
      SendingIdentityQueries.delete(user_id, id, revision)
    end)
  end

  defp delete_version(_user_id, :new), do: {:error, :not_found}

  defp charge_test(user_id) do
    case RateLimiter.consume(:user_smtp_test, user_id, 1) do
      :ok -> :ok
      {:error, {:rate_limited, _remaining}} -> {:error, :rate_limited}
    end
  end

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

  # Resolve credentials before charging the test budget, then reserve capacity
  # before opening a socket. The user is the fresh verified account, so only
  # its current email can be selected as the test recipient.
  @spec test_candidate(UserSchema.t(), SendingIdentitySchema.t()) ::
          {:ok, term()} | {:error, term()}
  defp test_candidate(%UserSchema{id: user_id} = user, %SendingIdentitySchema{} = candidate) do
    with {:ok, transport} <- transport_credentials(candidate),
         :ok <- charge_test(user_id) do
      Connections.with_owner(user_id, fn ->
        Transport.deliver(test_email(user, candidate), transport)
      end)
    end
  end

  defp transport_credentials(candidate) do
    with {:ok, username} <- credential(candidate, :username),
         {:ok, password} <- credential(candidate, :password) do
      {:ok,
       %{
         host: candidate.host,
         port: candidate.port,
         security: candidate.security,
         username: username,
         password: password
       }}
    end
  end

  # A submitted credential wins. A blank one falls back to the stored value,
  # which the changeset has already cleared when the server changed.
  defp credential(candidate, field) do
    case Map.fetch!(candidate, field) do
      value when is_binary(value) and value != "" -> {:ok, value}
      _blank -> stored_credential(candidate, field)
    end
  end

  defp stored_credential(candidate, field) do
    case SendingIdentitySchema.decrypt_credential(candidate, field) do
      {:ok, plaintext} when is_binary(plaintext) and plaintext != "" -> {:ok, plaintext}
      _unavailable -> {:error, :credentials_unavailable}
    end
  end

  defp test_email(user, candidate) do
    Email.new()
    |> Email.from({candidate.from_name, candidate.from_address})
    |> Email.to(user.email)
    |> Email.subject(dgettext("emails_account", "SMTP sending test"))
    |> Email.text_body(dgettext("emails_account", "Your SMTP server accepted this test message."))
  end

  defp persist_tested(settings, changeset) do
    revision = if is_nil(settings.id), do: 1, else: settings.revision + 1

    changeset =
      changeset
      |> SendingIdentitySchema.encrypt_credentials()
      |> Changeset.change(
        tested_revision: revision,
        tested_at: Clock.utc_now()
      )
      # A booking send can report failure while this network test is running.
      # Force both clears even when they were nil in the pre-test snapshot.
      |> Changeset.force_change(:last_error, nil)
      |> Changeset.force_change(:last_failed_at, nil)
      |> Changeset.force_change(:failing_notice_owed, false)

    if is_nil(settings.id),
      do: SendingIdentityQueries.insert(changeset),
      else: SendingIdentityQueries.update(changeset)
  end

  defp tested?(%SendingIdentitySchema{
         revision: revision,
         tested_revision: revision,
         tested_at: %DateTime{}
       }),
       do: :ok

  defp tested?(_settings), do: {:error, :not_tested}

  defp set_enabled(settings, enabled) do
    with_change_notice(settings.user_id, lifecycle_change(settings, enabled), fn ->
      settings |> Changeset.change(enabled: enabled) |> update_lifecycle()
    end)
  end

  # Re-enabling an enabled identity, or disabling a disabled one, changes nothing.
  defp lifecycle_change(%SendingIdentitySchema{enabled: enabled}, enabled), do: nil
  defp lifecycle_change(_settings, true), do: "enabled"
  defp lifecycle_change(_settings, false), do: "disabled"

  # Which change a tested save makes, for the owner's notice: nil for a
  # display-name-only edit, or a save that changes nothing.
  defp saved_change(%SendingIdentitySchema{id: nil}, _changeset), do: "added"

  defp saved_change(_settings, changeset) do
    notified = SendingIdentitySchema.fields() -- @silent_fields
    if Enum.any?(notified, &Changeset.changed?(changeset, &1)), do: "updated"
  end

  # Runs `write` and schedules the owner's change notice in one transaction,
  # so a change never commits without its email. `nil` is no notice. Returns
  # what `write` returned: `{:ok, result}`, a bare `:ok`, or its error.
  defp with_change_notice(_user_id, nil, write), do: write.()

  defp with_change_notice(user_id, change, write) do
    transaction =
      Repo.transaction(fn ->
        with {:ok, written} <- written(write.()),
             :ok <- EmailScheduler.schedule_custom_sender_changed(user_id, change) do
          written
        else
          {:error, reason} -> Repo.rollback(reason)
        end
      end)

    if transaction == {:ok, :ok}, do: :ok, else: transaction
  end

  defp written(:ok), do: {:ok, :ok}
  defp written(result), do: result

  # Activation changes invalidate older forms but do not change the tested
  # SMTP payload. Carry its test evidence to the new lifecycle revision.
  defp update_lifecycle(changeset) do
    if changeset.data.tested_revision == changeset.data.revision do
      changeset
      |> Changeset.change(tested_revision: changeset.data.revision + 1)
      |> SendingIdentityQueries.update()
    else
      SendingIdentityQueries.update(changeset)
    end
  end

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
