defmodule Tymeslot.Integrations.Calendar.SystemPause do
  @moduledoc """
  What it means for a calendar integration to be paused by the system
  (`paused_by_system_at`), after `Tymeslot.Integrations.HealthCheck.AutoPause`
  gave up on reading it.

  Such an integration stays active, so that it goes on counting for
  availability: a calendar Tymeslot can no longer read is not an empty one.
  It is no longer probed, swept or given a push channel, and takes no
  bookings. What its owner's booking page does meanwhile depends on how the
  provider is read (`effect/1`).

  The pause ends when the owner reconnects the integration or switches it
  off, and either write clears the mark. An integration its owner has
  switched off is inactive and never marked.
  """

  alias Tymeslot.Integrations.Calendar.AvailabilityView
  alias Tymeslot.Integrations.Calendar.ProviderConfig

  @typedoc """
  * `:closes_booking_page`: the provider is read live, so no time can be
    checked against the calendar and none is offered.
  * `:keeps_known_events`: the provider is read from the event cache, so the
    events it last held go on blocking and the page stays open.
  * `:none`: not paused by the system, or no calendar of it blocks.
  """
  @type effect :: :closes_booking_page | :keeps_known_events | :none

  @doc "Whether the system paused `integration`."
  @spec paused?(map()) :: boolean()
  def paused?(%{paused_by_system_at: %DateTime{}}), do: true
  def paused?(_integration), do: false

  @doc """
  Whether `integration` is out of use until its owner acts: paused by the
  system, or flagged for reconnection.
  """
  @spec awaiting_owner?(map()) :: boolean()
  def awaiting_owner?(%{needs_reauth: true}), do: true
  def awaiting_owner?(integration), do: paused?(integration)

  @doc "What the system's pause of `integration` does to its owner's booking page."
  @spec effect(map()) :: effect()
  def effect(integration) do
    cond do
      not paused?(integration) -> :none
      AvailabilityView.of(integration) == nil -> :none
      ProviderConfig.cached_availability?(integration.provider) -> :keeps_known_events
      true -> :closes_booking_page
    end
  end
end
