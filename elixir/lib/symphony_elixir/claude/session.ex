defmodule SymphonyElixir.Claude.Session do
  @moduledoc """
  Claude Code agent backend, selected with `agent.backend: claude`.

  It has the same shape as `Codex.AppServer` (`start_session/2`, `run_turn/4`, `stop_session/1`),
  so `AgentRunner` can drive either. Each turn runs

      claude -p <prompt> --output-format stream-json --verbose --permission-mode <mode>

  in the workspace. The first turn creates a session id (`--session-id`) and later turns
  `--resume` it, so the agent keeps its context for the whole work item. The agent talks to the
  tracker with its own tools (for example `gh`); no dynamic tools are injected.
  """

  require Logger

  alias SymphonyElixir.Config

  @type session :: %{
          workspace: Path.t(),
          session_uuid: String.t(),
          state: pid(),
          worker_host: String.t() | nil
        }

  @type totals :: %{turn: non_neg_integer(), input: non_neg_integer(), output: non_neg_integer()}

  @spec start_session(Path.t(), keyword()) :: {:ok, session()} | {:error, term()}
  def start_session(workspace, opts \\ []) do
    cond do
      Keyword.get(opts, :worker_host) != nil ->
        {:error, :claude_backend_does_not_support_ssh_workers}

      not File.dir?(workspace) ->
        {:error, {:invalid_workspace_cwd, :not_a_directory, workspace}}

      true ->
        {:ok, state} = Agent.start_link(fn -> %{turn: 0, input: 0, output: 0} end)
        {:ok, %{workspace: Path.expand(workspace), session_uuid: uuid4(), state: state, worker_host: nil}}
    end
  end

  @spec stop_session(session()) :: :ok
  def stop_session(%{state: state}) do
    if Process.alive?(state), do: Agent.stop(state)
    :ok
  end

  @spec run_turn(session(), String.t(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def run_turn(%{workspace: workspace, session_uuid: uuid, state: state}, prompt, issue, opts \\ []) do
    on_message = Keyword.get(opts, :on_message, fn _message -> :ok end)
    settings = Config.settings!()
    totals = Agent.get_and_update(state, fn s -> {s, %{s | turn: s.turn + 1}} end)
    turn = totals.turn + 1
    session_id = "#{uuid}-turn#{turn}"

    port = open_port(workspace, uuid, turn, prompt, settings)
    os_pid = os_pid(port)
    context = %{on_message: on_message, session_id: session_id, os_pid: os_pid, totals: totals}

    emit(context, :session_started, %{thread_id: uuid, turn_id: "turn#{turn}"})
    Logger.info("Claude turn #{turn} started for #{issue_context(issue)} session_id=#{session_id}")

    case await(port, context, settings.codex.turn_timeout_ms, "") do
      {:ok, result, usage} ->
        Agent.update(state, fn s -> %{s | input: usage.input, output: usage.output} end)
        {:ok, %{result: result, session_id: session_id, thread_id: uuid, turn_id: "turn#{turn}"}}

      {:error, reason} ->
        emit(context, :turn_ended_with_error, %{reason: reason})
        {:error, reason}
    end
  end

  # The process may already be gone when the port is queried (very fast exits).
  defp os_pid(port) do
    case Port.info(port, :os_pid) do
      {:os_pid, pid} -> to_string(pid)
      _ -> nil
    end
  end

  defp open_port(workspace, uuid, turn, prompt, settings) do
    agent = settings.agent

    args =
      ["-p", prompt, "--output-format", "stream-json", "--verbose", "--permission-mode", agent.claude_permission_mode] ++
        if(turn == 1, do: ["--session-id", uuid], else: ["--resume", uuid]) ++
        if(agent.claude_model in [nil, ""], do: [], else: ["--model", agent.claude_model])

    executable = System.find_executable(agent.claude_command) || agent.claude_command

    Port.open({:spawn_executable, executable}, [
      :binary,
      :exit_status,
      :stderr_to_stdout,
      :hide,
      {:line, 4_000_000},
      {:cd, workspace},
      {:args, args}
    ])
  end

  defp await(port, context, timeout_ms, partial) do
    receive do
      {^port, {:data, {:noeol, chunk}}} ->
        await(port, context, timeout_ms, partial <> chunk)

      {^port, {:data, {:eol, line}}} ->
        case handle_line(partial <> line, context) do
          :continue ->
            await(port, context, timeout_ms, "")

          {:done, result, usage} ->
            drain_exit(port)
            {:ok, result, usage}

          {:failed, reason} ->
            drain_exit(port)
            {:error, reason}
        end

      {^port, {:exit_status, 0}} ->
        {:error, :claude_exited_without_result}

      {^port, {:exit_status, status}} ->
        {:error, {:port_exit, status}}
    after
      timeout_ms ->
        stop_port(port)
        {:error, :turn_timeout}
    end
  end

  defp handle_line(line, context) do
    case Jason.decode(line) do
      {:ok, %{"type" => "result"} = message} ->
        usage = cumulative_usage(context.totals, message["usage"])
        event = if message["is_error"], do: :turn_failed, else: :turn_completed
        emit(context, event, %{payload: result_payload(message, usage), raw: line})

        if message["is_error"] do
          {:failed, {:claude_error, message["subtype"], message["result"]}}
        else
          {:done, message["result"], usage}
        end

      {:ok, %{"type" => type} = message} ->
        emit(context, :notification, %{payload: %{"method" => "claude/#{type}", "params" => message}, raw: line})
        :continue

      _not_json ->
        Logger.debug("Claude non-JSON output: #{String.slice(line, 0, 200)}")
        :continue
    end
  end

  # Claude reports usage per invocation; the orchestrator wants running totals for the whole work item.
  defp cumulative_usage(totals, usage) do
    usage = usage || %{}

    input =
      (usage["input_tokens"] || 0) + (usage["cache_creation_input_tokens"] || 0) +
        (usage["cache_read_input_tokens"] || 0)

    %{input: totals.input + input, output: totals.output + (usage["output_tokens"] || 0)}
  end

  defp result_payload(message, usage) do
    %{
      "method" => "claude/result",
      "params" => %{
        "result" => message,
        "tokenUsage" => %{
          "total" => %{
            "inputTokens" => usage.input,
            "outputTokens" => usage.output,
            "totalTokens" => usage.input + usage.output
          }
        }
      }
    }
  end

  defp drain_exit(port) do
    receive do
      {^port, {:exit_status, _status}} -> :ok
    after
      2_000 -> stop_port(port)
    end
  end

  defp stop_port(port) do
    if Port.info(port), do: Port.close(port)
    :ok
  end

  defp emit(context, event, details) do
    message =
      details
      |> Map.merge(%{
        event: event,
        session_id: context.session_id,
        codex_app_server_pid: context.os_pid,
        timestamp: DateTime.utc_now()
      })

    context.on_message.(message)
  end

  defp issue_context(%{id: id, identifier: identifier}), do: "issue_id=#{id} issue_identifier=#{identifier}"
  defp issue_context(_issue), do: "issue"

  defp uuid4 do
    <<a::32, b::16, c::16, d::16, e::48>> = :crypto.strong_rand_bytes(16)
    c = Bitwise.bor(Bitwise.band(c, 0x0FFF), 0x4000)
    d = Bitwise.bor(Bitwise.band(d, 0x3FFF), 0x8000)

    "~8.16.0b-~4.16.0b-~4.16.0b-~4.16.0b-~12.16.0b"
    |> :io_lib.format([a, b, c, d, e])
    |> IO.iodata_to_binary()
  end
end
