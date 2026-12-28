defmodule SymphonyElixir.Notion.AdapterTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.Notion.Adapter, as: NotionAdapter
  alias SymphonyElixir.Notion.AgentTool, as: NotionAgentTool
  alias SymphonyElixir.Notion.Client, as: NotionClient

  # Made-up identifiers. No real workspace ID belongs in this file.
  @data_source_id "11111111-1111-4111-8111-111111111111"
  @other_data_source_id "22222222-2222-4222-8222-222222222222"
  @database_id "33333333-3333-4333-8333-333333333333"

  defmodule FakeNotionClient do
    def fetch_issues_by_states(states) do
      send(self(), {:notion_states_called, states})
      {:ok, states}
    end

    def fetch_issues_by_ids(ids) do
      send(self(), {:notion_ids_called, ids})
      {:ok, ids}
    end
  end

  setup do
    notion_client_module = Application.get_env(:symphony_elixir, :notion_client_module)
    previous_api_key = System.get_env("NOTION_API_KEY")
    System.delete_env("NOTION_API_KEY")

    on_exit(fn ->
      restore_env("NOTION_API_KEY", previous_api_key)

      if is_nil(notion_client_module) do
        Application.delete_env(:symphony_elixir, :notion_client_module)
      else
        Application.put_env(:symphony_elixir, :notion_client_module, notion_client_module)
      end
    end)

    :ok
  end

  describe "adapter" do
    test "is registered, validates config, delegates reads, and advertises notion_api" do
      assert {:ok, NotionAdapter} = Tracker.adapter_for_kind("notion")

      settings = tracker_settings()

      assert :ok = NotionAdapter.validate_config(settings)
      assert :ok = Tracker.validate_config(settings)
      assert :ok = NotionAdapter.validate_config(%{settings | active_states: [], terminal_states: []})

      assert {:error, :missing_notion_active_states} =
               NotionAdapter.validate_config(%{settings | active_states: nil})

      assert {:error, :missing_notion_terminal_states} =
               NotionAdapter.validate_config(%{settings | terminal_states: nil})

      assert {:error, :invalid_notion_states} =
               NotionAdapter.validate_config(%{settings | active_states: [" "]})

      assert {:error, :invalid_notion_states} =
               NotionAdapter.validate_config(%{settings | terminal_states: [42]})

      assert {:error, :missing_notion_repo} =
               NotionAdapter.validate_config(tracker_settings(%{"repo" => nil}))

      Application.put_env(:symphony_elixir, :notion_client_module, FakeNotionClient)

      assert {:ok, ["Ready for Agent"]} = NotionAdapter.fetch_issues_by_states(["Ready for Agent"])
      assert_receive {:notion_states_called, ["Ready for Agent"]}

      assert {:ok, ["page"]} = NotionAdapter.fetch_issues_by_ids(["page"])
      assert_receive {:notion_ids_called, ["page"]}

      assert [%{"name" => "notion_api", "inputSchema" => %{"required" => ["action"]}}] =
               NotionAdapter.agent_tool_specs()

      assert NotionAdapter.secret_environment_names(settings) == ["NOTION_API_KEY"]

      result =
        NotionAdapter.execute_agent_tool(
          "notion_api",
          %{"action" => "get_ticket"},
          tracker_settings: settings,
          issue: current_issue(),
          notion_client: fn "GET", _path, [], nil, _opts -> {:ok, %{status: 200, body: raw_page(1)}} end
        )

      assert result["success"]
    end

    test "tracker binds Notion tools and token env names from provider config" do
      token_env = "SYMPHONY_NOTION_TOKEN_#{System.unique_integer([:positive])}"
      System.put_env(token_env, "test-token")
      on_exit(fn -> System.delete_env(token_env) end)

      write_notion_workflow!(Workflow.workflow_file_path(), "$#{token_env}")

      binding = Tracker.bind_agent_tools()

      assert binding.adapter == NotionAdapter
      assert binding.secret_environment_names == ["NOTION_API_KEY", token_env]
      assert [%{"name" => "notion_api"}] = binding.tool_specs
      assert :ok = Config.validate!()

      provider = Config.settings!().tracker.provider
      assert provider["data_source_id"] == @data_source_id
      assert provider["repo"] == "acme/widgets"
      assert provider["runner"] == "Codex"
      assert provider["endpoint"] == "https://notion.example.test"
      assert provider["notion_version"] == "2026-12-01"
      assert provider["properties"] == %{"title" => "Name"}
      assert provider["api_key"] == "$#{token_env}"
    end
  end

  describe "client settings" do
    test "resolves defaults, overrides, and secret references" do
      assert {:ok, settings} = NotionClient.settings(tracker_settings())

      assert settings.endpoint == "https://api.notion.com"
      assert settings.notion_version == "2026-12-01"
      assert settings.runner == "Codex"
      assert settings.repo == "acme/widgets"
      assert settings.data_source_id == @data_source_id
      assert settings.api_key == "test-token"
      assert settings.terminal_states == ["done", "canceled", "duplicate"]
      assert settings.properties["dispatchable"] == "Dispatchable"
      assert settings.properties["blocked_by"] == "Blocked by"

      assert {:ok, overridden} =
               NotionClient.settings(
                 tracker_settings(%{
                   "endpoint" => "https://notion.example.test/",
                   "notion_version" => "2026-03-11",
                   "runner" => "Claude",
                   "properties" => %{"title" => "Name", :status => " State "}
                 })
               )

      assert overridden.endpoint == "https://notion.example.test"
      assert overridden.notion_version == "2026-03-11"
      assert overridden.runner == "Claude"
      assert overridden.properties["title"] == "Name"
      assert overridden.properties["status"] == "State"
      assert overridden.properties["runner"] == "Runner"

      System.put_env("NOTION_API_KEY", "env-token")
      assert {:ok, %{api_key: "env-token"}} = NotionClient.settings(tracker_settings(%{"api_key" => nil}))

      assert {:ok, %{api_key: "env-token"}} =
               NotionClient.settings(tracker_settings(%{"api_key" => "$SYMPHONY_NOTION_UNSET_TOKEN"}))

      assert NotionClient.secret_environment_names(tracker_settings(%{"api_key" => "$SYMPHONY_NOTION_TOKEN"})) ==
               ["NOTION_API_KEY", "SYMPHONY_NOTION_TOKEN"]

      assert NotionClient.secret_environment_names(%{}) == ["NOTION_API_KEY"]

      System.put_env("SYMPHONY_NOTION_TEST_DATA_SOURCE", @other_data_source_id)
      on_exit(fn -> System.delete_env("SYMPHONY_NOTION_TEST_DATA_SOURCE") end)

      assert {:ok, %{data_source_id: @other_data_source_id}} =
               NotionClient.settings(tracker_settings(%{"data_source_id" => "$SYMPHONY_NOTION_TEST_DATA_SOURCE"}))
    end

    test "reports each validation error" do
      assert :ok = NotionClient.validate_settings(tracker_settings())

      assert {:error, :missing_notion_data_source_id} =
               NotionClient.validate_settings(tracker_settings(%{"data_source_id" => nil}))

      assert {:error, :missing_notion_data_source_id} = NotionClient.validate_settings(%{})

      assert {:error, :invalid_notion_data_source_id} =
               NotionClient.validate_settings(tracker_settings(%{"data_source_id" => "../v1/users"}))

      assert {:error, :missing_notion_repo} =
               NotionClient.validate_settings(tracker_settings(%{"repo" => " "}))

      assert {:error, :missing_notion_api_token} =
               NotionClient.validate_settings(tracker_settings(%{"api_key" => nil}))

      assert {:error, :missing_notion_api_token} =
               NotionClient.validate_settings(tracker_settings(%{"api_key" => "$SYMPHONY_NOTION_UNSET_TOKEN"}))

      assert {:error, :missing_notion_api_token} =
               NotionClient.validate_settings(tracker_settings(%{"api_key" => "$not a name"}))

      Enum.each(["http://api.notion.com", "https://", "https://notion.example.test?x=1", 42], fn endpoint ->
        assert {:error, :invalid_notion_endpoint} =
                 NotionClient.validate_settings(tracker_settings(%{"endpoint" => endpoint}))
      end)

      Enum.each(["$SYMPHONY_NOTION_UNSET_RUNNER", "$not a name", " ", 42], fn runner ->
        assert {:error, :invalid_notion_runner} =
                 NotionClient.validate_settings(tracker_settings(%{"runner" => runner}))
      end)

      Enum.each(["latest", 20_261_201], fn version ->
        assert {:error, :invalid_notion_version} =
                 NotionClient.validate_settings(tracker_settings(%{"notion_version" => version}))
      end)

      Enum.each(
        [
          "Title",
          %{"unknown_field" => "Name"},
          %{"title" => " "},
          %{"title" => 42},
          %{%{"title" => "x"} => "Name"},
          %{"agent_blocked" => "authorized"}
        ],
        fn properties ->
          assert {:error, :invalid_notion_properties} =
                   NotionClient.validate_settings(tracker_settings(%{"properties" => properties}))
        end
      )
    end

    test "compares Notion IDs with or without dashes" do
      assert NotionClient.valid_id?(@data_source_id)
      assert NotionClient.valid_id?(String.replace(@data_source_id, "-", ""))
      refute NotionClient.valid_id?("not-an-id")
      refute NotionClient.valid_id?(nil)

      assert NotionClient.same_id?(@data_source_id, String.upcase(String.replace(@data_source_id, "-", "")))
      refute NotionClient.same_id?(@data_source_id, @other_data_source_id)
      refute NotionClient.same_id?("not-an-id", "not-an-id")
      refute NotionClient.same_id?(nil, @data_source_id)
    end
  end

  describe "normalization" do
    test "maps a ticket page to the normalized issue fields" do
      page =
        raw_page(12,
          blocked_by: [page_id(90), page_id(91)],
          branch: "eng-12-add-widget",
          priority: "High",
          workstream: "API",
          type: "Bug"
        )

      assert {:ok, issue} = NotionClient.normalize_page_for_test(page, tracker_settings())

      assert issue.id == page_id(12)

      assert issue.native_ref == %{
               "page_id" => page_id(12),
               "data_source_id" => @data_source_id,
               "ticket_number" => 12,
               "url" => "https://app.notion.com/p/ticket-12"
             }

      assert issue.identifier == "ENG-12"
      assert issue.title == "Ticket 12"
      assert issue.state == "Ready for Agent"
      assert issue.labels == ["runner:codex", "route:standard", "ws:api", "type:bug"]
      assert issue.priority == 2
      assert issue.dispatchable == true

      assert issue.blocked_by == [
               %{id: page_id(90), identifier: nil, state: nil},
               %{id: page_id(91), identifier: nil, state: nil}
             ]

      assert issue.branch_name == "eng-12-add-widget"
      assert issue.url == "https://app.notion.com/p/ticket-12"
      assert issue.assignee_id == nil
      assert issue.description == nil
      assert issue.created_at == ~U[2026-09-01 09:00:00.000Z]
      assert issue.updated_at == ~U[2026-09-04 14:30:00.000Z]
    end

    test "falls back to null and empty values for optional fields" do
      page =
        raw_page(7, route: nil, branch: nil, priority: nil, url: nil)
        |> put_in(["properties", "Ticket ID", "unique_id", "prefix"], nil)
        |> put_in(["properties", "Blocked by"], %{"type" => "relation", "relation" => [%{"id" => ""}, %{}]})
        |> Map.put("created_time", "yesterday")
        |> Map.delete("last_edited_time")

      assert {:ok, issue} = NotionClient.normalize_page_for_test(page, tracker_settings())

      assert issue.identifier == "7"
      assert issue.labels == ["runner:codex"]
      assert issue.priority == nil
      assert issue.branch_name == nil
      assert issue.url == nil
      assert issue.blocked_by == []
      assert issue.created_at == nil
      assert issue.updated_at == nil
      refute Map.has_key?(issue.native_ref, "url")

      priorities =
        Enum.map(["Urgent", "High", "Medium", "Low", "Someday"], fn priority ->
          {:ok, issue} = NotionClient.normalize_page_for_test(raw_page(1, priority: priority), tracker_settings())
          issue.priority
        end)

      assert priorities == [1, 2, 3, 4, nil]
    end

    test "reads dispatchable from the formula without re-deriving the gate" do
      blocked =
        raw_page(3, state: "Ready for Agent", dispatchable: false, blocked_by: [page_id(4)])

      assert {:ok, %Issue{state: "Ready for Agent", dispatchable: false, blocked_by: [%{id: blocker}]}} =
               NotionClient.normalize_page_for_test(blocked, tracker_settings())

      assert blocker == page_id(4)

      # The adapter has no opinion of its own: a formula that says true wins
      # even when a blocker relation is present.
      unblocked = raw_page(3, state: "Ready for Agent", dispatchable: true, blocked_by: [page_id(4)])
      assert {:ok, %Issue{dispatchable: true}} = NotionClient.normalize_page_for_test(unblocked, tracker_settings())
    end

    test "treats records without the required fields as malformed" do
      malformed = [
        put_in(raw_page(1), ["properties", "Title", "title"], []),
        put_in(raw_page(1), ["properties", "Title", "title"], [%{"plain_text" => "  "}, %{}]),
        put_in(raw_page(1), ["properties", "Title"], %{"type" => "title", "title" => nil}),
        put_in(raw_page(1), ["properties", "Ticket ID", "unique_id", "number"], nil),
        update_in(raw_page(1), ["properties"], &Map.delete(&1, "Ticket ID")),
        put_in(raw_page(1), ["properties", "Status", "status"], nil),
        put_in(raw_page(1), ["properties", "Status", "status"], %{"name" => " "}),
        update_in(raw_page(1), ["properties"], &Map.delete(&1, "Dispatchable")),
        put_in(raw_page(1), ["properties", "Dispatchable", "formula"], %{"type" => "string", "string" => "true"}),
        put_in(raw_page(1), ["properties", "Dispatchable", "formula"], %{"type" => "boolean", "boolean" => nil}),
        put_in(raw_page(1), ["properties", "Dispatchable", "formula"], %{"type" => "unsupported", "unsupported" => %{}}),
        put_in(raw_page(1), ["properties", "Dispatchable"], %{"type" => "checkbox", "checkbox" => true}),
        update_in(raw_page(1), ["properties"], &Map.delete(&1, "Runner")),
        put_in(raw_page(1), ["properties", "Repo", "rollup"], %{"type" => "unsupported", "unsupported" => %{}}),
        update_in(raw_page(1), ["properties"], &Map.delete(&1, "Repo")),
        Map.put(raw_page(1), "id", "not-an-id"),
        Map.delete(raw_page(1), "properties"),
        %{"object" => "list"},
        "page"
      ]

      Enum.each(malformed, fn page ->
        assert NotionClient.normalize_page_for_test(page, tracker_settings()) == :malformed
      end)
    end

    test "treats pages outside the data source, runner, or repo as out of scope" do
      out_of_scope = [
        Map.put(raw_page(1), "in_trash", true),
        Map.put(raw_page(1), "is_archived", true),
        Map.put(raw_page(1), "archived", true),
        put_in(raw_page(1), ["parent", "data_source_id"], @other_data_source_id),
        Map.put(raw_page(1), "parent", %{"type" => "page_id", "page_id" => page_id(2)}),
        Map.put(raw_page(1), "parent", "workspace"),
        Map.put(raw_page(1), "parent", ["a"]),
        Map.delete(raw_page(1), "parent"),
        raw_page(1, runner: "Claude"),
        raw_page(1, runner: nil),
        raw_page(1, repo: "acme/other"),
        put_in(raw_page(1), ["properties", "Repo", "rollup", "array"], [])
      ]

      Enum.each(out_of_scope, fn page ->
        assert NotionClient.normalize_page_for_test(page, tracker_settings()) == :out_of_scope
      end)

      assert {:ok, %Issue{}} =
               NotionClient.normalize_page_for_test(raw_page(1, repo: "Acme/Widgets", runner: " codex "), tracker_settings())

      assert {:error, :missing_notion_repo} =
               NotionClient.normalize_page_for_test(raw_page(1), tracker_settings(%{"repo" => nil}))
    end

    test "reads the repo only from select rollup items and honors renamed properties" do
      mixed = [%{"type" => "number", "number" => 1}, %{"type" => "select", "select" => %{"name" => "acme/widgets"}}]
      page = put_in(raw_page(1), ["properties", "Repo", "rollup", "array"], mixed)
      assert {:ok, %Issue{}} = NotionClient.normalize_page_for_test(page, tracker_settings())

      Enum.each(
        [
          [%{"type" => "rich_text", "rich_text" => [%{"plain_text" => "acme/widgets"}]}],
          [%{"type" => "url", "url" => "acme/widgets"}],
          [%{"type" => "select", "select" => nil}],
          ["acme/widgets"]
        ],
        fn items ->
          page = put_in(raw_page(1), ["properties", "Repo", "rollup", "array"], items)
          assert NotionClient.normalize_page_for_test(page, tracker_settings()) == :out_of_scope
        end
      )

      renamed =
        raw_page(1)
        |> update_in(["properties"], fn properties ->
          {title, properties} = Map.pop(properties, "Title")
          Map.put(properties, "Name", title)
        end)

      assert NotionClient.normalize_page_for_test(renamed, tracker_settings()) == :malformed

      assert {:ok, %Issue{title: "Ticket 1"}} =
               NotionClient.normalize_page_for_test(renamed, tracker_settings(%{"properties" => %{"title" => "Name"}}))
    end
  end

  describe "fetch_issues_by_states" do
    test "pages the data source query, filters states, drops malformed rows, and fetches bodies" do
      dispatchable_id = page_id(1)

      request_fun = fn
        "POST", path, query, body, settings ->
          send(self(), {:notion_query, path, query, body, settings})

          case Map.get(body, "start_cursor") do
            nil ->
              ok(%{
                "object" => "list",
                "results" => [
                  raw_page(1),
                  put_in(raw_page(2), ["properties", "Title", "title"], []),
                  raw_page(3, state: "Done"),
                  raw_page(4, runner: "Claude")
                ],
                "has_more" => true,
                "next_cursor" => "cursor-2"
              })

            "cursor-2" ->
              ok(%{
                "object" => "list",
                "results" => [raw_page(5, state: "In Progress", dispatchable: false)],
                "has_more" => false,
                "next_cursor" => nil
              })
          end

        "GET", path, [], nil, _settings ->
          send(self(), {:notion_body, path})
          ok(%{"object" => "page_markdown", "markdown" => "## Goal\n\nShip it.\n", "truncated" => false})
      end

      log =
        capture_log(fn ->
          assert {:ok, issues} =
                   NotionClient.fetch_issues_by_states_for_test(
                     ["Ready for Agent", "In Progress"],
                     tracker_settings(),
                     request_fun
                   )

          assert Enum.map(issues, & &1.identifier) == ["ENG-1", "ENG-5"]
          assert Enum.map(issues, & &1.description) == ["## Goal\n\nShip it.", nil]
          assert Enum.map(issues, & &1.dispatchable) == [true, false]
        end)

      assert log =~ "Dropping malformed Notion ticket records count=1"

      path = "/v1/data_sources/#{@data_source_id}/query"

      assert_received {:notion_query, ^path, query, first_body, %{api_key: "test-token", notion_version: "2026-12-01", endpoint: "https://api.notion.com"}}

      assert first_body == %{
               "page_size" => 100,
               "filter" => %{
                 "and" => [
                   %{
                     "or" => [
                       %{"property" => "Status", "status" => %{"equals" => "Ready for Agent"}},
                       %{"property" => "Status", "status" => %{"equals" => "In Progress"}}
                     ]
                   },
                   %{"property" => "Runner", "select" => %{"equals" => "Codex"}},
                   %{"property" => "Repo", "rollup" => %{"any" => %{"select" => %{"equals" => "acme/widgets"}}}}
                 ]
               }
             }

      assert Enum.all?(query, fn {key, _value} -> key == "filter_properties" end)

      assert Enum.sort(Enum.map(query, &elem(&1, 1))) ==
               Enum.sort([
                 "Title",
                 "Ticket ID",
                 "Status",
                 "Runner",
                 "Route",
                 "Workstream",
                 "Type",
                 "Priority",
                 "Dispatchable",
                 "Blocked by",
                 "Branch",
                 "Repo"
               ])

      assert_received {:notion_query, ^path, _query, %{"start_cursor" => "cursor-2"}, _settings}
      refute_received {:notion_query, _path, _query, _body, _settings}

      body_path = "/v1/pages/#{dispatchable_id}/markdown"
      assert_received {:notion_body, ^body_path}
      refute_received {:notion_body, _path}
    end

    test "uses a single status condition and skips bodies for terminal tickets" do
      request_fun = fn "POST", _path, _query, body, _settings ->
        send(self(), {:notion_filter, body["filter"]})
        ok(%{"results" => [raw_page(1, state: "Done", dispatchable: true)], "has_more" => false})
      end

      assert {:ok, [%Issue{state: "Done", dispatchable: true, description: nil}]} =
               NotionClient.fetch_issues_by_states_for_test(["Done", "Done"], tracker_settings(), request_fun)

      assert_received {:notion_filter, %{"and" => [%{"property" => "Status", "status" => %{"equals" => "Done"}} | _]}}
    end

    test "returns an empty result without a request for an empty state list" do
      assert {:ok, []} =
               NotionClient.fetch_issues_by_states_for_test([], tracker_settings(), fn _m, _p, _q, _b, _s ->
                 flunk("empty Notion states should not make an HTTP request")
               end)

      assert {:error, :missing_notion_repo} =
               NotionClient.fetch_issues_by_states_for_test(
                 ["Ready for Agent"],
                 tracker_settings(%{"repo" => nil}),
                 fn _m, _p, _q, _b, _s -> flunk("invalid settings should not make an HTTP request") end
               )
    end

    test "fails on pagination integrity, payload, status, and transport errors" do
      fetch = fn request_fun ->
        capture_result(fn ->
          NotionClient.fetch_issues_by_states_for_test(["Ready for Agent"], tracker_settings(), request_fun)
        end)
      end

      assert {:error, :notion_missing_next_cursor} =
               fetch.(fn _m, _p, _q, _b, _s -> ok(%{"results" => [], "has_more" => true, "next_cursor" => nil}) end)

      assert {:error, :notion_repeated_cursor} =
               fetch.(fn _m, _p, _q, _b, _s -> ok(%{"results" => [], "has_more" => true, "next_cursor" => "again"}) end)

      assert {:error, :notion_query_incomplete} =
               fetch.(fn _m, _p, _q, _b, _s ->
                 ok(%{
                   "results" => [],
                   "has_more" => false,
                   "request_status" => %{"type" => "incomplete", "incomplete_reason" => "query_result_limit_reached"}
                 })
               end)

      assert {:error, :notion_unknown_payload} = fetch.(fn _m, _p, _q, _b, _s -> ok(%{"results" => "nope"}) end)
      assert {:error, :notion_unknown_payload} = fetch.(fn _m, _p, _q, _b, _s -> :unexpected end)

      assert {:error, {:notion_api_status, 400}} =
               fetch.(fn _m, _p, _q, _b, _s -> {:ok, %{status: 400, body: %{"code" => "validation_error"}}} end)

      assert {:error, {:notion_api_request, :timeout}} =
               fetch.(fn _m, _p, _q, _b, _s -> {:error, {:notion_api_request, :timeout}} end)

      body_failure = fn body_response ->
        fetch.(fn
          "POST", _p, _q, _b, _s -> ok(%{"results" => [raw_page(1)], "has_more" => false})
          "GET", _p, _q, _b, _s -> body_response
        end)
      end

      assert {:ok, []} = body_failure.({:ok, %{status: 404, body: %{}}})
      assert {:error, {:notion_api_status, 500}} = body_failure.({:ok, %{status: 500, body: %{}}})
      assert {:error, :notion_unknown_payload} = body_failure.(ok(%{"markdown" => nil}))
      assert {:error, {:notion_api_request, :closed}} = body_failure.({:error, {:notion_api_request, :closed}})
    end
  end

  describe "fetch_issues_by_ids" do
    test "refreshes each page, omits pages no longer visible, and fetches bodies" do
      ids = [page_id(1), page_id(2), page_id(3), page_id(4), page_id(5), page_id(6), page_id(1), "not-an-id"]

      pages = %{
        page_id(1) => ok(raw_page(1, state: "In Progress")),
        page_id(2) => {:ok, %{status: 404, body: %{"object" => "error", "code" => "object_not_found"}}},
        page_id(3) => ok(Map.put(raw_page(3), "in_trash", true)),
        page_id(4) => ok(put_in(raw_page(4), ["parent", "data_source_id"], @other_data_source_id)),
        page_id(5) => ok(raw_page(5, runner: "Claude")),
        page_id(6) => ok(raw_page(6, state: "In Review", dispatchable: false))
      }

      request_fun = fn "GET", "/v1/pages/" <> rest, [], nil, _settings ->
        send(self(), {:notion_get, rest})

        case String.split(rest, "/") do
          [id] -> Map.fetch!(pages, id)
          [_id, "markdown"] -> ok(%{"markdown" => "Body"})
        end
      end

      assert {:ok, issues} = NotionClient.fetch_issues_by_ids_for_test(ids, tracker_settings(), request_fun)

      assert Enum.map(issues, &{&1.id, &1.state, &1.dispatchable, &1.description}) == [
               {page_id(1), "In Progress", true, "Body"},
               {page_id(6), "In Review", false, nil}
             ]

      requested =
        Stream.repeatedly(fn ->
          receive do
            {:notion_get, rest} -> rest
          after
            0 -> nil
          end
        end)
        |> Enum.take_while(&(&1 != nil))

      assert requested == Enum.map(1..6, &page_id/1) ++ ["#{page_id(1)}/markdown"]
    end

    test "fails instead of omitting a malformed requested record" do
      malformed = put_in(raw_page(2), ["properties", "Dispatchable", "formula"], %{"type" => "unsupported"})

      request_fun = fn "GET", "/v1/pages/" <> id, [], nil, _settings ->
        if id == page_id(2), do: ok(malformed), else: ok(raw_page(1, dispatchable: false))
      end

      assert {:error, {:notion_malformed_record, id}} =
               NotionClient.fetch_issues_by_ids_for_test([page_id(1), page_id(2)], tracker_settings(), request_fun)

      assert id == page_id(2)
    end

    test "returns an empty result without a request for an empty ID list" do
      assert {:ok, []} =
               NotionClient.fetch_issues_by_ids_for_test([], tracker_settings(), fn _m, _p, _q, _b, _s ->
                 flunk("empty Notion IDs should not make an HTTP request")
               end)

      assert {:ok, []} =
               NotionClient.fetch_issues_by_ids_for_test(["../users"], tracker_settings(), fn _m, _p, _q, _b, _s ->
                 flunk("an ID that cannot be a Notion page should not make an HTTP request")
               end)

      assert {:error, :missing_notion_data_source_id} =
               NotionClient.fetch_issues_by_ids_for_test(
                 [page_id(1)],
                 tracker_settings(%{"data_source_id" => nil}),
                 fn _m, _p, _q, _b, _s -> flunk("invalid settings should not make an HTTP request") end
               )
    end

    test "fails on status, transport, and body errors" do
      fetch = fn request_fun ->
        capture_result(fn ->
          NotionClient.fetch_issues_by_ids_for_test([page_id(1)], tracker_settings(), request_fun)
        end)
      end

      assert {:error, {:notion_api_status, 500}} = fetch.(fn _m, _p, _q, _b, _s -> {:ok, %{status: 500, body: %{}}} end)
      assert {:error, {:notion_api_status, 403}} = fetch.(fn _m, _p, _q, _b, _s -> {:ok, %{status: 403, body: %{}}} end)

      assert {:error, {:notion_api_request, :econnrefused}} =
               fetch.(fn _m, _p, _q, _b, _s -> {:error, {:notion_api_request, :econnrefused}} end)

      body_status = fn status ->
        fetch.(fn
          "GET", "/v1/pages/" <> rest, _q, _b, _s ->
            if String.ends_with?(rest, "/markdown"), do: {:ok, %{status: status, body: %{}}}, else: ok(raw_page(1))
        end)
      end

      assert {:error, {:notion_api_status, 502}} = body_status.(502)

      # The page left the integration's view between the two reads.
      assert {:ok, []} = body_status.(404)
    end
  end

  describe "rate limiting" do
    test "retries HTTP 429 after the Retry-After delay" do
      Process.put(:notion_attempts, 0)

      request_fun = fn "POST", _path, _query, _body, _settings ->
        attempt = Process.get(:notion_attempts)
        Process.put(:notion_attempts, attempt + 1)

        case attempt do
          0 -> rate_limited(%{"Retry-After" => "2"})
          1 -> rate_limited([{"retry-after", ["3"]}])
          _ -> ok(%{"results" => [raw_page(1, dispatchable: false)], "has_more" => false})
        end
      end

      log =
        capture_log(fn ->
          assert {:ok, [%Issue{identifier: "ENG-1"}]} =
                   NotionClient.fetch_issues_by_states_for_test(
                     ["Ready for Agent"],
                     tracker_settings(),
                     request_fun,
                     sleep_fun: fn ms -> send(self(), {:notion_slept, ms}) end
                   )
        end)

      assert log =~ "Notion API rate limited status=429 retry_after_ms=2000 attempt=1"
      assert log =~ "Notion API rate limited status=429 retry_after_ms=3000 attempt=2"
      assert_received {:notion_slept, 2_000}
      assert_received {:notion_slept, 3_000}
      refute_received {:notion_slept, _ms}
      assert Process.get(:notion_attempts) == 3
    end

    test "reads the delay from the error body and defaults to one second" do
      sleep_fun = fn ms -> send(self(), {:notion_slept, ms}) end

      responses = [
        {:ok, %{status: 429, body: %{"code" => "rate_limited", "additional_data" => %{"retry_after" => "4"}}}},
        {:ok, %{status: 429, headers: %{"retry-after" => "soon"}, body: "rate limited"}},
        {:ok, %{status: 429, headers: :none, body: %{"additional_data" => %{"retry_after" => 5}}}}
      ]

      Enum.each(responses, fn response ->
        Process.put(:notion_attempts, 0)

        request_fun = fn "GET", _path, _query, _body, _settings ->
          attempt = Process.get(:notion_attempts)
          Process.put(:notion_attempts, attempt + 1)
          if attempt == 0, do: response, else: ok(raw_page(1, dispatchable: false))
        end

        capture_log(fn ->
          assert {:ok, [%Issue{}]} =
                   NotionClient.fetch_issues_by_ids_for_test(
                     [page_id(1)],
                     tracker_settings(),
                     request_fun,
                     sleep_fun: sleep_fun
                   )
        end)
      end)

      assert_received {:notion_slept, 4_000}
      assert_received {:notion_slept, 1_000}
      assert_received {:notion_slept, 5_000}
    end

    test "gives up as rate limited when retries run out or the delay is too long" do
      sleep_fun = fn ms -> send(self(), {:notion_slept, ms}) end
      Process.put(:notion_attempts, 0)

      always_limited = fn _m, _p, _q, _b, _s ->
        Process.put(:notion_attempts, Process.get(:notion_attempts) + 1)
        rate_limited(%{"retry-after" => "1"})
      end

      capture_log(fn ->
        assert {:error, {:notion_rate_limited, 1_000}} =
                 NotionClient.fetch_issues_by_states_for_test(
                   ["Ready for Agent"],
                   tracker_settings(),
                   always_limited,
                   sleep_fun: sleep_fun
                 )
      end)

      assert Process.get(:notion_attempts) == 3
      assert_received {:notion_slept, 1_000}
      assert_received {:notion_slept, 1_000}
      refute_received {:notion_slept, _ms}

      assert {:error, {:notion_rate_limited, 60_000}} =
               NotionClient.fetch_issues_by_ids_for_test(
                 [page_id(1)],
                 tracker_settings(),
                 fn _m, _p, _q, _b, _s -> rate_limited(%{"retry-after" => "60"}) end,
                 sleep_fun: sleep_fun
               )

      refute_received {:notion_slept, _ms}
    end
  end

  describe "request" do
    test "sends one request with session-bound settings and returns any status" do
      request_fun = fn method, path, query, body, settings ->
        send(self(), {:notion_request, method, path, query, body, settings.api_key})
        {:ok, %{status: 404, headers: %{}, body: %{"code" => "object_not_found"}}}
      end

      assert {:ok, %{status: 404, body: %{"code" => "object_not_found"}}} =
               NotionClient.request("GET", "/v1/pages/#{page_id(1)}", [], nil,
                 tracker_settings: tracker_settings(),
                 request_fun: request_fun
               )

      path = "/v1/pages/#{page_id(1)}"
      assert_received {:notion_request, "GET", ^path, [], nil, "test-token"}

      assert {:error, :missing_notion_api_token} =
               NotionClient.request("GET", path, [], nil,
                 tracker_settings: tracker_settings(%{"api_key" => nil}),
                 request_fun: request_fun
               )
    end

    test "falls back to the workflow's tracker settings" do
      write_notion_workflow!(Workflow.workflow_file_path(), "workflow-token")

      request_fun = fn "GET", "/v1/comments", [{"block_id", _id}], nil, settings ->
        {:ok, %{status: 200, body: %{"token" => settings.api_key, "endpoint" => settings.endpoint}}}
      end

      assert {:ok, %{status: 200, body: %{"token" => "workflow-token", "endpoint" => "https://notion.example.test"}}} =
               NotionClient.request("GET", "/v1/comments", [{"block_id", page_id(1)}], nil, request_fun: request_fun)

      assert {:ok, []} = NotionClient.fetch_issues_by_states([])
      assert {:ok, []} = NotionClient.fetch_issues_by_ids([])
    end
  end

  describe "notion_api reads" do
    test "gets the current ticket and other tickets in the same data source" do
      client = fn "GET", path, [], nil, opts ->
        send(self(), {:notion_get, path, opts})
        {:ok, %{status: 200, body: raw_page(2)}}
      end

      current = call_tool(%{"action" => "get_ticket"}, client)
      assert current["success"]
      assert %{"status" => 200, "body" => %{"id" => _id}} = Jason.decode!(current["output"])
      assert [%{"type" => "inputText", "text" => text}] = current["contentItems"]
      assert text == current["output"]

      current_path = "/v1/pages/#{page_id(1)}"
      assert_received {:notion_get, ^current_path, [tracker_settings: %{kind: "notion"}]}

      other = call_tool(%{"action" => " Get_Ticket ", "ticket" => page_id(2)}, client)
      assert other["success"]
      other_path = "/v1/pages/#{page_id(2)}"
      assert_received {:notion_get, ^other_path, _opts}
    end

    test "reads the body of the current ticket or of another ticket in the data source" do
      client = fn "GET", path, [], nil, _opts ->
        send(self(), {:notion_get, path})

        if String.ends_with?(path, "/markdown") do
          {:ok, %{status: 200, body: %{"markdown" => "## Workpad"}}}
        else
          {:ok, %{status: 200, body: raw_page(2)}}
        end
      end

      assert call_tool(%{"action" => "read_body"}, client)["success"]
      current_body = "/v1/pages/#{page_id(1)}/markdown"
      assert_received {:notion_get, ^current_body}
      refute_received {:notion_get, _path}

      assert call_tool(%{"action" => "read_body", "ticket" => page_id(2)}, client)["success"]
      other_page = "/v1/pages/#{page_id(2)}"
      other_body = "/v1/pages/#{page_id(2)}/markdown"
      assert_received {:notion_get, ^other_page}
      assert_received {:notion_get, ^other_body}
    end

    test "queries only the configured data source" do
      client = fn "POST", path, query, body, _opts ->
        send(self(), {:notion_query, path, query, body})
        {:ok, %{status: 200, body: %{"results" => []}}}
      end

      arguments = %{
        "action" => "query_tickets",
        "filter" => %{"property" => "Ticket ID", "unique_id" => %{"equals" => 12}},
        "sorts" => [%{"timestamp" => "created_time", "direction" => "descending"}],
        "start_cursor" => "cursor-2",
        "page_size" => 10
      }

      assert call_tool(arguments, client)["success"]

      path = "/v1/data_sources/#{@data_source_id}/query"
      assert_received {:notion_query, ^path, query, body}
      assert body == Map.delete(arguments, "action")
      assert {"filter_properties", "Agent status"} in query
      assert {"filter_properties", "Authorized"} in query
      assert length(query) == 18

      assert call_tool(%{"action" => "query_tickets"}, client)["success"]
      assert_received {:notion_query, ^path, _query, body}
      assert body == %{}
    end

    test "lists comments on the current ticket" do
      client = fn "GET", "/v1/comments", query, nil, _opts ->
        send(self(), {:notion_comments, query})
        {:ok, %{status: 200, body: %{"results" => []}}}
      end

      assert call_tool(%{"action" => "list_comments"}, client)["success"]
      assert_received {:notion_comments, [{"block_id", block_id}]}
      assert block_id == page_id(1)

      assert call_tool(%{"action" => "list_comments", "start_cursor" => "next"}, client)["success"]
      assert_received {:notion_comments, [{"block_id", ^block_id}, {"start_cursor", "next"}]}
    end
  end

  describe "notion_api writes" do
    test "updates the allowed properties of the current ticket" do
      client = fn "PATCH", path, [], body, _opts ->
        send(self(), {:notion_patch, path, body})
        {:ok, %{status: 200, body: %{"object" => "page"}}}
      end

      result =
        call_tool(
          %{
            "action" => "update_ticket",
            "properties" => %{
              "Status" => " In Review ",
              "agent_status" => "Opened the pull request",
              "Agent blocked" => false,
              "attempts" => 2,
              "branch" => "eng-1-add-widget",
              "PR" => "https://github.example.test/acme/widgets/pull/7"
            }
          },
          client
        )

      assert result["success"]

      path = "/v1/pages/#{page_id(1)}"
      assert_received {:notion_patch, ^path, %{"properties" => properties}}

      assert properties == %{
               "Status" => %{"status" => %{"name" => "In Review"}},
               "Agent status" => %{
                 "rich_text" => [%{"type" => "text", "text" => %{"content" => "Opened the pull request"}}]
               },
               "Agent blocked" => %{"checkbox" => false},
               "Attempts" => %{"number" => 2},
               "Branch" => %{
                 "rich_text" => [%{"type" => "text", "text" => %{"content" => "eng-1-add-widget"}}]
               },
               "PR" => %{"url" => "https://github.example.test/acme/widgets/pull/7"}
             }

      cleared =
        call_tool(
          %{"action" => "update_ticket", "properties" => %{"agent_status" => nil, "branch" => nil, "pr" => nil}},
          client
        )

      assert cleared["success"]

      assert_received {:notion_patch, ^path,
                       %{
                         "properties" => %{
                           "Agent status" => %{"rich_text" => []},
                           "Branch" => %{"rich_text" => []},
                           "PR" => %{"url" => nil}
                         }
                       }}
    end

    test "writes to renamed properties through their configured names" do
      settings = tracker_settings(%{"properties" => %{"status" => "State", "agent_status" => "Bot note"}})

      client = fn "PATCH", _path, [], body, _opts ->
        send(self(), {:notion_patch, body})
        {:ok, %{status: 200, body: %{}}}
      end

      arguments = %{"action" => "update_ticket", "properties" => %{"State" => "In Review", "bot note" => "done"}}
      assert call_tool(arguments, client, tracker_settings: settings)["success"]

      assert_received {:notion_patch, %{"properties" => %{"State" => %{"status" => _}, "Bot note" => %{"rich_text" => _}}}}
    end

    test "appends Markdown to the current ticket's body" do
      client = fn "PATCH", path, [], body, _opts ->
        send(self(), {:notion_patch, path, body})
        {:ok, %{status: 200, body: %{"object" => "page_markdown"}}}
      end

      assert call_tool(%{"action" => "append_body", "markdown" => "- [x] Ran the tests"}, client)["success"]

      path = "/v1/pages/#{page_id(1)}/markdown"

      assert_received {:notion_patch, ^path,
                       %{
                         "type" => "insert_content",
                         "insert_content" => %{"content" => "- [x] Ran the tests", "position" => %{"type" => "end"}}
                       }}

      anchored = %{"action" => "append_body", "markdown" => "Note", "after" => "## Workpad"}
      assert call_tool(anchored, client)["success"]

      assert_received {:notion_patch, ^path,
                       %{
                         "insert_content" => %{
                           "content" => "Note",
                           "position" => %{"type" => "after_content", "anchor" => "## Workpad"}
                         }
                       }}
    end

    test "adds a comment to the current ticket, splitting long text" do
      client = fn "POST", "/v1/comments", [], body, _opts ->
        send(self(), {:notion_comment, body})
        {:ok, %{status: 200, body: %{"object" => "comment"}}}
      end

      assert call_tool(%{"action" => "add_comment", "text" => " Ready for review "}, client)["success"]

      assert_received {:notion_comment,
                       %{
                         "parent" => %{"page_id" => parent_id},
                         "rich_text" => [%{"type" => "text", "text" => %{"content" => "Ready for review"}}]
                       }}

      assert parent_id == page_id(1)

      assert call_tool(%{"action" => "add_comment", "text" => String.duplicate("é", 2_500)}, client)["success"]
      assert_received {:notion_comment, %{"rich_text" => chunks}}
      assert Enum.map(chunks, &String.length(&1["text"]["content"])) == [1_000, 1_000, 500]
    end

    test "creates follow-up tickets unauthorized in Backlog in the same data source" do
      client = fn "POST", "/v1/pages", [], body, _opts ->
        send(self(), {:notion_create, body})
        {:ok, %{status: 200, body: %{"object" => "page"}}}
      end

      arguments = %{"action" => "create_ticket", "title" => "Follow up", "markdown" => "## Goal\n\nTidy up."}
      assert call_tool(arguments, client)["success"]

      assert_received {:notion_create, body}

      assert body == %{
               "parent" => %{"type" => "data_source_id", "data_source_id" => @data_source_id},
               "properties" => %{
                 "Title" => %{"title" => [%{"type" => "text", "text" => %{"content" => "Follow up"}}]},
                 "Status" => %{"status" => %{"name" => "Backlog"}},
                 "Authorized" => %{"checkbox" => false}
               },
               "markdown" => "## Goal\n\nTidy up."
             }

      assert call_tool(%{"action" => "create_ticket", "title" => "No body"}, client)["success"]
      assert_received {:notion_create, body}
      refute Map.has_key?(body, "markdown")
    end
  end

  describe "notion_api refusals" do
    test "refuses writes to the owner's dispatch gate" do
      Enum.each(
        [
          "Authorized",
          "authorized",
          " AUTHORIZED ",
          "Runner",
          "Route",
          "Project",
          "Blocked by",
          "blocked_by",
          "blocked-by"
        ],
        fn key ->
          message = refused(%{"action" => "update_ticket", "properties" => %{key => true}})
          assert message =~ "cannot write #{inspect(key)}"
          assert message =~ "owner-controlled"
        end
      )

      message =
        refused(%{
          "action" => "update_ticket",
          "properties" => %{"status" => "In Review", "Authorized" => true}
        })

      assert message =~ "owner-controlled"
    end

    test "refuses the gate under a renamed property, by either name" do
      settings = tracker_settings(%{"properties" => %{"authorized" => "Approved"}})

      Enum.each(["Approved", "approved", "authorized"], fn key ->
        message = refused(%{"action" => "update_ticket", "properties" => %{key => true}}, tracker_settings: settings)
        assert message =~ "owner-controlled"
      end)
    end

    test "refuses terminal statuses" do
      disguised = ["Done\u200B", "\u00A0Done", "Ｄｏｎｅ", "D-o-n-e", "du pli cate", "Done."]

      Enum.each(["Done", "Canceled", "Cancelled", "Duplicate", " done ", "DUPLICATE"] ++ disguised, fn status ->
        message = refused(%{"action" => "update_ticket", "properties" => %{"status" => status}})
        assert message =~ "cannot set Status"
      end)

      settings = %{tracker_settings() | terminal_states: ["Shipped"]}

      assert refused(%{"action" => "update_ticket", "properties" => %{"status" => "shipped"}},
               tracker_settings: settings
             ) =~ "cannot set Status"

      assert refused(%{"action" => "update_ticket", "properties" => %{"status" => "Done"}},
               tracker_settings: settings
             ) =~ "cannot set Status"

      # A state name without letters or digits is still compared, exactly.
      symbols = %{tracker_settings() | terminal_states: ["✅"]}

      assert refused(%{"action" => "update_ticket", "properties" => %{"status" => "✅"}},
               tracker_settings: symbols
             ) =~ "cannot set Status"

      client = fn "PATCH", _path, [], _body, _opts -> {:ok, %{status: 200, body: %{}}} end

      Enum.each(["🚧", "In Review", "Not Done Yet"], fn status ->
        arguments = %{"action" => "update_ticket", "properties" => %{"status" => status}}
        assert call_tool(arguments, client, tracker_settings: symbols)["success"]
      end)
    end

    test "refuses properties outside the allowlist and invalid values" do
      Enum.each(["Title", "Priority", "Risk", "Assignee", "Parent", "Dispatchable", "Repo", "ticket_id"], fn key ->
        message = refused(%{"action" => "update_ticket", "properties" => %{key => "x"}})
        assert message =~ "Writable properties: status, agent_status, agent_blocked, attempts, branch, pr"
      end)

      assert refused(%{"action" => "update_ticket", "properties" => %{42 => "x"}}) =~ "Writable properties"

      Enum.each(
        [
          %{"status" => " "},
          %{"status" => nil},
          %{"status" => %{"name" => "In Review"}},
          %{"agent_status" => 42},
          %{"agent_status" => String.duplicate("x", 100_001)},
          %{"agent_blocked" => "true"},
          %{"attempts" => -1},
          %{"attempts" => 1.5},
          %{"branch" => ["a"]},
          %{"pr" => "javascript:alert(1)"},
          %{"pr" => "https://example.test/" <> String.duplicate("a", 2_000)},
          %{"pr" => 7}
        ],
        fn properties ->
          message = refused(%{"action" => "update_ticket", "properties" => properties})
          assert message =~ "has an invalid value"
        end
      )

      Enum.each([nil, %{}, "status=Done", ["status"]], fn properties ->
        message = refused(%{"action" => "update_ticket", "properties" => properties})
        assert message =~ "notion_api.properties is missing or invalid"
      end)
    end

    test "refuses archiving, deleting, retargeting, and raw requests" do
      Enum.each(
        [
          %{"action" => "update_ticket", "properties" => %{"status" => "In Review"}, "in_trash" => true},
          %{"action" => "update_ticket", "properties" => %{"status" => "In Review"}, "is_archived" => true},
          %{"action" => "update_ticket", "properties" => %{"status" => "In Review"}, "archived" => true},
          %{"action" => "update_ticket", "properties" => %{"status" => "In Review"}, "erase_content" => true},
          %{"action" => "update_ticket", "properties" => %{"status" => "In Review"}, "ticket" => page_id(2)},
          %{"action" => "append_body", "markdown" => "x", "ticket" => page_id(2)},
          %{"action" => "add_comment", "text" => "x", "ticket" => page_id(2)},
          %{"action" => "create_ticket", "title" => "x", "parent" => %{"page_id" => page_id(2)}},
          %{"action" => "create_ticket", "title" => "x", "properties" => %{"Authorized" => true}},
          %{"action" => "query_tickets", "data_source_id" => @other_data_source_id},
          %{"action" => "get_ticket", "method" => "DELETE", "path" => "/v1/blocks/#{page_id(2)}"}
        ],
        fn arguments ->
          assert refused(arguments) =~ "does not accept"
        end
      )

      Enum.each(
        [
          %{"action" => "delete_ticket"},
          %{"action" => "archive"},
          %{"action" => "request"},
          %{"action" => 7},
          %{}
        ],
        fn arguments ->
          assert refused(arguments) =~ "notion_api.action must be one of"
        end
      )

      Enum.each(["not-an-object", ["get_ticket"], nil], fn arguments ->
        assert refused(arguments) =~ "expects an object with an action"
      end)
    end

    test "refuses pages outside the configured data source" do
      outside_pages = [
        put_in(raw_page(2), ["parent", "data_source_id"], @other_data_source_id),
        Map.put(raw_page(2), "parent", %{"type" => "page_id", "page_id" => page_id(1)}),
        Map.put(raw_page(2), "parent", %{"type" => "workspace", "workspace" => true}),
        %{"object" => "page", "id" => page_id(2)}
      ]

      Enum.each(outside_pages, fn page ->
        client = fn "GET", path, [], nil, _opts ->
          refute String.ends_with?(path, "/markdown")
          {:ok, %{status: 200, body: page}}
        end

        Enum.each(["get_ticket", "read_body"], fn action ->
          result = call_tool(%{"action" => action, "ticket" => page_id(2)}, client)
          refute result["success"]
          assert error_message(result) =~ "only reach tickets in the configured Tickets data source"
          refute result["output"] =~ "Ticket 2"
        end)
      end)

      Enum.each(["../../users", "#{page_id(2)}/children", 42, ""], fn ticket ->
        assert refused(%{"action" => "get_ticket", "ticket" => ticket}) =~ "notion_api.ticket is missing or invalid"
        assert refused(%{"action" => "read_body", "ticket" => ticket}) =~ "notion_api.ticket is missing or invalid"
      end)
    end

    test "passes a failed lookup of another ticket back without reading its body" do
      client = fn "GET", path, [], nil, _opts ->
        refute String.ends_with?(path, "/markdown")
        {:ok, %{status: 404, body: %{"object" => "error", "code" => "object_not_found"}}}
      end

      Enum.each(["get_ticket", "read_body"], fn action ->
        result = call_tool(%{"action" => action, "ticket" => page_id(2)}, client)
        refute result["success"]
        assert %{"status" => 404, "body" => %{"code" => "object_not_found"}} = Jason.decode!(result["output"])
      end)
    end

    test "refuses a session whose ticket is missing or belongs to another data source" do
      arguments = %{"action" => "update_ticket", "properties" => %{"status" => "In Review"}}

      Enum.each([nil, %{id: page_id(1)}, %Issue{id: page_id(1), native_ref: nil}], fn issue ->
        assert refused(arguments, issue: issue) =~ "needs the current Notion ticket"
      end)

      other_source = current_issue(native_ref: %{"data_source_id" => @other_data_source_id})
      assert refused(arguments, issue: other_source) =~ "only reach tickets in the configured Tickets data source"

      bad_id = %{current_issue() | id: "../users"}
      assert refused(arguments, issue: bad_id) =~ "only reach tickets in the configured Tickets data source"
    end

    test "refuses Markdown that references pages or databases, and invalid arguments" do
      Enum.each(
        [
          "<page url=\"https://app.notion.com/p/other\">Other</page>",
          "Intro\n< PAGE>New subpage</page>",
          "<database url=\"https://app.notion.com/p/db\">Tickets</database>",
          "<database>New database</database>",
          "<data-source url=\"x\">Rows</data-source>",
          "<synced_block_reference url=\"https://app.notion.com/p/other#abc\">x</synced_block_reference>",
          "<mention-page url=\"https://app.notion.com/p/other\"/>",
          "<mention-database URL = \"https://app.notion.com/p/db\"/>",
          "<unknown url=\"https://app.notion.com/p/other#abc\" alt=\"x\"/>",
          "<image source=\"https://example.test/a.png\"/>",
          "<video src='https://example.test/a.mp4'/>",
          "<table data-source-url=\"collection://x\"></table>"
        ],
        fn markdown ->
          assert refused(%{"action" => "append_body", "markdown" => markdown}) =~ "must not contain <page>"
          assert refused(%{"action" => "create_ticket", "title" => "x", "markdown" => markdown}) =~ "must not contain <page>"
        end
      )

      client = fn _method, _path, [], _body, _opts -> {:ok, %{status: 200, body: %{}}} end

      Enum.each(
        [
          "See [the pull request](https://github.example.test/acme/widgets/pull/7).",
          "```elixir\nMap.get(opts, :url)\n```\n\n- [x] `a < b` and `b > c`",
          "<details>\n<summary>Workpad</summary>\n\nNotes\n</details>"
        ],
        fn markdown ->
          assert call_tool(%{"action" => "append_body", "markdown" => markdown}, client)["success"]
        end
      )

      invalid = [
        {%{"action" => "append_body"}, "markdown"},
        {%{"action" => "append_body", "markdown" => "  "}, "markdown"},
        {%{"action" => "append_body", "markdown" => 42}, "markdown"},
        {%{"action" => "append_body", "markdown" => "x", "after" => " "}, "after"},
        {%{"action" => "append_body", "markdown" => "x", "after" => 3}, "after"},
        {%{"action" => "add_comment"}, "text"},
        {%{"action" => "add_comment", "text" => " "}, "text"},
        {%{"action" => "add_comment", "text" => String.duplicate("x", 100_001)}, "text"},
        {%{"action" => "create_ticket"}, "title"},
        {%{"action" => "create_ticket", "title" => 42}, "title"},
        {%{"action" => "create_ticket", "title" => "x", "markdown" => " "}, "markdown"},
        {%{"action" => "list_comments", "start_cursor" => 42}, "start_cursor"},
        {%{"action" => "query_tickets", "filter" => "Status = Done"}, "filter"},
        {%{"action" => "query_tickets", "sorts" => %{}}, "sorts"},
        {%{"action" => "query_tickets", "start_cursor" => ""}, "start_cursor"},
        {%{"action" => "query_tickets", "page_size" => 101}, "page_size"},
        {%{"action" => "query_tickets", "page_size" => "10"}, "page_size"}
      ]

      Enum.each(invalid, fn {arguments, name} ->
        assert refused(arguments) =~ "notion_api.#{name} is missing or invalid"
      end)
    end
  end

  describe "notion_api failures" do
    test "reports unsupported tools, missing settings, and client failures" do
      unsupported = NotionAgentTool.execute("notion_rest", %{}, [])
      refute unsupported["success"]
      assert Jason.decode!(unsupported["output"])["error"]["supportedTools"] == ["notion_api"]

      arguments = %{"action" => "get_ticket"}

      assert refused(arguments, tracker_settings: nil) =~ "Notion tool execution failed"
      assert refused(arguments, tracker_settings: tracker_settings(%{"api_key" => nil})) =~ "missing Notion auth"

      failures = [
        {:missing_notion_api_token, "missing Notion auth"},
        {{:notion_api_request, :timeout}, "failed before receiving a response"},
        {{:notion_rate_limited, 60_000}, "Retry after 60000 ms"},
        {:unexpected, "Notion tool execution failed"}
      ]

      Enum.each(failures, fn {reason, expected} ->
        result = call_tool(arguments, fn _method, _path, _query, _body, _opts -> {:error, reason} end)
        refute result["success"]
        assert error_message(result) =~ expected
      end)

      Enum.each([{:ok, %{status: "bad", body: %{}}}, :unexpected], fn response ->
        result = call_tool(arguments, fn _method, _path, _query, _body, _opts -> response end)
        refute result["success"]
        assert error_message(result) =~ "Notion tool execution failed"
      end)

      provider_error =
        call_tool(
          %{"action" => "update_ticket", "properties" => %{"status" => "Nowhere"}},
          fn _method, _path, _query, _body, _opts ->
            {:ok, %{status: 400, body: %{"object" => "error", "code" => "validation_error"}}}
          end
        )

      refute provider_error["success"]
      assert %{"status" => 400, "body" => %{"code" => "validation_error"}} = Jason.decode!(provider_error["output"])

      non_json_body =
        call_tool(%{"action" => "read_body"}, fn _method, _path, _query, _body, _opts ->
          {:ok, %{status: 200, body: self()}}
        end)

      assert non_json_body["success"]
      assert non_json_body["output"] =~ "#PID"
    end

    test "request retries a rate-limited call before returning it" do
      Process.put(:notion_attempts, 0)

      request_fun = fn "GET", "/v1/pages/" <> _rest, [], nil, _settings ->
        attempt = Process.get(:notion_attempts)
        Process.put(:notion_attempts, attempt + 1)
        if attempt == 0, do: rate_limited(%{"retry-after" => "0"}), else: ok(%{"markdown" => "Body"})
      end

      capture_log(fn ->
        assert {:ok, %{status: 200, body: %{"markdown" => "Body"}}} =
                 NotionClient.request("GET", "/v1/pages/#{page_id(1)}/markdown", [], nil,
                   tracker_settings: tracker_settings(),
                   request_fun: request_fun,
                   sleep_fun: fn 0 -> :ok end
                 )
      end)

      assert Process.get(:notion_attempts) == 2
    end
  end

  defp call_tool(arguments, client, opts \\ []) do
    defaults = [tracker_settings: tracker_settings(), issue: current_issue(), notion_client: client]
    NotionAgentTool.execute("notion_api", arguments, Keyword.merge(defaults, opts))
  end

  defp refused(arguments, opts \\ []) do
    result =
      call_tool(
        arguments,
        fn method, path, _query, _body, _opts ->
          flunk("a refused notion_api call must not reach Notion: #{method} #{path}")
        end,
        opts
      )

    refute result["success"]
    error_message(result)
  end

  defp error_message(result) do
    assert %{"error" => %{"message" => message}} = Jason.decode!(result["output"])
    message
  end

  defp capture_result(fun) do
    parent = self()
    capture_log(fn -> send(parent, {:captured_result, fun.()}) end)

    receive do
      {:captured_result, result} -> result
    end
  end

  defp ok(body), do: {:ok, %{status: 200, headers: %{}, body: body}}

  defp rate_limited(headers) do
    {:ok, %{status: 429, headers: headers, body: %{"object" => "error", "code" => "rate_limited"}}}
  end

  defp current_issue(overrides \\ []) do
    struct!(
      %Issue{
        id: page_id(1),
        identifier: "ENG-1",
        title: "Ticket 1",
        state: "In Progress",
        dispatchable: true,
        native_ref: %{
          "page_id" => page_id(1),
          "data_source_id" => @data_source_id,
          "ticket_number" => 1,
          "url" => "https://app.notion.com/p/ticket-1"
        }
      },
      overrides
    )
  end

  defp tracker_settings(provider_overrides \\ %{}) do
    %{
      kind: "notion",
      provider:
        Map.merge(
          %{
            "data_source_id" => @data_source_id,
            "repo" => "acme/widgets",
            "api_key" => "test-token"
          },
          provider_overrides
        ),
      active_states: ["Ready for Agent", "In Progress", "Rework", "Merging"],
      terminal_states: ["Done", "Canceled", "Duplicate"]
    }
  end

  defp page_id(number) do
    "aaaaaaaa-aaaa-4aaa-8aaa-" <> String.pad_leading(Integer.to_string(number), 12, "0")
  end

  defp raw_page(number, opts \\ []) do
    opts =
      Keyword.merge(
        [
          state: "Ready for Agent",
          dispatchable: true,
          runner: "Codex",
          route: "standard",
          repo: "acme/widgets",
          workstream: nil,
          type: nil,
          priority: "Medium",
          branch: nil,
          blocked_by: [],
          url: "https://app.notion.com/p/ticket-#{number}"
        ],
        opts
      )

    %{
      "object" => "page",
      "id" => page_id(number),
      "created_time" => "2026-09-01T09:00:00.000Z",
      "last_edited_time" => "2026-09-04T14:30:00.000Z",
      "in_trash" => false,
      "is_archived" => false,
      "url" => opts[:url],
      "parent" => %{
        "type" => "data_source_id",
        "data_source_id" => @data_source_id,
        "database_id" => @database_id
      },
      "properties" => %{
        "Title" => %{"id" => "title", "type" => "title", "title" => rich_text("Ticket #{number}")},
        "Ticket ID" => %{"type" => "unique_id", "unique_id" => %{"prefix" => "ENG", "number" => number}},
        "Status" => %{"type" => "status", "status" => %{"id" => "s", "name" => opts[:state], "color" => "blue"}},
        "Runner" => select(opts[:runner]),
        "Route" => select(opts[:route]),
        "Workstream" => select(opts[:workstream]),
        "Type" => select(opts[:type]),
        "Priority" => select(opts[:priority]),
        "Dispatchable" => %{
          "type" => "formula",
          "formula" => %{"type" => "boolean", "boolean" => opts[:dispatchable]}
        },
        "Blocked by" => %{
          "type" => "relation",
          "relation" => Enum.map(opts[:blocked_by], &%{"id" => &1}),
          "has_more" => false
        },
        "Branch" => %{"type" => "rich_text", "rich_text" => rich_text(opts[:branch])},
        "Repo" => %{
          "type" => "rollup",
          "rollup" => %{
            "type" => "array",
            "array" => [select(opts[:repo])],
            "function" => "show_original"
          }
        }
      }
    }
  end

  defp select(nil), do: %{"type" => "select", "select" => nil}
  defp select(name), do: %{"type" => "select", "select" => %{"id" => "o", "name" => name, "color" => "gray"}}

  defp rich_text(nil), do: []

  defp rich_text(text) do
    [%{"type" => "text", "text" => %{"content" => text}, "plain_text" => text, "href" => nil}]
  end

  defp write_notion_workflow!(path, token) do
    File.write!(
      path,
      """
      ---
      tracker:
        kind: notion
        provider:
          data_source_id: "#{@data_source_id}"
          repo: "acme/widgets"
          runner: "Codex"
          api_key: #{Jason.encode!(token)}
          endpoint: "https://notion.example.test"
          notion_version: "2026-12-01"
          properties:
            title: "Name"
        required_labels: ["route:standard"]
        active_states: ["Ready for Agent", "In Progress", "Rework", "Merging"]
        terminal_states: ["Done", "Canceled", "Duplicate"]
      ---

      You are working on {{ issue.identifier }}.
      """
    )

    if Process.whereis(SymphonyElixir.WorkflowStore) do
      assert :ok = SymphonyElixir.WorkflowStore.force_reload()
    end
  end
end
