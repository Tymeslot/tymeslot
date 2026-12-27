defmodule Tymeslot.BookingPages.MeetingTypeAddressTest do
  @moduledoc """
  `/<username>/<x>` is one of the host's booking pages or one of their meeting
  types, never two of them: the meeting type side of the check, whose page
  side is in `Tymeslot.BookingPagesTest`.
  """
  use Tymeslot.DataCase, async: true

  @moduletag :meeting_types
  @moduletag :profiles

  import Tymeslot.Factory

  alias Tymeslot.BookingPages
  alias Tymeslot.MeetingTypes
  alias Tymeslot.Repo

  @clash "is already the address of one of your booking pages"
  @type_clash "is already the address of one of your meeting types"

  setup do
    user = insert(:user)
    profile = insert(:profile, user: user, username: "joern-17")
    page = insert(:booking_page, profile: profile, slug: "coaching")
    %{user: user, profile: profile, page: page}
  end

  defp attrs(user, extra),
    do: Map.merge(%{name: "Intro", duration_minutes: 30, user_id: user.id}, extra)

  describe "creating a meeting type" do
    test "whose name gives a page's slug is refused on the name", %{user: user} do
      assert {:error, changeset} =
               MeetingTypes.create_meeting_type(attrs(user, %{name: "Coaching"}))

      assert {@clash, _opts} = changeset.errors[:name]
      assert MeetingTypes.get_all_meeting_types(user.id) == []
    end

    test "whose transliterated name gives a page's slug is refused on the name", %{
      user: user,
      profile: profile
    } do
      insert(:booking_page, profile: profile, slug: "konsultatsiia")

      assert {:error, changeset} =
               MeetingTypes.create_meeting_type(attrs(user, %{name: "Консультація"}))

      assert {@clash, _opts} = changeset.errors[:name]
    end

    test "whose custom slug is a page's is refused on the slug", %{user: user} do
      assert {:error, changeset} =
               MeetingTypes.create_meeting_type(attrs(user, %{slug: "coaching"}))

      assert {@clash, _opts} = changeset.errors[:slug]
    end

    test "with another host's page slug goes ahead", %{user: user} do
      insert(:booking_page, slug: "mentoring")

      assert {:ok, _type} = MeetingTypes.create_meeting_type(attrs(user, %{name: "Mentoring"}))
    end

    test "for a user with no profile goes ahead" do
      user = insert(:user)

      assert {:ok, _type} = MeetingTypes.create_meeting_type(attrs(user, %{name: "Coaching"}))
    end

    test "on a former page address takes it, ending the redirect", %{
      user: user,
      profile: profile,
      page: page
    } do
      {:ok, _page} = BookingPages.update_details(page, %{"slug" => "coaching-pages"})
      assert {:moved, "coaching-pages"} = BookingPages.locate(profile, "coaching")

      assert {:ok, _type} = MeetingTypes.create_meeting_type(attrs(user, %{name: "Coaching"}))

      assert BookingPages.locate(profile, "coaching") == :error
    end
  end

  describe "updating a meeting type" do
    test "renamed to a page's slug is refused", %{user: user} do
      type = insert(:meeting_type, user: user, name: "Intro")

      assert {:error, changeset} = MeetingTypes.update_meeting_type(type, %{name: "Coaching"})
      assert {@clash, _opts} = changeset.errors[:name]
      assert Repo.reload!(type).name == "Intro"
    end

    test "keeping its slug is never a clash", %{user: user} do
      # As a race between the two checks would have left it.
      type = insert(:meeting_type, user: user, name: "Coaching")

      assert {:ok, %{description: "Still here"}} =
               MeetingTypes.update_meeting_type(type, %{description: "Still here"})
    end

    test "given a page's slug as its link is refused as taken", %{user: user} do
      type = insert(:meeting_type, user: user, name: "Intro")

      assert {:error, :slug_taken} = MeetingTypes.update_slug(type, "Coaching")
      assert Repo.reload!(type).slug == nil
    end

    test "cleared back to a name-derived slug that is a page's is refused", %{user: user} do
      type = insert(:meeting_type, user: user, name: "Coaching", slug: "coaching-call")

      assert {:error, :slug_taken} = MeetingTypes.update_slug(type, nil)
      assert Repo.reload!(type).slug == "coaching-call"
    end

    test "given a free slug goes ahead", %{user: user} do
      type = insert(:meeting_type, user: user, name: "Intro")

      assert {:ok, %{slug: "free-link"}} = MeetingTypes.update_slug(type, "free-link")
    end
  end

  describe "the address of another of the host's meeting types" do
    test "is refused to a new type on the name it comes from", %{user: user} do
      for {existing, name} <- [{"1:1 Coaching", "1-1 Coaching"}, {"Дзвінок 30", "Зустріч 30"}] do
        insert(:meeting_type, user: user, name: existing)

        assert {:error, changeset} = MeetingTypes.create_meeting_type(attrs(user, %{name: name}))
        assert {@type_clash, _opts} = changeset.errors[:name]
      end

      assert length(MeetingTypes.get_all_meeting_types(user.id)) == 2
    end

    test "is refused to a new type on the custom slug it comes from", %{user: user} do
      insert(:meeting_type, user: user, name: "Quick chat", is_active: false)

      assert {:error, changeset} =
               MeetingTypes.create_meeting_type(attrs(user, %{slug: "quick-chat"}))

      assert {@type_clash, _opts} = changeset.errors[:slug]
    end

    test "is refused to a new type whose name gives another's custom slug", %{user: user} do
      insert(:meeting_type, user: user, name: "Secret", slug: "intro", is_private: true)

      assert {:error, changeset} = MeetingTypes.create_meeting_type(attrs(user, %{}))
      assert {@type_clash, _opts} = changeset.errors[:name]
    end

    test "is refused to a renamed type", %{user: user} do
      insert(:meeting_type, user: user, name: "1:1 Coaching")
      type = insert(:meeting_type, user: user, name: "Intro")

      assert {:error, changeset} = MeetingTypes.update_meeting_type(type, %{name: "1-1 Coaching"})
      assert {@type_clash, _opts} = changeset.errors[:name]
      assert Repo.reload!(type).name == "Intro"
    end

    test "is refused to a type whose custom slug is cleared", %{user: user} do
      insert(:meeting_type, user: user, name: "1:1 Coaching")
      type = insert(:meeting_type, user: user, name: "1-1 Coaching", slug: "one-to-one")

      assert {:error, :slug_taken} = MeetingTypes.update_slug(type, nil)
      assert Repo.reload!(type).slug == "one-to-one"
    end

    test "is refused for a user with no profile as well" do
      user = insert(:user)
      insert(:meeting_type, user: user, name: "1:1 Coaching")

      assert {:error, changeset} =
               MeetingTypes.create_meeting_type(attrs(user, %{name: "1-1 Coaching"}))

      assert {@type_clash, _opts} = changeset.errors[:name]
    end

    test "is no matter where it is another host's", %{user: user} do
      insert(:meeting_type, name: "1:1 Coaching")

      assert {:ok, _type} =
               MeetingTypes.create_meeting_type(attrs(user, %{name: "1-1 Coaching"}))
    end

    test "may be kept by a type that shares it already", %{user: user} do
      insert(:meeting_type, user: user, name: "1:1 Coaching")
      type = insert(:meeting_type, user: user, name: "1-1 Coaching")

      assert {:ok, %{name: "1 - 1 Coaching", description: "Still here"}} =
               MeetingTypes.update_meeting_type(type, %{
                 name: "1 - 1 Coaching",
                 description: "Still here"
               })
    end

    test "is reported as the name being taken where the names are the same", %{user: user} do
      insert(:meeting_type, user: user, name: "Intro")

      assert {:error, changeset} = MeetingTypes.create_meeting_type(attrs(user, %{}))
      assert {message, _opts} = changeset.errors[:name] || changeset.errors[:user_id]
      refute message == @type_clash
    end
  end

  test "a new default type gets a link of its own when its name's is taken", %{user: user} do
    insert(:meeting_type, user: user, name: "Intro call!", is_active: false, is_archived: true)

    assert {:ok, %{name: "Intro call", slug: slug}} =
             MeetingTypes.create_default_meeting_type(user.id)

    assert slug =~ ~r/\A[a-z2-7]{13}\z/
  end

  test "the seeded default type gets a link of its own when its name's is taken", %{user: user} do
    insert(:meeting_type, user: user, name: "Intro call!")

    :ok = MeetingTypes.seed_default_meeting_types(user.id)

    seeded = Enum.find(MeetingTypes.get_all_meeting_types(user.id), &(&1.name == "Intro call"))
    assert seeded.slug =~ ~r/\A[a-z2-7]{13}\z/
  end

  test "a custom slug may not be a path routed beneath a type", %{user: user} do
    assert {:error, changeset} =
             MeetingTypes.create_meeting_type(attrs(user, %{slug: "thank-you"}))

    assert {"is reserved", _opts} = changeset.errors[:slug]
  end
end
