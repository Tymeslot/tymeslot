defmodule Tymeslot.AbuseReports.PageLinkPolicy do
  @moduledoc """
  Decides whose public pages offer visitors the "Report this page" link,
  on an instance that takes abuse reports (`Tymeslot.AbuseReports`).

  Configured via `config :tymeslot, :abuse_report_link_policy, MyPolicy`;
  the default, `Tymeslot.AbuseReports.EveryPage`, offers it on every page.
  It governs only the link on the pages: the report form stays open to
  anyone who has its address, and the emails keep their report line.
  """

  @callback show_page_link?(user_id :: pos_integer()) :: boolean()
end
