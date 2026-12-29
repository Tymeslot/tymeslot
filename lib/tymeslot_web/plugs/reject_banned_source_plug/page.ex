defmodule TymeslotWeb.Plugs.RejectBannedSourcePlug.Page do
  @moduledoc """
  The page a visitor from a banned source sees.

  It is sent from the endpoint, ahead of the session, the router and the
  security headers, and to hostile traffic at volume. So it is a complete
  document with inline styles that loads nothing (the app's own assets would be
  refused to the same visitor), reads neither the session nor the database, and
  takes its language from the `Accept-Language` header alone and its form of
  address from the instance's setting.
  """
  use Phoenix.Component
  use Gettext, backend: TymeslotWeb.Gettext
  use TymeslotWeb.Gettext.Audience, :guest

  alias Phoenix.HTML.Safe
  alias Tymeslot.AddressForm
  alias Tymeslot.Locales
  alias Tymeslot.Profiles.GuestAddress
  alias TymeslotWeb.Helpers.AcceptLanguage

  @minute_ms :timer.minutes(1)

  @doc "The page for `conn`'s visitor, whose ban ends in `retry_after_ms`."
  @spec render(Plug.Conn.t(), pos_integer()) :: iodata()
  def render(conn, retry_after_ms) do
    locale = locale(conn)

    # Scoped, because a keep-alive connection's later requests run in this
    # same process. Rendered to iodata inside it, while both are set.
    AddressForm.with_form(GuestAddress.instance_default(), fn ->
      Gettext.with_locale(TymeslotWeb.Gettext, locale, fn ->
        %{lang: Locales.bcp47(locale), minutes: ceil(retry_after_ms / @minute_ms)}
        |> page()
        |> Safe.to_iodata()
      end)
    end)
  end

  # An unreadable header is not logged: a banned source could fill the log.
  defp locale(conn) do
    candidates =
      case AcceptLanguage.tags(conn) do
        {:ok, tags} -> Enum.map(tags, &Locales.normalize/1)
        {:error, _header} -> []
      end

    Locales.resolve(candidates, Locales.booking_default_locale(), :booking)
  end

  attr :lang, :string, required: true
  attr :minutes, :integer, required: true

  defp page(assigns) do
    ~H"""
    <!DOCTYPE html>
    <html lang={@lang}>
      <head>
        <meta charset="utf-8" />
        <meta name="viewport" content="width=device-width, initial-scale=1" />
        <meta name="robots" content="noindex" />
        <title>{dgettext("common", "Access paused for a while")}</title>
        <style>
          html, body { margin: 0; height: 100%; }
          body {
            display: flex;
            align-items: center;
            justify-content: center;
            padding: 24px;
            box-sizing: border-box;
            background: #f8fafc;
            color: #475569;
            font-family: system-ui, -apple-system, "Segoe UI", Roboto, Helvetica, Arial, sans-serif;
            text-align: center;
          }
          main { max-width: 440px; }
          h1 { margin: 0 0 12px; font-size: 20px; font-weight: 600; color: #0f172a; }
          p { margin: 0 0 12px; font-size: 16px; line-height: 1.5; }
        </style>
      </head>
      <body>
        <main>
          <h1>{dgettext("common", "Access from your network is paused")}</h1>
          <p>
            {dgettext(
              "common",
              "We noticed unusual traffic from your network, so we have paused access from it for a while. Someone else may have caused it: offices, universities and mobile providers often share one connection between many people."
            )}
          </p>
          <p>
            {dngettext(
              "common",
              "The pause ends by itself in about %{count} minute. Please try again then.",
              "The pause ends by itself in about %{count} minutes. Please try again then.",
              @minutes
            )}
          </p>
        </main>
      </body>
    </html>
    """
  end
end
