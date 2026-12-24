defmodule Tymeslot.MeetingTypes.AddressRepairTest do
  @moduledoc """
  Which of several meeting types sharing an address keeps it, and that the
  others become reachable at a link of their own.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :meeting_types

  import Tymeslot.ConfigTestHelpers

  alias Tymeslot.Features.DefaultAccessChecker
  alias Tymeslot.MeetingTypes
  alias Tymeslot.MeetingTypes.AddressRepair
  alias Tymeslot.Repo

  @generated ~r/\A[a-z2-7]{13}\z/

  defmodule NoGroupsChecker do
    @moduledoc false
    @behaviour Tymeslot.Features.CheckerBehaviour

    @impl Tymeslot.Features.CheckerBehaviour
    def check_access(_user_id, :group_bookings_allowed), do: {:error, :insufficient_plan}
    def check_access(_user_id, _feature), do: :ok
  end

  defmodule FailingChecker do
    @moduledoc false
    @behaviour Tymeslot.Features.CheckerBehaviour

    @impl Tymeslot.Features.CheckerBehaviour
    def check_access(_user_id, _feature), do: raise("checker down")
  end

  setup do
    with_scoped_config(:tymeslot,
      feature_access_checker: DefaultAccessChecker,
      meeting_payments_enabled: true
    )

    user = insert(:user)
    %{user: user, profile: insert(:profile, user: user)}
  end

  defp type(user, name, attrs \\ []),
    do: insert(:meeting_type, [user: user, name: name] ++ attrs)

  defp slug_of(type), do: Repo.reload!(type).slug

  defp opened(user, address) do
    case MeetingTypes.find_by_slug(user.id, address) do
      nil -> nil
      type -> type.id
    end
  end

  test "the address keeps opening its type, and every other type gets a link that opens it",
       %{user: user} do
    third = type(user, "1 - 1 Coaching", sort_order: 3)
    second = type(user, "1-1 Coaching", sort_order: 2)
    first = type(user, "1:1 Coaching", sort_order: 1)
    alone = type(user, "Intro", sort_order: 0)

    assert opened(user, "1-1-coaching") == first.id

    assert AddressRepair.run() == %{moved: 2, failed_hosts: 0}

    assert opened(user, "1-1-coaching") == first.id
    assert {slug_of(first), slug_of(alone)} == {nil, nil}

    for moved <- [second, third] do
      assert slug_of(moved) =~ @generated
      assert opened(user, slug_of(moved)) == moved.id
    end

    # A second run finds nothing to do.
    assert AddressRepair.run() == %{moved: 0, failed_hosts: 0}
  end

  test "a type with that custom link keeps it over one earlier in the host's order", %{user: user} do
    named = type(user, "Coaching", sort_order: 0)
    linked = type(user, "Secret", slug: "coaching", is_private: true, sort_order: 5)

    AddressRepair.run()

    assert slug_of(linked) == "coaching"
    assert slug_of(named) =~ @generated
    assert opened(user, "coaching") == linked.id
  end

  test "names spelt alike are separated as well", %{user: user} do
    first = type(user, "Дзвінок 30", sort_order: 0)
    second = type(user, "Зустріч 30", sort_order: 1)

    AddressRepair.run()

    assert slug_of(first) == nil
    assert slug_of(second) =~ @generated
  end

  test "a switched-off type gives way to one that is on, its custom link included", %{user: user} do
    off = type(user, "Off", slug: "coaching", is_active: false, sort_order: 0)
    on = type(user, "Coaching", sort_order: 1)

    AddressRepair.run()

    assert slug_of(on) == nil
    assert slug_of(off) =~ @generated
    assert opened(user, "coaching") == on.id
  end

  test "a paused group type gives way to the type the address opens", %{user: user} do
    with_scoped_config(:tymeslot, :feature_access_checker, NoGroupsChecker)
    paused = type(user, "Work: shop", max_participants: 5, sort_order: 0)
    open = type(user, "Work shop", sort_order: 1)

    AddressRepair.run()

    assert slug_of(open) == nil
    assert slug_of(paused) =~ @generated
  end

  test "a paid type that cannot be sold gives way to the type the address opens", %{user: user} do
    paid =
      type(user, "Con: sult", payment_required: true, price_cents: 5000, sort_order: 0)

    free = type(user, "Con sult", sort_order: 1)

    AddressRepair.run()

    assert slug_of(free) == nil
    assert slug_of(paid) =~ @generated
  end

  test "an address that opens no type stays with one that is switched on", %{user: user} do
    with_scoped_config(:tymeslot, :feature_access_checker, NoGroupsChecker)
    off = type(user, "Work shop", is_active: false, sort_order: 0)
    paused = type(user, "Work: shop", max_participants: 5, sort_order: 1)

    AddressRepair.run()

    assert slug_of(paused) == nil
    assert slug_of(off) =~ @generated
  end

  test "types of different hosts may share an address, and a host needs no profile", %{user: user} do
    other = insert(:user)
    mine = type(user, "Coaching")
    theirs = type(other, "Coaching", sort_order: 0)
    theirs_too = type(other, "Coaching!", sort_order: 1)

    assert AddressRepair.run() == %{moved: 1, failed_hosts: 0}

    assert {slug_of(mine), slug_of(theirs)} == {nil, nil}
    assert slug_of(theirs_too) =~ @generated
  end

  @tag :capture_log
  test "a host whose access cannot be checked is left for a later run", %{user: user} do
    types = [type(user, "Coaching", sort_order: 0), type(user, "Coaching!", sort_order: 1)]

    with_scoped_config(:tymeslot, :feature_access_checker, FailingChecker)
    assert AddressRepair.run() == %{moved: 0, failed_hosts: 1}
    assert Enum.map(types, &slug_of/1) == [nil, nil]

    with_scoped_config(:tymeslot, :feature_access_checker, DefaultAccessChecker)
    assert AddressRepair.run() == %{moved: 1, failed_hosts: 0}
  end

  test "every host is reached when there are more than one batch of them" do
    now = DateTime.utc_now(:second)
    user_ids = for _n <- 1..501, do: insert(:user).id

    rows =
      for user_id <- user_ids, name <- ["Coaching", "Coaching!"] do
        %{user_id: user_id, name: name, duration_minutes: 30, inserted_at: now, updated_at: now}
      end

    {1002, _rows} = Repo.insert_all(MeetingTypes.MeetingTypeSchema, rows)

    assert AddressRepair.run() == %{moved: 501, failed_hosts: 0}
  end
end
