defmodule TymeslotWeb.Dashboard.AnalyticsLive.Figures do
  @moduledoc "How the analytics page writes its numbers."

  alias Tymeslot.Utils.LocaleFormat

  @doc "A number to one decimal place, in the current locale: 66.7 in English, 66,7 in German."
  @spec decimal(float()) :: String.t()
  def decimal(number),
    do: LocaleFormat.format_number(number, Gettext.get_locale(TymeslotWeb.Gettext), 1)
end
