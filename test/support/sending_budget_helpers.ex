defmodule Tymeslot.SendingBudgetHelpers do
  @moduledoc """
  The record `Tymeslot.Security.SendingBudget` keeps of the addresses an
  account was charged to email, for tests whose events carry guests the
  test inserted rather than invited through Tymeslot.

  A notice about a calendar event reaches only guests the organiser was
  charged for, so a test standing for an event whose guests were invited
  through Tymeslot (or told through "Tell guests", which charges them)
  charges them first with `invited!/2` or `invited_guests!/1`.
  """

  alias Tymeslot.Repo
  alias Tymeslot.Security.SendingBudget

  @doc "Charges the account `user` (a user or its id) for `emails`, as inviting them would."
  @spec invited!(%{id: pos_integer()} | pos_integer(), [String.t()]) :: :ok
  def invited!(%{id: user_id}, emails), do: invited!(user_id, emails)

  def invited!(user_id, emails) when is_integer(user_id) do
    :ok = SendingBudget.charge(user_id, emails)
  end

  @doc """
  Charges the owner of the cached calendar event `event` for every guest on
  it, as inviting them through Tymeslot would. Answers the event.
  """
  @spec invited_guests!(map()) :: map()
  def invited_guests!(event) do
    %{calendar_integration: %{user_id: user_id}} =
      Repo.preload(event, :calendar_integration, force: true)

    emails =
      event.attendees
      |> List.wrap()
      |> Enum.map(&(Map.get(&1, :email) || Map.get(&1, "email")))
      |> Enum.filter(&is_binary/1)

    invited!(user_id, emails)
    event
  end
end
