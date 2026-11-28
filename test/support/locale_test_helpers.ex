defmodule Tymeslot.LocaleTestHelpers do
  @moduledoc """
  Puts a booking-only locale into the locale config for one test, restoring
  the config on exit.

  Dutch stands in as the booking-only locale: the supported list is kept as
  configured and `booking_only:` becomes `[dutch()]`. It mutates application
  env, so a module using it must be `async: false`.
  """

  import Tymeslot.ConfigTestHelpers, only: [with_config: 3]

  @dutch %{code: "nl", name: "Nederlands", country_code: :nld}

  @doc "The booking-only locale entry `with_booking_only_dutch/1` configures."
  @spec dutch() :: map()
  def dutch, do: @dutch

  @doc """
  ExUnit `setup` callback: `setup :with_booking_only_dutch`.
  """
  @spec with_booking_only_dutch(map()) :: :ok
  def with_booking_only_dutch(_context) do
    config = Application.get_env(:tymeslot, :locales, [])
    with_config(:tymeslot, :locales, Keyword.put(config, :booking_only, [@dutch]))
  end
end
