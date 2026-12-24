defmodule Tymeslot.MeetingTypes.Slugs do
  @moduledoc """
  Slug resolution and custom-slug management for meeting types.

  A meeting type's URL is identified by its *effective slug*: the custom slug
  when one has been set, otherwise a slug derived from the name. Custom slugs
  power private/direct booking links — a readable or randomised secret address
  that reaches a single meeting type without exposing the rest of a public page.
  """

  use Gettext, backend: TymeslotWeb.Gettext

  alias Ecto.Changeset
  alias Tymeslot.BookingPages
  alias Tymeslot.MeetingTypes.GroupAccess
  alias Tymeslot.MeetingTypes.MeetingTypeQueries
  alias Tymeslot.MeetingTypes.MeetingTypeSchema
  alias Tymeslot.MeetingTypes.PaymentAccess
  alias Tymeslot.MeetingTypes.SlugRules
  alias Tymeslot.Repo

  @doc """
  Finds a meeting type by its effective slug.

  Resolves against active types only — including private ones, which carry no
  public listing but are still bookable through their direct link. An inactive
  type is therefore unreachable, which is what pauses a shared link when the
  organiser turns the type off. A paused group type
  (`Tymeslot.MeetingTypes.GroupAccess`) and a paid type whose host is not
  accepting payments (`Tymeslot.MeetingTypes.PaymentAccess`) are unreachable
  for the same reason.
  """
  @spec find_by_slug(integer(), String.t()) :: Ecto.Schema.t() | nil
  def find_by_slug(user_id, slug) do
    active =
      user_id
      |> MeetingTypeQueries.list_active_meeting_types()
      |> GroupAccess.reject_paused()
      |> PaymentAccess.reject_unsellable()

    # Prefer a type whose custom `slug` field is an exact match over one that
    # only matches via its name-derived slug. This prevents a public type from
    # shadowing a private type (or any other type with a custom slug) when both
    # would yield the same effective slug.
    Enum.find(active, fn mt -> mt.slug == slug end) ||
      Enum.find(active, fn mt -> effective_slug(mt) == slug end)
  end

  @doc "The slug that identifies a meeting type in its URL (`SlugRules.effective/1`)."
  @spec effective_slug(%{:name => String.t(), optional(atom()) => term()}) :: String.t()
  defdelegate effective_slug(meeting_type), to: SlugRules, as: :effective

  @doc "The slug a meeting type's name gives (`SlugRules.from_name/1`)."
  @spec to_slug(%{:name => String.t(), optional(atom()) => term()}) :: String.t()
  def to_slug(%{name: name}), do: SlugRules.from_name(name)

  @doc """
  The effective slug, used in URLs.
  """
  @spec to_duration_string(Ecto.Schema.t()) :: String.t()
  def to_duration_string(meeting_type) do
    effective_slug(meeting_type)
  end

  @doc """
  Generates a random, unguessable booking slug that does not collide with any of
  the user's existing meeting-type slugs. Used by the "randomise link" action to
  turn a readable link into a secret one (and to rotate a leaked link).
  """
  @spec generate_random_slug(integer()) :: String.t()
  def generate_random_slug(user_id) do
    taken = taken_slugs(user_id, nil)

    Enum.find(Stream.repeatedly(&SlugRules.random/0), fn slug ->
      not MapSet.member?(taken, slug)
    end)
  end

  @doc """
  Whether one of the user's meeting types (active or not) has `slug` as its
  effective slug, so its address is `/<username>/<slug>`.
  """
  @spec in_use?(integer(), String.t()) :: boolean()
  def in_use?(user_id, slug), do: MapSet.member?(taken_slugs(user_id, nil), slug)

  # Normalises a user-supplied slug the same way the schema does: blank becomes
  # `nil` (derive from name), otherwise trimmed and downcased.
  defp normalize_slug(nil), do: nil

  defp normalize_slug(slug) when is_binary(slug) do
    case slug |> String.trim() |> String.downcase() do
      "" -> nil
      normalized -> normalized
    end
  end

  @doc """
  Sets (or clears) a meeting type's custom booking slug.

  Pass `nil` or a blank string to revert to the name-derived slug, or to a
  random one when the name gives none. Changing the
  slug invalidates any link previously shared for this type, so callers must
  confirm intent before calling this. Returns `{:error, :slug_taken}` when the
  slug collides with another of the user's meeting types or with one of their
  booking pages (`claim_address/1`).
  """
  @spec update_slug(Ecto.Schema.t(), String.t() | nil) ::
          {:ok, Ecto.Schema.t()} | {:error, :slug_taken | Ecto.Changeset.t()}
  def update_slug(meeting_type, slug) do
    attrs = %{slug: normalize_slug(slug)}
    changeset = MeetingTypeSchema.slug_changeset(meeting_type, attrs)

    with :ok <- gate_slug_available(meeting_type.user_id, attrs, meeting_type.id) do
      Repo.transaction(fn ->
        with :ok <- claim(meeting_type, Changeset.apply_changes(changeset)),
             {:ok, updated} <- MeetingTypeQueries.update_meeting_type(changeset) do
          updated
        else
          {:error, :taken_by_page} -> Repo.rollback(:slug_taken)
          {:error, changeset} -> Repo.rollback(changeset)
        end
      end)
    end
  end

  @doc """
  Checks, inside the caller's transaction, that the effective slug
  `changeset` leaves its meeting type with is not the slug of one of the
  owner's booking pages, which share `/<username>/<x>` with it
  (`Tymeslot.BookingPages.claim_meeting_type_slug/2`). An unchanged slug, and
  a changeset already invalid, are left alone. A clash is an error on the
  field the slug comes from: the custom slug, or else the name.
  """
  @spec claim_address(Changeset.t()) :: {:ok, Changeset.t()} | {:error, Changeset.t()}
  def claim_address(%Changeset{valid?: true, data: before} = changeset) do
    after_change = Changeset.apply_changes(changeset)

    case claim(before, after_change) do
      :ok ->
        {:ok, changeset}

      {:error, :taken_by_page} ->
        field = if after_change.slug in [nil, ""], do: :name, else: :slug
        action = if before.id, do: :update, else: :insert

        {:error,
         changeset
         |> Changeset.add_error(field, page_clash_message(), validation: :booking_page_slug)
         |> Map.put(:action, action)}
    end
  end

  def claim_address(changeset), do: {:ok, changeset}

  defp claim(before, after_change) do
    slug = effective_slug(after_change)

    if before.id != nil and effective_slug(before) == slug,
      do: :ok,
      else: BookingPages.claim_meeting_type_slug(after_change.user_id, slug)
  end

  # Built at call time so it follows the caller's locale.
  defp page_clash_message,
    do: dgettext("errors", "is already the address of one of your booking pages")

  # Effective slugs already taken by the user's other meeting types (optionally
  # excluding one, so a type doesn't conflict with itself on update).
  defp taken_slugs(user_id, exclude_id) do
    user_id
    |> MeetingTypeQueries.list_all_meeting_types()
    |> Enum.reject(fn mt -> exclude_id && mt.id == exclude_id end)
    |> Enum.map(&effective_slug/1)
    |> MapSet.new()
  end

  # A custom slug must not collide with another of the user's meeting types,
  # whether that sibling carries a custom slug or a name-derived one (the latter
  # is invisible to the DB unique index, so it is checked here).
  defp gate_slug_available(_user_id, %{slug: nil}, _exclude_id), do: :ok

  defp gate_slug_available(user_id, %{slug: slug}, exclude_id) when is_binary(slug) do
    if MapSet.member?(taken_slugs(user_id, exclude_id), slug),
      do: {:error, :slug_taken},
      else: :ok
  end
end
