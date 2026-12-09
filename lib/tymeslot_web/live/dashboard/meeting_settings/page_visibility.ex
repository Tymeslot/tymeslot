defmodule TymeslotWeb.Dashboard.MeetingSettings.PageVisibility do
  @moduledoc """
  Where a meeting type is listed, shaped for the meeting type editor's
  Visibility switches (`Tymeslot.BookingPages.listed_on?/3`).
  """

  alias Tymeslot.BookingPages

  @type row :: %{id: String.t(), address: String.t(), checked: boolean()}

  @doc """
  One row per page, the username's first; none without a type, nor without
  a username, since every page's address is under it, `<username>/<slug>`.
  """
  @spec rows(String.t() | nil, [map()], map(), map() | nil) :: [row()]
  def rows(_username, _pages, _memberships, nil), do: []
  def rows(username, _pages, _memberships, _type) when username in [nil, ""], do: []

  def rows(username, pages, memberships, type) do
    [
      %{
        id: "profile",
        address: username,
        checked: BookingPages.listed_on?(nil, memberships, type)
      }
      | Enum.map(pages, fn page ->
          %{
            id: to_string(page.id),
            address: "#{username}/#{page.slug}",
            checked: BookingPages.listed_on?(page, memberships, type)
          }
        end)
    ]
  end
end
