defmodule Tymeslot.Security.SendingBudget do
  @moduledoc """
  The limit on invitations an account makes the platform send to addresses
  it types, counted per address rather than per action.

  An account can have the platform email people of its choosing, from the
  platform's own sending address, in four ways: a calendar event with
  guests, a guest added to an event, a quick-add meeting, and guests added
  to a booking. A booking a visitor makes on the account's pages is the
  visitor's action, but the guests the visitor brings are invited in the
  account's name, so they count too. Each of these calls `charge/2` with
  the addresses it is about to invite, before anything is written or sent,
  so a refusal leaves nothing half-done and the person is told why.

  Two limits apply, both named in `Tymeslot.Security.RateLimiter.Limits`
  and sized by `config :tymeslot, :sending_budget`:

  - the account's budget, an hourly and a daily number of addresses that
    depends on its standing (`Tymeslot.Security.AccountStanding`): the
    `:sending_budget_*` limits;
  - each address's own, so that one mailbox receives only so many such
    invitations whoever sends them (`:first_contact_recipient`).

  Every address charged is recorded against the account
  (`sending_budget_recipients`, hashed). An update or cancellation about an
  event goes to people already on it, who were charged when this account
  invited them, so `charge_new_recipients/2` charges only those it never
  invited: the guests of an event made in another calendar and synced in,
  whom the platform would otherwise email in the account's name for free.
  It is charged as the change is asked for, so a refused cancellation
  leaves the event, and its guests, as they were. A notice sent later than
  it was asked for, by a job, goes only to the addresses recorded
  (`charged/2`), since anyone who joined the event meanwhile was never
  charged.

  Nothing is charged where email is delivered: by then the action has
  succeeded and been reported, and a refusal there would silently drop it.
  """

  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.Security.AccountStanding
  alias Tymeslot.Security.RateLimiter
  alias Tymeslot.Security.SendingBudget.ChargedRecipientQueries

  @budgets %{
    new: :sending_budget_new,
    established: :sending_budget_established,
    trusted: :sending_budget_trusted
  }

  @type refusal :: {:error, :sending_limit, String.t()}

  @doc """
  Charges the invitations to `emails` to the account `user_id`, all or
  none, and to each address's own limit.

  Addresses are compared trimmed and lower-cased, and each is counted once.
  Answers `{:error, :sending_limit, message}`, charging nothing, when an
  address has had as many invitations as it may take for now (the message
  names it) or when the account's budget cannot take them all; the
  message, in the current locale, is for the account's owner.

  Two concurrent charges may both read an address as having room, and its
  limit can then be passed by one; the account's budget is never passed.

  The addresses charged are recorded for the account, so that notices to
  them about the same events are not charged again (`charge_new_recipients/2`).
  """
  @spec charge(pos_integer(), [String.t()]) :: :ok | refusal()
  def charge(user_id, emails) when is_integer(user_id) and user_id > 0 and is_list(emails) do
    case normalise(emails) do
      [] -> :ok
      recipients -> charge_recipients(user_id, recipients)
    end
  end

  @doc """
  Charges, as `charge/2` does, those of `emails` the account `user_id` has
  never been charged for, before a notice about an event already sent to
  them goes out: an update, a cancellation, a removal. The addresses it
  was charged for before cost nothing again.
  """
  @spec charge_new_recipients(pos_integer(), [String.t()]) :: :ok | refusal()
  def charge_new_recipients(user_id, emails)
      when is_integer(user_id) and user_id > 0 and is_list(emails) do
    recipients = normalise(emails)
    recorded = ChargedRecipientQueries.recorded(user_id, Enum.map(recipients, &hash/1))

    case Enum.reject(recipients, &MapSet.member?(recorded, hash(&1))) do
      [] -> :ok
      new -> charge_recipients(user_id, new)
    end
  end

  @doc """
  Those of `emails` the account `user_id` has been charged for, as given:
  who a notice sent later than it was asked for may reach.
  """
  @spec charged(pos_integer() | nil, [String.t()]) :: [String.t()]
  def charged(user_id, emails) when is_integer(user_id) and is_list(emails) do
    hashes = emails |> Enum.filter(&is_binary/1) |> Enum.map(&(&1 |> normalise_one() |> hash()))
    recorded = ChargedRecipientQueries.recorded(user_id, Enum.uniq(hashes))

    Enum.filter(emails, &(is_binary(&1) and MapSet.member?(recorded, hash(normalise_one(&1)))))
  end

  def charged(nil, _emails), do: []

  defp charge_recipients(user_id, recipients) do
    with :ok <- recipients_have_room(recipients),
         :ok <- charge_account(user_id, length(recipients)) do
      Enum.each(recipients, &RateLimiter.consume(:first_contact_recipient, &1, 1))
      ChargedRecipientQueries.record(user_id, Enum.map(recipients, &hash/1))
    end
  end

  defp recipients_have_room(recipients) do
    case Enum.filter(recipients, &(RateLimiter.remaining(:first_contact_recipient, &1) == 0)) do
      [] -> :ok
      full -> {:error, :sending_limit, recipients_message(full)}
    end
  end

  defp charge_account(user_id, count) do
    budget = Map.fetch!(@budgets, AccountStanding.tier(user_id))

    case RateLimiter.consume(budget, user_id, count) do
      :ok -> :ok
      {:error, {:rate_limited, remaining}} -> {:error, :sending_limit, budget_message(remaining)}
    end
  end

  defp normalise(emails) do
    emails
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&normalise_one/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  defp normalise_one(email), do: email |> String.trim() |> String.downcase()

  defp hash(address), do: :crypto.hash(:sha256, address)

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
