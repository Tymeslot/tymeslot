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

  Only a first invitation is charged. Updates, reminders and cancellations
  go to people whose invitation was charged already, and refusing a
  cancellation would harm its recipient, so they are never counted. Nor is
  anything checked where email is delivered: by then the action has
  succeeded and been reported, and a refusal there would silently drop its
  invitations.
  """

  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.Security.AccountStanding
  alias Tymeslot.Security.RateLimiter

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
  """
  @spec charge(pos_integer(), [String.t()]) :: :ok | refusal()
  def charge(user_id, emails) when is_integer(user_id) and user_id > 0 and is_list(emails) do
    case normalise(emails) do
      [] -> :ok
      recipients -> charge_recipients(user_id, recipients)
    end
  end

  defp charge_recipients(user_id, recipients) do
    with :ok <- recipients_have_room(recipients),
         :ok <- charge_account(user_id, length(recipients)) do
      Enum.each(recipients, &RateLimiter.consume(:first_contact_recipient, &1, 1))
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
    |> Enum.map(&(&1 |> String.trim() |> String.downcase()))
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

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
