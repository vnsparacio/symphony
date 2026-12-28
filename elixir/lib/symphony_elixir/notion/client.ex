defmodule SymphonyElixir.Notion.Client do
  @moduledoc """
  Thin Notion REST client for polling tickets in one data source.

  Scope is the configured data source narrowed to one runner and one
  repository. Dispatch eligibility is read from the data source's
  `Dispatchable` formula and is never re-derived here.
  """

  require Logger
  alias SymphonyElixir.Config
  alias SymphonyElixir.Tracker.Issue

  @default_endpoint "https://api.notion.com"
  @notion_version "2026-12-01"
  @default_runner "Codex"
  @page_size 100
  @max_rate_limit_retries 2
  @max_retry_wait_ms 10_000
  @default_retry_wait_ms 1_000

  @default_properties %{
    "title" => "Title",
    "ticket_id" => "Ticket ID",
    "status" => "Status",
    "runner" => "Runner",
    "route" => "Route",
    "workstream" => "Workstream",
    "type" => "Type",
    "priority" => "Priority",
    "dispatchable" => "Dispatchable",
    "blocked_by" => "Blocked by",
    "branch" => "Branch",
    "repo" => "Repo",
    "authorized" => "Authorized",
    "project" => "Project",
    "agent_status" => "Agent status",
    "agent_blocked" => "Agent blocked",
    "attempts" => "Attempts",
    "pr" => "PR"
  }

  @poll_fields [
    "title",
    "ticket_id",
    "status",
    "runner",
    "route",
    "workstream",
    "type",
    "priority",
    "dispatchable",
    "blocked_by",
    "branch",
    "repo"
  ]

  @priorities %{"urgent" => 1, "high" => 2, "medium" => 3, "low" => 4}

  @id_pattern ~r/\A[0-9a-fA-F]{8}-?[0-9a-fA-F]{4}-?[0-9a-fA-F]{4}-?[0-9a-fA-F]{4}-?[0-9a-fA-F]{12}\z/

  @type request_fun :: (String.t(), String.t(), [{String.t(), String.t()}], term(), map() -> term())

  @spec validate_settings(map()) :: :ok | {:error, term()}
  def validate_settings(tracker_settings) do
    with {:ok, _settings} <- settings(tracker_settings), do: :ok
  end

  @spec secret_environment_names(map()) :: [String.t()]
  def secret_environment_names(tracker_settings) do
    provider = provider_settings(tracker_settings)

    ["NOTION_API_KEY" | env_reference_names([provider["api_key"]])]
    |> Enum.uniq()
  end

  @spec fetch_issues_by_states([String.t()]) :: {:ok, [Issue.t()]} | {:error, term()}
  def fetch_issues_by_states(states) when is_list(states) do
    fetch_issues_by_states(states, Config.settings!().tracker, [])
  end

  @spec fetch_issues_by_ids([String.t()]) :: {:ok, [Issue.t()]} | {:error, term()}
  def fetch_issues_by_ids(ids) when is_list(ids) do
    fetch_issues_by_ids(ids, Config.settings!().tracker, [])
  end

  @doc """
  Sends one Notion request with the configured credential. An HTTP 429
  response is retried after its `Retry-After` delay; any other response is
  returned to the caller whatever its status.
  """
  @spec request(String.t(), String.t(), [{String.t(), String.t()}], term(), keyword()) ::
          {:ok, %{status: integer(), body: term()}} | {:error, term()}
  def request(method, path, query, body, opts \\ [])
      when is_binary(method) and is_binary(path) and is_list(query) and is_list(opts) do
    tracker_settings = Keyword.get_lazy(opts, :tracker_settings, fn -> Config.settings!().tracker end)

    with {:ok, notion_settings} <- settings(tracker_settings) do
      request_with_retry(method, path, query, body, with_transport(notion_settings, opts), 0)
    end
  end

  @doc """
  Resolves the effective Notion settings from tracker settings: endpoint,
  credential, scope, property names, and normalized terminal states.
  """
  @spec settings(map()) :: {:ok, map()} | {:error, term()}
  def settings(tracker_settings) when is_map(tracker_settings) do
    provider = provider_settings(tracker_settings)

    with {:ok, data_source_id} <- data_source_id(provider),
         {:ok, repo} <- required(provider, "repo", :missing_notion_repo),
         {:ok, runner} <- runner(provider),
         {:ok, api_key} <- api_key(provider),
         {:ok, endpoint} <- endpoint(provider),
         {:ok, notion_version} <- notion_version(provider),
         {:ok, properties} <- properties(provider) do
      {:ok,
       %{
         endpoint: endpoint,
         api_key: api_key,
         notion_version: notion_version,
         data_source_id: data_source_id,
         repo: repo,
         runner: runner,
         properties: properties,
         terminal_states: terminal_states(tracker_settings)
       }}
    end
  end

  @spec valid_id?(term()) :: boolean()
  def valid_id?(id) when is_binary(id), do: Regex.match?(@id_pattern, id)
  def valid_id?(_id), do: false

  @spec same_id?(term(), term()) :: boolean()
  def same_id?(left, right) when is_binary(left) and is_binary(right) do
    valid_id?(left) and comparable_id(left) == comparable_id(right)
  end

  def same_id?(_left, _right), do: false

  @doc false
  @spec normalize_page_for_test(map(), map()) :: {:ok, Issue.t()} | :out_of_scope | :malformed | {:error, term()}
  def normalize_page_for_test(page, tracker_settings) when is_map(tracker_settings) do
    with {:ok, notion_settings} <- settings(tracker_settings) do
      normalize_page(page, notion_settings)
    end
  end

  @doc false
  @spec fetch_issues_by_states_for_test([String.t()], map(), request_fun(), keyword()) ::
          {:ok, [Issue.t()]} | {:error, term()}
  def fetch_issues_by_states_for_test(states, tracker_settings, request_fun, opts \\ [])
      when is_list(states) and is_map(tracker_settings) and is_function(request_fun, 5) do
    fetch_issues_by_states(states, tracker_settings, Keyword.put(opts, :request_fun, request_fun))
  end

  @doc false
  @spec fetch_issues_by_ids_for_test([String.t()], map(), request_fun(), keyword()) ::
          {:ok, [Issue.t()]} | {:error, term()}
  def fetch_issues_by_ids_for_test(ids, tracker_settings, request_fun, opts \\ [])
      when is_list(ids) and is_map(tracker_settings) and is_function(request_fun, 5) do
    fetch_issues_by_ids(ids, tracker_settings, Keyword.put(opts, :request_fun, request_fun))
  end

  defp fetch_issues_by_states([], _tracker_settings, _opts), do: {:ok, []}

  defp fetch_issues_by_states(states, tracker_settings, opts) do
    with {:ok, notion_settings} <- settings(tracker_settings) do
      settings = with_transport(notion_settings, opts)

      with {:ok, issues} <- fetch_state_pages(states, settings, nil, [], []) do
        attach_descriptions(issues, settings)
      end
    end
  end

  defp fetch_state_pages(states, settings, cursor, seen_cursors, pages) do
    body =
      %{"filter" => state_filter(states, settings), "page_size" => @page_size}
      |> maybe_put("start_cursor", cursor)

    with {:ok, payload} <-
           request_json(
             "POST",
             "/v1/data_sources/#{settings.data_source_id}/query",
             poll_query(settings),
             body,
             settings
           ),
         {:ok, raw_pages, next_cursor} <- query_page(payload) do
      updated_pages = [normalize_candidate_page(raw_pages, states, settings) | pages]

      cond do
        next_cursor == :done ->
          {:ok, updated_pages |> Enum.reverse() |> List.flatten()}

        next_cursor in seen_cursors ->
          {:error, :notion_repeated_cursor}

        true ->
          fetch_state_pages(states, settings, next_cursor, [next_cursor | seen_cursors], updated_pages)
      end
    end
  end

  defp fetch_issues_by_ids([], _tracker_settings, _opts), do: {:ok, []}

  defp fetch_issues_by_ids(ids, tracker_settings, opts) do
    with {:ok, notion_settings} <- settings(tracker_settings) do
      settings = with_transport(notion_settings, opts)

      ids
      |> Enum.filter(&valid_id?/1)
      |> Enum.uniq_by(&comparable_id/1)
      |> fetch_requested_pages(settings, [])
    end
  end

  defp fetch_requested_pages([], settings, issues) do
    issues |> Enum.reverse() |> attach_descriptions(settings)
  end

  defp fetch_requested_pages([id | rest], settings, issues) do
    case request_with_retry("GET", "/v1/pages/#{id}", [], nil, settings, 0) do
      {:ok, %{status: 404}} ->
        fetch_requested_pages(rest, settings, issues)

      {:ok, %{status: status, body: page}} when status in 200..299 ->
        case normalize_page(page, settings) do
          {:ok, issue} -> fetch_requested_pages(rest, settings, [issue | issues])
          :out_of_scope -> fetch_requested_pages(rest, settings, issues)
          :malformed -> {:error, {:notion_malformed_record, id}}
        end

      {:ok, %{status: status}} ->
        Logger.error("Notion API request failed status=#{status} method=GET path=/v1/pages/#{id}")
        {:error, {:notion_api_status, status}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp query_page(%{"request_status" => %{"type" => "incomplete"}}) do
    {:error, :notion_query_incomplete}
  end

  defp query_page(%{"results" => results, "has_more" => true, "next_cursor" => cursor})
       when is_list(results) and is_binary(cursor) and cursor != "" do
    {:ok, results, cursor}
  end

  defp query_page(%{"results" => results, "has_more" => true}) when is_list(results) do
    {:error, :notion_missing_next_cursor}
  end

  defp query_page(%{"results" => results, "has_more" => false}) when is_list(results) do
    {:ok, results, :done}
  end

  defp query_page(_payload), do: {:error, :notion_unknown_payload}

  defp normalize_candidate_page(raw_pages, states, settings) do
    requested_states = states |> Enum.map(&normalize_state/1) |> MapSet.new()
    normalized = Enum.map(raw_pages, &normalize_page(&1, settings))
    malformed_count = Enum.count(normalized, &(&1 == :malformed))

    if malformed_count > 0 do
      Logger.warning("Dropping malformed Notion ticket records count=#{malformed_count}")
    end

    Enum.flat_map(normalized, fn
      {:ok, %Issue{state: state} = issue} ->
        if MapSet.member?(requested_states, normalize_state(state)), do: [issue], else: []

      _ ->
        []
    end)
  end

  defp attach_descriptions(issues, settings) do
    issues
    |> Enum.reduce_while({:ok, []}, fn issue, {:ok, acc} ->
      case attach_description(issue, settings) do
        {:ok, issue} -> {:cont, {:ok, [issue | acc]}}
        :omit -> {:cont, {:ok, acc}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, issues} -> {:ok, Enum.reverse(issues)}
      {:error, reason} -> {:error, reason}
    end
  end

  # The page body is only needed to prompt a worker, so it is fetched for
  # tickets that could still be dispatched or are running. A 404 means the
  # page left the integration's view after it was listed, so it is omitted.
  defp attach_description(%Issue{dispatchable: true, id: id, state: state} = issue, settings) do
    if normalize_state(state) in settings.terminal_states do
      {:ok, issue}
    else
      case request_json("GET", "/v1/pages/#{id}/markdown", [], nil, settings) do
        {:ok, %{"markdown" => markdown}} when is_binary(markdown) ->
          {:ok, %{issue | description: normalize_string(markdown)}}

        {:ok, _payload} ->
          {:error, :notion_unknown_payload}

        {:error, {:notion_api_status, 404}} ->
          Logger.warning("Omitting Notion ticket whose body is no longer visible issue_id=#{id}")
          :omit

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp attach_description(%Issue{} = issue, _settings), do: {:ok, issue}

  defp normalize_page(%{"object" => "page", "id" => id, "properties" => properties} = page, settings)
       when is_binary(id) and is_map(properties) do
    cond do
      not valid_id?(id) -> :malformed
      trashed?(page) -> :out_of_scope
      not same_id?(parent_data_source_id(page), settings.data_source_id) -> :out_of_scope
      true -> normalize_scoped_page(page, id, properties, settings)
    end
  end

  defp normalize_page(_page, _settings), do: :malformed

  defp normalize_scoped_page(page, id, properties, settings) do
    names = settings.properties

    with {:ok, runner} <- select_name(properties[names["runner"]]),
         {:ok, repos} <- rollup_strings(properties[names["repo"]]) do
      if same_name?(runner, settings.runner) and Enum.any?(repos, &same_name?(&1, settings.repo)) do
        build_issue(page, id, properties, runner, settings)
      else
        :out_of_scope
      end
    else
      :error -> :malformed
    end
  end

  defp build_issue(page, id, properties, runner, settings) do
    names = settings.properties
    ticket = ticket_id(properties[names["ticket_id"]])
    title = plain_text(properties[names["title"]], "title")
    state = status_name(properties[names["status"]])
    dispatchable = formula_boolean(properties[names["dispatchable"]])

    if is_map(ticket) and present_string?(title) and present_string?(state) and is_boolean(dispatchable) do
      {:ok,
       %Issue{
         id: id,
         native_ref: native_ref(id, page, ticket.number),
         identifier: ticket.identifier,
         title: String.trim(title),
         description: nil,
         priority: priority(properties[names["priority"]]),
         state: state,
         branch_name: normalize_string(plain_text(properties[names["branch"]], "rich_text")),
         url: normalize_string(page["url"]),
         assignee_id: nil,
         labels: labels(runner, properties, names),
         blocked_by: blocked_by(properties[names["blocked_by"]]),
         dispatchable: dispatchable,
         created_at: parse_datetime(page["created_time"]),
         updated_at: parse_datetime(page["last_edited_time"])
       }}
    else
      :malformed
    end
  end

  defp parent_data_source_id(%{"parent" => %{"data_source_id" => data_source_id}}), do: data_source_id
  defp parent_data_source_id(_page), do: nil

  defp trashed?(page) do
    page["in_trash"] == true or page["is_archived"] == true or page["archived"] == true
  end

  defp native_ref(id, page, ticket_number) do
    %{
      "page_id" => id,
      "data_source_id" => parent_data_source_id(page),
      "ticket_number" => ticket_number,
      "url" => normalize_string(page["url"])
    }
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new()
  end

  defp ticket_id(%{"type" => "unique_id", "unique_id" => %{"number" => number} = unique_id})
       when is_integer(number) do
    identifier =
      case normalize_string(unique_id["prefix"]) do
        nil -> Integer.to_string(number)
        prefix -> "#{String.trim(prefix)}-#{number}"
      end

    %{identifier: identifier, number: number}
  end

  defp ticket_id(_property), do: nil

  defp status_name(%{"type" => "status", "status" => %{"name" => name}}) when is_binary(name), do: name
  defp status_name(_property), do: nil

  # A boolean formula arrives as {"type": "formula", "formula": {"type":
  # "boolean", "boolean": true}}. Anything else, including an "unsupported"
  # result, leaves eligibility unknown and makes the record malformed.
  defp formula_boolean(%{"type" => "formula", "formula" => %{"type" => "boolean", "boolean" => value}})
       when is_boolean(value),
       do: value

  defp formula_boolean(_property), do: nil

  defp select_name(%{"type" => "select", "select" => %{"name" => name}}) when is_binary(name), do: {:ok, name}
  defp select_name(%{"type" => "select", "select" => nil}), do: {:ok, nil}
  defp select_name(_property), do: :error

  defp optional_select_name(property) do
    case select_name(property) do
      {:ok, name} -> name
      :error -> nil
    end
  end

  defp rollup_strings(%{"type" => "rollup", "rollup" => %{"type" => "array", "array" => items}})
       when is_list(items) do
    {:ok, Enum.flat_map(items, &rollup_item_strings/1)}
  end

  defp rollup_strings(_property), do: :error

  defp rollup_item_strings(%{"type" => "select"} = item), do: List.wrap(optional_select_name(item))
  defp rollup_item_strings(_item), do: []

  defp plain_text(%{"type" => type} = property, type) do
    case property[type] do
      fragments when is_list(fragments) ->
        Enum.map_join(fragments, "", fn
          %{"plain_text" => text} when is_binary(text) -> text
          _ -> ""
        end)

      _ ->
        nil
    end
  end

  defp plain_text(_property, _type), do: nil

  defp priority(property) do
    case optional_select_name(property) do
      nil -> nil
      name -> Map.get(@priorities, normalize_state(name))
    end
  end

  defp labels(runner, properties, names) do
    [
      {"runner", runner},
      {"route", optional_select_name(properties[names["route"]])},
      {"ws", optional_select_name(properties[names["workstream"]])},
      {"type", optional_select_name(properties[names["type"]])}
    ]
    |> Enum.flat_map(fn {prefix, value} ->
      case normalize_state(value) do
        "" -> []
        normalized -> ["#{prefix}:#{normalized}"]
      end
    end)
    |> Enum.uniq()
  end

  # Notion returns at most 25 relation references inline. Blockers are
  # best-effort metadata here; the gate itself is the Dispatchable formula.
  defp blocked_by(%{"type" => "relation", "relation" => relations}) when is_list(relations) do
    Enum.flat_map(relations, fn
      %{"id" => id} when is_binary(id) and id != "" -> [%{id: id, identifier: nil, state: nil}]
      _ -> []
    end)
  end

  defp blocked_by(_property), do: []

  defp state_filter(states, settings) do
    names = settings.properties

    status_filters =
      states
      |> Enum.uniq()
      |> Enum.map(&%{"property" => names["status"], "status" => %{"equals" => &1}})

    status_filter =
      case status_filters do
        [single] -> single
        many -> %{"or" => many}
      end

    %{
      "and" => [
        status_filter,
        %{"property" => names["runner"], "select" => %{"equals" => settings.runner}},
        %{"property" => names["repo"], "rollup" => %{"any" => %{"select" => %{"equals" => settings.repo}}}}
      ]
    }
  end

  # From Notion-Version 2026-12-01 a query returns only the title unless the
  # wanted properties are named.
  defp poll_query(settings) do
    Enum.map(@poll_fields, &{"filter_properties", settings.properties[&1]})
  end

  defp request_json(method, path, query, body, settings) do
    case request_with_retry(method, path, query, body, settings, 0) do
      {:ok, %{status: status, body: payload}} when status in 200..299 ->
        {:ok, payload}

      {:ok, %{status: status}} ->
        Logger.error("Notion API request failed status=#{status} method=#{method} path=#{path}")
        {:error, {:notion_api_status, status}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp request_with_retry(method, path, query, body, settings, attempt) do
    case settings.request_fun.(method, path, query, body, settings) do
      {:ok, %{status: 429} = response} ->
        wait_ms = retry_after_ms(response)

        if attempt < @max_rate_limit_retries and wait_ms <= @max_retry_wait_ms do
          Logger.warning("Notion API rate limited status=429 retry_after_ms=#{wait_ms} attempt=#{attempt + 1}")
          settings.sleep_fun.(wait_ms)
          request_with_retry(method, path, query, body, settings, attempt + 1)
        else
          {:error, {:notion_rate_limited, wait_ms}}
        end

      {:ok, %{status: status} = response} when is_integer(status) ->
        {:ok, %{status: status, body: Map.get(response, :body)}}

      {:error, reason} ->
        {:error, reason}

      _ ->
        {:error, :notion_unknown_payload}
    end
  end

  # Retry-After is an integer number of seconds; the error body repeats it as
  # additional_data.retry_after.
  defp retry_after_ms(response) do
    header = response |> Map.get(:headers) |> header_value("retry-after")
    body_value = response |> Map.get(:body) |> body_retry_after()

    case parse_seconds(header) || parse_seconds(body_value) do
      nil -> @default_retry_wait_ms
      seconds -> seconds * 1_000
    end
  end

  defp header_value(headers, name) when is_map(headers) or is_list(headers) do
    Enum.find_value(headers, fn
      {key, value} when is_binary(key) -> if String.downcase(key) == name, do: List.first(List.wrap(value))
      _ -> nil
    end)
  end

  defp header_value(_headers, _name), do: nil

  defp body_retry_after(%{"additional_data" => %{"retry_after" => value}}), do: value
  defp body_retry_after(_body), do: nil

  defp parse_seconds(value) when is_integer(value) and value >= 0, do: value

  defp parse_seconds(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {seconds, ""} when seconds >= 0 -> seconds
      _ -> nil
    end
  end

  defp parse_seconds(_value), do: nil

  defp perform_request(method, path, query, body, settings) do
    with {:ok, request_method} <- request_method(method) do
      request_opts = [
        method: request_method,
        url: settings.endpoint <> path,
        headers: notion_headers(settings),
        params: query,
        retry: false,
        redirect: false,
        connect_options: [timeout: 30_000],
        receive_timeout: 30_000
      ]

      request_opts = if is_nil(body), do: request_opts, else: Keyword.put(request_opts, :json, body)

      case Req.request(request_opts) do
        {:ok, response} -> {:ok, %{status: response.status, headers: response.headers, body: response.body}}
        {:error, reason} -> {:error, {:notion_api_request, reason}}
      end
    end
  end

  defp with_transport(notion_settings, opts) do
    Map.merge(notion_settings, %{
      request_fun: Keyword.get(opts, :request_fun, &perform_request/5),
      sleep_fun: Keyword.get(opts, :sleep_fun, &Process.sleep/1)
    })
  end

  defp notion_headers(settings) do
    [
      {"Accept", "application/json"},
      {"Authorization", "Bearer #{settings.api_key}"},
      {"Notion-Version", settings.notion_version}
    ]
  end

  defp request_method("GET"), do: {:ok, :get}
  defp request_method("POST"), do: {:ok, :post}
  defp request_method("PATCH"), do: {:ok, :patch}
  defp request_method(_method), do: {:error, :invalid_notion_method}

  defp data_source_id(provider) do
    case resolve_setting(provider["data_source_id"], nil) do
      nil -> {:error, :missing_notion_data_source_id}
      id -> if valid_id?(id), do: {:ok, id}, else: {:error, :invalid_notion_data_source_id}
    end
  end

  defp required(provider, key, missing_error) do
    case resolve_setting(provider[key], nil) do
      nil -> {:error, missing_error}
      value -> {:ok, value}
    end
  end

  # Falling back to the default for an unresolvable value would silently
  # point the scope at another runner's tickets.
  defp runner(%{"runner" => runner}) when not is_nil(runner) do
    required(%{"runner" => runner}, "runner", :invalid_notion_runner)
  end

  defp runner(_provider), do: {:ok, @default_runner}

  defp api_key(provider) do
    case resolve_setting(provider["api_key"], System.get_env("NOTION_API_KEY")) do
      nil -> {:error, :missing_notion_api_token}
      api_key -> {:ok, api_key}
    end
  end

  defp endpoint(%{"endpoint" => endpoint}) when not is_nil(endpoint) do
    resolved = resolve_setting(endpoint, nil)

    if valid_endpoint?(resolved) do
      {:ok, String.trim_trailing(resolved, "/")}
    else
      {:error, :invalid_notion_endpoint}
    end
  end

  defp endpoint(_provider), do: {:ok, @default_endpoint}

  defp notion_version(%{"notion_version" => version}) when not is_nil(version) do
    resolved = resolve_setting(version, nil)

    if is_binary(resolved) and String.match?(resolved, ~r/\A\d{4}-\d{2}-\d{2}\z/) do
      {:ok, resolved}
    else
      {:error, :invalid_notion_version}
    end
  end

  defp notion_version(_provider), do: {:ok, @notion_version}

  defp properties(%{"properties" => overrides}) when is_map(overrides) do
    overrides = Map.new(overrides, fn {field, name} -> {inspect_key(field), normalize_string(name)} end)
    properties = Map.merge(@default_properties, overrides)

    if Enum.all?(overrides, fn {field, name} -> Map.has_key?(@default_properties, field) and is_binary(name) end) and
         distinct_names?(properties) do
      {:ok, properties}
    else
      {:error, :invalid_notion_properties}
    end
  end

  defp properties(%{"properties" => overrides}) when not is_nil(overrides), do: {:error, :invalid_notion_properties}
  defp properties(_provider), do: {:ok, @default_properties}

  defp inspect_key(key) when is_binary(key), do: key
  defp inspect_key(key) when is_atom(key), do: Atom.to_string(key)
  defp inspect_key(key), do: inspect(key)

  # Two fields sharing one property name would let a write to an allowed
  # field land on a protected property.
  defp distinct_names?(properties) do
    names = properties |> Map.values() |> Enum.map(&normalize_state/1)
    length(names) == length(Enum.uniq(names))
  end

  defp provider_settings(%{provider: provider}) when is_map(provider), do: provider
  defp provider_settings(_tracker_settings), do: %{}

  defp resolve_setting(nil, fallback), do: normalize_string(fallback)

  defp resolve_setting("$" <> env_name, fallback) do
    if valid_env_name?(env_name) do
      normalize_string(System.get_env(env_name) || fallback)
    else
      nil
    end
  end

  defp resolve_setting(value, _fallback), do: normalize_string(value)

  defp normalize_string(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalize_string(_value), do: nil

  defp terminal_states(%{terminal_states: states}) when is_list(states) do
    states
    |> Enum.map(&normalize_state/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp terminal_states(_tracker_settings), do: []

  defp env_reference_names(values) do
    Enum.flat_map(values, fn
      "$" <> env_name when is_binary(env_name) -> if valid_env_name?(env_name), do: [env_name], else: []
      _ -> []
    end)
  end

  defp valid_env_name?(name), do: String.match?(name, ~r/^[A-Za-z_][A-Za-z0-9_]*$/)

  defp valid_endpoint?(value) when is_binary(value) do
    case URI.parse(value) do
      %URI{scheme: "https", host: host, query: nil, fragment: nil} when is_binary(host) and host != "" -> true
      _ -> false
    end
  end

  defp valid_endpoint?(_value), do: false

  defp parse_datetime(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, datetime, _offset} -> datetime
      _ -> nil
    end
  end

  defp parse_datetime(_value), do: nil

  defp comparable_id(id), do: id |> String.replace("-", "") |> String.downcase()

  defp same_name?(left, right) when is_binary(left) and is_binary(right) do
    normalize_state(left) == normalize_state(right)
  end

  defp same_name?(_left, _right), do: false

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp normalize_state(value) when is_binary(value), do: value |> String.trim() |> String.downcase()
  defp normalize_state(_value), do: ""

  defp present_string?(value) when is_binary(value), do: String.trim(value) != ""
  defp present_string?(_value), do: false
end
