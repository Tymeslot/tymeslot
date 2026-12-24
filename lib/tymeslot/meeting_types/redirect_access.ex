defmodule Tymeslot.MeetingTypes.RedirectAccess do
  @moduledoc """
  Whether a meeting type's redirect after booking applies right now, as
  `Tymeslot.MeetingTypes.SeriesAccess` answers for a series.

  Sending bookers to a page of the host's own can be a gated feature
  (`:booking_redirect_allowed`, answered by the configured
  `Tymeslot.Features` checker), checked when the host sets it up
  (`Tymeslot.MeetingTypes.FormValidation`) and again here when a booker
  books, so a host who loses access keeps the address they saved but their
  bookers see the built-in confirmation.
  """

  alias Tymeslot.Features
  alias Tymeslot.MeetingTypes.MeetingTypeSchema

  require Logger

  @feature :booking_redirect_allowed

  @doc "The feature atom the gate checks."
  @spec feature() :: atom()
  def feature, do: @feature

  @doc "Whether the type has a redirect address, or passes the booking's details on."
  @spec configured?(map()) :: boolean()
  def configured?(%{redirect_url: url, redirect_pass_details: pass_details?}),
    do: is_binary(url) or pass_details? == true

  @doc """
  The meeting type as a booking made now treats it: unchanged while the host
  has the feature, otherwise with no redirect address and no details passed
  on. A type with neither set is never checked. A checker failure counts as
  no access.
  """
  @spec effective(MeetingTypeSchema.t() | nil) :: MeetingTypeSchema.t() | nil
  def effective(nil), do: nil

  def effective(%{user_id: user_id} = meeting_type) do
    if configured?(meeting_type) and not allowed?(user_id),
      do: %{meeting_type | redirect_url: nil, redirect_pass_details: false},
      else: meeting_type
  end

  defp allowed?(user_id) do
    case Features.check_access(user_id, @feature) do
      :ok ->
        true

      {:error, :feature_access_checker_failed} ->
        Logger.warning("Booking redirect access check failed; showing the confirmation",
          user_id: user_id
        )

        false

      {:error, _denied} ->
        false
    end
  end
end
