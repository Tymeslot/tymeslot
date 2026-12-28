defmodule Tymeslot.Invitations do
  @moduledoc """
  Single-use invitation links for invitation-only meeting types.

  A link books one appointment. It is used up only once a booking holds it
  (see `Tymeslot.Invitations.InvitationStatus`), can expire or be revoked, and
  its status is always derived from its meetings. Revoking stops new bookings
  only; it never cancels one.

  A link resolves only while its type is active and invitation-only. Switching
  `invitation_only` off makes every outstanding link resolve `:not_found`;
  switching it back on makes each link that was never used, revoked or let
  expire bookable again. This is intended: none of those links was revoked,
  and the host can revoke any of them.
  """

  @behaviour Tymeslot.Security.EncryptedStorage

  alias Ecto.Changeset
  alias Tymeslot.AccountLimits.AccountTotals
  alias Tymeslot.Clock
  alias Tymeslot.Invitations.{InvitationQueries, InvitationSchema, InvitationStatus}
  alias Tymeslot.Meetings.{MeetingQueries, MeetingSchema, MeetingState}
  alias Tymeslot.MeetingTypes
  alias Tymeslot.MeetingTypes.MeetingTypeSchema
  alias Tymeslot.MeetingTypes.PaymentAccess
  alias Tymeslot.Security.EncryptedString
  alias Tymeslot.Security.RateLimiter
  alias Tymeslot.Security.Token

  # The links' tokens, kept encrypted so the host can be shown a link again.
  @impl Tymeslot.Security.EncryptedStorage
  def encrypted_storage,
    do: {InvitationSchema.__schema__(:source), EncryptedString.columns(InvitationSchema)}

  @type entry :: %{
          invitation: InvitationSchema.t(),
          status: InvitationStatus.status(),
          meeting: MeetingSchema.t() | nil
        }

  @doc """
  Creates an invitation for one of the host's invitation-only types. The
  returned struct carries the plaintext token, which is not recoverable from
  the database except through the encrypted column.

  A host already holding their total of unused links, across all their types,
  is refused with `{:error, {:total_reached, :invitations}}`
  (`Tymeslot.AccountLimits.AccountTotals`).
  """
  @spec create(pos_integer(), MeetingTypeSchema.t(), map()) ::
          {:ok, InvitationSchema.t()}
          | {:error, :rate_limited, String.t()}
          | {:error, AccountTotals.refusal()}
          | {:error, :not_invitation_only}
          | {:error, :not_found}
          | {:error, Ecto.Changeset.t()}
  def create(user_id, %MeetingTypeSchema{id: meeting_type_id}, attrs) do
    # The type is read afresh: the struct the caller holds may be stale.
    case MeetingTypes.get_meeting_type(meeting_type_id, user_id) do
      nil -> {:error, :not_found}
      %MeetingTypeSchema{invitation_only: false} -> {:error, :not_invitation_only}
      %MeetingTypeSchema{} = meeting_type -> insert_invitation(user_id, meeting_type, attrs)
    end
  end

  # Validates before rate-limiting, so a rejected form, or one refused at the
  # host's total, spends none of the host's allowance.
  defp insert_invitation(user_id, meeting_type, attrs) do
    changeset =
      InvitationSchema.creation_changeset(
        %InvitationSchema{meeting_type_id: meeting_type.id, user_id: user_id},
        attrs
      )

    with :ok <- validated(changeset),
         :ok <- AccountTotals.check(:invitations, user_id),
         :ok <- RateLimiter.check(:invitation_create, user_id) do
      InvitationQueries.insert(changeset)
    end
  end

  defp validated(%Changeset{valid?: true}), do: :ok
  defp validated(%Changeset{} = changeset), do: {:error, %{changeset | action: :insert}}

  @doc """
  The host's invitations for a type, newest first, each with its derived
  status. `limit:` caps how many are loaded (the newest).

  Only meetings the host may see (`MeetingState.visible_to_organiser?/1`)
  count here, so an invitation whose booking awaits its attendee's email
  verification or its payment reads as available. The booking side still
  reads every meeting, so the hold refuses a second booker meanwhile.
  """
  @spec list(pos_integer(), MeetingTypeSchema.t(), limit: pos_integer()) :: [entry()]
  def list(user_id, %MeetingTypeSchema{id: meeting_type_id}, opts \\ []) do
    now = Clock.utc_now()

    user_id
    |> InvitationQueries.list_for_meeting_type(meeting_type_id, opts)
    |> Enum.map(fn %InvitationSchema{meetings: all_meetings} = invitation ->
      meetings = visible_to_host(all_meetings)
      consuming = InvitationStatus.consuming_meeting(invitation, meetings)

      %{
        invitation: invitation,
        status: InvitationStatus.status(invitation, consuming, now),
        meeting: consuming || List.first(meetings)
      }
    end)
  end

  @doc "Stops new bookings through the invitation. Repeating it changes nothing."
  @spec revoke(pos_integer(), pos_integer()) :: {:ok, InvitationSchema.t()} | {:error, :not_found}
  def revoke(user_id, id) do
    with_invitation(user_id, id, fn
      %InvitationSchema{revoked_at: nil} = invitation ->
        invitation
        |> InvitationSchema.revoke_changeset(Clock.utc_now())
        |> InvitationQueries.update()

      %InvitationSchema{} = invitation ->
        {:ok, invitation}
    end)
  end

  @doc """
  Whether the invitation has been revoked (and not reopened since). An
  invitation that no longer exists reads as not revoked.

  For a booking held while its attendee confirms their email: the host never
  sees it, so may revoke the link it came through meanwhile.

  Intentionally not scoped to a host: the system asks with only the id.
  """
  @spec revoked?(pos_integer()) :: boolean()
  def revoked?(id),
    do: match?(%InvitationSchema{revoked_at: %DateTime{}}, InvitationQueries.get(id))

  @doc """
  Makes a used invitation (whose meeting no longer holds a slot) or a revoked
  one bookable again. Meetings booked before the reopen stop counting.

  A revoked invitation whose expiry has passed is refused with
  `{:error, :expired}`, since reopening it would only leave it expired; nothing
  is written. A reopened link is unused again, so a host already holding their
  total of unused links is refused as `create/3` refuses them.

  Judged on the meetings the host can see, as `list/3` is, so every Reopen the
  list offers works. A link the host revoked while a booking through it
  awaited its attendee's email verification therefore reopens; the held
  booking keeps occupying the link (a second booker is still refused) and, if
  its attendee then verifies, goes ahead on a link the host has made bookable
  again. Had the host left it revoked, verification would refuse it instead.
  """
  @spec reopen(pos_integer(), pos_integer()) ::
          {:ok, InvitationSchema.t()}
          | {:error, :not_found | :not_reopenable | :expired}
          | {:error, AccountTotals.refusal()}
  def reopen(user_id, id) do
    now = Clock.utc_now()

    with_invitation(user_id, id, fn invitation ->
      with :ok <- check_reopenable(invitation, host_consuming_meeting(invitation), now),
           :ok <- AccountTotals.check(:invitations, user_id) do
        invitation |> InvitationSchema.reopen_changeset(now) |> InvitationQueries.update()
      end
    end)
  end

  defp check_reopenable(invitation, consuming, now) do
    cond do
      InvitationStatus.reopenable?(invitation, consuming) -> :ok
      InvitationStatus.status(invitation, consuming, now) != :revoked -> {:error, :not_reopenable}
      InvitationStatus.expired?(invitation, now) -> {:error, :expired}
      true -> :ok
    end
  end

  @doc """
  Finds the invitation behind a link's token, if the link can be used to book.
  The error says why not, for a page to explain. `:unsellable` is a link that
  is still available for a paid type whose host can't take payments right now
  (`Tymeslot.MeetingTypes.PaymentAccess`): it books again once they can.

  Intentionally not scoped to a host: guests call it with only a token.
  """
  @spec resolve(String.t() | nil) ::
          {:ok, InvitationSchema.t()}
          | {:error, :not_found | :used | :expired | :revoked | :unsellable}
  def resolve(token) when is_binary(token) do
    with %InvitationSchema{} = invitation <-
           token |> Token.hash_token() |> InvitationQueries.get_by_token_hash(),
         true <- bookable_type?(invitation) do
      case status_of(invitation) do
        :available -> check_sellable(invitation)
        reason -> {:error, reason}
      end
    else
      _unknown -> {:error, :not_found}
    end
  end

  def resolve(_token), do: {:error, :not_found}

  defp check_sellable(%InvitationSchema{meeting_type: type} = invitation) do
    case PaymentAccess.host_access([type], invitation.user_id) do
      :ok -> {:ok, invitation}
      {:error, _reason} -> {:error, :unsellable}
    end
  end

  @doc """
  The host whose link `token` is, for a page to send a guest to when
  `resolve/1` refuses the link for any other reason than `:not_found`. nil wherever
  `resolve/1` gives `:not_found`, so a guess at a token learns no host.
  """
  @spec host_user_id(String.t() | nil) :: pos_integer() | nil
  def host_user_id(token) when is_binary(token) do
    case token |> Token.hash_token() |> InvitationQueries.get_by_token_hash() do
      %InvitationSchema{user_id: user_id} = invitation ->
        if bookable_type?(invitation), do: user_id

      nil ->
        nil
    end
  end

  def host_user_id(_token), do: nil

  @doc """
  Pre-check at booking time: the invitation belongs to the meeting type and is
  still available, and its type is active and still invitation-only. The
  database index, not this, guarantees single use.

  Intentionally not scoped to a host: guests call it with only an id.
  """
  @spec check_claimable(pos_integer(), pos_integer()) :: :ok | {:error, :invitation_unavailable}
  def check_claimable(invitation_id, meeting_type_id) do
    case InvitationQueries.get(invitation_id) do
      %InvitationSchema{meeting_type_id: ^meeting_type_id} = invitation ->
        if bookable_type?(invitation) and status_of(invitation) == :available,
          do: :ok,
          else: {:error, :invitation_unavailable}

      _other ->
        {:error, :invitation_unavailable}
    end
  end

  @doc """
  What a guest whose paid booking through an invitation did not go ahead (a
  checkout cancelled or failed) needs to book through the same invitation
  again: `{:ok, token}`, the link's token, for a link back to the booking
  page and never for a log; `:held` while `meeting` itself still awaits its
  payment or its attendee's email verification, so holds the invitation
  until its checkout or its hold lapses; `:none` for a
  meeting booked without an invitation, or whose invitation is gone. Whether
  the link then books is the entry gate's decision, which says why when it
  does not.

  Intentionally not scoped to a host: the guest has only their meeting.
  """
  @spec retry_token(MeetingSchema.t()) :: {:ok, String.t()} | :held | :none
  def retry_token(%MeetingSchema{invitation_id: nil}), do: :none

  def retry_token(%MeetingSchema{invitation_id: id} = meeting) do
    if MeetingState.awaiting_payment?(meeting) or MeetingState.awaiting_verification?(meeting) do
      :held
    else
      case InvitationQueries.get(id) do
        %InvitationSchema{token: token} when is_binary(token) -> {:ok, token}
        _gone -> :none
      end
    end
  end

  defp bookable_type?(%InvitationSchema{meeting_type: meeting_type}),
    do: meeting_type.is_active and meeting_type.invitation_only

  defp consuming_meeting(%InvitationSchema{id: id} = invitation),
    do: InvitationStatus.consuming_meeting(invitation, MeetingQueries.list_for_invitation(id))

  # The consuming meeting as the host sees it: bookings hidden from the host
  # (`MeetingState.visible_to_organiser?/1`) do not count.
  defp host_consuming_meeting(%InvitationSchema{id: id} = invitation) do
    meetings = id |> MeetingQueries.list_for_invitation() |> visible_to_host()
    InvitationStatus.consuming_meeting(invitation, meetings)
  end

  defp visible_to_host(meetings), do: Enum.filter(meetings, &MeetingState.visible_to_organiser?/1)

  defp status_of(invitation),
    do: InvitationStatus.status(invitation, consuming_meeting(invitation), Clock.utc_now())

  defp with_invitation(user_id, id, fun) do
    case InvitationQueries.get_for_user(user_id, id) do
      nil -> {:error, :not_found}
      invitation -> fun.(invitation)
    end
  end
end
