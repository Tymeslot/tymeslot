defmodule Tymeslot.AnnouncementsAudienceTestCatalog do
  @moduledoc false
  # Test-only fixture catalog with one entry per audience. Tests swap
  # `:announcement_catalogs` to `[__MODULE__]`.

  alias Tymeslot.Announcements.Announcement

  @spec list() :: [Announcement.t()]
  def list do
    [
      %Announcement{
        key: "test_for_everyone",
        title: "For everyone",
        body: "Shown to every user",
        published_at: ~U[2026-01-01 00:00:00Z]
      },
      %Announcement{
        key: "test_for_admins",
        audience: :instance_admins,
        title: "For instance admins",
        body: "Shown to admins only",
        published_at: ~U[2026-02-01 00:00:00Z]
      }
    ]
  end
end
