defmodule Tymeslot.Integrations.Calendar.DelegatedMailboxes do
  @moduledoc """
  The addresses of other people's mailboxes an Exchange login can open, as the
  host types them and as they are stored.

  One Exchange integration is one login; the mailboxes it can open as a
  delegate are a list on that integration, never one integration each. This
  module is the single place the list is read and checked, so the connection
  form and the integration changeset cannot disagree about what a valid list is.

  Addresses are stored lower-cased: Exchange treats SMTP addresses
  case-insensitively, and the calendars discovered for a mailbox are keyed by
  its address, so two spellings of one address would be two calendars.
  """

  alias Tymeslot.Integrations.Calendar.CredentialFields
  alias Tymeslot.Integrations.Shared.StoredReason
  alias Tymeslot.Workers.SyncExchangeCalendarWorker

  @max_mailboxes 20

  @type invalid :: :too_many | {:invalid_address, String.t()}

  @doc "The most mailboxes one integration may list."
  @spec max_mailboxes() :: pos_integer()
  def max_mailboxes, do: @max_mailboxes

  @doc """
  Reads a list or a typed string (one address per line, commas also accepted)
  into trimmed, lower-cased addresses with blanks and repeats dropped, in the
  order first given. Anything that is neither a string nor a list reads as
  empty.
  """
  @spec normalise(term()) :: [String.t()]
  def normalise(value) when is_binary(value),
    do: value |> String.split([",", "\r\n", "\n", "\r"]) |> normalise()

  def normalise(values) when is_list(values) do
    values
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&(&1 |> String.trim() |> String.downcase()))
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  def normalise(_other), do: []

  @doc """
  The error for a mailbox in the list that Exchange would not open: a
  refusal the server answered for that mailbox (a response code) names its
  address, which `Shared.ErrorMessages` and the Exchange sync word for the
  owner: `:permission` for a refusal, `:not_found` for a mailbox or calendar
  the server does not have, and any other code as it was answered.

  Any other reason is the connection's, not the mailbox's (a server error, a
  timeout, the host's circuit breaker, rejected credentials), and is returned
  as it is, so it is handled as the same failure of the login's own mailbox
  would be. A sync words its failures with `read_failure/2` instead.
  """
  @spec unreachable(String.t(), term()) ::
          {:delegated_mailbox_unreachable, String.t(), :permission | :not_found | String.t()}
          | term()
  def unreachable(address, {:response_code, code}),
    do: {:delegated_mailbox_unreachable, address, mailbox_reason(code)}

  def unreachable(_address, reason), do: reason

  @doc """
  The failure of a sync's read of a mailbox in the list, or of caching what
  was read: always names the address, whatever the reason.

  A sync reads these mailboxes only once the login's own has answered in the
  same cycle, so nothing that goes wrong with one of them is the
  connection's. A refusal the server answered is worded as `unreachable/2`
  words it, and a 401 or 403 is `:permission`: the login's credentials have
  just been accepted, so it is this mailbox that refuses them. Any other
  reason (a timeout, a server error, a guarded empty answer) is kept as it is,
  for the next cycle to read the mailbox again. A failure already naming its
  mailbox is returned unchanged.
  """
  @spec read_failure(String.t() | nil, term()) ::
          {:delegated_mailbox_unreachable, String.t() | nil, term()}
  def read_failure(_address, {:delegated_mailbox_unreachable, _named, _reason} = failure),
    do: failure

  def read_failure(address, {:response_code, _code} = reason), do: unreachable(address, reason)

  def read_failure(address, reason) when reason in [:unauthorized, :forbidden],
    do: {:delegated_mailbox_unreachable, address, :permission}

  def read_failure(address, reason), do: {:delegated_mailbox_unreachable, address, reason}

  # Discovery's `GetFolder` and the availability read's `GetUserAvailability`
  # say the same two things in different codes.
  defp mailbox_reason(code) when code in ["ErrorAccessDenied", "ErrorNoFreeBusyAccess"],
    do: :permission

  defp mailbox_reason(code)
       when code in [
              "ErrorNonExistentMailbox",
              "ErrorFolderNotFound",
              "ErrorMailRecipientNotFound"
            ],
       do: :not_found

  defp mailbox_reason(code), do: code

  @doc """
  Whether `sync_error` is the notice an Exchange sync leaves when a mailbox
  in the list could not be read: it refused the login, does not exist, or
  failed in any other way (`read_failure/2`). Such a sync completed for
  everything else, so the connection counts as healthy and the notice is
  shown on its own (`Tymeslot.Workers.SyncHealth`).
  """
  @spec mailbox_notice?(String.t() | nil) :: boolean()
  def mailbox_notice?(sync_error) when is_binary(sync_error),
    do: StoredReason.msgid(sync_error) in notice_msgids()

  def mailbox_notice?(_sync_error), do: false

  # One reason for each of the notices the sync words, for a mailbox it names
  # and for one it cannot.
  defp notice_msgids do
    for address <- [nil, "mailbox"], why <- [:permission, :not_found, :timeout] do
      {:delegated_mailbox_unreachable, address, why}
      |> SyncExchangeCalendarWorker.sync_error_message()
      |> StoredReason.msgid()
    end
  end

  @doc """
  Checks a list for the rules that need no other field: its length, and that
  each address has the shape of a mailbox (`CredentialFields.mailbox/2`).

  The first address that fails is the one named. The list is normalised first,
  so `{:ok, list}` carries what should be stored.
  """
  @spec validate(term(), map()) :: {:ok, [String.t()]} | {:error, invalid()}
  def validate(value, metadata \\ %{}) do
    mailboxes = normalise(value)

    if length(mailboxes) > @max_mailboxes do
      {:error, :too_many}
    else
      check_each(mailboxes, metadata)
    end
  end

  defp check_each(mailboxes, metadata) do
    case Enum.find(mailboxes, &(not valid_address?(&1, metadata))) do
      nil -> {:ok, mailboxes}
      address -> {:error, {:invalid_address, address}}
    end
  end

  defp valid_address?(address, metadata) do
    match?({:ok, ^address}, CredentialFields.mailbox(address, metadata))
  end
end
