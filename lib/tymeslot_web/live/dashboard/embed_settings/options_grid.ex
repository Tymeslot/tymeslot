defmodule TymeslotWeb.Live.Dashboard.EmbedSettings.OptionsGrid do
  @moduledoc """
  Renders the embed options grid for the dashboard.
  """
  use TymeslotWeb, :html
  use Gettext, backend: TymeslotWeb.Gettext

  alias TymeslotWeb.Live.Dashboard.EmbedSettings.Helpers
  alias TymeslotWeb.Live.Shared.DocsUrl

  @doc """
  Renders the embed options grid.
  """
  attr :selected_embed_type, :string, required: true
  attr :username, :string, required: true
  attr :meeting_type, :string, default: nil
  attr :base_url, :string, required: true
  attr :booking_url, :string, required: true
  attr :embed_layout, :string, default: "column"
  attr :embed_locale, :string, default: ""
  attr :offered_locales, :list, required: true, doc: "the locale codes the organiser offers"
  attr :profile, :map, required: true, doc: "the organiser's, whose languages the labels are in"
  attr :initial_height, :any, default: nil
  attr :max_width, :any, default: nil
  attr :prefill_name, :string, default: ""
  attr :prefill_email, :string, default: ""
  attr :myself, :any, required: true

  @spec options_grid(map()) :: Phoenix.LiveView.Rendered.t()
  def options_grid(assigns) do
    assigns = assign(assigns, :snippet_options, Helpers.snippet_options(assigns))

    ~H"""
    <.customise_panel
      embed_layout={@embed_layout}
      embed_locale={@embed_locale}
      offered_locales={@offered_locales}
      initial_height={@initial_height}
      max_width={@max_width}
      myself={@myself}
    />

    <div class="grid grid-cols-1 lg:grid-cols-2 gap-6">
      <.embed_option_card
        type="inline"
        snippet={Helpers.embed_code("inline", @snippet_options)}
        selected={@selected_embed_type == "inline"}
        title={dgettext("dashboard_embed", "Inline Embed")}
        description={dgettext("dashboard_embed", "Embed directly into your webpage")}
        badge={dgettext("dashboard_embed", "Recommended")}
        badge_tone={:brand}
        myself={@myself}
      >
        <:preview>
          <div class="bg-white rounded shadow-sm p-4">
            <div class="flex items-center space-x-2 mb-3">
              <div class="w-3 h-3 rounded-token-full bg-red-400"></div>
              <div class="w-3 h-3 rounded-token-full bg-yellow-400"></div>
              <div class="w-3 h-3 rounded-token-full bg-green-400"></div>
            </div>
            <div class="space-y-2">
              <div class="h-2 bg-tymeslot-200 rounded w-3/4"></div>
              <div class="h-2 bg-tymeslot-200 rounded w-1/2"></div>
              <div class="mt-4 p-3 bg-linear-to-br from-turquoise-50 to-cyan-50 border-2 border-turquoise-200 rounded-token-lg">
                <div class="flex items-center space-x-2">
                  <.icon name="hero-calendar" class="w-4 h-4 text-turquoise-600" />
                  <div class="text-token-xs font-semibold text-turquoise-700">
                    {dgettext("dashboard_embed", "Your booking widget here")}
                  </div>
                </div>
              </div>
              <div class="h-2 bg-tymeslot-200 rounded w-2/3"></div>
            </div>
          </div>
        </:preview>
        <:footer_info>
          {dgettext(
            "dashboard_embed",
            "Shows the booking calendar right on your page. Copy the code and paste it into your website's HTML."
          )}
        </:footer_info>
      </.embed_option_card>

      <%!-- Popup Modal option card --%>
      <.embed_option_card
        type="popup"
        snippet={Helpers.embed_code("popup", @snippet_options)}
        selected={@selected_embed_type == "popup"}
        title={dgettext("dashboard_embed", "Popup Modal")}
        description={dgettext("dashboard_embed", "Trigger a modal overlay with a button")}
        badge={dgettext("dashboard_embed", "Popular")}
        badge_tone={:info}
        myself={@myself}
      >
        <:preview>
          <div class="bg-white rounded shadow-sm p-4">
            <div class="flex items-center space-x-2 mb-3">
              <div class="w-3 h-3 rounded-token-full bg-red-400"></div>
              <div class="w-3 h-3 rounded-token-full bg-yellow-400"></div>
              <div class="w-3 h-3 rounded-token-full bg-green-400"></div>
            </div>
            <div class="space-y-2">
              <div class="h-2 bg-tymeslot-200 rounded w-3/4"></div>
              <div class="h-2 bg-tymeslot-200 rounded w-1/2"></div>
              <div class="mt-4 flex justify-center">
                <div class="px-4 py-2 text-white text-token-xs font-bold rounded-token-lg shadow-lg bg-turquoise-600">
                  {dgettext("dashboard_embed", "Book a Meeting →")}
                </div>
              </div>
              <div class="h-2 bg-tymeslot-200 rounded w-2/3"></div>
            </div>
          </div>
        </:preview>
        <:footer_info>
          {dgettext(
            "dashboard_embed",
            "Visitors click a button on your page and the booking calendar opens in an overlay."
          )}
        </:footer_info>
      </.embed_option_card>

      <.embed_option_card
        type="link"
        snippet={Helpers.embed_code("link", @snippet_options)}
        selected={@selected_embed_type == "link"}
        title={dgettext("dashboard_embed", "Direct Link")}
        description={dgettext("dashboard_embed", "Simple link to your booking page")}
        badge={dgettext("dashboard_embed", "Easiest")}
        badge_tone={:neutral}
        myself={@myself}
      >
        <:preview>
          <div class="bg-white rounded shadow-sm p-4">
            <div class="flex items-center space-x-2 mb-3">
              <div class="w-3 h-3 rounded-token-full bg-red-400"></div>
              <div class="w-3 h-3 rounded-token-full bg-yellow-400"></div>
              <div class="w-3 h-3 rounded-token-full bg-green-400"></div>
            </div>
            <div class="space-y-2">
              <div class="h-2 bg-tymeslot-200 rounded w-3/4"></div>
              <div class="h-2 bg-tymeslot-200 rounded w-1/2"></div>
              <div class="mt-4">
                <div class="text-token-xs text-turquoise-600 underline font-medium">
                  {dgettext("dashboard_embed", "Schedule a meeting with me →")}
                </div>
              </div>
              <div class="h-2 bg-tymeslot-200 rounded w-2/3"></div>
            </div>
          </div>
        </:preview>
        <:settings>
          <.link_prefill_form
            snippet_options={@snippet_options}
            prefill_name={@prefill_name}
            prefill_email={@prefill_email}
            myself={@myself}
          />
        </:settings>
        <:footer_info>
          {dgettext(
            "dashboard_embed",
            "Share this link in emails, social media bios, or messages. No code needed."
          )}
        </:footer_info>
      </.embed_option_card>

      <.embed_option_card
        type="floating"
        snippet={Helpers.embed_code("floating", @snippet_options)}
        selected={@selected_embed_type == "floating"}
        title={dgettext("dashboard_embed", "Floating Button")}
        description={dgettext("dashboard_embed", "Fixed button in corner of page")}
        myself={@myself}
      >
        <:preview>
          <div class="mb-0 bg-tymeslot-50 rounded-token-lg p-0 relative overflow-hidden">
            <div class="bg-white rounded shadow-sm p-4">
              <div class="flex items-center space-x-2 mb-3">
                <div class="w-3 h-3 rounded-token-full bg-red-400"></div>
                <div class="w-3 h-3 rounded-token-full bg-yellow-400"></div>
                <div class="w-3 h-3 rounded-token-full bg-green-400"></div>
              </div>
              <div class="space-y-2">
                <div class="h-2 bg-tymeslot-200 rounded w-3/4"></div>
                <div class="h-2 bg-tymeslot-200 rounded w-1/2"></div>
                <div class="h-2 bg-tymeslot-200 rounded w-2/3"></div>
              </div>
            </div>
            <%!-- Floating button preview --%>
            <div class="absolute bottom-4 right-4">
              <div class="w-8 h-8 rounded-token-full shadow-lg flex items-center justify-center bg-turquoise-600">
                <.icon name="hero-calendar" class="w-4 h-4 text-white" />
              </div>
            </div>
          </div>
        </:preview>
        <:footer_info>
          {dgettext(
            "dashboard_embed",
            "A floating button stays visible as visitors scroll - like a chat widget, but for booking."
          )}
        </:footer_info>
      </.embed_option_card>
    </div>

    <%!-- WordPress plugin callout. Hardcoded links: Core standalone has no /docs,
         and the plugin (on WordPress.org, source on GitHub) works against any
         instance, cloud or self-hosted. --%>
    <div class="mt-8 flex items-start gap-3 rounded-token-xl border-2 border-blue-200 bg-blue-50 p-5">
      <.icon name="hero-puzzle-piece" class="mt-0.5 h-6 w-6 shrink-0 text-blue-600" />
      <div class="space-y-1">
        <p class="font-semibold text-blue-900">{dgettext("dashboard_embed", "Using WordPress?")}</p>
        <p class="text-token-sm text-blue-800">
          {dgettext(
            "dashboard_embed",
            "Install the official Tymeslot plugin to embed your booking page with a block or shortcode - no code."
          )}
          <a
            href="https://wordpress.org/plugins/tymeslot/"
            target="_blank"
            rel="noopener noreferrer"
            data-analytics-event="wordpress_plugin_cta_clicked"
            data-analytics-props={Jason.encode!(%{source_page: "embed_settings"})}
            class="font-bold text-blue-700 underline hover:text-blue-900"
          >
            {dgettext("dashboard_embed", "Get it on WordPress.org")}
          </a>
          <span class="text-blue-400" aria-hidden="true">·</span>
          <a
            href="https://github.com/Tymeslot/tymeslot-wordpress"
            target="_blank"
            rel="noopener noreferrer"
            data-analytics-event="github_cta_clicked"
            data-analytics-props={Jason.encode!(%{source_page: "embed_settings"})}
            class="font-semibold text-blue-700 underline hover:text-blue-900"
          >
            {dgettext("dashboard_embed", "source")}
          </a>
        </p>
      </div>
    </div>

    <%!-- Links to the docs hub; standalone Core does not serve /docs itself. --%>
    <p class="mt-6 text-center text-token-sm text-tymeslot-500">
      {raw(
        dgettext(
          "dashboard_embed",
          "Need help? See the %{guide} for step-by-step instructions, platform tips, and customisation options.",
          guide: DocsUrl.article_link("embed", dgettext("dashboard_embed", "embedding guide"))
        )
      )}
    </p>
    """
  end

  # Customisation panel — controls that drive every card's generated snippet.
  # Three knobs:
  #   - layout: "column" (default — wide canvas, adapts to any container) or
  #     "default" (centred-with-cap, for standalone-style placements)
  #   - initial-height: placeholder height (px) shown before the iframe auto-resizes
  #   - max-width: container max-width (px) for inline + popup + floating
  attr :embed_layout, :string, required: true
  attr :embed_locale, :string, required: true
  attr :offered_locales, :list, required: true
  attr :initial_height, :any, required: true
  attr :max_width, :any, required: true
  attr :myself, :any, required: true

  defp customise_panel(assigns) do
    ~H"""
    <div class="mb-6 bg-white border-2 border-tymeslot-200 rounded-token-lg p-6">
      <div class="flex items-center justify-between mb-4">
        <div>
          <h2 class="text-token-lg font-semibold text-tymeslot-900">
            {dgettext("dashboard_embed", "Customise")}
          </h2>
          <p class="text-token-sm text-tymeslot-600 mt-1">
            {dgettext(
              "dashboard_embed",
              "Updates every snippet below. Defaults work for most embeds - adjust when your site needs them."
            )}
          </p>
        </div>
      </div>

      <.form
        for={%{}}
        as={:customise}
        id="embed-customisation-form"
        phx-change="update_customisation"
        phx-target={@myself}
        class="grid grid-cols-1 md:grid-cols-2 lg:grid-cols-4 gap-4"
        novalidate
      >
        <%!-- Each field fills its grid cell and its description takes the
        spare height, so the controls line up whichever description runs
        longest in the dashboard's language. --%>
        <%!-- Layout --%>
        <.select
          id="embed-layout"
          class="flex flex-col [&>p]:grow"
          name="customise[layout]"
          label={dgettext("dashboard_embed", "Layout")}
          options={[
            {dgettext("dashboard_embed", "Column - wide canvas, fills the container (recommended)"),
             "column"},
            {dgettext("dashboard_embed", "Default - centred with a ~640px cap (standalone-style)"),
             "default"}
          ]}
          value={@embed_layout}
        >
          <:description>
            {dgettext(
              "dashboard_embed",
              "Column adapts to any container width. Default centres the booker - useful when you want a self-contained card inside a wide page."
            )}
          </:description>
        </.select>

        <%!-- Language --%>
        <.select
          id="embed-language"
          class="flex flex-col [&>p]:grow"
          name="customise[locale]"
          label={dgettext("dashboard_embed", "Language")}
          options={[
            {dgettext("dashboard_embed", "Auto - visitor's browser"), ""}
            | Helpers.language_options(@offered_locales)
          ]}
          value={@embed_locale}
        >
          <:description>
            {dgettext(
              "dashboard_embed",
              "Language for the booking page. Auto follows each visitor's browser preference."
            )}
          </:description>
        </.select>

        <%!-- No step: the server accepts any pixel value in range, and a
        stored width like 320 or 1024 is not a multiple of anything round.
        A step here would make the form unsubmittable for whoever already
        has one. --%>
        <%!-- Initial height --%>
        <.input
          type="number"
          id="embed-initial-height"
          class="flex flex-col [&>p]:grow"
          name="customise[initial_height]"
          label={dgettext("dashboard_embed", "Initial height (px)")}
          min="200"
          max="2000"
          placeholder="400"
          value={@initial_height}
          phx-debounce="blur"
        >
          <:description>
            {dgettext(
              "dashboard_embed",
              "Placeholder shown before the iframe auto-resizes. Inline only."
            )}
          </:description>
        </.input>

        <%!-- Max width --%>
        <.input
          type="number"
          id="embed-max-width"
          class="flex flex-col [&>p]:grow"
          name="customise[max_width]"
          label={dgettext("dashboard_embed", "Max width (px)")}
          min="200"
          max="2000"
          placeholder="1000"
          value={@max_width}
          phx-debounce="blur"
        >
          <:description>
            {dgettext("dashboard_embed", "Container max-width. Modal popup defaults to 1000px.")}
          </:description>
        </.input>
      </.form>
    </div>
    """
  end

  # The visitor details the direct link opens with. A value the booking form
  # would refuse is left out of the link (`Helpers.link_prefill/1`), and the
  # field says so rather than let the organiser send a link that silently
  # drops it.
  attr :snippet_options, :map, required: true
  attr :prefill_name, :string, required: true
  attr :prefill_email, :string, required: true
  attr :myself, :any, required: true

  defp link_prefill_form(assigns) do
    carried = Helpers.link_prefill(assigns.snippet_options)

    assigns =
      assign(assigns,
        name_errors: prefill_errors(assigns.prefill_name, carried["name"]),
        email_errors: prefill_errors(assigns.prefill_email, carried["email"])
      )

    ~H"""
    <.form
      for={%{}}
      as={:prefill}
      id="embed-link-prefill-form"
      phx-change="update_link_prefill"
      phx-target={@myself}
      class="mb-4 space-y-3"
      novalidate
    >
      <.input
        type="text"
        id="embed-prefill-name"
        name="prefill[name]"
        label={dgettext("dashboard_embed", "Visitor's name (optional)")}
        value={@prefill_name}
        errors={@name_errors}
        maxlength="100"
        autocomplete="off"
        phx-debounce="300"
      />
      <.input
        type="email"
        id="embed-prefill-email"
        name="prefill[email]"
        label={dgettext("dashboard_embed", "Visitor's email (optional)")}
        value={@prefill_email}
        errors={@email_errors}
        maxlength="254"
        autocomplete="off"
        phx-debounce="300"
      />
      <p class="text-token-xs text-tymeslot-600">
        {dgettext(
          "dashboard_embed",
          "The booking form opens with these filled in, and the visitor can still change them. That makes the link personal: send it only to this person. The details sit after the # in the link, which browsers never send to a server, but anyone who has the link can read them."
        )}
      </p>
    </.form>
    """
  end

  defp prefill_errors(typed, carried) do
    if String.trim(typed) == "" or carried,
      do: [],
      else: [
        dgettext(
          "dashboard_embed",
          "The booking form would not accept this, so the link leaves it out."
        )
      ]
  end

  # Internal component for an individual embed option card.
  slot :preview, required: true
  slot :settings, doc: "controls of this option's own, shown above its snippet"
  slot :footer_info, required: true
  attr :type, :string, required: true

  attr :snippet, :string,
    required: true,
    doc: "the code shown on the card and copied by its button"

  attr :selected, :boolean, default: false
  attr :title, :string, required: true
  attr :description, :string, required: true
  attr :badge, :string, default: nil
  attr :badge_tone, :atom, default: :neutral
  attr :myself, :any, required: true

  defp embed_option_card(assigns) do
    ~H"""
    <div
      class={[
        "embed-option-card cursor-pointer group relative min-w-0",
        @selected && "border-turquoise-500 shadow-md"
      ]}
      phx-click="select_embed_type"
      phx-value-type={@type}
      phx-target={@myself}
      data-selected={to_string(@selected)}
    >
      <div
        :if={@selected}
        class="absolute -top-3 -right-3 w-8 h-8 bg-turquoise-600 rounded-token-full flex items-center justify-center text-white shadow-lg z-10"
      >
        <.icon name="hero-check" class="w-5 h-5" />
      </div>
      <div class="p-6">
        <div class="flex items-start justify-between mb-4">
          <div>
            <h2 class="text-token-lg font-semibold text-tymeslot-900">{@title}</h2>
            <p class="text-token-sm text-tymeslot-600 mt-1">{@description}</p>
          </div>
          <.pill :if={@badge} tone={@badge_tone} size={:sm} uppercase>{@badge}</.pill>
        </div>

        <%!-- Preview --%>
        <div class="mb-4 bg-tymeslot-50 rounded-token-lg p-4 border-2 border-tymeslot-200">
          {render_slot(@preview)}
        </div>

        {render_slot(@settings)}

        <%!-- Code Snippet: lines keep their shape and scroll sideways inside
              the block rather than breaking mid-token. The block takes focus
              so a keyboard user can scroll it to the end of a line. --%>
        <div class="relative">
          <pre
            data-testid={"embed-snippet-#{@type}"}
            tabindex="0"
            role="region"
            aria-label={dgettext("dashboard_embed", "%{title} code", title: @title)}
            class="bg-tymeslot-900 text-tymeslot-100 rounded-token-lg p-4 pr-20 text-token-xs whitespace-pre overflow-x-auto focus-visible:outline-hidden focus-visible:ring-2 focus-visible:ring-turquoise-400 focus-visible:ring-offset-2"
          ><code class="block">{@snippet}</code></pre>
          <%!-- Copied in the browser, inside the click, so the copy works
                over plain HTTP and the toast only says so when it did.
                `booking_link_copied` goes to the LiveView, which records
                the share. The snippet is re-rendered with every option
                change, so the button always carries the code shown. --%>
          <.action_button
            id={"embed-copy-#{@type}"}
            type="button"
            size={:sm}
            class="absolute top-2 right-2"
            phx-hook="CopyOnClick"
            phx-click="booking_link_copied"
            phx-value-channel="embed"
            data-copy-text={@snippet}
            data-copy-feedback={dgettext("dashboard_embed", "Code copied to clipboard!")}
          >
            {dgettext("dashboard_embed", "Copy")}
          </.action_button>
        </div>

        <div class="mt-4 flex items-start space-x-2 text-token-xs text-tymeslot-700">
          <.icon name="hero-information-circle" class="w-4 h-4 text-turquoise-600 shrink-0 mt-0.5" />
          <span class="flex-1">{render_slot(@footer_info)}</span>
        </div>
      </div>
    </div>
    """
  end
end
