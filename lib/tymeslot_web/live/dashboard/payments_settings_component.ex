defmodule TymeslotWeb.Dashboard.PaymentsSettingsComponent do
  @moduledoc """
  Host-facing payments dashboard, rendered inside the dashboard shell.

  Surfaces the Stripe Connect onboarding state, recent payments, lifetime
  totals, the default-currency selector, the refund flow, and the disconnect
  flow, for a host with full access (`MeetingPayments.payments_access/2`,
  which the integrations hub passes in as `payments_access`). A host settling
  up without access (`:settle_only`) is told why, and gets only what settles
  payments already taken: the outstanding refunds, the recent payments, the
  refund flow and disconnect. Nothing that takes a payment or changes a
  price renders for them, and `change_currency` refuses them too.

  This component owns only orchestration: data loading, event handling, and
  composing the presentational sub-components under
  `TymeslotWeb.Dashboard.PaymentsSettings.*`. Following the dashboard
  convention, it reloads the host's payments, stats, and pending count in
  `update/2` — the connect account is reused from the integrations hub's
  already-loaded `connect_account` assign when present, and loaded
  independently only when mounted standalone (the `:payments` dashboard
  action). Flash messages are forwarded to the parent LiveView via `Flash`
  (a bare `put_flash/3` inside a LiveComponent never reaches the rendered
  flash group).
  """
  use TymeslotWeb, :live_component
  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.Features
  alias Tymeslot.Infrastructure.Tasks
  alias Tymeslot.MeetingPayments
  alias Tymeslot.MeetingPayments.BookingPayments
  alias Tymeslot.MeetingPayments.ConnectAccounts
  alias Tymeslot.Profiles
  alias TymeslotWeb.Components.Dashboard.ConfirmIdentityComponent
  alias TymeslotWeb.Dashboard.PaymentsSettings.StripeConsent
  alias TymeslotWeb.Helpers.PaymentsAccessMessage

  import TymeslotWeb.Dashboard.PaymentsSettings.ConnectCta, only: [connect_cta: 1]
  import TymeslotWeb.Dashboard.PaymentsSettings.CurrencySelector, only: [currency_selector: 1]
  import TymeslotWeb.Dashboard.PaymentsSettings.DisconnectModal, only: [disconnect_modal: 1]
  import TymeslotWeb.Dashboard.PaymentsSettings.DisconnectZone, only: [disconnect_zone: 1]
  import TymeslotWeb.Dashboard.PaymentsSettings.LifetimeStats, only: [lifetime_stats: 1]

  import TymeslotWeb.Dashboard.PaymentsSettings.OutstandingRefunds,
    only: [outstanding_refunds: 1]

  import TymeslotWeb.Dashboard.PaymentsSettings.PaymentsTable, only: [payments_table: 1]
  import TymeslotWeb.Dashboard.PaymentsSettings.RefundModal, only: [refund_modal: 1]
  import TymeslotWeb.Dashboard.PaymentsSettings.SettleOnly, only: [settle_only: 1]

  import TymeslotWeb.Dashboard.PaymentsSettings.StatusCard,
    only: [status_card: 1, needs_onboarding?: 1]

  @blank_refund_form %{type: "full", amount: ""}

  @impl Phoenix.LiveComponent
  @spec mount(Phoenix.LiveView.Socket.t()) :: {:ok, Phoenix.LiveView.Socket.t()}
  def mount(socket) do
    {:ok,
     socket
     |> ModalHook.mount_modal(refund: false, disconnect: false)
     |> assign(:refund_submitting, false)
     |> assign(:refund_error, nil)
     |> assign(:refund_form, @blank_refund_form)
     |> assign(:connect_account, nil)
     # Closed until the hub says otherwise.
     |> assign(payments_access: :none, access_message: nil)
     |> assign(profile: nil, time_format: "24h")
     |> assign(session_token: nil, awaiting_identity: nil, connecting: false)
     |> assign(:checking_status, false)
     |> assign(:payments, [])
     |> assign(:outstanding_refunds, [])
     |> assign(:outstanding_refunds_summary, %{count: 0, totals: []})
     |> assign(:stats, [])
     |> assign(pending_payments_count: 0, settling_payments_count: 0)}
  end

  @impl Phoenix.LiveComponent
  @spec update(map(), Phoenix.LiveView.Socket.t()) :: {:ok, Phoenix.LiveView.Socket.t()}
  def update(%{identity_confirmed: confirmed?}, socket),
    do: ConfirmIdentityComponent.resume(socket, confirmed?, &handle_event/3)

  def update(assigns, socket) do
    socket = assign(socket, assigns)

    {:ok,
     socket
     |> assign(:access_message, access_message(socket.assigns))
     |> assign_payments_state(socket.assigns.current_user, assigns)}
  end

  defp access_message(%{payments_access: :full}), do: nil

  defp access_message(%{current_user: user}) do
    case Features.meeting_payments_access(user.id) do
      {:error, reason} -> PaymentsAccessMessage.for_reason(reason)
      :ok -> nil
    end
  end

  @impl Phoenix.LiveComponent
  @spec render(map()) :: Phoenix.LiveView.Rendered.t()
  def render(assigns) do
    ~H"""
    <div id="payments-settings" class="space-y-10">
      <%!--
        Outside the connect-account branch on purpose. These are obligations
        the host has already incurred, and they do not stop existing when the
        account goes away: a disconnect is precisely when the host most needs
        to see them, so the debt renders above the reconnect prompt.
      --%>
      <.outstanding_refunds
        payments={@outstanding_refunds}
        total_count={@outstanding_refunds_summary.count}
        account={@connect_account}
        myself={@myself}
      />

      <.settle_only
        :if={@payments_access != :full}
        access_message={@access_message}
        account={@connect_account}
        payments={@payments}
        timezone={Profiles.timezone(@profile)}
        time_format={@time_format}
        checking={@checking_status}
        myself={@myself}
      />

      <div :if={@payments_access == :full and is_nil(@connect_account)}>
        <.connect_cta myself={@myself} connecting={@connecting} />
      </div>

      <div :if={@payments_access == :full and not is_nil(@connect_account)} class="space-y-8">
        <.status_card
          account={@connect_account}
          myself={@myself}
          checking={@checking_status}
          connecting={@connecting}
        />

        <%!--
          The operational sections (currency, payments, stats) only make sense
          once onboarding is submitted. While the account is still
          `:incomplete`, the StatusCard shows its connect prompt (or the link to
          finish in Stripe) instead. Disconnect stays available once the row
          holds an account: one Stripe has closed or rejected can never finish
          onboarding, and disconnecting is how the host starts again with a new
          one. A placeholder row (a host who cancelled at Stripe) holds none, so
          there is nothing to disconnect.
        --%>
        <div :if={not needs_onboarding?(@connect_account)} class="space-y-8">
          <.currency_selector account={@connect_account} myself={@myself} />
          <.payments_table
            payments={@payments}
            account={@connect_account}
            timezone={Profiles.timezone(@profile)}
            time_format={@time_format}
            myself={@myself}
          />
          <.lifetime_stats stats={@stats} account={@connect_account} />
        </div>

        <.disconnect_zone :if={not is_nil(@connect_account.provider_account_id)} myself={@myself} />
      </div>

      <.refund_modal
        payment={@refund_modal_data}
        submitting={@refund_submitting}
        error={@refund_error}
        form={@refund_form}
        myself={@myself}
      />

      <.disconnect_modal
        open={@show_disconnect_modal}
        pending_count={@pending_payments_count}
        settling_count={@settling_payments_count}
        outstanding_refunds={@outstanding_refunds_summary}
        settle_only={@payments_access != :full}
        myself={@myself}
      />
    </div>
    """
  end

  # ── Event handlers ────────────────────────────────────────────────

  @impl Phoenix.LiveComponent
  def handle_event("connect_stripe", _params, socket),
    do: {:noreply, StripeConsent.connect(socket)}

  def handle_event("open_disconnect_modal", _params, socket) do
    {:noreply, ModalHook.show_modal(socket, :disconnect)}
  end

  def handle_event("close_disconnect_modal", _params, socket) do
    {:noreply, ModalHook.hide_modal(socket, :disconnect)}
  end

  def handle_event("disconnect", _params, socket) do
    user = socket.assigns.current_user
    socket = ModalHook.hide_modal(socket, :disconnect)

    case MeetingPayments.disconnect(user) do
      {:ok, result} ->
        Flash.info(disconnect_message(result))
        {:noreply, assign_payments_state(socket, user)}

      {:error, _reason} ->
        Flash.error(
          dgettext("dashboard_payments", "Could not disconnect Stripe. Please try again.")
        )

        {:noreply, socket}
    end
  end

  # The check is a Stripe API call, run as a task so the button's loading
  # state paints while it is in flight.
  def handle_event(
        "check_connect_status",
        _params,
        %{assigns: %{checking_status: true}} = socket
      ),
      do: {:noreply, socket}

  def handle_event("check_connect_status", _params, socket) do
    user_id = socket.assigns.current_user.id

    {:noreply,
     socket
     |> assign(:checking_status, true)
     |> start_async(
       :check_connect_status,
       Tasks.with_context(fn -> ConnectAccounts.refresh_for_user(user_id) end)
     )}
  end

  # Only full access offers the selector; the context refuses anyone else
  # as well, since a change resets every paid price.
  def handle_event("change_currency", %{"currency" => currency}, socket) do
    %{current_user: user, connect_account: account, payments_access: access} = socket.assigns

    if access == :full and not is_nil(account),
      do: change_currency(socket, user, currency),
      else: {:noreply, socket}
  end

  def handle_event("open_refund_modal", %{"id" => id}, socket) do
    case BookingPayments.get_payment_for_host(id, socket.assigns.current_user.id) do
      {:ok, payment} -> open_refund_modal(socket, payment)
      {:error, :not_found} -> {:noreply, socket}
    end
  end

  def handle_event("close_refund_modal", _params, socket) do
    {:noreply,
     socket
     |> ModalHook.hide_modal(:refund)
     |> assign(:refund_submitting, false)
     |> reset_refund_form()}
  end

  # The payment always comes from the open modal, never from params: the form
  # posts a `payment_id` this handler deliberately ignores.
  def handle_event("submit_refund", params, socket) do
    ModalHook.with_modal_data(socket, :refund, fn payment ->
      # Re-fetch to pick up concurrent changes (e.g. a refund issued from another
      # tab) before parsing the amount, so "full" means the balance left now.
      # The refund itself re-checks ownership and re-validates under the row lock.
      case BookingPayments.get_payment_for_host(payment.id, socket.assigns.current_user.id) do
        {:ok, fresh_payment} -> do_submit_refund(socket, fresh_payment, params)
        {:error, :not_found} -> {:noreply, socket}
      end
    end)
  end

  # ── Private orchestration ─────────────────────────────────────────

  # Two independent facts, either of which may be absent: what the disconnect
  # cancelled, and what it left the host still owing. Composed from whole
  # sentences rather than a clause per combination, so naming a third
  # consequence later does not double the message table.
  defp disconnect_message(%{cancelled_count: cancelled, outstanding_refunds_count: outstanding}) do
    [
      dgettext("dashboard_payments", "Stripe account disconnected."),
      cancelled_sentence(cancelled),
      outstanding_refunds_sentence(outstanding)
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" ")
  end

  defp cancelled_sentence(0), do: nil

  defp cancelled_sentence(count) do
    dngettext(
      "dashboard_payments",
      "%{count} pending booking cancelled.",
      "%{count} pending bookings cancelled.",
      count
    )
  end

  defp outstanding_refunds_sentence(0), do: nil

  defp outstanding_refunds_sentence(count) do
    dngettext(
      "dashboard_payments",
      "%{count} refund is still outstanding and must now be issued from your Stripe dashboard.",
      "%{count} refunds are still outstanding and must now be issued from your Stripe dashboard.",
      count
    )
  end

  # A payment refundable but for its pending refunds opens too: the dialog
  # shows them being processed, with nothing left to submit.
  defp open_refund_modal(socket, payment) do
    if MeetingPayments.refundable_ignoring_pending?(payment) do
      {:noreply, socket |> reset_refund_form() |> ModalHook.show_modal(:refund, payment)}
    else
      Flash.error(
        dgettext(
          "dashboard_payments",
          "This payment can no longer be refunded from Tymeslot. Refunds older than 60 days must be processed in your Stripe dashboard."
        )
      )

      {:noreply, socket}
    end
  end

  defp change_currency(socket, user, currency) do
    case MeetingPayments.change_default_currency(socket.assigns.connect_account, currency) do
      {:ok, :reset} ->
        Flash.info(
          dgettext(
            "dashboard_payments",
            "Currency updated. Paid meeting-type prices have been reset."
          )
        )

        {:noreply, assign_payments_state(socket, user)}

      {:ok, :no_reset} ->
        Flash.info(dgettext("dashboard_payments", "Currency updated."))
        {:noreply, assign_payments_state(socket, user)}

      {:ok, :unchanged} ->
        {:noreply, socket}

      {:error, :unsupported_currency} ->
        Flash.error(dgettext("dashboard_payments", "Currency not supported."))
        {:noreply, socket}

      {:error, :pending_payments_exist} ->
        Flash.error(
          dgettext(
            "dashboard_payments",
            "A checkout is in progress in your current currency. Try again in a few minutes."
          )
        )

        {:noreply, socket}

      # Access lost since the page loaded is refused with its reason.
      {:error, reason} ->
        Flash.error(
          PaymentsAccessMessage.for_reason(reason) ||
            dgettext("dashboard_payments", "Could not update currency. Please try again.")
        )

        {:noreply, socket}
    end
  end

  defp do_submit_refund(socket, payment, params) do
    # Kept whatever the outcome: the radios and the amount live in the browser
    # until submit, and a re-render without them would snap back to a full refund.
    socket = assign(socket, :refund_form, refund_form(params))

    case MeetingPayments.parse_refund_amount(payment, params) do
      {:ok, amount_cents} ->
        socket
        |> assign(refund_submitting: true, refund_error: nil)
        |> process_refund(payment, amount_cents)

      {:error, :refund_in_progress} ->
        handle_refund_failure(socket, :refund_in_progress)

      {:error, reason} ->
        {:noreply, assign(socket, :refund_error, parse_refund_error_message(reason))}
    end
  end

  defp refund_form(params) do
    %{
      type: if(params["refund_type"] == "partial", do: "partial", else: "full"),
      amount: if(is_binary(params["amount"]), do: params["amount"], else: "")
    }
  end

  defp still_incomplete_notice do
    Flash.info(
      dgettext(
        "dashboard_payments",
        "Stripe still needs some details. Finish setup in Stripe, then check again."
      )
    )
  end

  defp reset_refund_form(socket),
    do: assign(socket, refund_error: nil, refund_form: @blank_refund_form)

  # Run the blocking Stripe refund call in an async task so the
  # `refund_submitting` spinner actually paints — assigning it and then making
  # the synchronous call in the same handle_event would never yield a render
  # between the two. The refund is recorded under the payment's row lock,
  # scoped to the host, so a forged or raced request still cannot refund
  # another host's payment, and a second submit while it is pending is
  # refused (`:refund_in_progress`) rather than refunding twice. The task is
  # named by the payment so that a crashed one can still be traced to it.
  defp process_refund(socket, payment, amount_cents) do
    user_id = socket.assigns.current_user.id

    {:noreply,
     start_async(
       socket,
       {:issue_refund, payment.id},
       Tasks.with_context(fn ->
         MeetingPayments.refund_now(payment, amount_cents, :host, host_user_id: user_id)
       end)
     )}
  end

  @impl Phoenix.LiveComponent
  def handle_async(:check_connect_status, result, socket) do
    socket = assign(socket, :checking_status, false)

    case result do
      {:ok, :ok} ->
        socket = assign_payments_state(socket, socket.assigns.current_user)
        if needs_onboarding?(socket.assigns.connect_account), do: still_incomplete_notice()
        {:noreply, socket}

      {:ok, {:error, :rate_limited, message}} ->
        Flash.error(message)
        {:noreply, socket}

      _failed ->
        Flash.error(
          dgettext(
            "dashboard_payments",
            "Could not reach Stripe to check your account. Please try again."
          )
        )

        {:noreply, socket}
    end
  end

  def handle_async({:issue_refund, _payment_id}, {:ok, {:ok, _refund}}, socket) do
    Flash.info(
      dgettext(
        "dashboard_payments",
        "Refund issued. The attendee will receive a confirmation email."
      )
    )

    {:noreply, refund_settled(socket)}
  end

  def handle_async({:issue_refund, _payment_id}, {:ok, {pending, _refund}}, socket)
      when pending in [:pending, :stuck] do
    refund_submitted(socket)
  end

  def handle_async({:issue_refund, _payment_id}, {:ok, {:error, reason}}, socket) do
    handle_refund_failure(socket, reason)
  end

  # The refund is recorded, with the job that retries it, before Stripe is
  # called, so a task that crashed may have left one pending. Telling the host
  # to try again then would invite a second refund on top of it.
  def handle_async({:issue_refund, payment_id}, {:exit, reason}, socket) do
    case BookingPayments.get_payment_for_host(payment_id, socket.assigns.current_user.id) do
      {:ok, payment} ->
        if MeetingPayments.refund_pending?(payment),
          do: refund_submitted(socket),
          else: handle_refund_failure(socket, reason)

      {:error, :not_found} ->
        handle_refund_failure(socket, reason)
    end
  end

  # Recorded, and Tymeslot keeps trying: the host is not invited to retry.
  defp refund_submitted(socket) do
    Flash.info(
      dgettext(
        "dashboard_payments",
        "Refund submitted. Stripe has not confirmed it yet; Tymeslot keeps trying and emails the attendee once it goes through."
      )
    )

    {:noreply, refund_settled(socket)}
  end

  defp handle_refund_failure(socket, reason) do
    Flash.error(refund_error_message(reason))
    {:noreply, assign(socket, :refund_submitting, false)}
  end

  defp refund_settled(socket) do
    socket
    |> ModalHook.hide_modal(:refund)
    |> assign(:refund_submitting, false)
    |> assign_payments_state(socket.assigns.current_user)
  end

  # Mutation handlers always want a fresh reload of everything (the account
  # itself may have just changed), so they call the 2-arity form.
  defp assign_payments_state(socket, user), do: assign_payments_state(socket, user, %{})

  # `update/2` passes the raw incoming assigns: when the integrations hub has
  # already loaded the connect account for its active tab child, reuse it
  # instead of re-querying the same row. Falls back to loading independently
  # when mounted standalone via the `:payments` dashboard action (no
  # `connect_account` assign present).
  defp assign_payments_state(socket, user, assigns) do
    connect_account =
      case assigns do
        %{connect_account: connect_account} -> connect_account
        _no_connect_account -> MeetingPayments.get_connect_account_for_user(user.id)
      end

    socket
    |> assign(:connect_account, connect_account)
    |> assign(:payments, BookingPayments.list_payments_for_host(user.id))
    |> assign(:outstanding_refunds, BookingPayments.list_outstanding_refunds_for_host(user.id))
    |> assign(
      :outstanding_refunds_summary,
      BookingPayments.outstanding_refunds_summary_for_host(user.id)
    )
    |> assign(:stats, BookingPayments.lifetime_stats_for_host(user.id))
    |> assign_open_checkouts(user)
  end

  # A settling payment is pending too, and the disconnect dialog says
  # something else of each, so neither is counted as the other.
  defp assign_open_checkouts(socket, user) do
    settling = BookingPayments.count_settling_payments_for_host(user.id)
    pending = BookingPayments.count_pending_payments_for_host(user.id)

    assign(socket,
      pending_payments_count: max(pending - settling, 0),
      settling_payments_count: settling
    )
  end

  defp parse_refund_error_message(:choose_type),
    do: dgettext("dashboard_payments", "Choose a refund type.")

  defp parse_refund_error_message(:invalid_amount),
    do: dgettext("dashboard_payments", "Enter a valid refund amount.")

  defp parse_refund_error_message(:exceeds_remaining),
    do: dgettext("dashboard_payments", "Amount exceeds the remaining refundable balance.")

  defp refund_error_message(:outside_refund_window),
    do:
      dgettext(
        "dashboard_payments",
        "Refunds older than 60 days must be processed in your Stripe dashboard."
      )

  defp refund_error_message(:already_refunded),
    do: dgettext("dashboard_payments", "This payment has already been fully refunded.")

  defp refund_error_message(:under_dispute),
    do:
      dgettext(
        "dashboard_payments",
        "This payment is under dispute and must be handled in your Stripe dashboard."
      )

  defp refund_error_message(:invalid_amount),
    do:
      dgettext(
        "dashboard_payments",
        "Refund amount must be greater than zero and within the remaining balance."
      )

  defp refund_error_message(:not_paid),
    do:
      dgettext(
        "dashboard_payments",
        "This booking has not been paid yet, so it cannot be refunded."
      )

  defp refund_error_message(:refund_in_progress),
    do: dgettext("dashboard_payments", "A refund for this payment is already being processed.")

  defp refund_error_message(:refund_failed),
    do:
      dgettext(
        "dashboard_payments",
        "Stripe declined this refund. Check the payment in your Stripe dashboard."
      )

  defp refund_error_message(:missing_charge),
    do:
      dgettext(
        "dashboard_payments",
        "Stripe has not yet captured a charge for this booking. Try again in a moment."
      )

  defp refund_error_message(_other),
    do:
      dgettext(
        "dashboard_payments",
        "Something went wrong while issuing the refund. Please try again."
      )
end
