defmodule TymeslotWeb.Components.Icons.ProviderIcon do
  @moduledoc """
  Unified provider icon component for both calendar and video providers.

  Renders logos for all supported providers in different sizes by referencing external image files.
  Used across dashboard components for consistent branding.

  Paths resolve through `Endpoint.static_path/1`, so production serves the
  digested filename and `Plug.Static` answers with immutable cache headers.
  """
  use Phoenix.Component
  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.Integrations.Video.ProviderConfig, as: VideoProviderConfig
  alias TymeslotWeb.Endpoint

  @video_meta_providers ~w(in_person local none)
  @oauth_only_providers ~w(github oauth)
  @calendar_providers ~w(
    google_calendar outlook outlook_calendar nextcloud nextcloud_calendar
    caldav radicale zimbra mailbox_org apple baikal ics_url exchange
  )

  # Providers whose logo ships as one SVG, which stays sharp at every size and
  # pixel density, instead of the per-size WebP exports the others still use.
  # A list of logo files rather than of the CalDAV provider family, so the
  # CalDAV-list check does not apply.
  # credo:disable-for-next-line CredoChecks.NoInlineCaldavList
  @vector_logos ~w(caldav radicale baikal outlook teams kmeet whereby)

  @doc """
  Renders a provider icon for calendar, video, and OAuth providers.

  Supports different sizes (compact, medium, large) and all providers:
  - Video: mirotalk, google_meet, teams, zoom, kmeet, jitsi, nextcloud_talk, whereby, custom, in_person, local, none
  - Calendar: google, google_calendar, outlook, outlook_calendar, nextcloud, nextcloud_calendar, caldav, radicale, zimbra, mailbox_org
  - OAuth: google, github

  ## Examples

      <.provider_icon provider="google" type="calendar" size="large" />
      <.provider_icon provider="mirotalk" type="video" size="compact" />
      <.provider_icon provider="google_meet" size="large" />
      <.provider_icon provider="google" type="oauth" size="medium" />
  """
  attr :provider, :string, required: true
  attr :type, :string, default: nil, values: ["calendar", "video", "oauth", nil]
  attr :size, :string, default: "large", values: ["compact", "medium", "large", "mini"]
  attr :class, :string, default: ""
  attr :icon_class, :string, default: ""
  attr :loading, :string, default: "lazy", values: ["lazy", "eager"]

  attr :alt, :string,
    default: nil,
    doc: "Defaults to naming the provider; pass \"\" where the name is already written beside it"

  @spec provider_icon(map()) :: Phoenix.LiveView.Rendered.t()
  def provider_icon(assigns) do
    icon_path = build_icon_path(assigns.provider, assigns.type, assigns.size)

    assigns =
      assigns
      |> assign(:icon_path, icon_path && Endpoint.static_path(icon_path))
      |> assign(:icon_px, icon_pixels(assigns.size))
      |> assign(:alt_text, assigns.alt || alt_text(assigns.provider))

    ~H"""
    <img
      src={@icon_path}
      class={build_icon_classes(@size, @class)}
      alt={@alt_text}
      width={@icon_px}
      height={@icon_px}
      loading={@loading}
      decoding="async"
    />
    """
  end

  # A subscription is named for what it is rather than for its provider key,
  # which would read as "ics_url icon". Kept as functions rather than a lookup
  # attribute: a `dgettext/2` call in an attribute would freeze the locale at
  # compile time.
  defp alt_text("ics_url"), do: dgettext("dashboard_common", "Calendar subscription")

  defp alt_text("nextcloud_talk"),
    do: dgettext("dashboard_common", "%{provider} icon", provider: "Nextcloud Talk")

  defp alt_text(provider),
    do: dgettext("dashboard_common", "%{provider} icon", provider: provider)

  # The in-memory debug calendar (dev only) has no branded logo. Point at a
  # bundled demo SVG — which scales to any size — so it renders an icon instead
  # of a broken `<img>` for the missing `debug.png`.
  defp build_icon_path("debug", _type, _size), do: "/icons/providers/calendar/debug.svg"

  # Apple ships a single monochrome glyph (the Apple logo) rather than the
  # multi-size branded PNGs the other providers use. Point at the bundled SVG —
  # which scales to any size — instead of a non-existent apple.png.
  defp build_icon_path("apple", _type, _size), do: "/icons/providers/calendar/apple.svg"

  # A subscription has no vendor behind it — the feed can come from anywhere —
  # so there is no logo to size-tier. Point at the bundled generic SVG.
  defp build_icon_path("ics_url", _type, _size), do: "/icons/providers/calendar/ics_url.svg"

  # Exchange is a server product rather than a consumer brand, and reproducing
  # Microsoft's mark at three resolutions is not something to improvise. Point
  # at a bundled generic SVG — which scales to any size — instead of a
  # non-existent exchange.webp.
  defp build_icon_path("exchange", _type, _size), do: "/icons/providers/calendar/exchange.svg"

  # Nextcloud Talk's marks may not be used without Nextcloud GmbH's permission,
  # so its card shows a neutral video icon and names the provider in text. The
  # bundled SVG scales to any size.
  defp build_icon_path("nextcloud_talk", _type, _size), do: "/icons/providers/video/generic.svg"

  defp build_icon_path(provider, type, size) do
    # Determine the type based on provider if not explicitly set
    provider_type = type || determine_provider_type(provider)

    # Map mini size to compact for the icon file path if needed
    # (Assuming we use compact icons for mini size)
    actual_size = if size == "mini", do: "compact", else: size

    # Ensure we have all required parameters
    if provider && provider_type && actual_size do
      icon_file(provider_type, actual_size, normalize_provider_filename(provider))
    else
      # Return nil if any parameter is missing
      nil
    end
  end

  defp icon_file(type, _size, filename) when filename in @vector_logos,
    do: "/icons/providers/#{type}/#{filename}.svg"

  defp icon_file(type, size, filename), do: "/icons/providers/#{type}/#{size}/#{filename}.webp"

  # Some providers are referenced by aliases (e.g. "google_calendar") but their
  # icon files are stored under the shorter base name ("google").
  defp normalize_provider_filename("google_calendar"), do: "google"
  defp normalize_provider_filename("outlook_calendar"), do: "outlook"
  defp normalize_provider_filename("nextcloud_calendar"), do: "nextcloud"
  defp normalize_provider_filename(provider), do: provider

  defp determine_provider_type(provider) do
    cond do
      video_provider?(provider) -> "video"
      provider in @oauth_only_providers -> "oauth"
      # Note: OAuth providers share names with calendar providers.
      # Caller should explicitly specify type="oauth" when using OAuth context.
      provider == "google" -> "calendar"
      provider in @calendar_providers -> "calendar"
      true -> "calendar"
    end
  end

  defp video_provider?(provider) when is_binary(provider) do
    provider in @video_meta_providers or
      match?({:ok, _atom}, VideoProviderConfig.parse_known(provider))
  end

  defp video_provider?(_other), do: false

  defp build_icon_classes(size, additional_class) do
    base_classes =
      case size do
        "large" -> "w-8 h-8"
        "medium" -> "w-7 h-7"
        "compact" -> "w-6 h-6"
        "mini" -> "w-4 h-4"
      end

    "#{base_classes} #{additional_class}"
  end

  # Intrinsic `width`/`height` matching the rendered box, so the icon reserves
  # its space before the stylesheet lands. The files themselves are exported at
  # twice these dimensions for retina displays.
  defp icon_pixels("large"), do: 32
  defp icon_pixels("medium"), do: 28
  defp icon_pixels("compact"), do: 24
  defp icon_pixels("mini"), do: 16
end
