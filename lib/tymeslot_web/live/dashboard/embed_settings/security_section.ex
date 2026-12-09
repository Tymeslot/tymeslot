defmodule TymeslotWeb.Live.Dashboard.EmbedSettings.SecuritySection do
  @moduledoc """
  Renders the security settings section for the embed settings dashboard.
  """
  use TymeslotWeb, :html
  use Gettext, backend: TymeslotWeb.Gettext

  @doc """
  Renders the security settings section.
  """
  attr :allowed_domains, :list, required: true

  attr :requires_https, :boolean,
    default: false,
    doc: "whether the booking form's bot check can only run on a page served over HTTPS"

  attr :myself, :any, required: true

  @spec security_section(map()) :: Phoenix.LiveView.Rendered.t()
  def security_section(assigns) do
    ~H"""
    <div class="bg-white rounded-token-2xl border-2 border-tymeslot-200 p-5 sm:p-8">
      <div class="flex items-start justify-between mb-6">
        <div class="flex-1">
          <div class="flex items-center space-x-3 mb-2">
            <.icon name="hero-lock-closed" class="w-6 h-6 text-amber-600" />
            <h2 class="text-token-lg font-semibold text-tymeslot-900">
              {dgettext("dashboard_embed", "Security & Domain Control")}
            </h2>
          </div>
          <p class="text-tymeslot-600">
            {dgettext("dashboard_embed", "Control which websites can embed your booking page")}
          </p>
        </div>
      </div>

      <div class="space-y-6">
        <%!-- Explanation --%>
        <div class="bg-linear-to-r from-blue-50 to-cyan-50 border-2 border-blue-200 rounded-token-xl p-6">
          <div class="flex items-start space-x-3">
            <.icon name="hero-information-circle" class="w-6 h-6 text-blue-600 shrink-0 mt-1" />
            <div class="space-y-2 text-token-sm">
              <p class="font-semibold text-blue-900">
                {dgettext("dashboard_embed", "How Domain Whitelisting Works")}
              </p>
              <p class="text-blue-800">
                {dgettext(
                  "dashboard_embed",
                  "By default, embedding is disabled to prevent unauthorised use of your booking page. To enable embedding, you must specify the domains you trust."
                )}
              </p>
              <p class="text-blue-800">
                {raw(
                  dgettext(
                    "dashboard_embed",
                    "For security, %{emphasis} to only specific domains you trust. This prevents your booking page from appearing on unauthorised websites.",
                    emphasis:
                      ~s(<strong>) <>
                        dgettext("dashboard_embed", "you must restrict embedding") <> ~s(</strong>)
                  )
                )}
              </p>
              <ul class="list-disc list-inside text-blue-800 space-y-1 mt-2">
                <li>
                  {raw(
                    dgettext(
                      "dashboard_embed",
                      "%{action} to enable and restrict embedding to only those sites",
                      action:
                        ~s(<strong>) <> dgettext("dashboard_embed", "Add domains") <> ~s(</strong>)
                    )
                  )}
                </li>
                <li>
                  {raw(
                    dgettext(
                      "dashboard_embed",
                      "%{action} to block all embedding (default)",
                      action:
                        ~s(<strong>) <>
                          dgettext("dashboard_embed", "Use Disable Embedding") <> ~s(</strong>)
                    )
                  )}
                </li>
                <li>
                  {raw(
                    dgettext(
                      "dashboard_embed",
                      "Adding %{domain} automatically allows %{www_domain} too (and vice versa)",
                      domain: ~s(<code class="bg-blue-100 px-2 py-0.5 rounded">example.com</code>),
                      www_domain:
                        ~s(<code class="bg-blue-100 px-2 py-0.5 rounded">www.example.com</code>)
                    )
                  )}
                </li>
                <li :if={@requires_https} data-testid="embed-https-required">
                  {dgettext(
                    "dashboard_embed",
                    "Embed only on websites that use HTTPS: on a page served over plain http://, the booking form's bot check cannot run, so bookings cannot be sent from it"
                  )}
                </li>
                <li>
                  {raw(
                    dgettext(
                      "dashboard_embed",
                      "Use %{wildcard} to allow all subdomains",
                      wildcard: ~s(<code class="bg-blue-100 px-2 py-0.5 rounded">*.example.com</code>)
                    )
                  )}
                </li>
              </ul>
            </div>
          </div>
        </div>

        <%!-- Domain Input Form --%>
        <.form_wrapper
          for={%{}}
          id="embed-domains-form"
          phx-submit="save_embed_domains"
          phx-target={@myself}
          class="space-y-4"
        >
          <.input
            type="text"
            id="allowed_domains"
            name="allowed_domains"
            value=""
            label={dgettext("dashboard_embed", "Add Allowed Domain")}
            placeholder="example.com"
            icon="hero-globe-alt"
          />
          <p class="mt-2 text-token-xs text-tymeslot-600">
            {raw(
              dgettext(
                "dashboard_embed",
                "Enter a domain and press enter to add it. Don't include %{scheme} or paths.",
                scheme: ~s(<code class="bg-tymeslot-100 px-1 py-0.5 rounded">https://</code>)
              )
            )}
          </p>

          <%!-- Current Domains Tags --%>
          <%= if @allowed_domains != [] and @allowed_domains != ["none"] do %>
            <div class="flex flex-wrap gap-2 mt-4">
              <%= for domain <- @allowed_domains do %>
                <span class="inline-flex items-center px-3 py-1 rounded-token-full text-sm font-medium bg-turquoise-100 text-turquoise-800 border border-turquoise-200">
                  {domain}
                  <button
                    type="button"
                    phx-click="remove_domain"
                    phx-value-domain={domain}
                    phx-target={@myself}
                    aria-label={dgettext("dashboard_embed", "Remove %{domain}", domain: domain)}
                    class="ml-2 inline-flex items-center p-0.5 rounded-token-full text-turquoise-700 hover:bg-turquoise-200 hover:text-turquoise-900 focus:outline-hidden focus-visible:ring-2 focus-visible:ring-turquoise-500"
                  >
                    <.icon name="hero-x-mark-mini" class="h-3 w-3" />
                  </button>
                </span>
              <% end %>
            </div>
          <% end %>

          <%!-- Current Status --%>
          <div class="bg-tymeslot-50 rounded-token-lg p-4 border-2 border-tymeslot-200">
            <p class="text-token-sm font-semibold text-tymeslot-700 mb-2">
              {dgettext("dashboard_embed", "Current Status:")}
            </p>
            <div class="flex items-center space-x-2">
              <%= if @allowed_domains == [] or @allowed_domains == ["none"] do %>
                <.icon name="hero-x-mark" class="w-5 h-5 text-red-600" />
                <span class="text-token-sm text-tymeslot-700">
                  <strong>{dgettext("dashboard_embed", "Disabled:")}</strong>
                  {dgettext("dashboard_embed", "Embedding is blocked everywhere (default)")}
                </span>
              <% else %>
                <.icon name="hero-lock-closed" class="w-5 h-5 text-amber-600" />
                <span class="text-token-sm text-tymeslot-700">
                  <strong>{dgettext("dashboard_embed", "Restricted:")}</strong>
                  {dgettext("dashboard_embed", "Only your whitelisted domains can embed")}
                </span>
              <% end %>
            </div>
          </div>

          <%!-- Action Buttons --%>
          <%!-- Wraps, and lets a label break, so a long one fits a phone. --%>
          <div class="flex flex-wrap gap-3">
            <.action_button type="submit" class="max-w-full whitespace-normal">
              {dgettext("dashboard_embed", "Add Domain")}
            </.action_button>
            <%= if @allowed_domains != ["none"] and @allowed_domains != [] do %>
              <.action_button
                variant={:secondary}
                phx-click="clear_embed_domains"
                phx-target={@myself}
                class="max-w-full whitespace-normal"
              >
                {dgettext("dashboard_embed", "Disable All Embedding")}
              </.action_button>
            <% end %>
          </div>
        </.form_wrapper>
      </div>
    </div>
    """
  end
end
