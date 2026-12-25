defmodule Tymeslot.Integrations.Calendar.Exchange.Soap do
  @moduledoc """
  SOAP envelope construction and response parsing for EWS.

  Deliberately free of EWS domain knowledge: it wraps a body, parses a
  response, surfaces SOAP faults, and hands back response-message elements.
  Which operations exist and what their payloads mean belongs to
  `Exchange.Requests` and the normaliser modules.

  The XML on this path comes from a server the user nominated, so it is not
  trusted input. Parsing therefore goes through `Utils.SafeXml`, which refuses
  any `DOCTYPE` (so no external DTD is fetched and no entity expanded) and
  keeps every element and attribute name a binary, so a hostile server cannot
  grow the atom table.

  Unlike `CalDAV.XmlHandler`, this module applies no size cap of its own. EWS
  bodies reach it through `Tymeslot.Infrastructure.HTTPClient`, which streams
  every response through a byte budget (`:max_response_bytes`) and aborts the
  transfer once it is exceeded, so the size bound is already enforced at the
  transport layer.

  Callers extract values with `xpath/2,3` here rather than with
  `SafeXml.xpath/2,3`, because this one binds the `t:`, `m:`, `e:` and
  `s:` prefixes onto the expression and onto every subspec. Bindings live on the
  expression itself (SweetXml's `~x` sigil builds it), and each subspec
  carries its own.
  """

  import SweetXml, only: [sigil_x: 2, add_namespace: 3]

  alias Tymeslot.Integrations.Calendar.Utils.SafeXml

  require Logger

  @typedoc """
  A parsed XML node: the document root returned by `parse/1`, or any element
  within it. Opaque to callers beyond `xpath/2,3`.
  """
  @type document :: SafeXml.t()

  @typedoc "An xpath expression, as built by SweetXml's `~x` sigil."
  @type xpath_spec :: %SweetXpath{}

  @typedoc """
  Why a response could not be read as a success.

  `{:response_code, code}` carries the server's own code, EWS's vocabulary for
  what went wrong (`"ErrorAccessDenied"`, `"ErrorNonExistentMailbox"`), and
  `""` where the message stated none. `:no_response_messages` means the
  document carried no message of the requested name at all. A code that only
  asks the caller to wait is a `t:wait/0` instead.
  """
  @type failure :: :no_response_messages | wait() | {:response_code, String.t()}

  @typedoc """
  A server that would answer the same request later: throttled, with the
  seconds to wait, or without a service it depends on (its mailbox store, its
  directory). In the vocabulary the CalDAV client uses for the same two states.

  Throttling always carries its seconds, the server's own or a default. The
  bare `:rate_limited` counts as a failure of the host
  (`Tymeslot.Infrastructure.BreakerOutcome`), while a throttled mailbox is over
  its own budget and says nothing about the others there.
  """
  @type wait :: {:rate_limited, pos_integer()} | :server_unresponsive

  @types_ns "http://schemas.microsoft.com/exchange/services/2006/types"
  @messages_ns "http://schemas.microsoft.com/exchange/services/2006/messages"
  @errors_ns "http://schemas.microsoft.com/exchange/services/2006/errors"
  @soap_ns "http://schemas.xmlsoap.org/soap/envelope/"

  # Exchange 2013 is the lowest schema version carrying everything this
  # provider uses, and every supported on-premises server (2016, 2019, SE)
  # accepts it. Naming a newer version would exclude older servers for no gain.
  @server_version "Exchange2013"

  @namespaces [t: @types_ns, m: @messages_ns, e: @errors_ns, s: @soap_ns]

  # The caller is over its throttling budget, or over its share of connections.
  # https://learn.microsoft.com/en-us/exchange/client-developer/exchange-web-services/ews-throttling-in-exchange
  @throttled_codes ~w(ErrorServerBusy ErrorExceededConnectionCount)

  # The wait for a throttled request whose answer names none.
  @default_back_off_seconds 300

  # The codes Microsoft documents as passing: try again later, a store or
  # directory that is offline or overloaded, a mailbox being moved. The generic
  # `ErrorInternalServerError` is not one, since it says nothing either way.
  # https://learn.microsoft.com/en-us/exchange/client-developer/web-service-reference/responsecode
  @transient_codes ~w(ErrorInternalServerTransientError ErrorMailboxStoreUnavailable
                      ErrorADUnavailable ErrorADOperation ErrorInsufficientResources
                      ErrorNotEnoughMemory ErrorTimeoutExpired ErrorConnectionFailed
                      ErrorMailboxMoveInProgress)

  @doc """
  Wraps a request body in a SOAP envelope with the EWS version header.

  `body` is interpolated verbatim, so the caller owns its well-formedness and
  any escaping its values need. That is deliberate: callers pass an XML
  fragment they built, not text to be escaped.
  """
  @spec envelope(String.t()) :: String.t()
  def envelope(body) do
    """
    <?xml version="1.0" encoding="utf-8"?>
    <soap:Envelope xmlns:soap="#{@soap_ns}"
                   xmlns:t="#{@types_ns}"
                   xmlns:m="#{@messages_ns}">
      <soap:Header><t:RequestServerVersion Version="#{@server_version}"/></soap:Header>
      <soap:Body>#{body}</soap:Body>
    </soap:Envelope>
    """
  end

  @doc """
  Parses a SOAP response body.

  Returns `{:error, {:soap_fault, message}}` when the server answered a fault,
  or a `t:wait/0` when the fault's code only asks the caller to wait, and
  `{:error, :malformed_xml}` when the body is not XML at all. A fault is a
  normal outcome on this path (EWS answers one for a malformed request), so it
  is a typed error rather than an exception.

  A body that is not XML at all is logged as an anomaly. Pass `log: false`
  where it is not one: a caller that classifies the response by its HTTP status
  regardless (EWS answers a 500 with an IIS or reverse-proxy error page as a
  matter of course) would otherwise leave the operator reading a parse warning
  that describes a status failure.
  """
  @spec parse(String.t(), keyword()) ::
          {:ok, document()} | {:error, {:soap_fault, String.t()} | wait() | :malformed_xml}
  def parse(body, opts \\ []) when is_binary(body) do
    with {:ok, doc} <- parse_document(body, opts) do
      # The fault element is detected before its text is read: a fault whose
      # `faultstring` is empty is still a fault, and reading the text first
      # would make it indistinguishable from no fault at all.
      case xpath(doc, ~x"//s:Fault"o) do
        nil -> {:ok, doc}
        fault -> {:error, fault_reason(fault)}
      end
    end
  end

  # The code sits in the fault's detail, beside the back-off hint.
  defp fault_reason(fault) do
    wait(fault, text(fault, ~x".//e:ResponseCode/text()")) ||
      {:soap_fault, SafeXml.xpath(fault, ~x"./faultstring/text()"s)}
  end

  @doc "Returns every response message of the given local name."
  @spec response_messages(document(), String.t()) :: [document()]
  def response_messages(doc, message_name) do
    xpath(doc, ~x"//m:ResponseMessages/m:#{message_name}"l)
  end

  @doc "Returns the `ResponseCode` text of each given response message."
  @spec response_codes([document()]) :: [String.t()]
  def response_codes(messages) do
    Enum.map(messages, &response_code/1)
  end

  @doc """
  Returns the `ResponseCode` text of one response message.

  A message carrying no `m:ResponseCode` yields `""`, as does one carrying an
  empty element. The two are not distinguished, and need not be: `""` is not a
  valid EWS response code either way, so both mean "this message stated no
  outcome" and callers can treat them as one case.
  """
  @spec response_code(document()) :: String.t()
  def response_code(message) do
    xpath(message, ~x"./m:ResponseCode/text()"s)
  end

  @doc """
  Returns whether one response message states success.

  A message stating no code at all reads back as `""`, which is not `"NoError"`
  and so counts as a failure. That is deliberate: `""` is not a valid EWS
  response code, so the message stated no outcome and is not evidence of one.

  Read from `m:ResponseCode` rather than from the message's `ResponseClass`
  attribute, so that the one thing separating a readable message from an
  unreadable one is stated in a single place: this predicate is the only
  definition of success on the EWS path, and every caller that partitions
  messages goes through it.
  """
  @spec succeeded?(document()) :: boolean()
  def succeeded?(message), do: response_code(message) == "NoError"

  @doc """
  Returns the response messages of `message_name`, or the first stated failure.

  Every read on this path wants the same thing: the messages, but only if the
  server said they mean anything. Skipping a failed message instead answers an
  empty payload, and no caller can tell that apart from a mailbox that really
  is empty — a discovery reporting no calendars, or a sync reporting no
  events, both of which get persisted as the truth. Failing here keeps the
  server's own words in the error term, where they can be mapped to something
  the account owner can act on.

  A document carrying no message of that name at all is its own failure rather
  than an empty list, for the same reason: the operation was asked for and
  nothing answered it.
  """
  @spec require_success(document(), String.t()) :: {:ok, [document()]} | {:error, failure()}
  def require_success(doc, message_name) do
    case response_messages(doc, message_name) do
      [] -> {:error, :no_response_messages}
      messages -> first_failure(messages)
    end
  end

  defp first_failure(messages) do
    case Enum.find(messages, &(not succeeded?(&1))) do
      nil -> {:ok, messages}
      failed -> {:error, message_failure(failed)}
    end
  end

  @doc """
  Why a response message that is not a success failed. `code` is the message's
  own, given by a caller that reads it from elsewhere than `response_code/1`
  does.

  A throttled request can be reported as `ErrorInternalServerError` with the
  throttling named as its inner error, so the inner code is asked first.
  """
  @spec message_failure(document(), String.t() | nil) :: wait() | {:response_code, String.t()}
  def message_failure(message, code \\ nil) do
    code = code || response_code(message)

    with nil <- wait(message, detail_value(message, "InnerErrorResponseCode")),
         nil <- wait(message, code),
         do: {:response_code, code}
  end

  defp wait(node, code) when code in @throttled_codes do
    case node |> detail_value("BackOffMilliseconds") |> to_string() |> Integer.parse() do
      {milliseconds, _rest} when milliseconds > 0 -> {:rate_limited, ceil(milliseconds / 1000)}
      _no_hint -> {:rate_limited, @default_back_off_seconds}
    end
  end

  defp wait(_node, code) when code in @transient_codes, do: :server_unresponsive
  defp wait(_node, _code), do: nil

  # What a failure adds to its code, by name: `<t:Value Name="...">`.
  defp detail_value(node, name) do
    node
    |> xpath(~x".//t:Value"l)
    |> Enum.find_value(&(text(&1, ~x"./@Name") == name && text(&1, ~x"./text()")))
  end

  @doc "Binds the EWS prefixes (`t:`, `m:`, `e:`, `s:`) onto an xpath expression."
  @spec bind(xpath_spec()) :: xpath_spec()
  def bind(%SweetXpath{} = expr) do
    Enum.reduce(@namespaces, expr, fn {prefix, uri}, acc -> add_namespace(acc, prefix, uri) end)
  end

  @doc """
  `SafeXml.xpath/3` with the EWS prefixes bound on the spec and every subspec.

  Subspecs nest: a value of `[expression, key: expression]` is descended into,
  so every expression in the tree is bound however deep it sits.
  """
  @spec xpath(document(), xpath_spec(), keyword()) :: term()
  def xpath(node, spec, subspecs \\ []) do
    SafeXml.xpath(node, bind(spec), bind_subspecs(subspecs))
  end

  @doc """
  Reads one text or attribute value, answering `nil` where EWS answers `""`.

  A string-cast xpath returns `""` both for an element the server omitted and
  for one it sent empty, and every reader on this path means "absent" by
  either. Folding the emptiness check into the read keeps that decision in one
  place instead of once per call site.

  The spec is read as a string whatever cast modifier it carries, so
  `~x"./t:UID/text()"` and `~x"./t:UID/text()"s` behave alike. The `so`
  modifier is not a substitute: it answers `""` for a missing element too.

  A spec that can match more than one node needs care: casting a nodeset to a
  string concatenates every match, so a document-wide
  `//m:ResponseCode/text()` over two response messages answers
  `"NoErrorErrorAccessDenied"` rather than either code. The relative reads on
  this path descend from a single element and cannot match twice; a
  document-wide one is the caller's to bound.
  """
  @spec text(document(), xpath_spec()) :: String.t() | nil
  def text(node, %SweetXpath{} = spec) do
    case xpath(node, %{spec | cast_to: :string}) do
      "" -> nil
      value -> value
    end
  end

  defp bind_subspecs(subspecs) do
    Enum.map(subspecs, fn {key, value} -> {key, bind_subspec(value)} end)
  end

  defp bind_subspec(%SweetXpath{} = expr), do: bind(expr)
  defp bind_subspec([%SweetXpath{} = expr | nested]), do: [bind(expr) | bind_subspecs(nested)]

  defp parse_document(body, opts) do
    case SafeXml.parse(body) do
      {:ok, doc} ->
        {:ok, doc}

      {:error, reason} ->
        if Keyword.get(opts, :log, true) do
          Logger.warning("Exchange SOAP response is not parseable XML",
            error: cause_label(reason)
          )
        end

        {:error, :malformed_xml}
    end
  end

  # The body itself is never logged: it is calendar data from the user's
  # mailbox. `SafeXml` already reduces a failure to its shape and line, so
  # neither form here can carry input.
  defp cause_label(:doctype_not_allowed), do: "DOCTYPE refused"
  defp cause_label(:too_deep), do: "elements nested too deeply"
  defp cause_label({:malformed_xml, nil}), do: "malformed XML"
  defp cause_label({:malformed_xml, line}), do: "malformed XML at line #{line}"
end
