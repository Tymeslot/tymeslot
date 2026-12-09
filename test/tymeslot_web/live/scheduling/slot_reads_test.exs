defmodule TymeslotWeb.Live.Scheduling.SlotReadsTest do
  @moduledoc """
  Who the limit on reading a booking page's times applies to. What a visitor's
  clicks cost, and what the page shows past the limit, run through a real
  page in `TymeslotWeb.Live.Scheduling.WeekSlotsFlowTest`.
  """

  use ExUnit.Case, async: true

  @moduletag :scheduling

  alias Phoenix.LiveView.Socket
  alias Tymeslot.Security.RateLimiter
  alias Tymeslot.Security.RateLimiter.Limits
  alias TymeslotWeb.Live.Scheduling.SlotReads

  @ip "203.0.113.77"

  setup do
    for _hit <- 1..Limits.fetch!(:booking_slot_read)[:limit],
        do: :ok = RateLimiter.check(:booking_slot_read, @ip)

    :ok
  end

  test "a visitor past the limit is refused every kind of read" do
    for kind <- [:month, :week, :day] do
      assert {:error, %Socket{}} = SlotReads.charge(socket(%{}), kind)
    end
  end

  test "the organiser's verified preview is never refused" do
    assert {:ok, %Socket{}} = SlotReads.charge(socket(%{owner_preview: true}), :month)
  end

  test "a page that merely claims to be a preview is refused like any other" do
    assert {:error, %Socket{}} =
             SlotReads.charge(socket(%{theme_preview: true, owner_preview: false}), :month)
  end

  defp socket(assigns),
    do: %Socket{assigns: Map.merge(%{__changed__: %{}, client_ip: @ip}, assigns)}
end
