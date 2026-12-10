defmodule TymeslotWeb.Plugs.LocalePlugRegionalTest do
  @moduledoc """
  A request tag keeps its region only when the language-region pair is itself a
  registered locale (`pt-PT` is `pt_PT`); every other region is dropped, as
  before (`de-AT` is `de`, `pt-BR` and `pt-AO` are `pt`).
  """

  use TymeslotWeb.ConnCase, async: true

  @moduletag :i18n
  @moduletag :plugs

  alias TymeslotWeb.Plugs.LocalePlug

  defp resolve(conn, accept_language) do
    conn
    |> Map.put(:params, %{})
    |> fetch_session()
    |> put_req_header("accept-language", accept_language)
    |> LocalePlug.call(surface: :admin)
  end

  test "pt-PT in Accept-Language selects European Portuguese", %{conn: conn} do
    assert resolve(conn, "pt-PT,pt;q=0.9,en;q=0.8").assigns.locale == "pt_PT"
  end

  test "pt-BR and an unregistered region keep selecting Brazilian Portuguese", %{conn: conn} do
    assert resolve(conn, "pt-BR").assigns.locale == "pt"
    assert resolve(conn, "pt-AO").assigns.locale == "pt"
  end

  test "a region of a language with no regional locale is still dropped", %{conn: conn} do
    assert resolve(conn, "de-AT").assigns.locale == "de"
  end

  test "an explicit ?locale=pt-PT is accepted and remembered", %{conn: conn} do
    conn =
      conn
      |> Map.put(:params, %{"locale" => "pt-PT"})
      |> fetch_session()
      |> LocalePlug.call(surface: :admin)

    assert conn.assigns.locale == "pt_PT"
    assert get_session(conn, :chosen_locale) == "pt_PT"
  end
end
