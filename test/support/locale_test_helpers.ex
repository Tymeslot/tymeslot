defmodule Tymeslot.LocaleTestHelpers do
  @moduledoc """
  Puts a booking-only locale into the locale config for one test.

  Dutch stands in as the booking-only locale: the supported list is kept as
  configured and `booking_only:` becomes `[dutch()]`. The override is scoped to
  the test (`Tymeslot.ConfigTestHelpers.with_scoped_config/3`), so a module
  using it may be `async: true`.
  """

  import Tymeslot.ConfigTestHelpers, only: [with_scoped_config: 3]

  alias Tymeslot.AppEnv

  @dutch %{code: "nl", name: "Nederlands", country_code: :nld}

  @doc "The booking-only locale entry `with_booking_only_dutch/1` configures."
  @spec dutch() :: map()
  def dutch, do: @dutch

  @doc """
  ExUnit `setup` callback: `setup :with_booking_only_dutch`.
  """
  @spec with_booking_only_dutch(map()) :: :ok
  def with_booking_only_dutch(_context) do
    config = AppEnv.get_env(:tymeslot, :locales, [])
    with_scoped_config(:tymeslot, :locales, Keyword.put(config, :booking_only, [@dutch]))
  end
end
