defmodule SymphonyElixir.GitHubProject.Client do
  @moduledoc """
  GitHub GraphQL reads for the GitHub Projects (v2) tracker adapter.
  """

  require Logger

  @endpoint "https://api.github.com/graphql"
  @item_fields """
  id
  fieldValueByName(name: "Status") { ... on ProjectV2ItemFieldSingleSelectValue { name } }
  content {
    ... on Issue {
      id number title body url state createdAt updatedAt
      repository { name nameWithOwner }
      labels(first: 20) { nodes { name } }
      assignees(first: 1) { nodes { login } }
      blockedBy(first: 20) { nodes { number state repository { name } } }
    }
  }
  """

  @type settings :: %{
          owner: String.t(),
          owner_type: String.t(),
          project_number: integer(),
          repos: [String.t()],
          token: String.t()
        }

  @spec validate_settings(map()) :: :ok | {:error, term()}
  def validate_settings(tracker_settings) do
    with {:ok, _settings} <- settings(tracker_settings), do: :ok
  end

  @spec secret_environment_names(map()) :: [String.t()]
  def secret_environment_names(_tracker_settings), do: ["GITHUB_TOKEN", "GH_TOKEN"]

  @doc """
  Returns every item of the configured project (all pages) as raw GraphQL nodes.
  """
  @spec fetch_items(map()) :: {:ok, [map()]} | {:error, term()}
  def fetch_items(tracker_settings) do
    with {:ok, settings} <- settings(tracker_settings) do
      fetch_pages(settings, nil, [])
    end
  end

  @doc false
  @spec settings(map()) :: {:ok, settings()} | {:error, term()}
  def settings(tracker_settings) do
    provider = Map.get(tracker_settings, :provider) || %{}
    token = resolve(provider["token"]) || System.get_env("GITHUB_TOKEN")
    number = provider["project_number"]

    cond do
      not is_binary(provider["owner"]) -> {:error, :missing_github_project_owner}
      not is_integer(number) -> {:error, :missing_github_project_number}
      not is_binary(token) or token == "" -> {:error, :missing_github_token}
      true -> {:ok, build_settings(provider, number, token)}
    end
  end

  defp build_settings(provider, number, token) do
    %{
      owner: provider["owner"],
      owner_type: provider["owner_type"] || "user",
      project_number: number,
      repos: List.wrap(provider["repos"]),
      token: token
    }
  end

  defp fetch_pages(settings, cursor, acc) do
    owner_field = if settings.owner_type == "organization", do: "organization", else: "user"

    query = """
    query($owner: String!, $number: Int!, $cursor: String) {
      #{owner_field}(login: $owner) {
        projectV2(number: $number) {
          items(first: 50, after: $cursor) {
            pageInfo { hasNextPage endCursor }
            nodes { #{@item_fields} }
          }
        }
      }
    }
    """

    variables = %{"owner" => settings.owner, "number" => settings.project_number, "cursor" => cursor}

    with {:ok, data} <- graphql(settings, query, variables),
         %{"items" => %{"nodes" => nodes, "pageInfo" => page}} <- get_in(data, [owner_field, "projectV2"]) do
      acc = acc ++ nodes
      if page["hasNextPage"], do: fetch_pages(settings, page["endCursor"], acc), else: {:ok, acc}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :github_project_not_found}
    end
  end

  defp graphql(settings, query, variables) do
    case Req.post(@endpoint,
           json: %{"query" => query, "variables" => variables},
           headers: [{"Authorization", "Bearer #{settings.token}"}, {"User-Agent", "symphony-elixir"}],
           connect_options: [timeout: 30_000]
         ) do
      {:ok, %{status: 200, body: %{"data" => data} = body}} when is_map(data) ->
        if body["errors"], do: Logger.warning("GitHub GraphQL warnings: #{inspect(body["errors"])}")
        {:ok, data}

      {:ok, %{status: status, body: body}} ->
        Logger.error("GitHub GraphQL failed status=#{status} body=#{body |> inspect() |> String.slice(0, 300)}")
        {:error, {:github_api_status, status}}

      {:error, reason} ->
        {:error, {:github_api_request, reason}}
    end
  end

  defp resolve("$" <> name), do: System.get_env(name)
  defp resolve(value) when is_binary(value), do: value
  defp resolve(_value), do: nil
end
