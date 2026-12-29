defmodule TymeslotWeb.Plugs.LocalePlugSurfaceTest do
  use TymeslotWeb.ConnCase, async: true
  @moduletag :utils
  @moduletag :plugs

  import Tymeslot.ConfigTestHelpers

  alias Tymeslot.AddressForm
  alias TymeslotWeb.Plugs.LocalePlug

  setup do
    # Distinct per surface so a plug that ignored `:surface` could not pass by
    # coincidence: the two fallbacks can never be confused for one another.
    with_scoped_config(:tymeslot, admin_default_locale: "de", booking_default_locale: "fr")
  end

  defp resolve(opts, req_headers \\ []) do
    Enum.reduce(req_headers, build_conn(), fn {k, v}, conn -> put_req_header(conn, k, v) end)
    |> init_test_session(%{})
    |> Map.put(:params, %{})
    |> fetch_session()
    |> LocalePlug.call(opts)
  end

  describe "the surface option selects which fallback ends the chain" do
    test "surface: :admin falls back to the admin default" do
      assert resolve(surface: :admin).assigns.locale == "de"
    end

    test "surface: :booking falls back to the booking default" do
      assert resolve(surface: :booking).assigns.locale == "fr"
    end

    test "an unconfigured plug falls back to the booking default" do
      # The public surface is the safe way to be wrong: the plug is mounted on
      # public pipelines too, so an omitted option must not hand a visitor the
      # language the dashboard was configured for.
      assert resolve([]).assigns.locale == "fr"
    end
  end

  describe "the form of address a page starts in" do
    setup do
      with_scoped_config(:tymeslot, :booking_address_form, "informal")
    end

    test "is the instance's on the booking surface, over an earlier request's" do
      AddressForm.put(:formal)
      resolve(surface: :booking)

      assert AddressForm.current() == :informal
    end

    test "is none on the admin surface, over an earlier request's" do
      AddressForm.put(:informal)
      resolve(surface: :admin)

      assert AddressForm.current() == nil
    end

    test "is none on the booking surface of an instance that chose none" do
      with_scoped_config(:tymeslot, :booking_address_form, nil)
      AddressForm.put(:informal)
      resolve(surface: :booking)

      assert AddressForm.current() == nil
    end
  end

  describe "the fallback never outranks a detected locale" do
    test "a supported Accept-Language wins over the admin fallback" do
      conn = resolve([surface: :admin], [{"accept-language", "fr"}])

      assert conn.assigns.locale == "fr"
    end

    test "a supported Accept-Language wins over the booking fallback" do
      conn = resolve([surface: :booking], [{"accept-language", "de"}])

      assert conn.assigns.locale == "de"
    end

    test "an explicit locale param wins over the surface fallback" do
      conn =
        build_conn()
        |> init_test_session(%{})
        |> Map.put(:params, %{"locale" => "it"})
        |> fetch_session()
        |> LocalePlug.call(surface: :admin)

      assert conn.assigns.locale == "it"
    end

    test "an Accept-Language naming nothing supported reaches the surface fallback" do
      conn = resolve([surface: :admin], [{"accept-language", "ja,nl;q=0.8"}])

      assert conn.assigns.locale == "de"
    end
  end

  describe "a fallback is never remembered" do
    test "the admin fallback does not leak into a booking page in the same session" do
      admin = resolve(surface: :admin)
      assert admin.assigns.locale == "de"

      booking =
        build_conn()
        |> init_test_session(get_session(admin))
        |> Map.put(:params, %{})
        |> fetch_session()
        |> LocalePlug.call(surface: :booking)

      assert booking.assigns.locale == "fr"
    end

    test "a changed fallback reaches a session that already resolved the old one" do
      conn = resolve(surface: :booking)
      assert conn.assigns.locale == "fr"

      with_scoped_config(:tymeslot, :booking_default_locale, "it")

      conn =
        build_conn()
        |> init_test_session(get_session(conn))
        |> Map.put(:params, %{})
        |> fetch_session()
        |> LocalePlug.call(surface: :booking)

      assert conn.assigns.locale == "it"
    end
  end

  describe "each surface remembers its own choice" do
    defp call(session, opts, params \\ %{}) do
      build_conn()
      |> init_test_session(session)
      |> Map.put(:params, params)
      |> fetch_session()
      |> put_req_header("accept-language", "en")
      |> LocalePlug.call(opts)
    end

    @app [surface: :admin, prefer_user_locale: true]

    test "a booking page's pick does not change the app's language" do
      booking = call(%{}, [surface: :booking], %{"locale" => "de"})
      assert booking.assigns.locale == "de"

      app =
        build_conn()
        |> init_test_session(get_session(booking))
        |> Map.put(:params, %{})
        |> fetch_session()
        |> assign(:current_user, %{locale: nil})
        |> put_req_header("accept-language", "en")
        |> LocalePlug.call(@app)

      # The browser's en, not the booking page's de.
      assert app.assigns.locale == "en"
      assert app.assigns.ambient_locale == "en"
      assert app.assigns.locale_choice == nil
    end

    test "a booking page remembers its own pick on the next visit" do
      first = call(%{}, [surface: :booking], %{"locale" => "de"})

      assert call(get_session(first), surface: :booking).assigns.locale == "de"
    end

    test "the app remembers its own pick" do
      first = call(%{}, @app, %{"locale" => "it"})

      assert call(get_session(first), @app).assigns.locale == "it"
    end

    test "a pick made in the app still reaches booking pages" do
      first = call(%{}, @app, %{"locale" => "it"})

      assert call(get_session(first), surface: :booking).assigns.locale == "it"
    end

    test "a booking page's own pick wins over the app's" do
      session = %{chosen_locale: "it", booking_chosen_locale: "de"}

      assert call(session, surface: :booking).assigns.locale == "de"
      assert call(session, @app).assigns.locale == "it"
    end

    test "an unsupported booking pick falls through to the app's" do
      session = %{chosen_locale: "it", booking_chosen_locale: "xx"}

      assert call(session, surface: :booking).assigns.locale == "it"
    end
  end
end
