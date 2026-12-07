defmodule SymphonyElixir.Claude.SessionTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.Claude.Session
  alias SymphonyElixir.Config

  @fake_claude """
  #!/bin/sh
  # arguments: -p <prompt> --output-format stream-json --verbose --permission-mode <mode> (--session-id|--resume) <id> [--model m]
  echo "$@" >> "$FAKE_CLAUDE_LOG"
  echo '{"type":"system","subtype":"init"}'
  echo 'not json at all'
  case "$2" in
    crash) exit 3 ;;
    silent) exit 0 ;;
    slow) sleep 5 ;;
    fail) echo '{"type":"result","subtype":"error_during_execution","is_error":true,"result":"boom"}'; exit 0 ;;
  esac
  echo '{"type":"assistant","message":{"content":"working"}}'
  echo '{"type":"result","subtype":"success","is_error":false,"result":"done","usage":{"input_tokens":10,"cache_creation_input_tokens":5,"cache_read_input_tokens":5,"output_tokens":7}}'
  """

  setup do
    root = Path.join(System.tmp_dir!(), "symphony-claude-session-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(root, "workspace"))
    script = Path.join(root, "fake-claude")
    log = Path.join(root, "calls.log")
    File.write!(script, @fake_claude)
    File.chmod!(script, 0o755)
    System.put_env("FAKE_CLAUDE_LOG", log)
    on_exit(fn -> System.delete_env("FAKE_CLAUDE_LOG") end)
    on_exit(fn -> File.rm_rf(root) end)

    write_claude_workflow!(script, "claude-model-x", 5_000)
    {:ok, workspace: Path.join(root, "workspace"), log: log, script: script}
  end

  defp write_claude_workflow!(script, model, timeout_ms) do
    File.write!(Workflow.workflow_file_path(), """
    ---
    tracker:
      kind: memory
    agent:
      backend: claude
      claude_command: #{script}
      claude_model: "#{model}"
      claude_permission_mode: acceptEdits
    codex:
      turn_timeout_ms: #{timeout_ms}
    ---
    Work on it.
    """)

    if Process.whereis(SymphonyElixir.WorkflowStore), do: SymphonyElixir.WorkflowStore.force_reload()
  end

  defp collect_events(acc \\ []) do
    receive do
      {:event, message} -> collect_events([message | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp run(session, prompt) do
    parent = self()
    Session.run_turn(session, prompt, %{id: "1", identifier: "X-1"}, on_message: &send(parent, {:event, &1}))
  end

  test "settings select the claude backend", %{script: script} do
    assert Config.settings!().agent.backend == "claude"
    assert Config.settings!().agent.claude_command == script
  end

  test "runs turns, resumes the session and reports running token totals", %{workspace: workspace, log: log} do
    assert {:ok, session} = Session.start_session(workspace)
    assert {:ok, %{result: "done", turn_id: "turn1"}} = run(session, "first")
    assert {:ok, %{result: "done", turn_id: "turn2"}} = run(session, "second")
    assert :ok = Session.stop_session(session)
    assert :ok = Session.stop_session(session)

    [first_call, second_call] = log |> File.read!() |> String.split("\n", trim: true)
    assert first_call =~ "-p first --output-format stream-json --verbose --permission-mode acceptEdits --session-id #{session.session_uuid}"
    assert first_call =~ "--model claude-model-x"
    assert second_call =~ "--resume #{session.session_uuid}"

    events = collect_events()
    assert Enum.map(events, & &1.event) |> Enum.uniq() == [:session_started, :notification, :turn_completed]
    totals = for %{event: :turn_completed} = e <- events, do: e.payload["params"]["tokenUsage"]["total"]
    assert [%{"inputTokens" => 20, "outputTokens" => 7, "totalTokens" => 27}, %{"inputTokens" => 40, "outputTokens" => 14, "totalTokens" => 54}] = totals
    assert Enum.all?(events, &is_binary(&1.session_id))
  end

  test "a result with is_error fails the turn", %{workspace: workspace} do
    {:ok, session} = Session.start_session(workspace)
    assert {:error, {:claude_error, "error_during_execution", "boom"}} = run(session, "fail")
    events = collect_events() |> Enum.map(& &1.event)
    assert :turn_failed in events
    assert :turn_ended_with_error in events
    Session.stop_session(session)
  end

  test "a crash or a missing result is an error", %{workspace: workspace} do
    {:ok, session} = Session.start_session(workspace)
    assert {:error, {:port_exit, 3}} = run(session, "crash")
    assert {:error, :claude_exited_without_result} = run(session, "silent")
    Session.stop_session(session)
  end

  test "a turn that takes too long times out", %{workspace: workspace, script: script} do
    write_claude_workflow!(script, "", 300)
    {:ok, session} = Session.start_session(workspace)
    assert {:error, :turn_timeout} = run(session, "slow")
    Session.stop_session(session)
  end

  test "sessions need a local, existing workspace and tolerate default options", %{workspace: workspace} do
    assert {:error, :claude_backend_does_not_support_ssh_workers} = Session.start_session(workspace, worker_host: "host")
    assert {:error, {:invalid_workspace_cwd, :not_a_directory, _}} = Session.start_session(workspace <> "-missing")

    {:ok, session} = Session.start_session(workspace)
    assert {:ok, _} = Session.run_turn(session, "quiet", %{})
    Session.stop_session(session)
  end
end
