defmodule TymeslotWeb.Live.Dashboard.EmbedSettings.SnippetLabel do
  @moduledoc """
  The text a visitor sees on the popup button or the link snippet, in the
  embed's chosen language.

  The host picks the snippet in the dashboard, but the words are read by a
  visitor to the host's own site, in any booking language, so they translate
  in the guest-facing `embed` domain. `Helpers.embed_code/2` and the live
  preview both take them from here, so the preview shows the words the copied
  snippet will, in the same language.
  """

  use Gettext, backend: TymeslotWeb.Gettext
  use TymeslotWeb.Gettext.Audience, :guest

  alias Tymeslot.Locales

  @doc """
  The label of a `"popup"` or `"link"` snippet in `locale`, a booking locale
  code or `""` for "Auto".
  """
  @spec label(String.t(), String.t()) :: String.t()
  def label("popup", locale),
    do: in_locale(locale, fn -> dgettext("embed", "Book a Meeting") end)

  def label("link", locale),
    do: in_locale(locale, fn -> dgettext("embed", "Schedule a meeting") end)

  # With "Auto" the booking page the snippet opens still detects each
  # visitor's language, but the static text has to commit to one: the default
  # booking locale.
  defp in_locale("", fun), do: in_locale(Locales.booking_default_locale(), fun)
  defp in_locale(locale, fun), do: Gettext.with_locale(TymeslotWeb.Gettext, locale, fun)
end
