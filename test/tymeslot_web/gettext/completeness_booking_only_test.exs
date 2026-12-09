defmodule TymeslotWeb.Gettext.CompletenessBookingOnlyTest do
  @moduledoc """
  A booking-only locale is held to the guest domains for completeness and to every
  other gate in full, as `Tymeslot.GettextCompletenessCase` enforces, and a partial
  locale to the domains named for it in the same way. Runs the case's `Catalogue`
  checks over a fixture directory with two domains (`guest_a`, `host_b`) and one
  admin locale (`en`) beside one other (`xx`), loaded as booking-only or as a partial
  admin locale.
  """
  use ExUnit.Case, async: true

  alias Tymeslot.GettextCompletenessCase.Catalogue

  @moduletag :i18n
  @moduletag :utils
  @fixture Path.expand("../../support/fixtures/gettext_booking_only", __DIR__)
  @domains ["guest_a", "host_b"]

  # Each test works on its own copy, so a test can break the catalogues freely.
  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} do
    File.cp_r!(@fixture, tmp_dir)
    {:ok, path: tmp_dir}
  end

  defp load(path, opts \\ []) do
    Catalogue.load(
      path,
      @domains,
      Keyword.merge(
        [booking_only_domains: ["guest_a"], admin_locales: ["en"], booking_only_locales: ["xx"]],
        opts
      )
    )
  end

  defp po(path, locale, domain), do: Path.join([path, locale, "LC_MESSAGES", "#{domain}.po"])

  test "a booking-only locale passes with guest domains complete and host domains empty",
       %{path: path} do
    catalogues = load(path)

    assert Catalogue.untranslated(catalogues) == []
    assert Catalogue.fuzzy(catalogues) == []
    assert Catalogue.placeholder_mismatches(catalogues) == []
    assert Catalogue.plural_count_mismatches(catalogues) == []
    assert Catalogue.missing_catalogues(catalogues) == []
    assert Catalogue.header_problems(catalogues) == []
    assert Catalogue.unknown_required_domains(catalogues) == []
    assert {[], []} = Catalogue.template_drift(catalogues, "xx", "host_b")
  end

  test "a booking-only locale fails on an untranslated guest-domain message", %{path: path} do
    guest = po(path, "xx", "guest_a")
    File.write!(guest, guest |> File.read!() |> String.replace("Xx boek", ""))

    assert Catalogue.untranslated(load(path)) == ["xx (booking-only)/guest_a: Book a slot"]
  end

  test "a booking-only locale fails on a fuzzy entry in a host domain", %{path: path} do
    host = po(path, "xx", "host_b")

    File.write!(
      host,
      host
      |> File.read!()
      |> String.replace("msgid \"Dashboard\"", "#, fuzzy\nmsgid \"Dashboard\"")
    )

    assert Catalogue.fuzzy(load(path)) == ["xx (booking-only)/host_b: Dashboard"]
  end

  test "a booking-only locale fails on a wrong placeholder in a host domain", %{path: path} do
    host = po(path, "xx", "host_b")

    File.write!(
      host,
      host
      |> File.read!()
      |> String.replace(
        ~s(msgid "Invite %{name}"\nmsgstr ""),
        ~s(msgid "Invite %{name}"\nmsgstr "Xx %{who}")
      )
    )

    assert [finding] = Catalogue.placeholder_mismatches(load(path))
    assert finding =~ "xx (booking-only)/host_b: Invite %{name}"
    assert finding =~ ~s(unknown: ["who"], dropped: ["name"])
  end

  test "a booking-only locale still needs every catalogue file", %{path: path} do
    File.rm!(po(path, "xx", "host_b"))

    assert Catalogue.missing_catalogues(load(path)) == ["xx (booking-only)/host_b.po"]
  end

  test "an admin locale still needs every domain translated", %{path: path} do
    catalogues = load(path, admin_locales: ["en", "xx"], booking_only_locales: [])

    assert Catalogue.untranslated(catalogues) == [
             "xx/host_b: Dashboard",
             "xx/host_b: Invite %{name}"
           ]
  end

  test "booking-only locales are out of scope when no guest domains are given", %{path: path} do
    catalogues = load(path, booking_only_domains: nil)

    assert Catalogue.locales(catalogues) == ["en"]

    File.rm!(po(path, "xx", "host_b"))
    assert Catalogue.missing_catalogues(load(path, booking_only_domains: nil)) == []
  end

  test "a guest domain with no template is reported", %{path: path} do
    catalogues = load(path, booking_only_domains: ["guest_a", "guest_typo"])

    assert Catalogue.unknown_required_domains(catalogues) == ["guest_typo"]
  end

  describe "a partial admin locale" do
    defp load_partial(path, required) do
      load(path,
        admin_locales: ["en", "xx"],
        booking_only_locales: [],
        partial_locales: %{"xx" => required}
      )
    end

    test "passes with its named domains complete and the others empty", %{path: path} do
      catalogues = load_partial(path, ["guest_a"])

      assert Catalogue.untranslated(catalogues) == []
      assert Catalogue.unknown_required_domains(catalogues) == []
    end

    test "fails on an untranslated message in a named domain", %{path: path} do
      guest = po(path, "xx", "guest_a")
      File.write!(guest, guest |> File.read!() |> String.replace("Xx boek", ""))

      assert Catalogue.untranslated(load_partial(path, ["guest_a"])) == [
               "xx (partial)/guest_a: Book a slot"
             ]
    end

    test "still needs every catalogue file", %{path: path} do
      File.rm!(po(path, "xx", "host_b"))

      assert Catalogue.missing_catalogues(load_partial(path, ["guest_a"])) == [
               "xx (partial)/host_b.po"
             ]
    end

    test "a named domain with no template is reported", %{path: path} do
      catalogues = load_partial(path, ["guest_a", "partial_typo"])

      assert Catalogue.unknown_required_domains(catalogues) == ["partial_typo"]
    end
  end
end
