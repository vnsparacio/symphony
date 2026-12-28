defmodule SymphonyElixir.Notion.AgentTool do
  @moduledoc """
  Provider-native Notion tool exposed to Codex app-server turns.

  Unlike the raw REST tools of the other adapters, `notion_api` is a closed set
  of actions. A worker can update its own ticket's bookkeeping, read and append
  to its body, comment, read other tickets in the same data source, and file a
  follow-up ticket. It cannot write the owner's dispatch gate (`Authorized`,
  `Runner`, `Route`, `Project`, `Blocked by`), move a ticket to a terminal
  state, archive or delete anything, or address a page outside the configured
  Tickets data source.
  """

  alias SymphonyElixir.Notion.Client
  alias SymphonyElixir.Tracker.Issue

  @notion_api_tool "notion_api"

  @action_arguments %{
    "get_ticket" => ["ticket"],
    "query_tickets" => ["filter", "sorts", "start_cursor", "page_size"],
    "read_body" => ["ticket"],
    "update_ticket" => ["properties"],
    "append_body" => ["markdown", "after"],
    "list_comments" => ["start_cursor"],
    "add_comment" => ["text"],
    "create_ticket" => ["title", "markdown"]
  }
  @actions @action_arguments |> Map.keys() |> Enum.sort()

  @writable_fields ["status", "agent_status", "agent_blocked", "attempts", "branch", "pr"]
  @protected_fields ["authorized", "runner", "route", "project", "blocked_by"]
  @forbidden_statuses ["done", "canceled", "cancelled", "duplicate"]
  @follow_up_status "Backlog"

  # Notion caps one rich text element at 2000 characters and an array at 100
  # elements. Chunks of 1000 code points stay inside the cap however Notion
  # counts characters outside the Basic Multilingual Plane.
  @text_chunk_size 1_000
  @max_text_chunks 100

  # Notion's Markdown can create a subpage or database with a tag, and a tag
  # that carries a URL can point at content outside the current ticket
  # (synced block references, mentions). Both are refused.
  @forbidden_markdown_tags ~r/<\s*(page|database|data-source)\b/i
  @forbidden_markdown_urls ~r/<[^>]*\b(url|source|src|data-source-url)\s*=/i

  @notion_api_description """
  Read and update Notion tickets using Symphony's configured auth. Actions:
  get_ticket and read_body (current ticket, or `ticket` = page ID of another ticket in the same
  data source); query_tickets (`filter`, `sorts`, `start_cursor`, `page_size` as in Notion's
  data source query); update_ticket (`properties` limited to status, agent_status, agent_blocked,
  attempts, branch, pr; terminal statuses are refused); append_body (`markdown`, optional `after`
  anchor text) appends to the current ticket's body; list_comments and add_comment (`text`) on the
  current ticket; create_ticket (`title`, optional `markdown`) files an unauthorized Backlog ticket.
  """
  @notion_api_input_schema %{
    "type" => "object",
    "additionalProperties" => false,
    "required" => ["action"],
    "properties" => %{
      "action" => %{"type" => "string", "enum" => @actions, "description" => "Operation to run."},
      "ticket" => %{
        "type" => ["string", "null"],
        "description" => "Page ID of a ticket in the same data source. Defaults to the current ticket."
      },
      "properties" => %{
        "type" => ["object", "null"],
        "description" => "update_ticket: status, agent_status, agent_blocked, attempts, branch, pr.",
        "additionalProperties" => true
      },
      "markdown" => %{
        "type" => ["string", "null"],
        "description" => "append_body: Markdown to append. create_ticket: the new ticket's body."
      },
      "after" => %{
        "type" => ["string", "null"],
        "description" => "append_body: insert after the block that starts with this text instead of at the end."
      },
      "text" => %{"type" => ["string", "null"], "description" => "add_comment: comment text."},
      "title" => %{"type" => ["string", "null"], "description" => "create_ticket: title."},
      "filter" => %{
        "type" => ["object", "null"],
        "description" => "query_tickets: Notion filter object.",
        "additionalProperties" => true
      },
      "sorts" => %{"type" => ["array", "null"], "description" => "query_tickets: Notion sort objects."},
      "start_cursor" => %{"type" => ["string", "null"], "description" => "Pagination cursor."},
      "page_size" => %{"type" => ["integer", "null"], "description" => "query_tickets: 1 to 100."}
    }
  }

  @spec execute(String.t() | nil, term(), keyword()) :: map()
  def execute(tool, arguments, opts) do
    case tool do
      @notion_api_tool -> execute_notion_api(arguments, opts)
      other -> unsupported_tool_response(other)
    end
  end

  @spec tool_specs() :: [map()]
  def tool_specs do
    [
      %{
        "name" => @notion_api_tool,
        "description" => @notion_api_description,
        "inputSchema" => @notion_api_input_schema
      }
    ]
  end

  defp execute_notion_api(arguments, opts) do
    notion_client = Keyword.get(opts, :notion_client, &Client.request/5)
    client_opts = Keyword.take(opts, [:tracker_settings])
    request = fn method, path, query, body -> notion_client.(method, path, query, body, client_opts) end

    with {:ok, action, args} <- normalize_arguments(arguments),
         {:ok, settings} <- tool_settings(opts),
         {:ok, current_id} <- current_ticket(opts, settings),
         {:ok, %{status: status, body: body}} when is_integer(status) <-
           run(action, args, %{settings: settings, current_id: current_id, request: request}) do
      rest_response(status, body)
    else
      {:error, reason} -> failure_response(tool_error_payload(reason))
      _ -> failure_response(tool_error_payload(:notion_unknown_payload))
    end
  end

  defp normalize_arguments(arguments) when is_map(arguments) do
    with {:ok, action} <- normalize_action(Map.get(arguments, "action")) do
      case Map.keys(arguments) -- ["action" | Map.fetch!(@action_arguments, action)] do
        [] -> {:ok, action, arguments}
        [key | _rest] -> {:error, {:unsupported_argument, action, key}}
      end
    end
  end

  defp normalize_arguments(_arguments), do: {:error, :invalid_arguments}

  defp normalize_action(action) when is_binary(action) do
    normalized = action |> String.trim() |> String.downcase()
    if normalized in @actions, do: {:ok, normalized}, else: {:error, :invalid_action}
  end

  defp normalize_action(_action), do: {:error, :invalid_action}

  defp tool_settings(opts) do
    case Keyword.get(opts, :tracker_settings) do
      %{} = tracker_settings -> Client.settings(tracker_settings)
      _ -> {:error, :missing_tracker_settings}
    end
  end

  # The current ticket comes from the session's normalized issue, never from
  # tool arguments, so a worker cannot point its writes at another ticket.
  defp current_ticket(opts, settings) do
    case Keyword.get(opts, :issue) do
      %Issue{id: id, native_ref: %{"data_source_id" => data_source_id}} ->
        if Client.valid_id?(id) and Client.same_id?(data_source_id, settings.data_source_id) do
          {:ok, id}
        else
          {:error, :outside_data_source}
        end

      _ ->
        {:error, :missing_current_ticket}
    end
  end

  defp run("get_ticket", args, context) do
    with {:ok, id} <- ticket_argument(args, context), do: fetch_ticket(id, context)
  end

  defp run("read_body", args, context) do
    with {:ok, id} <- ticket_argument(args, context),
         :ok <- ensure_in_data_source(id, context) do
      context.request.("GET", "/v1/pages/#{id}/markdown", [], nil)
    end
  end

  defp run("query_tickets", args, context) do
    with {:ok, body} <- query_body(args) do
      context.request.(
        "POST",
        "/v1/data_sources/#{context.settings.data_source_id}/query",
        ticket_properties_query(context.settings),
        body
      )
    end
  end

  defp run("update_ticket", args, context) do
    with {:ok, properties} <- update_properties(Map.get(args, "properties"), context.settings) do
      context.request.("PATCH", "/v1/pages/#{context.current_id}", [], %{"properties" => properties})
    end
  end

  defp run("append_body", args, context) do
    with {:ok, markdown} <- markdown_argument(Map.get(args, "markdown")),
         {:ok, position} <- position_argument(Map.get(args, "after")) do
      body = %{
        "type" => "insert_content",
        "insert_content" => %{"content" => markdown, "position" => position}
      }

      context.request.("PATCH", "/v1/pages/#{context.current_id}/markdown", [], body)
    end
  end

  defp run("list_comments", args, context) do
    with {:ok, cursor} <- cursor_argument(Map.get(args, "start_cursor")) do
      context.request.("GET", "/v1/comments", [{"block_id", context.current_id}] ++ cursor, nil)
    end
  end

  defp run("add_comment", args, context) do
    with {:ok, rich_text} <- text_argument(Map.get(args, "text"), "text") do
      body = %{"parent" => %{"page_id" => context.current_id}, "rich_text" => rich_text}
      context.request.("POST", "/v1/comments", [], body)
    end
  end

  # Follow-up work lands unauthorized in Backlog with no Project, Runner or
  # Route, so it cannot be dispatched until the owner triages it.
  defp run("create_ticket", args, context) do
    names = context.settings.properties

    with {:ok, title} <- text_argument(Map.get(args, "title"), "title"),
         {:ok, markdown} <- optional_markdown_argument(Map.get(args, "markdown")) do
      body =
        %{
          "parent" => %{"type" => "data_source_id", "data_source_id" => context.settings.data_source_id},
          "properties" => %{
            names["title"] => %{"title" => title},
            names["status"] => %{"status" => %{"name" => @follow_up_status}},
            names["authorized"] => %{"checkbox" => false}
          }
        }
        |> maybe_put("markdown", markdown)

      context.request.("POST", "/v1/pages", [], body)
    end
  end

  defp ticket_argument(args, context) do
    case Map.get(args, "ticket") do
      nil -> {:ok, context.current_id}
      id -> if Client.valid_id?(id), do: {:ok, id}, else: {:error, {:invalid_argument, "ticket"}}
    end
  end

  # Reads of another page are only answered when Notion reports the configured
  # data source as its parent. Any other response is returned as it came.
  defp fetch_ticket(id, context) do
    case context.request.("GET", "/v1/pages/#{id}", [], nil) do
      {:ok, %{status: status, body: page}} = response when status in 200..299 ->
        if in_data_source?(page, context.settings), do: response, else: {:error, :outside_data_source}

      other ->
        other
    end
  end

  defp ensure_in_data_source(id, context) do
    if Client.same_id?(id, context.current_id) do
      :ok
    else
      case fetch_ticket(id, context) do
        {:ok, %{status: status}} when status in 200..299 -> :ok
        other -> other
      end
    end
  end

  defp in_data_source?(%{"parent" => %{"data_source_id" => data_source_id}}, settings) do
    Client.same_id?(data_source_id, settings.data_source_id)
  end

  defp in_data_source?(_page, _settings), do: false

  defp query_body(args) do
    Enum.reduce_while(["filter", "sorts", "start_cursor", "page_size"], {:ok, %{}}, fn key, {:ok, body} ->
      case query_argument(key, Map.get(args, key)) do
        :absent -> {:cont, {:ok, body}}
        {:ok, value} -> {:cont, {:ok, Map.put(body, key, value)}}
        :error -> {:halt, {:error, {:invalid_argument, key}}}
      end
    end)
  end

  defp query_argument(_key, nil), do: :absent

  defp query_argument(key, value) do
    if valid_query_argument?(key, value), do: {:ok, value}, else: :error
  end

  defp valid_query_argument?("filter", value), do: is_map(value)
  defp valid_query_argument?("sorts", value), do: is_list(value)
  defp valid_query_argument?("start_cursor", value), do: present_string?(value)
  defp valid_query_argument?("page_size", value), do: is_integer(value) and value in 1..100

  # From Notion-Version 2026-12-01 a query returns only the title unless the
  # wanted properties are named, so every mapped property is requested.
  defp ticket_properties_query(settings) do
    settings.properties
    |> Map.values()
    |> Enum.sort()
    |> Enum.map(&{"filter_properties", &1})
  end

  defp update_properties(properties, settings) when is_map(properties) and map_size(properties) > 0 do
    Enum.reduce_while(properties, {:ok, %{}}, fn {key, value}, {:ok, payload} ->
      with {:ok, field} <- writable_field(key, settings),
           {:ok, property_value} <- property_value(field, value, settings) do
        {:cont, {:ok, Map.put(payload, settings.properties[field], property_value)}}
      else
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp update_properties(_properties, _settings), do: {:error, {:invalid_argument, "properties"}}

  # A key may be the normalized field ("agent_status") or the property's name
  # in Notion ("Agent status"). It is refused if either reading is protected.
  defp writable_field(key, settings) when is_binary(key) do
    name = key |> String.trim() |> String.downcase()
    canonical = String.replace(name, ~r/[\s-]+/, "_")

    named =
      for {field, property_name} <- settings.properties, String.downcase(property_name) == name, do: field

    candidates = [canonical | named]

    cond do
      Enum.any?(candidates, &(&1 in @protected_fields)) -> {:error, {:protected_property, key}}
      field = Enum.find(candidates, &(&1 in @writable_fields)) -> {:ok, field}
      true -> {:error, {:unsupported_property, key}}
    end
  end

  defp writable_field(key, _settings), do: {:error, {:unsupported_property, key}}

  defp property_value("status", value, settings) when is_binary(value) do
    status = String.trim(value)

    cond do
      status == "" -> {:error, {:invalid_property_value, "status"}}
      terminal_status?(status, settings) -> {:error, {:forbidden_status, status}}
      true -> {:ok, %{"status" => %{"name" => status}}}
    end
  end

  defp property_value(field, nil, _settings) when field in ["agent_status", "branch"] do
    {:ok, %{"rich_text" => []}}
  end

  defp property_value(field, value, _settings) when field in ["agent_status", "branch"] and is_binary(value) do
    case rich_text(value) do
      {:ok, rich_text} -> {:ok, %{"rich_text" => rich_text}}
      :error -> {:error, {:invalid_property_value, field}}
    end
  end

  defp property_value("agent_blocked", value, _settings) when is_boolean(value) do
    {:ok, %{"checkbox" => value}}
  end

  defp property_value("attempts", value, _settings) when is_integer(value) and value >= 0 do
    {:ok, %{"number" => value}}
  end

  defp property_value("pr", nil, _settings), do: {:ok, %{"url" => nil}}

  defp property_value("pr", value, _settings) when is_binary(value) do
    url = String.trim(value)

    if String.starts_with?(url, ["https://", "http://"]) and String.length(url) <= 2_000 do
      {:ok, %{"url" => url}}
    else
      {:error, {:invalid_property_value, "pr"}}
    end
  end

  defp property_value(field, _value, _settings), do: {:error, {:invalid_property_value, field}}

  # Compared on letters and digits only, after Unicode compatibility folding,
  # so padding a terminal name with invisible or look-alike characters does
  # not get it past the check.
  defp terminal_status?(status, settings) do
    comparable = comparable_status(status)

    Enum.any?(@forbidden_statuses ++ settings.terminal_states, &(comparable_status(&1) == comparable))
  end

  defp comparable_status(status) do
    folded = status |> String.normalize(:nfkc) |> String.downcase()

    case String.replace(folded, ~r/[^\p{L}\p{N}]+/u, "") do
      "" -> folded
      letters_and_digits -> letters_and_digits
    end
  end

  defp markdown_argument(markdown) do
    cond do
      not present_string?(markdown) -> {:error, {:invalid_argument, "markdown"}}
      Regex.match?(@forbidden_markdown_tags, markdown) -> {:error, :forbidden_markdown}
      Regex.match?(@forbidden_markdown_urls, markdown) -> {:error, :forbidden_markdown}
      true -> {:ok, markdown}
    end
  end

  defp optional_markdown_argument(nil), do: {:ok, nil}
  defp optional_markdown_argument(markdown), do: markdown_argument(markdown)

  defp position_argument(nil), do: {:ok, %{"type" => "end"}}

  defp position_argument(anchor) do
    if present_string?(anchor) do
      {:ok, %{"type" => "after_content", "anchor" => anchor}}
    else
      {:error, {:invalid_argument, "after"}}
    end
  end

  defp cursor_argument(nil), do: {:ok, []}

  defp cursor_argument(cursor) do
    if present_string?(cursor) do
      {:ok, [{"start_cursor", cursor}]}
    else
      {:error, {:invalid_argument, "start_cursor"}}
    end
  end

  defp text_argument(text, name) do
    with true <- present_string?(text),
         {:ok, rich_text} <- rich_text(String.trim(text)) do
      {:ok, rich_text}
    else
      _ -> {:error, {:invalid_argument, name}}
    end
  end

  defp rich_text(text) do
    chunks =
      text
      |> String.codepoints()
      |> Enum.chunk_every(@text_chunk_size)
      |> Enum.map(&%{"type" => "text", "text" => %{"content" => Enum.join(&1)}})

    if length(chunks) <= @max_text_chunks, do: {:ok, chunks}, else: :error
  end

  defp rest_response(status, body) do
    dynamic_tool_response(status in 200..299, encode_payload(%{"status" => status, "body" => body}))
  end

  defp failure_response(payload), do: dynamic_tool_response(false, encode_payload(payload))

  defp dynamic_tool_response(success, output) do
    %{
      "success" => success,
      "output" => output,
      "contentItems" => [%{"type" => "inputText", "text" => output}]
    }
  end

  defp encode_payload(payload) do
    case Jason.encode(payload, pretty: true) do
      {:ok, output} -> output
      {:error, _reason} -> inspect(payload)
    end
  end

  defp unsupported_tool_response(tool) do
    failure_response(%{
      "error" => %{
        "message" => "Unsupported dynamic tool: #{inspect(tool)}.",
        "supportedTools" => supported_tool_names()
      }
    })
  end

  defp tool_error_payload(:invalid_arguments) do
    error("notion_api expects an object with an action.")
  end

  defp tool_error_payload(:invalid_action) do
    error("notion_api.action must be one of: #{Enum.join(@actions, ", ")}.")
  end

  defp tool_error_payload({:unsupported_argument, action, key}) do
    error(
      "notion_api action #{action} does not accept #{inspect(key)}. " <>
        "Archiving, deleting and raw API requests are not available."
    )
  end

  defp tool_error_payload({:invalid_argument, name}) do
    error("notion_api.#{name} is missing or invalid for this action.")
  end

  defp tool_error_payload({:protected_property, key}) do
    error(
      "notion_api cannot write #{inspect(key)}. " <>
        "Authorized, Runner, Route, Project and Blocked by are owner-controlled."
    )
  end

  defp tool_error_payload({:unsupported_property, key}) do
    error("notion_api cannot write #{inspect(key)}. Writable properties: #{Enum.join(@writable_fields, ", ")}.")
  end

  defp tool_error_payload({:invalid_property_value, field}) do
    error("notion_api.properties.#{field} has an invalid value.")
  end

  defp tool_error_payload({:forbidden_status, status}) do
    error("notion_api cannot set Status to #{inspect(status)}. Terminal states are set by the owner.")
  end

  defp tool_error_payload(:forbidden_markdown) do
    error(
      "notion_api Markdown must not contain <page>, <database> or <data-source> tags, " <>
        "or any tag with a url or source attribute. Use [text](url) links instead."
    )
  end

  defp tool_error_payload(:outside_data_source) do
    error("notion_api can only reach tickets in the configured Tickets data source.")
  end

  defp tool_error_payload(:missing_current_ticket) do
    error("notion_api needs the current Notion ticket, and this session has none.")
  end

  defp tool_error_payload(:missing_notion_api_token) do
    error("Symphony is missing Notion auth. Set tracker.provider.api_key or export NOTION_API_KEY.")
  end

  defp tool_error_payload({:notion_api_request, reason}) do
    error("Notion API request failed before receiving a response.", inspect(reason))
  end

  defp tool_error_payload({:notion_rate_limited, retry_after_ms}) do
    error("Notion rate limited the request. Retry after #{retry_after_ms} ms.")
  end

  defp tool_error_payload(reason) do
    error("Notion tool execution failed.", inspect(reason))
  end

  defp error(message), do: %{"error" => %{"message" => message}}
  defp error(message, reason), do: %{"error" => %{"message" => message, "reason" => reason}}

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp present_string?(value) when is_binary(value), do: String.trim(value) != ""
  defp present_string?(_value), do: false

  defp supported_tool_names, do: Enum.map(tool_specs(), & &1["name"])
end
