# Notion adapter profile

The adapter profile that [`SPEC.md`](../../SPEC.md) section 11.2 requires for `tracker.kind: notion`.
Tickets are rows of one Notion data source. Code: `lib/symphony_elixir/notion/`.

## Configuration

```yaml
tracker:
  kind: notion
  provider:
    data_source_id: $NOTION_TICKETS_DATA_SOURCE_ID
    repo: "owner/name"
    runner: "Codex"
    api_key: $NOTION_API_KEY
  required_labels: ["route:standard"]
  active_states: ["Ready for Agent", "In Progress", "Rework", "Merging"]
  terminal_states: ["Done", "Canceled", "Duplicate"]
```

| `tracker.provider` key | Required | Default | Notes |
|---|---|---|---|
| `data_source_id` | yes | | ID of the Tickets data source, with or without dashes |
| `repo` | yes | | Scope: only tickets whose `Repo` rollup contains this value |
| `runner` | no | `Codex` | Scope: only tickets whose `Runner` select equals this value. The default applies only when the key is absent |
| `api_key` | yes | `NOTION_API_KEY` | Internal integration token. Use a `$VAR` reference, not a literal |
| `endpoint` | no | `https://api.notion.com` | HTTPS only, no query or fragment |
| `notion_version` | no | `2026-12-01` | `Notion-Version` header, `YYYY-MM-DD`. The adapter is written against the default |
| `properties` | no | see below | Map of normalized field to property name, for a differently named data source |

Every key except `properties` accepts a `$VAR` reference, resolved on the host. `api_key` falls back to
`NOTION_API_KEY` when unset or when its referenced variable is unset. Secret environment names:
`NOTION_API_KEY` plus the variable named by `api_key`; Symphony removes both from the Codex child.

`active_states` and `terminal_states` must be lists and should name existing `Status` options.
Every property in the list below must exist in the data source: Notion rejects a query that names
a property the schema does not have. The poll names `title` through `repo`; the tool's
`query_tickets` names all of them. `Repo` must be a rollup of a select, and `Status` needs a
`Backlog` option for `create_ticket`.

`properties` keys and their defaults: `title` (`Title`), `ticket_id` (`Ticket ID`), `status`
(`Status`), `runner` (`Runner`), `route` (`Route`), `workstream` (`Workstream`), `type` (`Type`),
`priority` (`Priority`), `dispatchable` (`Dispatchable`), `blocked_by` (`Blocked by`), `branch`
(`Branch`), `repo` (`Repo`), `authorized` (`Authorized`), `project` (`Project`), `agent_status`
(`Agent status`), `agent_blocked` (`Agent blocked`), `attempts` (`Attempts`), `pr` (`PR`). Unknown
keys, blank names, and two fields sharing one name are rejected.

Validation errors: `:missing_notion_data_source_id`, `:invalid_notion_data_source_id`,
`:missing_notion_repo`, `:invalid_notion_runner`, `:missing_notion_api_token`, `:invalid_notion_endpoint`,
`:invalid_notion_version`, `:invalid_notion_properties`, `:missing_notion_active_states`,
`:missing_notion_terminal_states`, `:invalid_notion_states`.

A state that is neither active nor terminal, such as In Review, stops the worker and keeps its
workspace. That is the hand-off wanted at review.

## Scope, requests and limits

Scope is the configured data source, narrowed to one runner and one repository.

- **Poll** (`fetch_issues_by_states`): `POST /v1/data_sources/{data_source_id}/query` with
  `page_size` 100 and a filter of `Status` in the requested states, `Runner` equal to the
  configured runner, and the `Repo` rollup containing the configured repo. The cursor is followed
  until `has_more` is false. The wanted properties are named with `filter_properties`, because
  from `2026-12-01` a query returns only the title otherwise. Returned rows are checked against the
  same scope and the requested states again on the host.
- **Refresh** (`fetch_issues_by_ids`): one `GET /v1/pages/{page_id}` per ID. A page is omitted
  when Notion answers 404, when it is in trash or archived, when its parent is another data
  source, or when its runner or repo no longer match. An ID that cannot be a Notion ID is omitted
  without a request.
- **Body**: `GET /v1/pages/{page_id}/markdown`, only for a ticket that is dispatchable and not in
  a terminal state, so one extra request per such ticket. A 404 here means the page left the
  integration's view after it was listed, and the ticket is omitted with a warning. Any other
  failed body read fails the whole call.
- **Empty input**: an empty state list or ID list returns `{:ok, []}` with no request.
- **Rate limits**: Notion allows about 3 requests per second per connection. HTTP 429 is
  retried up to twice after the `Retry-After` delay (integer seconds, also read from
  `additional_data.retry_after`, 1 second if absent). A delay above 10 seconds is not waited out,
  because reads run inside the orchestrator's poll: the call fails as rate limited and the next
  poll tries again.
- A query that hits Notion's 10,000 result cap fails instead of returning a partial list.
- Timeouts: 30 seconds to connect and to receive. Redirects are not followed.

## Normalization

`issue.id` is the ticket's page ID.

| `Issue` field | Source |
|---|---|
| `id` | Page `id` |
| `native_ref` | `{"page_id", "data_source_id", "ticket_number", "url"}`, string keys, nil values dropped |
| `identifier` | `Ticket ID` prefix and number, `ENG-12`; the number alone when there is no prefix |
| `title` | `Title` plain text, trimmed |
| `state` | `Status` option name, spelling preserved |
| `labels` | `runner:<Runner>`, `route:<Route>`, `ws:<Workstream>`, `type:<Type>`, lowercased, empty ones dropped |
| `priority` | `Priority`: Urgent 1, High 2, Medium 3, Low 4, otherwise `nil` |
| `dispatchable` | The boolean result of the `Dispatchable` formula |
| `blocked_by` | One `%{id: page_id, identifier: nil, state: nil}` per `Blocked by` relation |
| `branch_name` | `Branch` text, or `nil` |
| `url` | Page `url`, or `nil` |
| `assignee_id` | Always `nil` |
| `description` | Page body as Markdown, or `nil` when not fetched or empty |
| `created_at`, `updated_at` | Page `created_time` and `last_edited_time`; `nil` when unparseable |

The adapter does not re-derive the dispatch gate. It has no blocker, authorization or routing
logic of its own: `dispatchable` is whatever the formula says, so the rule lives in one place, the
data source. The formula must therefore stay true for a ticket in every active state while its
work should continue: Symphony stops a running worker whose ticket refreshes as not dispatchable.
A formula that is true only for a ticket waiting to start would stop each worker as soon as it
moved its ticket to In Progress. Notion returns at most 25 relation references inline, so `blocked_by` can be
truncated; it is metadata only.

A record is malformed when the title, ticket number or status is empty, when `Dispatchable` is
missing or is not a boolean formula result (an `unsupported` result included), or when `Runner` or
`Repo` cannot be read, since scope is then unknown. A malformed record is dropped from a poll with
one warning per page of results, and fails a refresh with `{:error, {:notion_malformed_record, id}}`.

## Agent tool: `notion_api`

One tool, executed on the host with the session-bound credential. It is a closed set of actions,
not a raw REST passthrough, so the worker cannot name a path, a method or a parent. The current
ticket is taken from the session's issue, never from arguments.

| `action` | Arguments | Request |
|---|---|---|
| `get_ticket` | `ticket` (optional page ID) | `GET /v1/pages/{id}` |
| `read_body` | `ticket` (optional page ID) | `GET /v1/pages/{id}/markdown` |
| `query_tickets` | `filter`, `sorts`, `start_cursor`, `page_size` (1 to 100) | `POST /v1/data_sources/{configured}/query` |
| `update_ticket` | `properties` | `PATCH /v1/pages/{current}` |
| `append_body` | `markdown`, optional `after` anchor text | `PATCH /v1/pages/{current}/markdown`, `insert_content` |
| `list_comments` | `start_cursor` | `GET /v1/comments?block_id={current}` |
| `add_comment` | `text` | `POST /v1/comments` |
| `create_ticket` | `title`, optional `markdown` | `POST /v1/pages` in the configured data source |

`update_ticket` accepts only `status`, `agent_status`, `agent_blocked`, `attempts`, `branch` and
`pr`, keyed by those names or by the property's name in Notion. `create_ticket` always sets
`Status` to Backlog and `Authorized` to unticked and sets no `Project`, `Runner` or `Route`, so a
follow-up cannot be dispatched until the owner triages it.

Refused, without a request to Notion:

- any write to `Authorized`, `Runner`, `Route`, `Project` or `Blocked by`, under their configured
  names too;
- setting `Status` to Done, Canceled or Duplicate, or to any configured terminal state. Names are
  compared on letters and digits after Unicode compatibility folding, ignoring case, so a
  terminal name padded with invisible or look-alike characters is refused too;
- any other property, and any argument an action does not list, which covers `in_trash`,
  `is_archived`, `erase_content`, a `parent`, a path or a method. There is no archive or delete
  action;
- a `ticket` that is not a Notion ID, and a session whose issue is not from the configured data
  source;
- Markdown containing a `<page>`, `<database>` or `<data-source>` tag, or any tag with a `url`,
  `source`, `src` or `data-source-url` attribute. Notion's Markdown can create a subpage with such
  a tag, its docs do not say whether a tag naming an existing page moves it, and synced block
  references and mentions point at content outside the ticket, so the tool sends none of them.
  The check is on the text, so it also refuses these tags inside a code block. Ordinary
  `[text](url)` links are allowed.

A read of another page is answered only when Notion reports the configured data source as that
page's parent; otherwise the tool refuses and returns none of the page. The tool does send the
`GET` to learn the parent, so for a known page ID the refusal, as opposed to Notion's 404, shows
that the integration can see a page with that ID.

Results are maps with `"success"`, a JSON string `"output"` and text `"contentItems"`. A Notion
response is returned as `{"status": ..., "body": ...}` with `"success"` true for 2xx. A refusal or
failure returns `"success" => false` with `{"error": {"message": ...}}`. A response body that
cannot be encoded as JSON is returned in inspected form. The tool adds no idempotency key; 429 is
retried as for reads.

## Errors

| Error form | Category | Meaning |
|---|---|---|
| `{:unsupported_tracker_kind, kind}` | `unsupported_tracker_kind` | Unknown `tracker.kind` |
| validation errors listed under Configuration, except the token | `invalid_tracker_config` | Missing or invalid provider key or state list |
| `:missing_notion_api_token` | `missing_tracker_secret` | No token configured or resolvable |
| `{:notion_api_request, reason}` | `tracker_request` | Transport failure |
| `{:notion_api_status, status}` | `tracker_status` | Non-success status other than 429 |
| `:notion_unknown_payload`, `{:notion_malformed_record, id}` | `tracker_response` | Unexpected payload, or a malformed requested record |
| `:notion_missing_next_cursor`, `:notion_repeated_cursor`, `:notion_query_incomplete` | `tracker_pagination` | Cursor missing with `has_more`, cursor repeated, result cap reached |
| `{:notion_rate_limited, retry_after_ms}` | `tracker_rate_limited` | HTTP 429 after retries, or a delay too long to wait |

Logs carry the human-readable detail.

## Checked against Notion's API reference

Read on 2026-12-28. Nothing below was run against a live workspace.

- **API version and endpoints.** The latest `Notion-Version` is `2026-12-01`
  ([versioning](https://developers.notion.com/reference/versioning),
  [changes by version](https://developers.notion.com/reference/changes-by-version)). It makes
  queries return only the title unless `filter_properties` names more, by property name or ID
  ([upgrade guide](https://developers.notion.com/guides/get-started/upgrade-guide-2026-12-01)).
  Endpoints used: [query a data source](https://developers.notion.com/reference/query-a-data-source),
  [retrieve a page](https://developers.notion.com/reference/retrieve-a-page),
  [retrieve page Markdown](https://developers.notion.com/reference/retrieve-page-markdown),
  [update page Markdown](https://developers.notion.com/reference/update-page-markdown),
  [update a page](https://developers.notion.com/reference/patch-page),
  [create a page](https://developers.notion.com/reference/post-page),
  [list comments](https://developers.notion.com/reference/list-comments) and
  [create a comment](https://developers.notion.com/reference/create-a-comment). A page in a data
  source has `parent: {"type": "data_source_id", "data_source_id": ..., "database_id": ...}` and the
  flags `in_trash` and `is_archived`; `archived` was removed in `2026-03-11`.
- **Formula values.** The REST API returns them in page objects. A boolean result is
  `{"type": "formula", "formula": {"type": "boolean", "boolean": true}}`. A formula that depends on
  too many related pages can come back as `{"type": "unsupported"}`, which this adapter treats as
  malformed ([page property values](https://developers.notion.com/reference/page-property-values)).
- **Filtering on a rollup.** Supported: a rollup filter takes `any`, `every` or `none` with the
  filter condition of the rolled-up type
  ([filter reference](https://developers.notion.com/reference/filter-data-source-entries)). The
  adapter sends `{"property": "Repo", "rollup": {"any": {"select": {"equals": repo}}}}`, so
  scoping by `Project` relation IDs was not needed. The docs show a text example, not a select
  one, and do not show a select inside a rollup array; the adapter reads items of the documented
  select shape there and ignores anything else.
- **Integration scope.** An internal integration reaches only pages and databases shared with it
  and their children; anything else answers 404 `object_not_found`
  ([authorization](https://developers.notion.com/docs/authorization),
  [capabilities](https://developers.notion.com/reference/capabilities),
  [status codes](https://developers.notion.com/reference/status-codes)). The integration needs the
  read, update and insert content capabilities, plus read and insert comments, which are off by
  default. It needs no user information.
- **Limits.** About 3 requests per second per connection; 429 `rate_limited` carries `Retry-After`
  in integer seconds; rich text is capped at 2000 characters per element and 100 elements
  ([request limits](https://developers.notion.com/reference/request-limits)). List endpoints take
  a `page_size` of 1 to 100 ([pagination](https://developers.notion.com/reference/pagination)).

Not verified, because it needs a live workspace: the select form of the rollup filter, the shape
of a select inside a rollup array, the behaviour of a status filter naming a missing option, what
Notion does with the Markdown tags the tool refuses, and every write the tool makes.

## Setting up the integration

1. Create an internal integration in the Notion workspace with the capabilities listed above.
2. Share only the page that holds the Tickets and Projects databases with it.
3. Export its token as `NOTION_API_KEY` on the Symphony host. Do not put it in `WORKFLOW.md`.
