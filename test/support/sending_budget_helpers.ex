defmodule Tymeslot.SendingBudgetHelpers do
  @moduledoc """
  The record `Tymeslot.AccountLimits.SendingBudget` keeps of the addresses an
  account was charged to email about each calendar event, for tests whose
  events carry guests the test inserted rather than invited through
  Tymeslot.

  A notice about a calendar event sent later than it was asked for reaches
  only guests the organiser was charged for on that event, so a test
  standing for an event whose guests were invited through Tymeslot (or told
  through "Tell guests", which charges them) charges them first with
  `invited!/3` or `invited_guests!/1`.
  """

  alias Tymeslot.AccountLimits.SendingBudget
  alias Tymeslot.Repo

  @doc """
  Charges the account `user` (a user or its id) for inviting `emails` to
  the event `event` (anything with the `:uid` its cached row carries), as
  inviting them to it would.
  """
  @spec invited!(%{id: pos_integer()} | pos_integer(), map(), [String.t()]) :: :ok
  def invited!(%{id: user_id}, event, emails), do: invited!(user_id, event, emails)

  def invited!(user_id, %{uid: uid}, emails) when is_integer(user_id) do
    :ok = SendingBudget.charge(user_id, emails, uid)
  end

  @doc """
  Charges the owner of the cached calendar event `event` for every guest on
  it, as inviting them to it through Tymeslot would. Answers the event.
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

    invited!(user_id, event, emails)
    event
  end
end
