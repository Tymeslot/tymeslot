defmodule Tymeslot.BookingPagesTest do
  use Tymeslot.DataCase, async: true

  @moduletag :profiles

  import ExUnit.CaptureLog
  import Tymeslot.Factory

  alias Tymeslot.BookingPages
  alias Tymeslot.Repo
  alias Tymeslot.ThemeCustomizations

  setup do
    user = insert(:user)
    profile = insert(:profile, user: user, username: "joern-15", booking_theme: "2")
    %{user: user, profile: profile}
  end

  describe "create/2" do
    test "creates a page on the profile's theme with its colours copied", %{profile: profile} do
      insert(:theme_customization, profile: profile, theme_id: "2", color_scheme: "ocean")

      assert {:ok, page} =
               BookingPages.create(profile, %{"name" => "einfachISO", "slug" => " EinfachISO "})

      assert page.slug == "einfachiso"
      assert page.booking_theme == "2"
      assert page.booking_text_enabled == false

      assert %{settings: %{"color_scheme" => "ocean"}} =
               ThemeCustomizations.get_by_profile_and_theme({profile.id, page.id}, "2")
    end

    # A row saved under rules since tightened (a retired scheme or preset)
    # reaches the page as the profile's page shows it: that option at its
    # default, every other option copied.
    test "copies a colour row the current rules reject with that option's default", %{
      profile: profile
    } do
      insert(:theme_customization, profile: profile, theme_id: "2", color_scheme: "ocean")

      insert(:theme_customization,
        profile: profile,
        theme_id: "1",
        color_scheme: "no-such",
        background_value: "gradient_3"
      )

      assert {:ok, page} =
               BookingPages.create(profile, %{"name" => "einfachISO", "slug" => "einfachiso"})

      assert %{settings: %{"color_scheme" => "ocean"}} =
               ThemeCustomizations.get_by_profile_and_theme({profile.id, page.id}, "2")

      assert %{settings: %{"color_scheme" => "default", "background_value" => "gradient_3"}} =
               ThemeCustomizations.get_by_profile_and_theme({profile.id, page.id}, "1")
    end

    # A theme retired since its row was saved cannot be copied at all; the
    # page is still created, without it.
    test "skips a colour row of a theme the catalogue no longer has", %{profile: profile} do
      insert(:theme_customization, profile: profile, theme_id: "2", color_scheme: "ocean")
      insert(:theme_customization, profile: profile, theme_id: "no-such-theme")

      {result, log} =
        with_log(fn ->
          BookingPages.create(profile, %{"name" => "einfachISO", "slug" => "einfachiso"})
        end)

      assert {:ok, page} = result

      assert %{settings: %{"color_scheme" => "ocean"}} =
               ThemeCustomizations.get_by_profile_and_theme({profile.id, page.id}, "2")

      refute ThemeCustomizations.get_by_profile_and_theme({profile.id, page.id}, "no-such-theme")
      assert log =~ "Skipped a colour row"
      assert log =~ "theme_id"
    end

    # Addresses are per profile now: a username is no clash at all.
    test "takes a slug that is someone's username", %{profile: profile} do
      insert(:profile, username: "taken-name")

      assert {:ok, %{slug: "taken-name"}} =
               BookingPages.create(profile, %{"name" => "X", "slug" => "Taken-Name"})
    end

    test "takes a slug another profile's page holds", %{profile: profile} do
      insert(:booking_page, slug: "einfachiso")

      assert {:ok, %{slug: "einfachiso"}} =
               BookingPages.create(profile, %{"name" => "X", "slug" => "einfachiso"})
    end

    test "refuses a slug another of the profile's pages holds, whatever its case", %{
      profile: profile
    } do
      insert(:booking_page, profile: profile, slug: "einfachiso")

      assert {"has already been taken", _opts} =
               BookingPages.change_new(profile, %{"name" => "X", "slug" => "EINFACHISO"}).errors[
                 :slug
               ]

      assert {:error, changeset} =
               BookingPages.create(profile, %{"name" => "X", "slug" => "EINFACHISO"})

      assert {"has already been taken", _opts} = changeset.errors[:slug]
    end

    # `/<username>/<x>` is a page or a meeting type, never both.
    test "refuses the effective slug of one of the profile's meeting types", %{
      user: user,
      profile: profile
    } do
      insert(:meeting_type, user: user, name: "Coaching Call")
      insert(:meeting_type, user: user, name: "Other", slug: "mentoring", is_active: false)

      for slug <- ["coaching-call", "mentoring"] do
        assert {:error, changeset} =
                 BookingPages.create(profile, %{"name" => "X", "slug" => slug})

        assert {"is already the address of one of your meeting types", _opts} =
                 changeset.errors[:slug]
      end

      assert BookingPages.list(profile.id) == []
    end

    test "refuses the paths routed under a username", %{profile: profile} do
      for slug <- ["book", "meeting", "poll", "thank-you"] do
        assert {:error, changeset} =
                 BookingPages.create(profile, %{"name" => "X", "slug" => slug})

        assert {"is reserved", _opts} = changeset.errors[:slug]
      end
    end

    # The site-wide reserved paths guard usernames, the first segment only.
    test "takes a slug reserved as a username", %{profile: profile} do
      assert {:ok, %{slug: "dashboard"}} =
               BookingPages.create(profile, %{"name" => "X", "slug" => "dashboard"})
    end

    test "ends the redirect of a former page address it takes", %{profile: profile} do
      old = insert(:booking_page, profile: profile, slug: "old-name")
      {:ok, _moved} = BookingPages.update_details(old, %{"slug" => "new-name"})
      assert {:moved, "new-name"} = BookingPages.locate(profile, "old-name")

      {:ok, page} = BookingPages.create(profile, %{"name" => "Fresh", "slug" => "old-name"})

      assert {:ok, %{id: id}} = BookingPages.locate(profile, "old-name")
      assert id == page.id
    end

    test "stops at the cap", %{profile: profile} do
      for n <- 1..BookingPages.max_pages() do
        insert(:booking_page, profile: profile, slug: "cap-page-#{n}")
      end

      assert {:error, :limit_reached} =
               BookingPages.create(profile, %{"name" => "One more", "slug" => "one-more"})
    end
  end

  describe "update_details/2" do
    test "keeping its own address is not a clash", %{profile: profile} do
      page = insert(:booking_page, profile: profile, slug: "einfachiso", name: "Old")

      assert {:ok, %{name: "New", slug: "einfachiso"}} =
               BookingPages.update_details(page, %{"name" => "New", "slug" => "einfachiso"})
    end

    test "moving to another of the profile's pages' slugs is refused", %{profile: profile} do
      insert(:booking_page, profile: profile, slug: "coaching")
      page = insert(:booking_page, profile: profile, slug: "einfachiso")

      assert {:error, changeset} =
               BookingPages.update_details(page, %{"name" => "X", "slug" => "coaching"})

      assert {"has already been taken", _opts} = changeset.errors[:slug]
    end

    test "moving to a meeting type's slug is refused", %{user: user, profile: profile} do
      insert(:meeting_type, user: user, name: "Coaching")
      page = insert(:booking_page, profile: profile, slug: "einfachiso")

      assert {"is already the address of one of your meeting types", _opts} =
               BookingPages.change_details(page, %{"slug" => "coaching"}).errors[:slug]

      assert {:error, changeset} = BookingPages.update_details(page, %{"slug" => "coaching"})

      assert {"is already the address of one of your meeting types", _opts} =
               changeset.errors[:slug]

      assert Repo.reload!(page).slug == "einfachiso"
    end

    test "the slug it leaves leads to it, and so do older ones", %{profile: profile} do
      page = insert(:booking_page, profile: profile, slug: "first")

      {:ok, page} = BookingPages.update_details(page, %{"slug" => "second"})
      {:ok, _page} = BookingPages.update_details(page, %{"slug" => "third"})

      assert {:moved, "third"} = BookingPages.locate(profile, "first")
      assert {:moved, "third"} = BookingPages.locate(profile, "Second")
      assert {:ok, %{slug: "third"}} = BookingPages.locate(profile, "third")
    end

    test "moving back to a former slug ends its redirect", %{profile: profile} do
      page = insert(:booking_page, profile: profile, slug: "first")

      {:ok, page} = BookingPages.update_details(page, %{"slug" => "second"})
      {:ok, _page} = BookingPages.update_details(page, %{"slug" => "first"})

      assert {:ok, %{slug: "first"}} = BookingPages.locate(profile, "first")
      assert {:moved, "first"} = BookingPages.locate(profile, "second")
    end

    test "a page deleted meanwhile is not found, not a crash", %{profile: profile} do
      page = insert(:booking_page, profile: profile, slug: "einfachiso", name: "Old")
      {:ok, _deleted} = BookingPages.delete(page)

      assert {:error, :not_found} = BookingPages.update_details(page, %{"name" => "New"})
    end

    # An emptied field casts to nil, which the trimming must let through to
    # the required check.
    test "an emptied name or address can't be blank, in the form and on save", %{
      profile: profile
    } do
      page = insert(:booking_page, profile: profile, slug: "einfachiso", name: "Old")

      for {field, attrs} <- [
            name: %{"name" => "", "slug" => "einfachiso"},
            slug: %{"name" => "Old", "slug" => " "}
          ] do
        assert {"can't be blank", _opts} = BookingPages.change_details(page, attrs).errors[field]
        assert {:error, changeset} = BookingPages.update_details(page, attrs)
        assert {"can't be blank", _opts} = changeset.errors[field]
      end

      assert %{name: "Old", slug: "einfachiso"} = Repo.reload!(page)
    end
  end

  test "update_theme/2 changes only the page", %{profile: profile} do
    page = insert(:booking_page, profile: profile, booking_theme: "2")

    assert {:ok, %{booking_theme: "1"}} = BookingPages.update_theme(page, "1")
    assert Repo.reload!(profile).booking_theme == "2"
  end

  test "update_booking_text/2 applies the profile's rules", %{profile: profile} do
    page = insert(:booking_page, profile: profile)

    assert {:error, changeset} =
             BookingPages.update_booking_text(page, %{"booking_text_enabled" => "true"})

    assert changeset.errors[:booking_heading]

    assert {:ok, page} =
             BookingPages.update_booking_text(page, %{
               "booking_text_enabled" => "true",
               "booking_heading" => "  Consulting  ",
               "booking_greeting" => "Hi",
               "booking_instruction" => "Pick one"
             })

    assert page.booking_heading == "Consulting"
  end

  test "delete/1 removes the page and its colours, not the profile's", %{profile: profile} do
    page = insert(:booking_page, profile: profile)
    insert(:theme_customization, profile: profile, theme_id: "1")
    insert(:theme_customization, profile: profile, booking_page: page, theme_id: "1")

    assert {:ok, _deleted} = BookingPages.delete(page)
    assert BookingPages.list(profile.id) == []
    assert ThemeCustomizations.get_by_profile_and_theme(profile.id, "1")
  end

  test "delete/1 sends the page's addresses, old and current, to the username", %{
    profile: profile
  } do
    page = insert(:booking_page, profile: profile, slug: "first")
    {:ok, page} = BookingPages.update_details(page, %{"slug" => "second"})

    assert {:ok, _deleted} = BookingPages.delete(page)

    assert {:moved, nil} = BookingPages.locate(profile, "first")
    assert {:moved, nil} = BookingPages.locate(profile, "second")
  end

  test "locate/2 knows only the profile's own addresses", %{profile: profile} do
    insert(:booking_page, slug: "theirs")

    assert BookingPages.locate(profile, "theirs") == :error
  end

  test "delete/1 of a page already deleted, say in another tab, succeeds", %{profile: profile} do
    page = insert(:booking_page, profile: profile)
    {:ok, _deleted} = BookingPages.delete(page)

    assert {:ok, _deleted_again} = BookingPages.delete(page)
  end

  test "fetch/2 only finds the profile's own pages", %{profile: profile} do
    mine = insert(:booking_page, profile: profile)
    theirs = insert(:booking_page)

    assert {:ok, %{id: id}} = BookingPages.fetch(profile.id, to_string(mine.id))
    assert id == mine.id
    assert {:error, :not_found} = BookingPages.fetch(profile.id, theirs.id)
    assert {:error, :not_found} = BookingPages.fetch(profile.id, "nonsense")
  end
end
