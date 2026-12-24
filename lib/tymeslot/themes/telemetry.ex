defmodule Tymeslot.Themes.Telemetry do
  @moduledoc """
  Telemetry events about which booking theme hosts choose, and the one place
  a theme becomes a metric tag.

  A theme is tagged by its catalogue key (`:quill`, `:rhythm`), the same
  bounded set the booking pages and the dashboard name themes by; a theme the
  catalogue does not hold is `:other`, so a stale or forged id never opens a
  series of its own.
  """

  alias Tymeslot.Themes.Catalog

  @type surface :: :profile | :booking_page
  @type tag :: Catalog.theme_key() | :other

  @doc """
  Emits `[:tymeslot, :theme, :selected]` for a theme a host chose, with the
  `surface` it applies to: their profile's own page, or one of their extra
  booking pages. `theme` is a theme id or key.
  """
  @spec theme_selected(String.t() | atom() | nil, surface()) :: :ok
  def theme_selected(theme, surface) when surface in [:profile, :booking_page] do
    :telemetry.execute([:tymeslot, :theme, :selected], %{count: 1}, %{
      theme: tag(theme),
      surface: surface
    })
  end

  @doc """
  The metric tag for a theme named by its id (`"1"`) or its key (`:quill`):
  the key when the catalogue holds it, else `:other`.
  """
  @spec tag(String.t() | atom() | nil) :: tag()
  def tag(id) when is_binary(id) do
    case Catalog.id_to_key(id) do
      {:ok, key} -> key
      {:error, _reason} -> :other
    end
  end

  def tag(nil), do: :other

  def tag(key) when is_atom(key) do
    if Map.has_key?(Catalog.all(), key), do: key, else: :other
  end

  def tag(_other), do: :other
end
