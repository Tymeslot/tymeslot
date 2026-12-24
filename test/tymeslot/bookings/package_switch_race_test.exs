defmodule Tymeslot.Bookings.PackageSwitchRaceTest do
  @moduledoc """
  One date booked while the host makes the type's dates one package, on
  real connections staged by `Tymeslot.Test.RaceConductor` (see its
  moduledoc for why the module is synchronous and why `on_exit` deletes
  what it committed).

  Whichever commits first decides: a booking leaves the dates to be booked
  one by one, and the package leaves the booking without a seat or a hold.
  """

  use Tymeslot.DataCase, async: false

  @moduletag :bookings
  @moduletag :payments
  @moduletag :integration
  @moduletag sync: :sandbox

  import Ecto.Query, only: [from: 2]
  import Mox
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.PackageTestHelpers
  import Tymeslot.Test.RaceConductor, only: [insert_into: 1, overlapping: 3, unboxed: 1]

  alias Ecto.Changeset
  alias Tymeslot.Auth.UserSchema
  alias Tymeslot.Bookings.Create
  alias Tymeslot.CalendarMock
  alias Tymeslot.MeetingPayments.BookingPaymentSchema
  alias Tymeslot.MeetingPayments.ConnectAccountSchema
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Meetings.Seats
  alias Tymeslot.MeetingTypes
  alias Tymeslot.PaidSeriesTestHelpers, as: Paid
  alias Tymeslot.Repo
  alias Tymeslot.Test.RaceConductor

  setup :set_mox_from_context

  setup do
    with_scoped_config(:tymeslot,
      feature_access_checker: Tymeslot.Features.DefaultAccessChecker,
      meeting_payments_enabled: true
    )

    stub(CalendarMock, :get_events_for_range_fresh, fn _user_id, _start, _end -> {:ok, []} end)

    stub(CalendarMock, :get_booking_integration_info, fn _context -> {:error, :no_integration} end)

    RaceConductor.attach_parking()

    last_job_id = unboxed(fn -> Repo.aggregate(Oban.Job, :max, :id) || 0 end)
    host = unboxed(fn -> Paid.paid_host() end)
    host_id = host.user.id

    on_exit(fn ->
      unboxed(fn ->
        Repo.delete_all(from(j in Oban.Job, where: j.id > ^last_job_id))
        Repo.delete_all(from(p in BookingPaymentSchema, where: p.host_user_id == ^host_id))
        Repo.delete_all(from(m in MeetingSchema, where: m.organizer_user_id == ^host_id))
        Repo.delete_all(from(a in ConnectAccountSchema, where: a.user_id == ^host_id))
        Repo.delete_all(from(u in UserSchema, where: u.id == ^host_id))
      end)
    end)

    %{host: host}
  end

  defp dated_type(host, attrs) do
    unboxed(fn ->
      type = package_type(host, [series_mode: nil] ++ attrs)
      %{type: type, date: plan!(type, at(5)), other: plan!(type, at(12))}
    end)
  end

  defp switching(type) do
    fn ->
      MeetingTypes.update_meeting_type(type, %{series_mode: :package},
        price_settable: true,
        host_charges_enabled: true
      )
    end
  end

  defp switched,
    do: &(&1[:source] == "meeting_types" and String.starts_with?(&1[:query], "UPDATE"))

  defp booking(type) do
    fn ->
      Create.execute(
        %{
          date: Date.add(Date.utc_today(), 5),
          time: "10:00",
          duration: "60min",
          user_timezone: "Etc/UTC",
          organizer_user_id: type.user_id,
          meeting_type_id: type.id
        },
        %{"name" => "Ada Lovelace", "email" => "ada@example.com", "message" => ""}
      )
    end
  end

  defp stored_mode(type), do: unboxed(fn -> Repo.reload!(type).series_mode end)
  defp seats(date), do: unboxed(fn -> Seats.seats_occupied(date.id) end)

  describe "a free date" do
    setup ctx, do: dated_type(ctx.host, [])

    test "is refused once the dates became a package", ctx do
      assert {{:ok, _package}, {:error, :package_only}} =
               overlapping(switching(ctx.type), switched(), booking(ctx.type))

      assert stored_mode(ctx.type) == :package
      assert seats(ctx.date) == 0
    end

    test "booked first keeps the dates from becoming a package", ctx do
      assert {{:ok, _meeting}, {:error, %Changeset{errors: [series_mode: _refusal]}}} =
               overlapping(
                 booking(ctx.type),
                 insert_into("meeting_participants"),
                 switching(ctx.type)
               )

      assert stored_mode(ctx.type) == nil
      assert seats(ctx.date) == 1
    end
  end

  describe "a paid date" do
    setup ctx, do: dated_type(ctx.host, payment_required: true, price_cents: 2_500)

    test "is not held once the dates became a package, and opens no checkout", ctx do
      assert {{:ok, _package}, {:error, :package_only}} =
               overlapping(switching(ctx.type), switched(), booking(ctx.type))

      assert stored_mode(ctx.type) == :package
      assert seats(ctx.date) == 0
    end

    test "held first keeps the dates from becoming a package", ctx do
      Paid.expect_checkout()

      assert {{:ok, :payment_required, %{seat_hold: _hold}},
              {:error, %Changeset{errors: [series_mode: _refusal]}}} =
               overlapping(booking(ctx.type), insert_into("seat_holds"), switching(ctx.type))

      assert stored_mode(ctx.type) == nil
      assert seats(ctx.date) == 1
    end
  end
end
