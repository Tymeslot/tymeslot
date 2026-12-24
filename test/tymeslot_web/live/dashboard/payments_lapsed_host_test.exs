defmodule TymeslotWeb.Dashboard.PaymentsLapsedHostTest do
  @moduledoc """
  A host whose plan no longer includes meeting payments still owes the
  refunds for payments already taken. The refund failed email sends them to
  their payments, and from there they must be able to refund through
  Tymeslot, which is the only way the platform fee goes back with the money.
  """
  use TymeslotWeb.LiveCase, async: true

  @moduletag :payments
  @moduletag :integration

  import Tymeslot.ConfigTestHelpers
  import Tymeslot.DashboardTestHelpers
  import Tymeslot.Factory

  alias Ecto.Changeset
  alias Tymeslot.Emails.Templates.RefundFailed
  alias Tymeslot.Emails.Templates.RefundFailed.RefundContext
  alias Tymeslot.Features.DefaultAccessChecker
  alias Tymeslot.MeetingPayments
  alias Tymeslot.MeetingTypes
  alias Tymeslot.Repo
  alias Tymeslot.StripeConnectTestHelpers
  alias Tymeslot.StripeStub
  alias Tymeslot.StripeStubResponses

  defmodule LapsedPlanChecker do
    @behaviour Tymeslot.Features.CheckerBehaviour
    @impl Tymeslot.Features.CheckerBehaviour
    def check_access(_user_id, :meeting_payments), do: {:error, :insufficient_plan}
    def check_access(_user_id, _feature), do: :ok
  end

  @plan "Meeting payments require an upgraded plan."

  setup :setup_dashboard_user

  setup %{user: user} do
    with_scoped_config(:tymeslot, :feature_access_checker, LapsedPlanChecker)

    account =
      insert(:connect_account,
        user: user,
        provider_account_id: "acct_lapsed",
        default_currency: "eur",
        details_submitted: true,
        charges_enabled: true,
        payouts_enabled: true
      )

    payment =
      insert(:paid_booking_payment,
        host_user_id: user.id,
        host_email: user.email,
        provider_account_id: account.provider_account_id,
        attendee_email: "outofpocket@example.com",
        amount_cents: 5000,
        application_fee_cents: 25,
        currency: "eur",
        meeting: insert(:cancelled_meeting, cancelled_at: DateTime.utc_now(:second))
      )

    %{account: account, payment: payment}
  end

  # The path of the email's "Open payments" button, as the host's browser
  # would request it.
  defp payments_link(user, payment) do
    email =
      RefundFailed.render(%RefundContext{
        host_email: user.email,
        host_user_id: user.id,
        amount_cents: payment.amount_cents,
        currency: payment.currency,
        attendee_email: payment.attendee_email
      })

    [link] =
      ~r{href="([^"]+/dashboard/payments[^"]*)"}
      |> Regex.scan(email.html_body, capture: :all_but_first)
      |> List.flatten()
      |> Enum.uniq()

    uri = URI.parse(link)
    if uri.query, do: "#{uri.path}?#{uri.query}", else: uri.path
  end

  test "the email's link opens the refunds owed, and the refund goes through with its fee",
       %{conn: conn, user: user, payment: payment} do
    StripeStub.stub(:create_refund, &StripeStubResponses.refund(&1, "re_LAPSED"))

    {:ok, view, _html} = conn |> live(payments_link(user, payment)) |> follow_redirect(conn)

    # The tab says why payments are limited; the redirect does not repeat it.
    assert has_element?(view, "#payments-settle-only", @plan)
    refute has_element?(view, "#app-flash-group-error", @plan)

    refund_button = "#outstanding-refunds button[phx-value-id='#{payment.id}']"
    view |> element(refund_button) |> render_click()

    view
    |> form("#refund-form", %{"refund_type" => "full"})
    |> render_submit()

    render_async(view, 5_000)

    assert [%{form: form}] = StripeStub.requests(:create_refund)
    assert form["amount"] == "5000"
    assert form["refund_application_fee"] == "true"

    assert Repo.reload!(payment).status == :refunded
    assert has_element?(view, "#app-flash-group-info", "Refund issued.")
    refute has_element?(view, refund_button)
  end

  # The screen settles its access when it loads. A plan that lapses while it
  # is open still offers the currency buttons, so the refusal comes from the
  # context, and the host is told why rather than that something went wrong.
  test "a currency change after the plan lapsed on an open screen is refused with the reason",
       %{conn: conn, user: user} do
    with_scoped_config(:tymeslot,
      feature_access_checker: DefaultAccessChecker,
      meeting_payments_enabled: true
    )

    paid = insert(:meeting_type, user: user, payment_required: true, price_cents: 5000)
    {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=payments")

    gbp = "#payments-settings button[phx-click='change_currency'][phx-value-currency='gbp']"
    refute has_element?(view, "#payments-settle-only")

    with_scoped_config(:tymeslot, :feature_access_checker, LapsedPlanChecker)
    view |> element(gbp) |> render_click()

    assert has_element?(view, "#app-flash-group-error", @plan)
    assert MeetingPayments.account_currency(user.id) == "eur"
    assert MeetingTypes.get_meeting_type(paid.id, user.id).price_cents == 5000
  end

  # The hub's restricted banner sends the host here; the restriction can block
  # the refunds they owe, so they must see why and be able to re-check once
  # they have resolved it in Stripe.
  test "a restricted account shows its reason, and Check again reads it back from Stripe",
       %{conn: conn, account: account} do
    account
    |> Changeset.change(charges_enabled: false, disabled_reason: "requirements.past_due")
    |> Repo.update!()

    StripeConnectTestHelpers.expect_retrieve("acct_lapsed", %{
      "charges_enabled" => true,
      "payouts_enabled" => true,
      "details_submitted" => true,
      "default_currency" => "eur"
    })

    {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=payments")

    check_again = "#payments-settle-only #stripe-connect-check-again"
    assert has_element?(view, "#payments-settle-only", "Reason: requirements.past_due")
    assert has_element?(view, check_again)

    view |> element(check_again) |> render_click()
    render_async(view, 5_000)

    assert %{charges_enabled: true, disabled_reason: nil} = Repo.reload!(account)
    refute has_element?(view, "#payments-settle-only", "Reason:")
    refute has_element?(view, check_again)
  end
end
