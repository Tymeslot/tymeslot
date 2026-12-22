defmodule Tymeslot.Infrastructure.Logging.OutboundPathTest do
  use ExUnit.Case, async: true

  @moduletag :infrastructure
  @moduletag :security
  @moduletag :unit

  alias Tymeslot.Infrastructure.Logging.OutboundPath

  doctest OutboundPath

  describe "loggable/2 on an API every deployment calls" do
    for {url, path} <- [
          {"https://www.googleapis.com/calendar/v3/users/me/calendarList",
           "/calendar/v3/users/me/calendarList"},
          {"https://www.googleapis.com/calendar/v3/freeBusy", "/calendar/v3/freeBusy"},
          {"https://login.microsoftonline.com/common/oauth2/v2.0/token",
           "/common/oauth2/v2.0/token"},
          {"https://graph.microsoft.com/v1.0/me/calendarView/delta",
           "/v1.0/me/calendarView/delta"},
          {"https://github.com/login/oauth/access_token", "/login/oauth/access_token"},
          {"https://slack.com/api/oauth.v2.access", "/api/oauth.v2.access"},
          {"https://slack.com/api/chat.postMessage", "/api/chat.postMessage"},
          {"https://API.Stripe.com/v1/checkout/sessions", "/v1/checkout/sessions"},
          {"https://outlook.office365.com/EWS/Exchange.asmx", "/EWS/Exchange.asmx"}
        ] do
      test "keeps the route #{path}" do
        assert OutboundPath.loggable("get", URI.parse(unquote(url))) == unquote(path)
      end
    end

    for {name, url, path} <- [
          {"a Graph event id with encoded padding",
           "https://graph.microsoft.com/v1.0/me/events/AAMkAGI2TG93RXhhbXBsZUlkAAA%3D/instances",
           "/v1.0/me/events/:id/instances"},
          {"a short Graph id", "https://graph.microsoft.com/v1.0/me/events/AAMkAD%3D",
           "/v1.0/me/events/:id"},
          {"a mailbox", "https://graph.microsoft.com/v1.0/users/jane%40example.com/events",
           "/v1.0/users/:id/events"},
          {"a calendar id that is a plain word",
           "https://www.googleapis.com/calendar/v3/calendars/family/events",
           "/calendar/v3/calendars/:id/events"},
          {"a long id of letters alone",
           "https://www.googleapis.com/calendar/v3/events/qwertyuiopasdfghjklz",
           "/calendar/v3/events/:id"},
          {"a Zoom meeting number", "https://api.zoom.us/v2/meetings/85123456789",
           "/v2/meetings/:id"},
          {"a room code", "https://www.googleapis.com/v2/spaces/abc-mnop-xyz", "/v2/spaces/:id"},
          {"a Telegram bot token",
           "https://api.telegram.org/bot123456789:AAHdqTcvCH1vGWJxfSeofSAs0K5PALDsaw/sendMessage",
           "/:id/sendMessage"},
          {"a Slack webhook", "https://hooks.slack.com/services/T024BE7LH/B024BE7LH/x7Kd",
           "/services/:id/:id/:id"}
        ] do
      test "masks #{name}" do
        assert OutboundPath.loggable("get", URI.parse(unquote(url))) == unquote(path)
      end
    end
  end

  describe "loggable/2 on a customer's server or a CalDAV service" do
    for {name, url, path} <- [
          {"a short CalDAV account and calendar",
           "https://cloud.example.org/remote.php/dav/calendars/jane/work/",
           "/remote.php/dav/calendars/:id/:id/"},
          {"an account at the root of the server", "https://dav.example.org/jane/", "/:id/"},
          {"an iCloud account and calendar",
           "https://p110-caldav.icloud.com/123456/calendars/family/", "/:id/calendars/:id/"},
          {"a published iCloud calendar", "https://p110-caldav.icloud.com/published/family",
           "/:id/:id"},
          {"a mailbox.org calendar", "https://dav.mailbox.org/caldav/work/", "/caldav/:id/"},
          {"a short video room", "https://meet.example.org/dm/k3v9qm2lp8rt", "/:id/:id"},
          {"a Nextcloud Talk room",
           "https://cloud.example.org/ocs/v2.php/apps/spreed/api/v4/room/xk3v9qm2",
           "/ocs/v2.php/apps/spreed/api/v4/room/:id"},
          {"a private feed whose address has no file name",
           "https://calendar.example.org/api/calendar/v1/url/Zm9vYmFy==/feed",
           "/api/calendar/v1/:id/:id/:id"}
        ] do
      test "masks #{name}" do
        assert OutboundPath.loggable("get", URI.parse(unquote(url))) == unquote(path)
      end
    end

    test "masks every segment of a URL without a host" do
      assert OutboundPath.loggable("get", URI.parse("calendar.example.org/jane")) == ":id/:id"
    end
  end

  describe "loggable/2 on a calendar file" do
    test "keeps nothing of the path a feed is fetched from" do
      for url <- [
            "https://calendar.example.org/api/calendar/v1/url/Zm9vYmFy==/calendar.ics",
            "https://calendar.google.com/calendar/ical/jane%40example.com/private-abc123/basic.ics",
            "https://calendar.example.org/feed.ICS/"
          ],
          method <- ["get", "GET", "head"] do
        assert OutboundPath.loggable(method, URI.parse(url)) == nil
      end
    end

    test "keeps the collection an event is written to" do
      assert OutboundPath.loggable(
               "put",
               URI.parse("https://dav.example.org/calendars/jane/work/uid-1.ics")
             ) ==
               "/calendars/:id/:id/:id"
    end
  end

  test "has nothing to log for a URL without a path" do
    assert OutboundPath.loggable("get", URI.parse("https://dav.example.org")) == nil
  end
end
