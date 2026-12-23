defmodule Tymeslot.Migrations.GiveUnreachableMeetingTypesASlugTest do
  @moduledoc """
  Value-correctness regression for
  `20261223163010_give_unreachable_meeting_types_a_slug`: which meeting types
  it gives a custom slug, and that it leaves every other one alone.

  The migration writes no DDL, so its rows stay in the test's sandbox
  transaction.
  """

  use Tymeslot.DataCase, async: false

  @moduletag :database
  @moduletag :migrations
  @moduletag :meeting_types
  @moduletag sync: :migrations

  alias Tymeslot.BookingPages.BookingPageRedirectQueries
  alias Tymeslot.MeetingTypes
  alias Tymeslot.MeetingTypes.MeetingTypeSchema
  alias Tymeslot.Repo
  alias Tymeslot.Test.MigrationRunner

  @version 20_261_223_163_010
  @generated ~r/\A[a-z2-7]{13}\z/

  setup do
    user = insert(:user)
    %{user: user, profile: insert(:profile, user: user)}
  end

  defp slug_of(type), do: Repo.reload!(type).slug

  test "names nothing can be spelt from get a slug of their own, switched off or not", %{
    user: user
  } do
    types =
      for {name, extra} <- [
            {"🎉", []},
            {"🎉🎉", [is_active: false]},
            {"日本語", [is_archived: true]},
            {"— !", [slug: ""]},
            {" ", []}
          ],
          do: insert(:meeting_type, [user: user, name: name] ++ extra)

    MigrationRunner.replay!(@version)

    slugs = Enum.map(types, &slug_of/1)
    assert Enum.reject(slugs, &(&1 =~ @generated)) == []
    assert Enum.uniq(slugs) == slugs

    # A second run finds nothing to do.
    MigrationRunner.replay!(@version)
    assert Enum.map(types, &slug_of/1) == slugs
  end

  test "types with an address keep it", %{user: user} do
    kept = [
      {insert(:meeting_type, user: user, name: "Консультація"), "konsultatsiia"},
      {insert(:meeting_type, user: user, name: "Дзвінок 30"), "30"},
      {insert(:meeting_type, user: user, name: "Café"), "caf"},
      {insert(:meeting_type, user: user, name: "🎈", slug: "party"), "party"}
    ]

    stored = Enum.map(kept, fn {type, _address} -> slug_of(type) end)

    MigrationRunner.replay!(@version)

    assert Enum.map(kept, fn {type, _address} -> slug_of(type) end) == stored

    for {type, address} <- kept,
        do: assert(MeetingTypes.effective_slug(Repo.reload!(type)) == address)
  end

  test "a transliteration that already leads elsewhere, or is reserved, is not used", %{
    user: user,
    profile: profile
  } do
    page = insert(:booking_page, profile: profile, slug: "konsultatsiia")
    :ok = BookingPageRedirectQueries.put(profile.id, "zustrich", page.id)
    named = insert(:meeting_type, user: user, name: "Dzvinok")
    linked = insert(:meeting_type, user: user, name: "Coaching", slug: "kouchynh")

    clashing =
      for name <- ["Консультація", "Зустріч", "Дзвінок", "Коучинг", "Полл"],
          do: insert(:meeting_type, user: user, name: name)

    MigrationRunner.replay!(@version)

    assert Enum.reject(clashing, &(slug_of(&1) =~ @generated)) == []
    assert slug_of(named) == nil
    assert slug_of(linked) == "kouchynh"
  end

  test "of two names spelt the same, the older type keeps the address", %{user: user} do
    older = insert(:meeting_type, user: user, name: "Зустріч")
    newer = insert(:meeting_type, user: user, name: "Зустріч!")
    another_host = insert(:meeting_type, user: insert(:user), name: "Зустріч")

    MigrationRunner.replay!(@version)

    assert slug_of(older) == nil
    assert slug_of(newer) =~ @generated
    assert slug_of(another_host) == nil
  end

  # The migration carries its own copy of the letter table; every letter of it
  # must spell as the app spells it, or a clash would be missed.
  test "spells every letter as the app does", %{user: user, profile: profile} do
    letters = String.graphemes("абвгґдеєжзиіїйклмнопрстуфхцчшщьюяёыэъ'’ʼäöüßłđøæœéñ")

    # Some letters are spelt by their place in the word.
    placed = letters ++ Enum.map(letters, &("в" <> &1)) ++ ["зг", "в'є", "в’я", "вʼю", "'є", "«ї"]

    types =
      for {letter, index} <- Enum.with_index(placed) do
        # The runs of "н" and "т" keep a silent letter from leaving the name
        # empty, and the names from being spelt alike.
        name =
          letter <>
            String.duplicate("н", rem(index, 10) + 1) <> String.duplicate("т", div(index, 10) + 1)

        type = insert(:meeting_type, user: user, name: name)
        insert(:booking_page, profile: profile, slug: MeetingTypes.effective_slug(type))
        type
      end

    MigrationRunner.replay!(@version)

    assert Enum.reject(types, &(slug_of(&1) =~ @generated)) == []
  end

  test "every row is reached when there are more than one batch of them", %{user: user} do
    now = DateTime.utc_now(:second)

    rows =
      for n <- 1..501 do
        %{
          user_id: user.id,
          name: String.duplicate("!", rem(n, 25) + 1) <> String.duplicate("?", div(n, 25)),
          duration_minutes: 30,
          inserted_at: now,
          updated_at: now
        }
      end

    # Rows of the test itself, not of a migration.
    # excellent_migrations:safety-assured-for-next-line operation_insert
    {501, _rows} = Repo.insert_all(MeetingTypeSchema, rows)

    MigrationRunner.replay!(@version)

    slugs = user.id |> MeetingTypes.get_all_meeting_types() |> Enum.map(& &1.slug)
    assert length(slugs) == 501
    assert Enum.reject(slugs, &(is_binary(&1) and &1 =~ @generated)) == []
  end
end
