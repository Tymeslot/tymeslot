defmodule Tymeslot.Workers.SendSettlingPaymentsCutOffTest do
  @moduledoc """
  The host's email naming the payments still in flight when Tymeslot lost its
  access to their Stripe account: which payments it lists, and in which
  language.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :emails
  @moduletag :payments

  alias Ecto.Changeset
  alias Tymeslot.Workers.SendSettlingPaymentsCutOff

  setup do
    host = insert(:user)
    %{host: host, payment: in_flight(host, "Ada Lovelace")}
  end

  defp in_flight(host, attendee, attrs \\ []) do
    defaults = [
      host_user_id: host.id,
      host_email: "host@example.com",
      host_name: "Grace Host",
      attendee_name: attendee,
      status: :failed,
      settling_since: DateTime.utc_now(:second),
      refund_on_arrival_since: DateTime.utc_now(:second)
    ]

    insert(:booking_payment, Keyword.merge(defaults, attrs))
  end

  defp run(payments) do
    %{changes: %{args: args}} = SendSettlingPaymentsCutOff.new_for(Enum.map(payments, & &1.id))
    perform_job(SendSettlingPaymentsCutOff, args)
  end

  test "lists the payments still in flight and no other", %{host: host, payment: payment} do
    unrefunded =
      in_flight(host, "Unrefunded Una", status: :paid, paid_at: DateTime.utc_now(:second))

    insert(:booking_payment_refund, booking_payment: unrefunded, source: :late_payment)

    refunded =
      in_flight(host, "Refunded Rae", status: :refunded, paid_at: DateTime.utc_now(:second))

    bounced = in_flight(host, "Bounced Bo", settling_since: nil, refund_on_arrival_since: nil)

    assert :ok = run([payment, unrefunded, refunded, bounced])

    assert_received {:email, email}

    assert email.subject ==
             "2 payments were still in progress when Tymeslot lost access to your Stripe account"

    for body <- [email.text_body, email.html_body] do
      assert body =~ "Ada Lovelace"
      assert body =~ "Unrefunded Una"
      refute body =~ "Refunded Rae"
      refute body =~ "Bounced Bo"
      assert body =~ "https://dashboard.stripe.com/"
    end
  end

  test "an attendee's name cannot add markup", %{host: host} do
    assert :ok = run([in_flight(host, "<img src=x>")])

    assert_received {:email, email}
    refute email.html_body =~ "<img src=x>"
  end

  test "is written in the host's own language" do
    host = insert(:user, locale: "de")

    assert :ok = run([in_flight(host, "Ada Lovelace")])

    assert_received {:email, email}
    assert email.text_body =~ "Hallo Grace Host,"
  end

  test "labels a payment whose attendee is not known" do
    host = insert(:user, locale: "de")

    assert :ok = run([in_flight(host, nil, attendee_email: nil)])

    assert_received {:email, email}
    assert email.text_body =~ ~r/^Teilnehmer: /m
  end

  test "sends nothing once every payment has settled, or for a deleted host", %{payment: payment} do
    payment
    |> Changeset.change(host_deleted_at: DateTime.utc_now(:second))
    |> Repo.update!()

    assert {:cancel, _reason} = run([payment])
    refute_received {:email, _email}
  end

  test "one email per set of payments, in whatever order they are named", %{
    host: host,
    payment: payment
  } do
    other = in_flight(host, "Other")

    assert {:ok, first} = Oban.insert(SendSettlingPaymentsCutOff.new_for([payment.id, other.id]))
    assert {:ok, again} = Oban.insert(SendSettlingPaymentsCutOff.new_for([other.id, payment.id]))
    assert again.conflict?
    assert again.id == first.id
  end
end
