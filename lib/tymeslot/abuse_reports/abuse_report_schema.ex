defmodule Tymeslot.AbuseReports.AbuseReportSchema do
  @moduledoc """
  A visitor's report that a host's public page, or a mail it caused, is being
  used for abuse: phishing, spam, impersonation or harmful content.

  Made against a profile, whose user id and username are copied onto the
  report so that it outlives the account: deleting the profile clears
  `profile_id` and leaves the rest as the record of what the page was used
  for. A report made from a poll's page or from a meeting's email also names
  that poll or meeting, which is cleared if it is deleted. Nothing about the
  reporter is stored. Reports are deleted a year after they were made
  (`Tymeslot.AbuseReports.prune_older_than/1`), whether or not the account
  still exists.
  """

  use Ecto.Schema

  import Ecto.Changeset

  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Polls.PollSchema
  alias Tymeslot.Profiles.ProfileSchema

  @reasons [:phishing, :spam, :impersonation, :harmful_content, :other]
  @details_max_length 2000

  @type reason :: :phishing | :spam | :impersonation | :harmful_content | :other

  @type t :: %__MODULE__{
          id: integer() | nil,
          profile_id: integer() | nil,
          host_user_id: integer() | nil,
          username: String.t() | nil,
          poll_id: Ecto.UUID.t() | nil,
          meeting_id: Ecto.UUID.t() | nil,
          reason: reason() | nil,
          details: String.t() | nil,
          alerted_at: DateTime.t() | nil,
          inserted_at: DateTime.t() | nil
        }

  schema "abuse_reports" do
    belongs_to(:profile, ProfileSchema)
    field(:host_user_id, :integer)
    field(:username, :string)
    belongs_to(:poll, PollSchema, type: :binary_id)
    belongs_to(:meeting, MeetingSchema, type: :binary_id)
    field(:reason, Ecto.Enum, values: @reasons)
    field(:details, :string)
    field(:alerted_at, :utc_datetime)

    timestamps(type: :utc_datetime, updated_at: false)
  end

  @doc "The reasons a report can give, in the order the form offers them."
  @spec reasons() :: [reason()]
  def reasons, do: @reasons

  @doc "The longest `details` a report may carry, in characters."
  @spec details_max_length() :: pos_integer()
  def details_max_length, do: @details_max_length

  @doc """
  What a visitor submits: the reason, required, and the details, optional.
  Validated on its own, before anything is looked up, so the form can show
  its errors.
  """
  @spec form_changeset(map()) :: Ecto.Changeset.t()
  def form_changeset(attrs) do
    %__MODULE__{}
    |> cast(attrs, [:reason, :details])
    |> update_change(:details, &strip_null_bytes/1)
    |> validate_required([:reason])
    |> validate_length(:details, max: @details_max_length)
  end

  @doc """
  A report against `profile_id`, with the host's `host_user_id` and
  `username` copied from it, and the poll or meeting it names, if any.
  """
  @spec create_changeset(Ecto.Changeset.t(), map()) :: Ecto.Changeset.t()
  def create_changeset(%Ecto.Changeset{} = form, target) do
    form
    |> change(target)
    |> validate_required([:profile_id, :host_user_id, :username])
    |> foreign_key_constraint(:profile_id)
    |> foreign_key_constraint(:poll_id)
    |> foreign_key_constraint(:meeting_id)
    |> check_constraint(:reason, name: :abuse_reports_reason)
  end

  defp strip_null_bytes(details) when is_binary(details), do: String.replace(details, "\x00", "")
  defp strip_null_bytes(details), do: details
end
