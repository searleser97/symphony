defmodule SymphonyElixir.GitHubProject.Adapter do
  @moduledoc """
  Tracker adapter driven by the columns of a GitHub Projects (v2) board.

  The work items are the board's issue cards; their `Status` column is the state Symphony
  schedules on (like a Linear status). One board can span several repositories.

  Config:

      tracker:
        kind: github_project
        provider:
          owner: my-user              # user or organization that owns the board
          owner_type: user            # user | organization
          project_number: 1
          repos: [repo-a, repo-b]     # optional allow-list
          token: $GITHUB_TOKEN        # optional (default GITHUB_TOKEN); needs the `project` scope
        active_states: [Todo, In Progress, Rework, Merging]
        terminal_states: [Done]

  GitHub's native "blocked by" relation keeps a `Todo` card from starting until the blocking issues
  are closed (or their card is in a terminal column). A closed issue always counts as terminal.
  """

  @behaviour SymphonyElixir.Tracker

  alias SymphonyElixir.Config
  alias SymphonyElixir.GitHubProject.Client
  alias SymphonyElixir.Tracker.Issue

  @impl true
  def validate_config(tracker_settings), do: Client.validate_settings(tracker_settings)

  @impl true
  def secret_environment_names(tracker_settings), do: Client.secret_environment_names(tracker_settings)

  @impl true
  def agent_tool_specs, do: []

  @impl true
  def execute_agent_tool(tool, _arguments, _opts) do
    %{
      "success" => false,
      "contentItems" => [%{"type" => "inputText", "text" => "Unsupported tool: #{inspect(tool)}. Use `gh`."}]
    }
  end

  @impl true
  def fetch_issues_by_states(states) do
    fetch_issues_by_states(states, Config.settings!().tracker, client_module())
  end

  @impl true
  def fetch_issues_by_ids(ids) do
    fetch_issues_by_ids(ids, Config.settings!().tracker, client_module())
  end

  @doc false
  @spec fetch_issues_by_states([String.t()], map(), module()) :: {:ok, [Issue.t()]} | {:error, term()}
  def fetch_issues_by_states(states, tracker_settings, client) do
    wanted = MapSet.new(states, &normalize/1)

    with {:ok, issues} <- load(tracker_settings, client) do
      {:ok, Enum.filter(issues, &MapSet.member?(wanted, normalize(&1.state)))}
    end
  end

  @doc false
  @spec fetch_issues_by_ids([String.t()], map(), module()) :: {:ok, [Issue.t()]} | {:error, term()}
  def fetch_issues_by_ids(ids, tracker_settings, client) do
    wanted = MapSet.new(ids)

    with {:ok, issues} <- load(tracker_settings, client) do
      {:ok, Enum.filter(issues, &MapSet.member?(wanted, &1.id))}
    end
  end

  defp client_module do
    Application.get_env(:symphony_elixir, :github_project_client_module, Client)
  end

  defp load(tracker_settings, client) do
    with {:ok, nodes} <- client.fetch_items(tracker_settings) do
      repos = tracker_settings |> Map.get(:provider, %{}) |> Map.get("repos") |> List.wrap()
      terminal = MapSet.new(tracker_settings.terminal_states || [], &normalize/1)
      entries = nodes |> Enum.map(&entry(&1, repos)) |> Enum.reject(&is_nil/1)
      terminal_name = List.first(tracker_settings.terminal_states || []) || "Done"

      index = Map.new(entries, fn entry -> {{entry.repo, entry.number}, effective_state(entry, terminal_name)} end)

      {:ok, Enum.map(entries, &to_issue(&1, index, terminal, terminal_name))}
    end
  end

  defp entry(%{"content" => %{"number" => number, "repository" => %{"name" => repo}} = issue} = node, repos)
       when is_integer(number) do
    if repos == [] or repo in repos do
      %{
        item_id: node["id"],
        status: get_in(node, ["fieldValueByName", "name"]) || "No Status",
        issue: issue,
        repo: repo,
        number: number
      }
    end
  end

  defp entry(_node, _repos), do: nil

  defp effective_state(%{issue: %{"state" => "CLOSED"}}, terminal_name), do: terminal_name
  defp effective_state(%{status: status}, _terminal_name), do: status

  defp to_issue(entry, index, terminal, terminal_name) do
    issue = entry.issue
    state = effective_state(entry, terminal_name)
    blockers = open_blockers(issue, index, terminal)
    waiting? = blockers != [] and normalize(state) == "todo"

    %Issue{
      id: entry.item_id,
      native_ref: %{
        "item_id" => entry.item_id,
        "issue_node_id" => issue["id"],
        "repo" => issue["repository"]["nameWithOwner"],
        "number" => entry.number
      },
      identifier: "#{entry.repo}-#{entry.number}",
      title: issue["title"],
      description: issue["body"],
      state: state,
      branch_name: "agent/#{entry.repo}-#{entry.number}",
      url: issue["url"],
      assignee_id: get_in(issue, ["assignees", "nodes", Access.at(0), "login"]),
      labels: Enum.map(get_in(issue, ["labels", "nodes"]) || [], & &1["name"]),
      blocked_by: if(waiting?, do: blockers, else: []),
      dispatchable: not waiting?,
      created_at: parse_datetime(issue["createdAt"]),
      updated_at: parse_datetime(issue["updatedAt"])
    }
  end

  # A closed blocker is resolved. An open one counts by its column when it is on the board, as "open" otherwise.
  defp open_blockers(%{"blockedBy" => %{"nodes" => nodes}}, index, terminal) do
    nodes
    |> Enum.reject(&(&1["state"] == "CLOSED"))
    |> Enum.flat_map(fn %{"number" => number, "repository" => %{"name" => repo}} ->
      state = Map.get(index, {repo, number}, "open")

      if MapSet.member?(terminal, normalize(state)) do
        []
      else
        [%{id: "#{repo}##{number}", identifier: "#{repo}-#{number}", state: state}]
      end
    end)
  end

  defp open_blockers(_issue, _index, _terminal), do: []

  defp normalize(value) when is_binary(value), do: value |> String.trim() |> String.downcase()
  defp normalize(_value), do: ""

  defp parse_datetime(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, datetime, _offset} -> datetime
      _ -> nil
    end
  end

  defp parse_datetime(_value), do: nil
end
