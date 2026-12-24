defmodule Tymeslot.AccountLimits.SendingBudget do
  @moduledoc """
  The limit on invitations an account makes the platform send to addresses
  it types, counted per address rather than per action.

  An account can have the platform email people of its choosing, from the
  platform's own sending address, in four ways: a calendar event with
  guests, a guest added to an event, a quick-add meeting, and guests added
  to a booking. A booking a visitor makes on the account's pages is the
  visitor's action, but the guests the visitor brings are invited in the
  account's name, so they count too. Each of these calls `charge/2` (or
  `charge/3`, for an event that already exists) with the addresses it is
  about to invite, before anything is written or sent, so a refusal leaves
  nothing half-done and the person is told why.

  Two limits apply, both named in `Tymeslot.Security.RateLimiter.Limits`
  and sized by `config :tymeslot, :sending_budget` for each account
  standing (`Tymeslot.AccountLimits.AccountStanding`):

  - the account's budget, an hourly and a daily number of addresses: the
    `:sending_budget_*` limits;
  - each address's own, so that one mailbox receives only so many such
    invitations whoever sends them (the `:first_contact_recipient_*`
    limits). The address's count is shared, and the sender's standing says
    how far it may go, so a new account cannot use an address as hard as
    an established one can.

  ## Notices about a calendar event

  An update or cancellation about a calendar event goes to the people on
  that event. Those the account invited to it were charged then, so the
  addresses charged are recorded against the account and the event
  (`sending_budget_recipients`, hashed), and `charge_new_recipients/3`
  charges only those not recorded for it: the guests of an event made in
  another calendar and synced in, whom the platform would otherwise email in
  the account's name for free. The record is per event, so an address
  invited once does not make notices to it free from any other event the
  account lists it on. An event is named by the uid its calendar caches it
  under, so each occurrence of a series the calendar lists on its own is an
  event of its own here.

  It is charged as the change is asked for, so a refused cancellation
  leaves the event, and its guests, as they were. A notice sent later than
  it was asked for, by a job, goes only to the addresses recorded for the
  event (`charged/3`), since anyone who joined it meanwhile was never
  charged.

  Nothing is refused where email is delivered: by then the action has
  succeeded and been reported, and a refusal there would silently drop it.
  A booking that waits for payment or for its booker to verify their
  address is only checked for room as it is made (`check/3`), and spends
  the budget once it is confirmed (`spend/2`), which never refuses.
  """

  use Gettext, backend: TymeslotWeb.Gettext

  require Logger

  alias Tymeslot.AccountLimits.AccountStanding
  alias Tymeslot.AccountLimits.SendingBudget.ChargedRecipientQueries
  alias Tymeslot.AccountLimits.SendingBudget.ChargedRecipientSchema
  alias Tymeslot.Clock
  alias Tymeslot.Security.RateLimiter
  alias Tymeslot.Security.RateLimiter.Limits

  # The account's budget and the per-address limit, by standing.
  @limits %{
    new: {:sending_budget_new, :first_contact_recipient_new},
    established: {:sending_budget_established, :first_contact_recipient_established},
    trusted: {:sending_budget_trusted, :first_contact_recipient_trusted}
  }

  @type refusal :: {:error, :sending_limit, String.t()}

  @typedoc """
  The calendar event notices are about, as the uid its cached row carries;
  nil for an event not known by one, about which nothing is recorded.
  """
  @type event_uid :: String.t() | nil

  @typedoc """
  Invitations not charged yet but owed should what they wait for happen:
  how many in the account's name, and how many to each address, whoever
  sends them. An address owed none may be left out.
  """
  @type held :: %{
          account: non_neg_integer(),
          addresses: %{String.t() => non_neg_integer()}
        }

  @nothing_held %{account: 0, addresses: %{}}

  @doc """
  Charges the invitations to `emails` to the account `user_id`, all or
  none, and to each address's own limit.

  Addresses are compared trimmed and lower-cased, and each is counted once.
  Answers `{:error, :sending_limit, message}`, charging nothing, when an
  address has had as many invitations as it may take for now (the message
  names it) or when the account's budget cannot take them all; the
  message, in the current locale, is for the account's owner, and says so
  when the invitations could not fit even in an unspent budget.

  Two concurrent charges may both read an address as having room, and its
  limit can then be passed by one; the account's budget is never passed.

  Nothing is recorded: the invitations are to a meeting, or to a calendar
  event that does not exist yet, whose creation records them once it does
  (`record/3`).
  """
  @spec charge(pos_integer(), [String.t()]) :: :ok | refusal()
  def charge(user_id, emails) when is_integer(user_id) and user_id > 0 and is_list(emails) do
    case normalise(emails) do
      [] -> :ok
      recipients -> charge_recipients(user_id, recipients)
    end
  end

  @doc """
  Gives back what `charge/2` took for the invitations to `emails`, to the
  account's budget and to each address's own limit, for an action that
  failed once they were charged and so invited none of them.
  """
  @spec release(pos_integer(), [String.t()]) :: :ok
  def release(user_id, emails) when is_integer(user_id) and user_id > 0 and is_list(emails) do
    case normalise(emails) do
      [] ->
        :ok

      recipients ->
        {budget, per_address} = limits_for(user_id)
        :ok = RateLimiter.release(budget, user_id, length(recipients))
        Enum.each(recipients, &RateLimiter.release(per_address, &1, 1))
    end
  end

  @doc """
  Charges, as `charge/2` does, the invitations to `emails` to the calendar
  event `event_uid`, and records them against it, so that later notices to
  them about it are not charged again.
  """
  @spec charge(pos_integer(), [String.t()], event_uid()) :: :ok | refusal()
  def charge(user_id, emails, event_uid)
      when is_integer(user_id) and user_id > 0 and is_list(emails) do
    recipients = normalise(emails)

    with :ok <- charge(user_id, recipients),
         do: ChargedRecipientQueries.record(user_id, event_uid, hashes(recipients))
  end

  @doc """
  Charges, as `charge/2` does, those of `emails` never charged to the
  account `user_id` for the calendar event `event_uid`, before a notice
  about it goes out to them: an update, a cancellation, a removal. The
  addresses already charged for it cost nothing again, and those charged
  now are recorded for it.
  """
  @spec charge_new_recipients(pos_integer(), [String.t()], event_uid()) :: :ok | refusal()
  def charge_new_recipients(user_id, emails, event_uid)
      when is_integer(user_id) and user_id > 0 and is_list(emails) do
    recipients = normalise(emails)
    recorded = recorded(user_id, event_uid, recipients)

    case Enum.reject(recipients, &MapSet.member?(recorded, hash(&1))) do
      [] -> :ok
      new -> charge(user_id, new, event_uid)
    end
  end

  @doc """
  Records `emails` as invited by the account `user_id` to the calendar
  event `event_uid`, charging nothing: for invitations already charged by
  `charge/2` as the event was asked for, before it existed to be named.
  """
  @spec record(pos_integer(), [String.t()], event_uid()) :: :ok
  def record(user_id, emails, event_uid)
      when is_integer(user_id) and user_id > 0 and is_list(emails),
      do: ChargedRecipientQueries.record(user_id, event_uid, hashes(normalise(emails)))

  @doc """
  Those of `emails` charged to the account `user_id` for the calendar event
  `event_uid`, as given: who a notice about it sent later than it was asked
  for may reach.
  """
  @spec charged(pos_integer() | nil, [String.t()], event_uid()) :: [String.t()]
  def charged(user_id, emails, event_uid) when is_integer(user_id) and is_list(emails) do
    given = Enum.filter(emails, &is_binary/1)
    recorded = recorded(user_id, event_uid, Enum.map(given, &normalise_one/1))

    Enum.filter(given, &MapSet.member?(recorded, hash(normalise_one(&1))))
  end

  def charged(nil, _emails, _event_uid), do: []

  @doc """
  When the account `user_id`'s budget has room for one more invitation,
  seen at `now`: nil when it has room now.
  """
  @spec room_at(pos_integer(), DateTime.t()) :: DateTime.t() | nil
  def room_at(user_id, %DateTime{} = now) when is_integer(user_id) and user_id > 0 do
    {budget, _per_address} = limits_for(user_id)

    case RateLimiter.retry_after(budget, user_id) do
      0 -> nil
      wait_ms -> now |> DateTime.add(wait_ms, :millisecond) |> DateTime.truncate(:second)
    end
  end

  @doc """
  Forgets which addresses were charged for calendar events, for records
  older than `days`. A notice about such an event charges its guests again;
  by then it is long past being one the account is still sending notices
  about.
  """
  @spec prune_records(pos_integer()) :: {non_neg_integer(), nil}
  def prune_records(days) when is_integer(days) and days > 0,
    do: ChargedRecipientQueries.delete_recorded_before(DateTime.add(Clock.utc_now(), -days, :day))

  @doc """
  Whether the invitations to `emails` would be charged by `charge/2` now,
  charging nothing: `:ok`, or the refusal `charge/2` would answer. For an
  action whose invitations go out only once it is confirmed, which spends
  them then (`spend/2`). The invitations `held` for others like it take up
  room as if they were spent.
  """
  @spec check(pos_integer(), [String.t()], held()) :: :ok | refusal()
  def check(user_id, emails, held \\ @nothing_held)
      when is_integer(user_id) and user_id > 0 and is_list(emails) do
    case normalise(emails) do
      [] ->
        :ok

      recipients ->
        {budget, per_address} = limits_for(user_id)

        with :ok <- recipients_have_room(per_address, recipients, held.addresses),
             do: account_has_room(budget, user_id, length(recipients), held.account)
    end
  end

  @doc """
  Whether the account `user_id`'s own budget has room for the invitations
  to `emails` now, whatever the addresses' own limits say. Charges nothing.
  """
  @spec room_for?(pos_integer(), [String.t()]) :: boolean()
  def room_for?(user_id, emails) when is_integer(user_id) and user_id > 0 and is_list(emails) do
    {budget, _per_address} = limits_for(user_id)
    account_has_room(budget, user_id, length(normalise(emails)), 0) == :ok
  end

  @doc """
  Spends the invitations to `emails` from the account `user_id`'s budget
  and from each address's own limit, without refusing: for invitations
  going out because an action checked by `check/3` has been confirmed, and
  paid for or verified, so that they are owed whatever the budget says by
  now. What does not fit is not charged, and is logged. `check/3` charges
  nothing, so actions it was not told of as `held` may all be confirmed
  after the budget is spent, and together pass it by all their guests.
  """
  @spec spend(pos_integer(), [String.t()]) :: :ok
  def spend(user_id, emails) when is_integer(user_id) and user_id > 0 and is_list(emails) do
    case normalise(emails) do
      [] -> :ok
      recipients -> spend_recipients(user_id, recipients)
    end
  end

  defp spend_recipients(user_id, recipients) do
    {budget, per_address} = limits_for(user_id)
    count = length(recipients)
    fits = min(count, max(RateLimiter.remaining(budget, user_id), 0))

    if fits > 0, do: RateLimiter.consume(budget, user_id, fits)

    if fits < count do
      Logger.warning("Sending budget passed by invitations already owed",
        user_id: user_id,
        requested: count,
        charged: fits
      )
    end

    Enum.each(recipients, &RateLimiter.consume(per_address, &1, 1))
  end

  defp charge_recipients(user_id, recipients) do
    {budget, per_address} = limits_for(user_id)

    with :ok <- recipients_have_room(per_address, recipients, %{}),
         :ok <- charge_account(budget, user_id, length(recipients)) do
      Enum.each(recipients, &RateLimiter.consume(per_address, &1, 1))
    end
  end

  defp recipients_have_room(per_address, recipients, held) do
    full? = &(RateLimiter.remaining(per_address, &1) <= Map.get(held, &1, 0))

    case Enum.filter(recipients, full?) do
      [] -> :ok
      full -> {:error, :sending_limit, recipients_message(full)}
    end
  end

  defp charge_account(budget, user_id, count) do
    case RateLimiter.consume(budget, user_id, count) do
      :ok ->
        :ok

      {:error, {:rate_limited, remaining}} ->
        {:error, :sending_limit, refusal(budget, count, remaining)}
    end
  end

  defp account_has_room(budget, user_id, count, held) do
    case max(RateLimiter.remaining(budget, user_id) - held, 0) do
      remaining when remaining >= count -> :ok
      remaining -> {:error, :sending_limit, refusal(budget, count, remaining)}
    end
  end

  defp limits_for(user_id), do: Map.fetch!(@limits, AccountStanding.tier(user_id))

  # More than the tightest window allows can never fit, however long the
  # account waits within its standing, so that is said rather than how many
  # are left.
  defp refusal(budget, count, remaining) do
    case allowance(budget) do
      allowance when count > allowance -> allowance_message(budget, allowance)
      _fits_when_unspent -> budget_message(remaining)
    end
  end

  defp allowance(budget),
    do:
      budget |> Limits.fetch!() |> Keyword.fetch!(:tiers) |> Enum.map(&elem(&1, 1)) |> Enum.min()

  defp recorded(user_id, event_uid, addresses),
    do: ChargedRecipientQueries.recorded(user_id, event_uid, hashes(addresses))

  defp normalise(emails) do
    emails
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&normalise_one/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  defp normalise_one(email), do: email |> String.trim() |> String.downcase()

  defp hashes(addresses), do: addresses |> Enum.map(&hash/1) |> Enum.uniq()

  defp hash(address), do: ChargedRecipientSchema.address_hash(address)

  defp budget_message(0),
    do:
      dgettext(
        "errors",
        "You have reached your sending limit for invitations. Please try again later."
      )

  defp budget_message(remaining),
    do:
      dngettext(
        "errors",
        "That would pass your sending limit for invitations: you can invite %{count} more person for now.",
        "That would pass your sending limit for invitations: you can invite %{count} more people for now.",
        remaining
      )

  defp allowance_message(:sending_budget_new, allowance),
    do:
      dngettext(
        "errors",
        "That is more people than a new account can invite at once: up to %{count} person. Invite fewer people, or try again once your account is older.",
        "That is more people than a new account can invite at once: up to %{count} people. Invite fewer people, or try again once your account is older.",
        allowance
      )

  defp allowance_message(_budget, allowance),
    do:
      dngettext(
        "errors",
        "That is more people than your account can invite at once: up to %{count} person. Invite fewer people.",
        "That is more people than your account can invite at once: up to %{count} people. Invite fewer people.",
        allowance
      )

  defp recipients_message(emails),
    do:
      dngettext(
        "errors",
        "%{emails} has been sent too many invitations recently. Please try again later.",
        "%{emails} have been sent too many invitations recently. Please try again later.",
        length(emails),
        emails: Enum.join(emails, ", ")
      )
end
