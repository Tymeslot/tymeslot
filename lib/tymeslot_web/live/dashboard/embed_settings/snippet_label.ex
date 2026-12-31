defmodule TymeslotWeb.Live.Dashboard.EmbedSettings.SnippetLabel do
  @moduledoc """
  The text a visitor sees on the popup button or the link snippet, in the
  embed's chosen language.

  The host picks the snippet in the dashboard, but the words are read by a
  visitor to the host's own site, in any booking language, so they translate
  in the guest-facing `embed` domain. `Helpers.embed_code/2` and the live
  preview both take them from here, so the preview shows the words the copied
  snippet will, in the same language and the host's form of address.
  """

  use Gettext, backend: TymeslotWeb.Gettext
  use TymeslotWeb.Gettext.Audience, :guest

  alias Tymeslot.AddressForm
  alias Tymeslot.ContentTranslations.Languages
  alias Tymeslot.Locales
  alias Tymeslot.Profiles.GuestAddress

  @doc """
  The label of a `"popup"` or `"link"` snippet in `locale`, a booking locale
  code or `""` for "Auto", on a snippet of the organiser `profile`'s.
  """
  @spec label(String.t(), String.t(), map() | nil) :: String.t()
  def label("popup", locale, profile),
    do: in_locale(locale, profile, fn -> dgettext("embed", "Book a Meeting") end)

  def label("link", locale, profile),
    do: in_locale(locale, profile, fn -> dgettext("embed", "Schedule a meeting") end)

  # With "Auto" the booking page the snippet opens still detects each
  # visitor's language, but the static text has to commit to one: the default
  # booking locale. Either way the text is only ever in a language the
  # organiser's booking page is offered in, else in the one their texts are
  # written in (`Languages.resolve/2`), as the page itself would be.
  defp in_locale("", profile, fun),
    do: in_locale(Locales.booking_default_locale(), profile, fun)

  defp in_locale(locale, profile, fun) do
    AddressForm.with_form(GuestAddress.of_profile(profile), fn ->
      Gettext.with_locale(TymeslotWeb.Gettext, Languages.resolve(profile, [locale]), fun)
    end)
  end
end
