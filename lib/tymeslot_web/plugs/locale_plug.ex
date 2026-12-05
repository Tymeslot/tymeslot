defmodule TymeslotWeb.Plugs.LocalePlug do
  @moduledoc """
  Resolves the request locale, applies it to Gettext, and assigns it.

  Sources, highest priority first; `Tymeslot.Locales.resolve/3` takes the
  first one acceptable on the pipeline's surface:

  1. Path-derived locale (`:path_locale` assign), set as a route assign by
     routers that serve locale-prefixed URLs (`/de/...`)
  2. The signed-in user's saved interface language (only with
     `prefer_user_locale: true`)
  3. The `?locale=` query parameter: an explicit choice
  4. An explicit choice remembered in the session from an earlier request
  5. The `Accept-Language` header, highest weight first
  6. The surface's fallback (`:surface` below)

  ## What the session remembers

  Only an explicit choice. An acceptable `?locale=` parameter is written to
  the session, and nothing else ever is: the user
  preference, the header and the fallback are derived afresh on every
  request. Persisting a derived locale would let one surface's fallback leak
  into another in the same session (the admin default rendering a public
  booking page), pin the session to whatever browser language it started
  with, and stop an admin's change to a fallback reaching existing sessions.

  A path-derived locale is not persisted either. The URL restates it on every
  request, so remembering it adds nothing for that URL, and it would silently
  re-language every unprefixed page a visitor reaches after landing on a
  single localised link.

  Each surface remembers its own choice. The app (`surface: :admin`: the
  dashboard, sign-in and marketing pages) keeps it under `:chosen_locale`, a
  booking page under `:booking_chosen_locale`, so a language an organiser
  picks while looking at their own booking page never re-languages their
  dashboard: that follows their saved language, then a choice made in the
  app itself, then the browser. A booking page reads its own key first, then
  `:chosen_locale`, so a language picked in the app, or on a booking page
  before the keys were split, still carries over to booking pages.

  The session key used to be `:locale`, which held derived values as well.
  That key is no longer read, so a derived locale stored before this change
  cannot outlive it as if it had been chosen.

  ## Assigns

    * `:locale` - the resolved locale.
    * `:ambient_locale` - the same resolution without the user's saved
      preference (source 2): what the page resolves to once that preference
      is cleared. Equal to `:locale` unless `prefer_user_locale` is set.
    * `:locale_choice` - the language the visitor picked themselves, if
      any: the `?locale=` choice, else the remembered one (sources 3 and 4),
      when acceptable.
    * `:browser_locales` - the acceptable, normalised `Accept-Language`
      tags (source 5), highest weight first and without duplicates.

  A booking page that offers only some languages ranks those two apart
  (`Tymeslot.ContentTranslations.Languages.visitor_locale/2`): a pick it does
  not offer gives the organiser's original, not the browser's next language.
    * `:visitor_week_start` - `:monday` or `:sunday` when the header's
      language tags settle it (`Tymeslot.Locales.WeekStart`), else `nil`.
      Read from the header alone: the region it carries is where the
      visitor lives, which a chosen interface language does not change.

  A connected LiveView mounts in its own process from a websocket, with no
  conn and no request headers. `live_session_data/1` carries these assigns to
  it through the live_session's signed static session, so the LiveView locale
  hooks reuse what the dead render resolved rather than re-deriving it.

  ## Options

    * `:prefer_user_locale` - consult the signed-in user's saved interface
      language (source 2). Off by default, so public booking pages never
      render in the language of whoever happens to be logged in.
    * `:surface` - `:admin` or `:booking`: which locale tier every source is
      checked against (`Tymeslot.Locales.acceptable?/2`), and which
      admin-editable fallback ends the chain. A booking-only locale is never
      applied, or remembered, on the admin surface. Defaults to `:booking`:
      the plug is mounted on public pipelines as well as the authenticated
      one, and a public visitor getting the booking fallback is the safe way
      to be wrong.
    * `:session` - read and remember the explicit choice in the session
      (source 4). Defaults to `true`; pass `false` on pipelines that do not
      fetch the session, such as pages only ever rendered in a cross-site
      iframe, where the browser withholds the session cookie anyway.

  ## Input handling

  Every candidate is whitelisted against the surface's locale codes by
  `Tymeslot.Locales.resolve/3`, so nothing reaches Gettext unless it is a
  known code. Normalisation therefore only has to let legitimate spellings
  match: trim, lowercase, and reduce a language-region tag to its primary
  language subtag (`de-AT` becomes `de`), unless the pair is itself a registered
  locale (`pt-PT` becomes `pt_PT`).
  Raw input is length-capped before any work is done on it.
  """
  alias Tymeslot.Locales
  alias Tymeslot.Locales.WeekStart
  import Plug.Conn
  require Logger

  @app_session_key :chosen_locale
  @booking_session_key :booking_chosen_locale

  # Generous for any real language tag (BCP 47 tags in the wild stay well
  # under this); anything longer is rejected before it is normalised.
  @max_locale_length 35
  @max_header_length 1000
  @max_tags_count 20

  @spec init(keyword()) :: keyword()
  def init(opts), do: opts

  @spec call(Plug.Conn.t(), keyword()) :: Plug.Conn.t()
  def call(conn, opts) do
    session? = Keyword.get(opts, :session, true)
    surface = Keyword.get(opts, :surface, :booking)
    choice = conn.params["locale"] |> normalize_locale() |> Locales.acceptable(surface)

    conn =
      if session? and choice,
        do: put_session(conn, session_key(surface), choice),
        else: conn

    path_locale = normalize_locale(conn.assigns[:path_locale])
    tags = header_tags(conn)
    picked = choice || remembered_choice(conn, surface, session?)

    browser =
      tags |> Enum.map(&normalize_locale/1) |> Enum.filter(&Locales.acceptable?(&1, surface))

    detected = [picked | browser]
    # The end of the chain: the admin-editable fallback for the surface this
    # pipeline serves. Reached only when no source above yielded a supported
    # locale, so setting it never overrides a visitor's actual preference.
    fallback = Locales.default_locale_for(surface)

    locale = Locales.resolve([path_locale, user_locale(conn, opts) | detected], fallback, surface)
    ambient_locale = Locales.resolve([path_locale | detected], fallback, surface)

    # Global: reaches every Gettext backend in this process, not just Core's.
    Gettext.put_locale(locale)

    merge_assigns(conn,
      locale: locale,
      ambient_locale: ambient_locale,
      locale_choice: picked,
      browser_locales: Enum.uniq(browser),
      visitor_week_start: WeekStart.from_language_tags(tags)
    )
  end

  @doc """
  The resolved locales for a LiveView's signed static session.

  Use as (or merge into) a live_session's `session:` so the connected mount
  sees exactly what the dead render resolved, including a locale that came
  from `Accept-Language` alone, which the websocket cannot see:

      live_session :name, session: {TymeslotWeb.Plugs.LocalePlug, :live_session_data, []}

  `TymeslotWeb.Hooks.LocaleHook` reads `"resolved_locale"`,
  `"locale_choice"`, `"browser_locales"` and `"visitor_week_start"`;
  `TymeslotWeb.Hooks.AppLocaleHook` reads `"path_locale"` and
  `"ambient_locale"` and re-applies the user's saved preference itself, so a
  preference changed after the page loaded still takes effect on a live
  remount. Absent assigns are left out.
  """
  @spec live_session_data(Plug.Conn.t()) :: %{optional(String.t()) => String.t() | [String.t()]}
  def live_session_data(conn) do
    Map.reject(
      %{
        "resolved_locale" => conn.assigns[:locale],
        "ambient_locale" => conn.assigns[:ambient_locale],
        "path_locale" => conn.assigns[:path_locale],
        "locale_choice" => conn.assigns[:locale_choice],
        "browser_locales" => conn.assigns[:browser_locales],
        "visitor_week_start" => week_start_string(conn.assigns[:visitor_week_start])
      },
      fn {_key, value} -> is_nil(value) end
    )
  end

  defp week_start_string(nil), do: nil
  defp week_start_string(week_start), do: Atom.to_string(week_start)

  defp session_key(:admin), do: @app_session_key
  defp session_key(_booking), do: @booking_session_key

  # Only consulted on pipelines that pass `prefer_user_locale: true` (the
  # authenticated app), never on public booking pages. Requires
  # `FetchCurrentUser` to have run earlier in the pipeline.
  defp user_locale(conn, opts) do
    with true <- Keyword.get(opts, :prefer_user_locale, false),
         %{locale: locale} <- conn.assigns[:current_user] do
      normalize_locale(locale)
    else
      _no_preference -> nil
    end
  end

  # The surface's own remembered choice; a booking page falls back to the
  # app's (see "What the session remembers"). The first acceptable one wins.
  defp remembered_choice(_conn, _surface, false), do: nil

  defp remembered_choice(conn, :admin, true),
    do: Locales.acceptable(get_session(conn, @app_session_key), :admin)

  defp remembered_choice(conn, _booking, true) do
    Locales.acceptable(get_session(conn, @booking_session_key), :booking) ||
      Locales.acceptable(get_session(conn, @app_session_key), :booking)
  end

  # The header's language tags as sent (`en-US`), highest weight first. Ties
  # keep header order. Over-long tags are dropped here, before anyone reads
  # them.
  defp header_tags(conn) do
    case get_req_header(conn, "accept-language") do
      [header | _rest] -> parse_accept_language(header)
      [] -> []
    end
  end

  defp parse_accept_language(header) do
    if byte_size(header) <= @max_header_length and String.valid?(header) do
      header
      |> String.split(",")
      |> Enum.take(@max_tags_count)
      |> Enum.flat_map(&parse_language_range/1)
      |> Enum.sort_by(fn {_tag, weight} -> weight end, :desc)
      |> Enum.map(fn {tag, _weight} -> tag end)
      |> Enum.filter(&(byte_size(&1) <= @max_locale_length))
    else
      Logger.warning("Invalid or oversized Accept-Language header",
        valid_utf8: String.valid?(header),
        size: byte_size(header)
      )

      []
    end
  end

  # RFC 9110: `language-range weight`, where
  # `weight = OWS ";" OWS "q=" qvalue`. A weight of 0 means "not acceptable",
  # so such a range is dropped rather than ranked last.
  defp parse_language_range(range) do
    case range |> String.split(";") |> Enum.map(&String.trim/1) do
      [tag] -> weighted(tag, 1.0)
      [tag, weight] -> weighted(tag, parse_qvalue(weight))
      _malformed -> []
    end
  end

  defp weighted(tag, weight) when is_float(weight) and weight > 0.0 and tag != "",
    do: [{tag, weight}]

  defp weighted(_tag, _weight), do: []

  # The "q" is case-insensitive; the qvalue must lie in 0..1.
  defp parse_qvalue(<<q, "=", value::binary>>) when q in [?q, ?Q] do
    case Float.parse(value) do
      {weight, ""} when weight >= 0.0 and weight <= 1.0 -> weight
      _invalid -> nil
    end
  end

  defp parse_qvalue(_weight), do: nil

  # Reduces a tag to its lowercased primary language subtag (`de-AT` and
  # `DE_at` both become `de`). Not a validator: `Locales.resolve/3`
  # whitelists the result against the surface's codes.
  defp normalize_locale(input) when is_binary(input) and byte_size(input) <= @max_locale_length do
    if String.valid?(input) do
      input
      |> String.trim()
      |> String.downcase()
      |> String.split(["-", "_"], parts: 2)
      |> language_or_registered_region()
    end
  end

  defp normalize_locale(_input), do: nil

  # A region survives only when the pair is itself a registered locale
  # (`pt-PT` becomes `pt_PT`, the form Gettext's directories and fallback use);
  # every other region is dropped (`de-AT` becomes `de`, `pt-AO` becomes `pt`).
  defp language_or_registered_region([language]), do: language

  defp language_or_registered_region([language, region]) do
    regional = language <> "_" <> String.upcase(region)
    if Locales.registered?(regional), do: regional, else: language
  end
end
