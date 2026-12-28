defmodule TymeslotWeb.AbuseReportLive do
  @moduledoc """
  The form a visitor uses to report a host's page for abuse: the link at the
  foot of every booking and poll page, and of the emails those pages cause,
  leads here (`Tymeslot.AbuseReports.report_url/2`).

  The reporter picks a reason and may add what they saw; the report goes to
  the instance's operator, never to the page's owner. `?poll=` and
  `?meeting=` name the poll or meeting the link was given for, and are passed
  back to `Tymeslot.AbuseReports.submit/3`, which keeps them only when they
  belong to the page.

  Served only while reports are on and for a username that is a profile's;
  otherwise the address is a 404.
  """

  use TymeslotWeb, :live_view
  use Gettext, backend: TymeslotWeb.Gettext
  use TymeslotWeb.Gettext.Audience, :guest

  alias Tymeslot.AbuseReports
  alias Tymeslot.AddressForm
  alias Tymeslot.Profiles
  alias Tymeslot.Profiles.GuestAddress
  alias Tymeslot.Utils.UrlBuilder
  alias TymeslotWeb.Components.CoreComponents.Forms
  alias TymeslotWeb.Components.Shared.TokenPage
  alias TymeslotWeb.Helpers.ClientIP
  alias TymeslotWeb.NotFoundError
  alias TymeslotWeb.Themes.Shared.SecurityFields

  @param_root "report"

  @impl Phoenix.LiveView
  def mount(%{"username" => username}, _session, socket) do
    {:ok,
     assign(socket,
       username: username,
       poll: nil,
       meeting: nil,
       sent: false,
       form: to_form(AbuseReports.change(), as: @param_root)
     )}
  end

  @impl Phoenix.LiveView
  def handle_params(params, _uri, socket) do
    username = socket.assigns.username
    unless AbuseReports.reportable?(username), do: raise(NotFoundError)

    # The page speaks as the reported page did.
    username
    |> Profiles.get_profile_by_username()
    |> GuestAddress.of_profile()
    |> AddressForm.put()

    {:noreply,
     assign(socket,
       page_title: dgettext("booking_manage", "Report this page"),
       poll: params["poll"],
       meeting: params["meeting"]
     )}
  end

  @impl Phoenix.LiveView
  def handle_event("validate", %{@param_root => params}, socket),
    do: {:noreply, assign(socket, :form, to_form(AbuseReports.change(params), as: @param_root))}

  def handle_event("submit", %{@param_root => params}, socket) do
    result =
      AbuseReports.submit(socket.assigns.username, params,
        source: ClientIP.get(socket),
        poll: socket.assigns.poll,
        meeting: socket.assigns.meeting
      )

    {:noreply, handle_result(socket, result, params)}
  end

  defp handle_result(socket, {:ok, _report}, _params), do: assign(socket, :sent, true)

  # A bot filled the honeypot: it sees the same thanks a person does, so it
  # cannot learn to skip the field.
  defp handle_result(socket, :honeypot, _params), do: assign(socket, :sent, true)

  defp handle_result(socket, {:error, %Ecto.Changeset{} = changeset}, _params),
    do: assign(socket, :form, to_form(changeset, as: @param_root))

  # Refused before the bot check, so the ALTCHA payload is unspent and the
  # widget keeps it for the next try.
  defp handle_result(socket, {:error, :rate_limited, _message}, _params) do
    put_flash(
      socket,
      :error,
      dgettext("booking_manage", "Too many reports from your connection. Please try again later.")
    )
  end

  defp handle_result(socket, {:error, reason}, params) do
    socket
    |> put_flash(:error, refusal(reason))
    |> SecurityFields.push_captcha_reset(:contact, params)
  end

  defp refusal(:captcha_unavailable),
    do:
      dgettext(
        "booking_manage",
        "The security check could not be completed. Please make sure JavaScript is enabled and that no browser extension is blocking it, then try again."
      )

  defp refusal(:captcha_insecure_context),
    do:
      dgettext(
        "booking_manage",
        "The security check needs a secure (HTTPS) connection, and this page was not loaded over one. Please open it over HTTPS and try again."
      )

  defp refusal(:captcha_failed),
    do: dgettext("booking_manage", "The security check failed. Please try again.")

  defp refusal(:not_found),
    do: dgettext("booking_manage", "There is no page at this address to report.")

  defp refusal(_reason),
    do: dgettext("booking_manage", "Your report could not be sent. Please try again later.")

  @impl Phoenix.LiveView
  def render(assigns) do
    assigns = assign(assigns, address: page_address(assigns.username), param_root: @param_root)

    ~H"""
    <TokenPage.shell>
      <div :if={@sent} data-testid="report-sent">
        <div class="mx-auto flex h-16 w-16 items-center justify-center rounded-token-full bg-turquoise-100 text-turquoise-600">
          <.icon name="hero-check" class="h-9 w-9" />
        </div>
        <h1 class="mt-6 text-token-2xl font-bold text-tymeslot-800">
          {dgettext("booking_manage", "Thank you for your report")}
        </h1>
        <p class="mt-2 text-token-base text-tymeslot-600">
          {dgettext(
            "booking_manage",
            "The people who run this site will look into it. The page's owner is not told who reported it."
          )}
        </p>
      </div>

      <div :if={!@sent} class="text-left">
        <h1 class="text-token-2xl font-bold text-tymeslot-800">
          {dgettext("booking_manage", "Report this page")}
        </h1>
        <p class="mt-2 text-token-base text-tymeslot-600">
          {dgettext(
            "booking_manage",
            "Tell the people who run this site if the page at %{address} is being used for phishing, spam or another kind of abuse. Your report goes to them, never to the page's owner.",
            address: @address
          )}
        </p>

        <.form
          for={@form}
          id="abuse-report-form"
          phx-change="validate"
          phx-submit="submit"
          novalidate
          class="mt-6 space-y-5"
          {SecurityFields.captcha_form_attrs(:contact, "abuse_report", @param_root)}
        >
          <.select
            field={@form[:reason]}
            id="report_reason"
            label={dgettext("booking_manage", "What is wrong with it?")}
            prompt={dgettext("booking_manage", "Choose a reason")}
            options={reason_options()}
            required
          />

          <.input
            field={@form[:details]}
            id="report_details"
            type="textarea"
            rows={4}
            maxlength={AbuseReports.details_max_length()}
            label={dgettext("booking_manage", "What did you see? (optional)")}
          />

          <Forms.honeypot_field id="report_feedback" param_root={@param_root} />
          <SecurityFields.captcha_field form={:contact} id_prefix="report" param_root={@param_root} />
          <SecurityFields.captcha_notice form={:contact} />

          <.action_button
            type="submit"
            variant={:primary}
            phx-disable-with={dgettext("booking_manage", "Sending…")}
            data-testid="submit-report"
          >
            {dgettext("booking_manage", "Send report")}
          </.action_button>
        </.form>
      </div>
    </TokenPage.shell>
    """
  end

  defp page_address(username), do: "#{UrlBuilder.host()}/#{username}"

  defp reason_options do
    Enum.map(AbuseReports.reasons(), &{reason_label(&1), Atom.to_string(&1)})
  end

  defp reason_label(:phishing),
    do: dgettext("booking_manage", "Phishing: it asks for passwords, payment or personal details")

  defp reason_label(:spam), do: dgettext("booking_manage", "Spam or unwanted messages")

  defp reason_label(:impersonation),
    do: dgettext("booking_manage", "It pretends to be someone else")

  defp reason_label(:harmful_content),
    do: dgettext("booking_manage", "Harmful or illegal content")

  defp reason_label(:other), do: dgettext("booking_manage", "Something else")
end
