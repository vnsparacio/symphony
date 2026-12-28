defmodule SymphonyElixir.NotionTransportTest do
  use ExUnit.Case, async: false

  alias SymphonyElixir.Notion.AgentTool
  alias SymphonyElixir.Tracker.Issue

  # Made-up identifiers and token.
  @token "transport-test-token"
  @data_source_id "11111111-1111-4111-8111-111111111111"
  @page_id "aaaaaaaa-aaaa-4aaa-8aaa-000000000001"
  @settings %{
    kind: "notion",
    provider: %{"data_source_id" => @data_source_id, "repo" => "acme/widgets", "api_key" => @token},
    active_states: ["In Progress"],
    terminal_states: ["Done"]
  }
  @issue %Issue{id: @page_id, native_ref: %{"data_source_id" => @data_source_id}}

  setup do
    defaults = Req.default_options()
    on_exit(fn -> Req.default_options(defaults) end)
    :ok
  end

  test "requests carry the bearer token, the pinned version, and JSON to the Notion host" do
    result = request(%{"action" => "update_ticket", "properties" => %{"status" => "In Review"}})

    assert result["success"]
    refute result["output"] =~ @token

    assert_received {:request, "PATCH", "api.notion.com", path, "", headers, body}
    assert path == "/v1/pages/#{@page_id}"
    assert {"authorization", "Bearer " <> @token} in headers
    assert {"notion-version", "2026-12-01"} in headers
    assert {"content-type", "application/json"} in headers
    assert Jason.decode!(body) == %{"properties" => %{"Status" => %{"status" => %{"name" => "In Review"}}}}
    refute_received {:request, _method, _host, _path, _query, _headers, _body}
  end

  test "query parameters are repeated and encoded, and reads send no body" do
    assert request(%{"action" => "query_tickets", "page_size" => 1})["success"]

    assert_received {:request, "POST", "api.notion.com", path, query, _headers, body}
    assert path == "/v1/data_sources/#{@data_source_id}/query"
    assert Jason.decode!(body) == %{"page_size" => 1}

    names = for {"filter_properties", name} <- URI.query_decoder(query), do: name
    assert "Blocked by" in names
    assert "Dispatchable" in names
    assert length(names) == 18

    assert request(%{"action" => "list_comments", "start_cursor" => "a&block_id=other#x"})["success"]
    assert_received {:request, "GET", "api.notion.com", "/v1/comments", query, _headers, ""}

    assert URI.decode_query(query) == %{"block_id" => @page_id, "start_cursor" => "a&block_id=other#x"}
  end

  test "redirects are not followed, so the token never leaves the Notion host" do
    result = request(%{"action" => "read_body"}, "https://sink.test/sink")

    refute result["success"]
    assert %{"status" => 302} = Jason.decode!(result["output"])
    assert_received {:request, "GET", "api.notion.com", _path, _query, _headers, _body}
    refute_received {:request, _method, _host, _path, _query, _headers, _body}
  end

  test "a rate-limited request is retried by the tool's default client" do
    Process.put(:rate_limit_once, true)

    assert request(%{"action" => "read_body"})["success"]

    assert_received {:request, "GET", "api.notion.com", _path, _query, _headers, _body}
    assert_received {:request, "GET", "api.notion.com", _path, _query, _headers, _body}
    refute_received {:request, _method, _host, _path, _query, _headers, _body}
  end

  # Keep the tool, the client, and Req's request steps real; replace only transport.
  defp request(arguments, location \\ nil) do
    owner = self()

    Req.default_options(
      plug: fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(owner, {:request, conn.method, conn.host, conn.request_path, conn.query_string, conn.req_headers, body})
        conn = Plug.Conn.put_resp_content_type(conn, "application/json")

        cond do
          location ->
            conn
            |> Plug.Conn.put_resp_header("location", location)
            |> Plug.Conn.send_resp(302, "{}")

          Process.get(:rate_limit_once) ->
            Process.delete(:rate_limit_once)

            conn
            |> Plug.Conn.put_resp_header("retry-after", "0")
            |> Plug.Conn.send_resp(429, ~s({"object":"error","code":"rate_limited"}))

          true ->
            Plug.Conn.send_resp(conn, 200, "{}")
        end
      end
    )

    AgentTool.execute("notion_api", arguments, tracker_settings: @settings, issue: @issue)
  end
end
