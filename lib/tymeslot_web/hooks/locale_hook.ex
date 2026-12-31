defmodule TymeslotWeb.Hooks.LocaleHook do
  @moduledoc """
  LiveView hook that sets the locale for public pages: booking, meeting
  management, polls, payment return, and the auth pages.

  The connected mount has no conn and no request headers, so it reuses what
  `TymeslotWeb.Plugs.LocalePlug` resolved on the dead render, which the
  live_session carries in as `"resolved_locale"` (see
  `LocalePlug.live_session_data/1`). A `?locale=` param on the mount URL still
  wins, so a locale switch applied by patching the URL is honoured.

  It also assigns what a booking page that offers only some languages picks
  its own from (`Tymeslot.ContentTranslations.Languages.visitor_locale/2`):
  `:locale_choice`, the language the visitor picked (the mount URL's
  `?locale=`, also assigned alone as `:locale_param`, else the dead render's
  `"locale_choice"`), and
  `:browser_locales`, the browser's (the dead render's `"browser_locales"`).

  And it assigns `:visitor_week_start` (`:monday`, `:sunday` or `nil`), the
  week start the dead render read from `Accept-Language`, for the booking
  calendar.

  The form of address (`Tymeslot.AddressForm`) starts as the surface's own
  (`Tymeslot.Profiles.GuestAddress.default_for/1`), as the plug sets it on the
  dead render; a booking page puts its host's once it knows the host.

  Two variants, one per locale surface (see `Tymeslot.Locales`):

    * `:default` - the booking surface, for pages a guest reads: any booking
      locale is accepted, and the booking default is the fallback.
    * `:admin` - the admin surface, for pages read by someone with (or about
      to have) an account, such as the auth pages and a host's meeting
      request: a booking-only locale is refused, and the admin default is
      the fallback.
  """

  import Phoenix.Component
  alias Tymeslot.AddressForm
  alias Tymeslot.Locales
  alias Tymeslot.Profiles.GuestAddress

  @spec on_mount(:default | :admin, map(), map(), Phoenix.LiveView.Socket.t()) ::
          {:cont, Phoenix.LiveView.Socket.t()}
  def on_mount(:default, params, session, socket),
    do: mount_locale(:booking, params, session, socket)

  def on_mount(:admin, params, session, socket),
    do: mount_locale(:admin, params, session, socket)

  defp mount_locale(surface, params, session, socket) do
    param = params["locale"] |> Locales.normalize() |> Locales.acceptable(surface)

    locale =
      Locales.resolve(
        [param, dead_render_locale(session)],
        Locales.default_locale_for(surface),
        surface
      )

    # Global: reaches every Gettext backend in this process, not just Core's.
    Gettext.put_locale(locale)
    AddressForm.put(GuestAddress.default_for(surface))

    {:cont,
     assign(socket,
       locale: locale,
       locale_param: param,
       locale_choice: param || session["locale_choice"],
       browser_locales: browser_locales(session, surface),
       visitor_week_start: visitor_week_start(session["visitor_week_start"])
     )}
  end

  # A session signed before the browser's languages were carried has only
  # the resolved locale to go on.
  defp browser_locales(%{"browser_locales" => locales}, _surface) when is_list(locales),
    do: locales

  defp browser_locales(session, surface) do
    session
    |> dead_render_locale()
    |> List.wrap()
    |> Enum.filter(&Locales.acceptable?(&1, surface))
  end

  defp visitor_week_start("monday"), do: :monday
  defp visitor_week_start("sunday"), do: :sunday
  defp visitor_week_start(_absent), do: nil

  # A page rendered before `live_session_data/1` existed reconnects after a
  # deploy with a signed session that has no "resolved_locale". Reading the
  # retired "locale" key for those alone keeps an open page in the language
  # it was rendered in, instead of switching it to the default mid-visit.
  defp dead_render_locale(%{"resolved_locale" => locale}), do: locale
  defp dead_render_locale(session), do: session["locale"]
end
