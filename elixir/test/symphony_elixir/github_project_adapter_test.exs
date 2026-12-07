defmodule SymphonyElixir.GitHubProject.AdapterTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.GitHubProject.Adapter
  alias SymphonyElixir.GitHubProject.Client

  defmodule FakeClient do
    def fetch_items(settings) do
      send(self(), {:items_requested, settings})
      Process.get(:fake_items, {:ok, []})
    end
  end

  setup do
    previous = Application.get_env(:symphony_elixir, :github_project_client_module)

    on_exit(fn ->
      if is_nil(previous) do
        Application.delete_env(:symphony_elixir, :github_project_client_module)
      else
        Application.put_env(:symphony_elixir, :github_project_client_module, previous)
      end
    end)

    :ok
  end

  defp settings(overrides \\ %{}) do
    %{
      kind: "github_project",
      provider:
        Map.merge(
          %{"owner" => "octo", "project_number" => 1, "token" => "test-token", "repos" => ["app", "tools"]},
          overrides
        ),
      active_states: ["Todo", "In Progress"],
      terminal_states: ["Done"]
    }
  end

  defp node(id, repo, number, status, extra \\ %{}) do
    issue =
      Map.merge(
        %{
          "id" => "I_#{id}",
          "number" => number,
          "title" => "Issue #{number}",
          "body" => "Body #{number}",
          "url" => "https://github.test/octo/#{repo}/issues/#{number}",
          "state" => "OPEN",
          "createdAt" => "2026-01-01T00:00:00Z",
          "updatedAt" => "not a date",
          "repository" => %{"name" => repo, "nameWithOwner" => "octo/#{repo}"},
          "labels" => %{"nodes" => [%{"name" => "bug"}]},
          "assignees" => %{"nodes" => [%{"login" => "octocat"}]},
          "blockedBy" => %{"nodes" => []}
        },
        extra
      )

    %{"id" => id, "fieldValueByName" => status && %{"name" => status}, "content" => issue}
  end

  defp blocker(repo, number, state), do: %{"number" => number, "state" => state, "repository" => %{"name" => repo}}

  defp fetch_states(nodes, states, tracker_settings \\ settings()) do
    Process.put(:fake_items, {:ok, nodes})
    Adapter.fetch_issues_by_states(states, tracker_settings, FakeClient)
  end

  test "validates config and advertises no tools" do
    assert :ok = Adapter.validate_config(settings())
    assert {:error, :missing_github_project_owner} = Adapter.validate_config(settings(%{"owner" => nil}))
    assert {:error, :missing_github_project_number} = Adapter.validate_config(settings(%{"project_number" => "1"}))
    assert {:error, :missing_github_token} = Adapter.validate_config(settings(%{"token" => ""}))
    assert {:error, :missing_github_project_owner} = Adapter.validate_config(%{provider: nil})

    System.put_env("SYMPHONY_TEST_PROJECT_TOKEN", "from-env")
    on_exit(fn -> System.delete_env("SYMPHONY_TEST_PROJECT_TOKEN") end)
    assert :ok = Adapter.validate_config(settings(%{"token" => "$SYMPHONY_TEST_PROJECT_TOKEN"}))
    assert {:ok, %{token: "from-env", owner_type: "user", repos: ["app", "tools"]}} = Client.settings(settings(%{"token" => "$SYMPHONY_TEST_PROJECT_TOKEN"}))
    assert {:ok, %{owner_type: "organization", repos: []}} = Client.settings(settings(%{"owner_type" => "organization", "repos" => nil}))

    assert Adapter.agent_tool_specs() == []
    assert %{"success" => false} = Adapter.execute_agent_tool("github_api", %{}, [])
    assert "GITHUB_TOKEN" in Adapter.secret_environment_names(settings())
  end

  test "maps board cards to issues and filters by column" do
    nodes = [
      node("PVTI_1", "app", 1, "Todo"),
      node("PVTI_2", "app", 2, "In Progress"),
      node("PVTI_3", "tools", 3, "Backlog"),
      node("PVTI_4", "other", 4, "Todo"),
      node("PVTI_5", "app", 5, nil),
      %{"id" => "PVTI_6", "content" => %{}},
      %{"id" => "PVTI_7", "content" => nil}
    ]

    assert {:ok, [first, second]} = fetch_states(nodes, [" todo", "In Progress"])
    assert first.id == "PVTI_1"
    assert first.identifier == "app-1"
    assert first.state == "Todo"
    assert first.branch_name == "agent/app-1"
    assert first.labels == ["bug"]
    assert first.assignee_id == "octocat"
    assert first.dispatchable
    assert first.blocked_by == []
    assert first.native_ref == %{"item_id" => "PVTI_1", "issue_node_id" => "I_PVTI_1", "repo" => "octo/app", "number" => 1}
    assert %DateTime{} = first.created_at
    assert first.updated_at == nil
    assert second.state == "In Progress"
    assert_received {:items_requested, %{kind: "github_project"}}

    assert {:ok, [%{state: "No Status"}]} = fetch_states(nodes, ["No Status"])
    assert {:ok, []} = fetch_states(nodes, ["Nothing"])

    assert {:ok, [%{identifier: "other-4"}]} =
             fetch_states(nodes, ["Todo"], settings(%{"repos" => []})) |> then(fn {:ok, issues} -> {:ok, Enum.filter(issues, &(&1.identifier == "other-4"))} end)

    assert {:ok, [%{id: "PVTI_2"}]} = fetch_states(nodes, ["In Progress"])
    assert {:ok, []} = fetch_states(nodes, [42])
  end

  test "a closed issue counts as terminal and issues without labels or assignees are fine" do
    closed = node("PVTI_1", "app", 1, "In Progress", %{"createdAt" => nil, "state" => "CLOSED", "labels" => nil, "assignees" => %{"nodes" => []}})

    assert {:ok, [%{state: "Done", labels: [], assignee_id: nil}]} = fetch_states([closed], ["Done"])

    no_terminal = %{settings() | terminal_states: nil}
    assert {:ok, [%{state: "Done"}]} = fetch_states([closed], ["Done"], no_terminal)
  end

  test "a Todo card waits for open blockers" do
    nodes = [
      node("PVTI_1", "app", 1, "Todo", %{
        "blockedBy" => %{
          "nodes" => [
            blocker("app", 2, "OPEN"),
            blocker("tools", 3, "OPEN"),
            blocker("app", 4, "CLOSED"),
            blocker("elsewhere", 5, "CLOSED"),
            blocker("elsewhere", 6, "OPEN")
          ]
        }
      }),
      node("PVTI_2", "app", 2, "In Progress"),
      node("PVTI_3", "tools", 3, "Done"),
      node("PVTI_4", "app", 4, "Todo")
    ]

    assert {:ok, [waiting, free]} = fetch_states(nodes, ["Todo"])
    refute waiting.dispatchable
    assert Enum.map(waiting.blocked_by, & &1.id) == ["app#2", "elsewhere#6"]
    assert Enum.map(waiting.blocked_by, & &1.state) == ["In Progress", "open"]
    assert free.dispatchable

    running =
      node("PVTI_9", "app", 9, "In Progress", %{"blockedBy" => %{"nodes" => [blocker("app", 2, "OPEN")]}})

    assert {:ok, [%{dispatchable: true, blocked_by: []}]} = fetch_states([running | nodes], ["In Progress"]) |> then(fn {:ok, issues} -> {:ok, Enum.filter(issues, &(&1.id == "PVTI_9"))} end)

    no_blocker_field = node("PVTI_8", "app", 8, "Todo") |> update_in(["content"], &Map.delete(&1, "blockedBy"))
    assert {:ok, [%{dispatchable: true}]} = fetch_states([no_blocker_field], ["Todo"])
  end

  test "fetches by item id and passes client errors through" do
    Process.put(:fake_items, {:ok, [node("PVTI_1", "app", 1, "Todo"), node("PVTI_2", "app", 2, "Todo")]})
    assert {:ok, [%{id: "PVTI_2"}]} = Adapter.fetch_issues_by_ids(["PVTI_2", "missing"], settings(), FakeClient)

    Process.put(:fake_items, {:error, :boom})
    assert {:error, :boom} = Adapter.fetch_issues_by_states(["Todo"], settings(), FakeClient)
    assert {:error, :boom} = Adapter.fetch_issues_by_ids(["PVTI_1"], settings(), FakeClient)
  end

  test "the configured client module is used by the tracker entry points" do
    Application.put_env(:symphony_elixir, :github_project_client_module, FakeClient)
    write_workflow_file!(Workflow.workflow_file_path(), tracker_kind: "memory")
    Process.put(:fake_items, {:ok, []})

    assert {:ok, []} = Adapter.fetch_issues_by_states(["Todo"])
    assert {:ok, []} = Adapter.fetch_issues_by_ids(["PVTI_1"])
  end
end
