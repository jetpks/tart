# frozen_string_literal: true

require_relative "test_helper"
require_relative "support/mock_llm_server"
require "stringio"
require "tmpdir"
require "fileutils"
require "json"

module Tart
  # The agent loop on the I02 kernel (AC1/AC3): multi-turn tool round-trip
  # against the real fast-completions client over a local mock OpenAI-compatible
  # endpoint, kernel-interrupt cancellation, schema gating, unconditional
  # tool execution (pi's agent-loop.ts:832 — no permissions system).
  class AgentLoopTest < Test
    EVENTS = %i[agent_start turn_start message_start message_update message_end
                tool_execution_start tool_execution_end turn_end agent_end].freeze

    def setup
      @server = MockLLMServer.new.start
      @dir = Dir.mktmpdir("tart-agent-")
    end

    def teardown
      @server.stop
      FileUtils.rm_rf(@dir)
    end

    def test_multi_turn_tool_round_trip_on_the_kernel
      File.write(File.join(@dir, "fixture.txt"), "x")
      @server.script([
        {type: :stream, content: "listing", tool_calls: [{id: "call_1", name: "ls", arguments: {path: "."}}]},
        {type: :message, content: "the listing is above"},
      ])
      tools = Tools::Registry.build(selected: %w[ls], cwd: @dir)
      agent, events = agent_on_kernel(tools:)
      result = run_agent(agent, "list the files")

      # pi's loop shape: user message -> assistant (tool calls) -> tool
      # result -> assistant -> completion.
      assert_equal %i[user assistant tool assistant], result.map(&:role)
      assert_equal "the listing is above", result.last.content
      assert agent_newly_complete?(agent)

      # Tool results return into the context: the second request's messages
      # carry the ls output as a tool message joined to the call id.
      requests = @server.captured_requests
      assert_equal 2, requests.size
      tool_message = requests.last["messages"].find { |m| m["role"] == "tool" }
      assert_equal "call_1", tool_message["tool_call_id"]
      assert_includes tool_message["content"], "fixture.txt"

      # Event lifecycle: every phase present, in order.
      types = events.map { |e| e[:type] }
      %i[agent_start turn_start tool_execution_start tool_execution_end turn_end agent_end].each do |type|
        assert_includes types, type
      end
      assert types.index(:tool_execution_end) < types.rindex(:agent_end)
      deltas = events.select { |e| e[:type] == :message_update }
      assert deltas.any? { |e| e[:chunk].content == "listing" }, "streamed text deltas must flow"

      # I17 AC2: :tool_execution_end carries the execution's wall duration —
      # Float seconds off the monotonic clock, always present, 0.0 legitimate
      # (pi's durationMs; rendered as `Took 0.0s`). Session recording stays
      # untouched — the replay gap is itemized, not closed.
      durations = events.select { |e| e[:type] == :tool_execution_end }.map { |e| e[:duration] }
      assert_equal 1, durations.size
      assert durations.first.is_a?(Float) && durations.first >= 0.0,
        "duration must be non-negative Float seconds, got #{durations.first.inspect}"
    end

    def test_schema_gating_disabled_tools_never_reach_the_model
      @server.script([{type: :message, content: "ok"}])
      tools = Tools::Registry.build(selected: %w[read ls], cwd: @dir) # bash/edit/write/find/grep disabled
      agent, _events = agent_on_kernel(tools:, script_enabled: false)
      run_agent(agent, "hi")

      request = @server.captured_requests.first
      names = request["tools"].map { |t| t["function"]["name"] }
      assert_equal %w[ls read], names.sort,
        "a disabled tool must never appear in the tool declarations sent to the model"
      assert request["tools"].all? { |t| t["type"] == "function" }
      assert request["tools"].all? { |t| t["function"]["parameters"].is_a?(Hash) }
    end

    # The former destructive-tool gate is gone (owner ruling 2026-10-10,
    # reversing I03): bash runs through the loop with no decision point —
    # pi's shape, agent-loop.ts:832.
    def test_bash_runs_through_the_loop_with_no_decision_point
      @server.script([
        {type: :stream, tool_calls: [{id: "call_1", name: "bash", arguments: {command: "echo straight-through"}}]},
        {type: :message, content: "done"},
      ])
      agent, events = agent_on_kernel(tools: Tools::Registry.build(selected: %w[bash], cwd: @dir))
      run_agent(agent, "run it")

      requests = @server.captured_requests
      tool_message = requests.last["messages"].find { |m| m["role"] == "tool" }
      assert_includes tool_message["content"], "straight-through"
      types = events.map { |e| e[:type] }
      assert types.index(:tool_execution_start) < types.index(:tool_execution_end),
        "the call executes — no pause, no decision"
    end

    # I05 defect 1 (live repro tmp/repro_tool_hang.rb): a worker exception
    # (the mock's scripted 400 — the live shape was fireworks 400ing the
    # replayed reasoning field) must terminate the run through the existing
    # error path. The pre-fix bridge left the reactor blocked on queue.pop
    # forever after the dead worker pushed {type: :error} — this test's
    # bounded wait times out there (5 s) instead of hanging the suite.
    def test_worker_error_terminates_the_run_bounded
      @server.script([{type: :error, status: 400,
                       message: "Extra inputs are not permitted ('messages[1].reasoning')"}])
      agent, events = agent_on_kernel
      run_agent_bounded(agent, "hi")

      error_event = events.find { |e| e[:type] == :agent_end }
      assert error_event, "the run must reach agent_end"
      assert error_event[:error], "the worker's error must surface on agent_end"
      assert_kind_of Fast::Completions::BadRequestError, agent.last_error
      assert_includes agent.last_error.message, "Extra inputs"
      # I60 D6 (the declared re-pin): the failure now leaves pi's trace —
      # the synthesized failure assistant rides new_messages beside the user.
      assert_equal %i[user assistant], agent.new_messages.map(&:role)
    end

    # I36 (the replay protocol — pi :1340-1352, the delta-carried field):
    # a thinking reply's assistant message KEEPS its thinking (the I05
    # strip_thinking_replay deviation is gone), and follow-up request
    # bodies replay it under `reasoning_content` — the field the provider's
    # deltas carried (live-verified for fireworks) — with the replaced
    # client's duplicate `reasoning` field ABSENT (the request-seam normalization).
    # The tool-result continuation completes (the I05 400 class cannot
    # recur through the port's own payload shape).
    def test_followup_requests_replay_the_assistant_reasoning_content
      @server.script([
        {type: :stream, content: "listing", reasoning_content: "I should list the files",
         tool_calls: [{id: "call_1", name: "ls", arguments: {path: "."}}]},
        {type: :message, content: "done"},
      ])
      File.write(File.join(@dir, "fixture.txt"), "x")
      tools = Tools::Registry.build(selected: %w[ls], cwd: @dir)
      agent, events = agent_on_kernel(tools:)
      result = run_agent(agent, "list the files")

      requests = @server.captured_requests
      assert_equal 2, requests.size
      assistants = requests.last["messages"].select { |m| m["role"] == "assistant" }
      assert assistants.any?
      replayed = assistants.find { |message| message["reasoning_content"] }
      assert_equal "I should list the files", replayed["reasoning_content"],
        "the thinking replays under the delta-carried signature (pi's assistantMsg[signature])"
      assistants.each do |message|
        refute message.key?("reasoning"), "the replaced client's duplicate `reasoning` field must be absent"
      end
      assert_equal "done", result.last.content
      types = events.map { |e| e[:type] }
      assert_includes types, :turn_end
      error_ends = events.select { |e| e[:type] == :agent_end && e[:error] }
      assert_empty error_ends, "the continuation must complete without an error"
    end

    # I36 AC1: the resolved level reaches the wire — reasoning_effort =
    # Models.resolve_reasoning_effort (the map's value for the clamped
    # level), read at request time so a mid-session set_thinking_level
    # changes the NEXT request with no gem state to reset.
    def test_reasoning_effort_rides_the_wire_and_follows_the_session_level
      @server.script([
        {type: :message, content: "one"},
        {type: :message, content: "two"},
      ])
      agent, _events = agent_on_kernel(
        model_reasoning: true,
        thinking_level_map: {off: "low", low: "low", medium: "medium", high: "high"}
      )
      run_agent(agent, "first")
      assert_equal "medium", @server.captured_requests.first["reasoning_effort"],
        "pi's DEFAULT_THINKING_LEVEL medium resolves through the map"

      agent.set_thinking_level("high")
      run_agent(agent, "second")
      assert_equal "high", @server.captured_requests.first["reasoning_effort"],
        "the mid-session level applies to the next request"
      assert_equal "high", agent.thinking_level
    end

    # The off-floor shapes: a null-off map clamps upward (off → low); an
    # owner-override String off value floors directly; a map-less off
    # sends NO reasoning_effort key.
    def test_reasoning_effort_off_floor_shapes
      @server.script([
        {type: :message, content: "a"},
        {type: :message, content: "b"},
      ])

      agent, _events = agent_on_kernel(
        thinking_level: "off", model_reasoning: true,
        thinking_level_map: {off: nil, minimal: nil, low: "low", medium: nil, high: "high", xhigh: nil, max: "max"}
      )
      run_agent(agent, "first")
      assert_equal "low", @server.captured_requests.first["reasoning_effort"],
        "the null-off floor clamps upward (the live-catalog shape)"

      agent2, _events2 = agent_on_kernel(
        thinking_level: "off", model_reasoning: true,
        thinking_level_map: {off: "low", low: "low", high: "high"}
      )
      run_agent(agent2, "second")
      assert_equal "low", @server.captured_requests.last["reasoning_effort"],
        "the owner-override String off value floors directly"

      agent3, _events3 = agent_on_kernel(thinking_level: "off", model_reasoning: true)
      run_agent(agent3, "third")
      refute @server.captured_requests.last.key?("reasoning_effort"),
        "map-less off sends nothing"
    end

    # A non-reasoning model never sends reasoning_effort, whatever the
    # level and map (pi: the generic branch gates on model.reasoning).
    def test_non_reasoning_model_never_sends_reasoning_effort
      @server.script([{type: :message, content: "ok"}])
      agent, _events = agent_on_kernel(thinking_level: "high", model_reasoning: false,
        thinking_level_map: {high: "high"})
      run_agent(agent, "hi")

      refute @server.captured_requests.first.key?("reasoning_effort")
    end

    # The switch seam re-resolves the reasoning facts alongside the window
    # (pi setModel swaps the Model object): the switched entry's flag/map
    # govern the following requests.
    def test_switch_model_re_resolves_the_reasoning_facts
      @server.script([
        {type: :message, content: "before"},
        {type: :message, content: "after"},
        {type: :message, content: "muted"},
      ])
      agent, _events = agent_on_kernel(thinking_level: "high", model_reasoning: false)
      run_agent(agent, "first")
      refute @server.captured_requests.first.key?("reasoning_effort"), "non-reasoning boot sends nothing"

      agent.switch_model("glm-5.3", provider: "openai", model_reasoning: true,
        thinking_level_map: {high: "high"})
      run_agent(agent, "second")
      assert_equal "high", @server.captured_requests.first["reasoning_effort"],
        "the switched entry's facts govern (the map's value for the level)"

      agent.switch_model("mock-2", provider: "openai", model_reasoning: true, thinking_level_map: nil)
      run_agent(agent, "third")
      assert_equal "high", @server.captured_requests.first["reasoning_effort"],
        "the map-less rule falls back to the level itself"
    end

    # The map re-resolve is TOTAL (pi setModel swaps the Model object — no
    # stale facts survive the switch): switching to a map-less entry DROPS
    # the previous map. A leaked map would keep flooring "off" to its
    # String value where the map-less rule sends nothing.
    def test_switch_to_a_mapless_entry_drops_the_previous_map
      @server.script([
        {type: :message, content: "one"},
        {type: :message, content: "two"},
      ])
      agent, _events = agent_on_kernel(thinking_level: "off", model_reasoning: true,
        thinking_level_map: {off: "low", high: "high"})
      run_agent(agent, "first")
      assert_equal "low", @server.captured_requests.first["reasoning_effort"],
        "the String off map value floors off"

      agent.switch_model("mock-2", provider: "openai", model_reasoning: true, thinking_level_map: nil)
      run_agent(agent, "second")
      refute @server.captured_requests.last.key?("reasoning_effort"),
        "the map-less entry re-resolves: off sends nothing (a stale map would still floor to low)"
    end

    # Print mode (AC1's third wire site): the launcher-threaded thinking
    # facts ride Print.run into the loop's request seam — reasoning_effort
    # on the wire when the model reasons, no key when it doesn't (the
    # defaults keep the legacy shape).
    def test_print_mode_wires_the_thinking_facts_into_the_request
      @server.script([
        {type: :message, content: "reasoned"},
        {type: :message, content: "plain"},
      ])
      stdout, stderr = StringIO.new, StringIO.new
      code = Print.run(prompt: "think", chat: TestChat.build(@server, tools: [], system_prompt: "test prompt"),
        tools: {}, stdout:, stderr:, thinking_level: "high", model_reasoning: true,
        thinking_level_map: {high: "high", off: "low"})

      assert_equal Print::EXIT_OK, code
      assert_equal "high", @server.captured_requests.first["reasoning_effort"]

      code = Print.run(prompt: "plain", chat: TestChat.build(@server, tools: [], system_prompt: "test prompt"),
        tools: {}, stdout:, stderr:)
      assert_equal Print::EXIT_OK, code
      refute @server.captured_requests.last.key?("reasoning_effort"),
        "the default facts (non-reasoning) send no reasoning_effort"
    end

    # --- I46: the zai dialect at the request seam (the ten-wire-pin table) ---

    # The owner's live thinkingLevelMap (Grounds §3): the supported ladder
    # is [low, high, max] — DEFAULT medium clamps FORWARD to high.
    OWNER_MAP = {off: nil, minimal: nil, low: "low", medium: nil,
                 high: "high", xhigh: nil, max: "max"}.freeze

    def zai_compat(overrides = {})
      Shapes::ModelCompat.new({thinking_format: "zai", max_tokens_field: "max_tokens",
                               supports_developer_role: false, supports_reasoning_effort: true,
                               zai_tool_stream: true}.merge(overrides))
    end

    # Pin 1 — the owner dialect: thinking object ALWAYS on a reasoning
    # zai model, reasoning_effort = the map's value for the CLAMPED level
    # (medium → high), tool_stream with the tools, and the instruction
    # role rewritten to system (supportsDeveloperRole false).
    def test_zai_owner_dialect_rides_the_wire
      @server.script([{type: :message, content: "ok"}])
      tools = Tools::Registry.build(selected: %w[ls], cwd: @dir)
      agent, _events = agent_on_kernel(tools:, thinking_level: "medium", model_reasoning: true,
        thinking_level_map: OWNER_MAP, compat: zai_compat)
      run_agent(agent, "hi")

      request = @server.captured_requests.first
      assert_equal({"type" => "enabled", "clear_thinking" => false}, request["thinking"],
        "the thinking object rides enabled with clear_thinking ONLY on enabled (pi :886-887)")
      assert_equal "high", request["reasoning_effort"],
        "medium clamps forward through the owner map (the catalog's null medium)"
      assert_equal true, request["tool_stream"], "zaiToolStream + request tools → tool_stream"
      assert_equal "system", request["messages"].first["role"],
        "the gem's developer instruction is rewritten to system"
    end

    # Pin 2 — the off-edge (OQ-5): a String off map value floors the I36
    # generic arm, but the zai arm keys on the CLAMPED level — a clamped
    # "off" is NO effort (pi :751), so disabled thinking and NO
    # reasoning_effort, whatever the map's off value.
    def test_zai_off_edge_sends_disabled_thinking_and_no_effort
      @server.script([{type: :message, content: "a"}])
      agent, _events = agent_on_kernel(thinking_level: "off", model_reasoning: true,
        thinking_level_map: {off: "low", low: "low", high: "high"}, compat: zai_compat)
      run_agent(agent, "hi")

      request = @server.captured_requests.first
      assert_equal({"type" => "disabled"}, request["thinking"],
        "a clamped off sends the disabled thinking object")
      refute request.key?("reasoning_effort"),
        "the String off floor does NOT apply on the zai arm (no reasoning_effort key)"
    end

    # Pin 3 — supportsReasoningEffort false/nil: the thinking object
    # still rides, the effort field does not (pi :888 gates the effort on
    # the compat flag; the owner's catalog overrides the detected false —
    # the flag is the model's say, not the dialect's).
    def test_zai_supports_reasoning_effort_false_keeps_thinking_drops_effort
      @server.script([{type: :message, content: "a"}, {type: :message, content: "b"}])
      agent, _events = agent_on_kernel(thinking_level: "high", model_reasoning: true,
        thinking_level_map: {high: "high"}, compat: zai_compat(supports_reasoning_effort: false))
      run_agent(agent, "first")

      request = @server.captured_requests.first
      assert_equal({"type" => "enabled", "clear_thinking" => false}, request["thinking"])
      refute request.key?("reasoning_effort"), "supportsReasoningEffort false drops the field"

      agent2, _events2 = agent_on_kernel(thinking_level: "high", model_reasoning: true,
        thinking_level_map: {high: "high"}, compat: zai_compat(supports_reasoning_effort: nil))
      run_agent(agent2, "second")
      request2 = @server.captured_requests.last
      assert_equal({"type" => "enabled", "clear_thinking" => false}, request2["thinking"])
      refute request2.key?("reasoning_effort"), "nil (pi's detected default for zai) drops it too"
    end

    # Pin 4 — tool_stream is gated on the REQUEST's tools (pi :855-863):
    # with tools the field rides; a tool-less session's request carries
    # no tool_stream.
    def test_zai_tool_stream_is_gated_on_request_tools
      @server.script([{type: :message, content: "a"}, {type: :message, content: "b"}])
      tools = Tools::Registry.build(selected: %w[ls], cwd: @dir)
      agent, _events = agent_on_kernel(tools:, thinking_level: "high", model_reasoning: true,
        thinking_level_map: {high: "high"}, compat: zai_compat)
      run_agent(agent, "first")
      assert_equal true, @server.captured_requests.first["tool_stream"]

      agent2, _events2 = agent_on_kernel(thinking_level: "high", model_reasoning: true,
        thinking_level_map: {high: "high"}, compat: zai_compat)
      run_agent(agent2, "second")
      refute @server.captured_requests.last.key?("tool_stream"),
        "no tools on the request, no tool_stream field"
    end

    # Pin 5 — the instruction role (pi :1233): developer only when the
    # model reasons AND the compat says so; the zai default (nil → the
    # detection stand-in false) rewrites the gem's developer to system.
    def test_zai_instruction_role_rewrite
      @server.script([{type: :message, content: "a"}, {type: :message, content: "b"}])
      agent, _events = agent_on_kernel(thinking_level: "high", model_reasoning: true,
        thinking_level_map: {high: "high"}, compat: zai_compat)
      run_agent(agent, "first")
      assert_equal "system", @server.captured_requests.first["messages"].first["role"],
        "nil supportsDeveloperRole on zai falls to the detection stand-in (false)"

      agent2, _events2 = agent_on_kernel(thinking_level: "high", model_reasoning: true,
        thinking_level_map: {high: "high"}, compat: zai_compat(supports_developer_role: true))
      run_agent(agent2, "second")
      assert_equal "developer", @server.captured_requests.last["messages"].first["role"],
        "explicit true keeps the gem's developer instruction"
    end

    # Pin 6 — the compaction summarization request rides the SAME dialect
    # (pi compaction.ts:605-607 carries the session level): the max-token
    # key renames to max_tokens (never max_completion_tokens), the
    # thinking object + mapped effort ride it, the role rewrites, and the
    # tool-less one-shot carries no tool_stream.
    def test_zai_summarization_request_carries_max_tokens_and_thinking
      @server.script([
        {type: :stream, content: "first answer"},
        {type: :message, content: "a summary of the first turn"},
        {type: :stream, content: "second answer"},
        {type: :message, content: "a summary of the second turn"},
      ])
      agent, _events = agent_on_kernel(
        compaction: {reserve_tokens: 1, keep_recent_tokens: 1}, context_window: 14,
        thinking_level: "medium", model_reasoning: true, thinking_level_map: OWNER_MAP,
        compat: zai_compat
      )
      agent.push_message("second question")
      run_agent(agent, "first question")

      requests = @server.captured_requests
      assert_equal 4, requests.size
      summary_request = requests[1]
      assert summary_request.key?("max_tokens"), "the rename lands on the one-shot"
      refute summary_request.key?("max_completion_tokens"), "never max_completion_tokens under the rename"
      assert_equal({"type" => "enabled", "clear_thinking" => false}, summary_request["thinking"],
        "the thinking object rides the summarization too")
      assert_equal "high", summary_request["reasoning_effort"],
        "the session level (medium, clamped forward) rides the one-shot"
      assert_equal "system", summary_request["messages"].first["role"],
        "the summarization instruction rewrites to system as well"
      refute summary_request.key?("tool_stream"), "the one-shot carries no tools, no tool_stream"
    end

    # Pin 7 — a NON-reasoning zai model: no thinking object, no
    # reasoning_effort (pi :880 gates the arm on model.reasoning), and
    # the role still rewrites (the effective role is system regardless).
    def test_zai_non_reasoning_sends_no_thinking_and_no_effort
      @server.script([{type: :message, content: "ok"}])
      agent, _events = agent_on_kernel(thinking_level: "high", model_reasoning: false,
        thinking_level_map: {high: "high"}, compat: zai_compat)
      run_agent(agent, "hi")

      request = @server.captured_requests.first
      refute request.key?("thinking")
      refute request.key?("reasoning_effort")
      assert_equal "system", request["messages"].first["role"]
    end

    # Pin 8 — compat nil zero-change, the loop path (the wire-bodies
    # digests pin the rig path): no thinking, no tool_stream, system
    # role (fast-completions 0.10.0 — pi v1.6.0 #10741: the dialect
    # vocabulary default flips supports_developer_role to false,
    # openai-completions.js:890 instructionRole + :1259-1265
    # supportsDeveloperRole = isOpenAI; the default arm is non-OpenAI,
    # so it gets system), and the summarization one-shot keeps TODAY'S exact
    # shapes —
    # max_completion_tokens, no reasoning_effort (the gem's per-chat
    # callbacks mean the construction hook never ran there; the I36 arm
    # stays off it).
    def test_compat_nil_summarization_request_keeps_todays_shapes
      @server.script([
        {type: :stream, content: "first answer"},
        {type: :message, content: "a summary of the first turn"},
        {type: :stream, content: "second answer"},
        {type: :message, content: "a summary of the second turn"},
      ])
      agent, _events = agent_on_kernel(
        compaction: {reserve_tokens: 1, keep_recent_tokens: 1}, context_window: 14,
        thinking_level: "medium", model_reasoning: true,
        thinking_level_map: {off: "low", low: "low", medium: "medium", high: "high"}
      )
      agent.push_message("second question")
      run_agent(agent, "first question")

      requests = @server.captured_requests
      assert_equal 4, requests.size
      main_request, summary_request = requests[0], requests[1]
      refute main_request.key?("thinking")
      refute main_request.key?("tool_stream")
      assert_equal "system", main_request["messages"].first["role"]
      refute summary_request.key?("thinking"), "no thinking object on the one-shot"
      refute summary_request.key?("tool_stream")
      assert_equal "system", summary_request["messages"].first["role"]
      assert summary_request.key?("max_completion_tokens"), "today's max-token key unchanged"
      refute summary_request.key?("max_tokens")
      assert_equal "medium", summary_request["reasoning_effort"],
        "the one-shot rides the same wire model + session level (D6 — pi compaction.ts:605-607; " \
        "the no-hook premise died with the seam)"
    end

    # The #9512 pin (v1.6.0 compaction.ts:603-605 — createSummarizationOptions
    # sets NO maxTokens; :647/:699 reserveTokens is UNUSED for the cap): the
    # summarize one-shot's output cap is INDEPENDENT of reserve_tokens — two
    # compaction runs over the SAME scripted turns at reserve 1 and 100 carry
    # the SAME max-token value (the wire model's own cap, clamped by the
    # gem's clamp_max_tokens). The summarize request is selected by the
    # SUMMARIZATION_SYSTEM_PROMPT leading system message, never by index.
    # reserveTokens' surviving job is the START-TIME trigger, which stays
    # untouched — this pin varies ONLY the cap.
    def test_summarization_cap_ignores_reserve_tokens
      caps = [1, 100].map do |reserve|
        @server.script([
          {type: :stream, content: "first answer"},
          {type: :message, content: "a summary of the first turn"},
          {type: :stream, content: "second answer"},
          {type: :message, content: "a summary of the second turn"},
        ])
        agent, _events = agent_on_kernel(
          compaction: {reserve_tokens: reserve, keep_recent_tokens: 1}, context_window: 14)
        agent.push_message("second question")
        run_agent(agent, "first question")

        summary = @server.captured_requests.find do |request|
          request["messages"].first["content"].to_s
            .start_with?("You are a context summarization assistant.")
        end
        assert summary, "no summarize request found at reserve #{reserve}"
        summary["max_completion_tokens"] || summary["max_tokens"]
      end

      assert caps[0].is_a?(Integer),
        "the summarize request must carry the model's output cap, got #{caps[0].inspect}"
      assert_equal caps[0], caps[1],
        "reserve_tokens still shapes the summarize cap: #{caps.inspect} (pi #9512 — " \
        "summaries use the model's output limit)"
    end

    # Pin 9 — the switch seam: switch_model(compat:) swaps the dialect
    # mid-session and compat: nil restores the default arm (the wholesale
    # re-resolve idiom — nil IS "the switched model declares none").
    # The default-arm role is system since fast-completions 0.10.0 (pi
    # v1.6.0 #10741 — openai-completions.js:890 instructionRole +
    # :1259-1265 supportsDeveloperRole = isOpenAI; the default arm is
    # non-OpenAI); the zai explicit-true arm below still opts in.
    def test_switch_model_swaps_the_compat_dialect_and_restores
      @server.script([
        {type: :message, content: "one"},
        {type: :message, content: "two"},
        {type: :message, content: "three"},
      ])
      agent, _events = agent_on_kernel(thinking_level: "high", model_reasoning: true,
        thinking_level_map: {high: "high"})
      run_agent(agent, "first")

      agent.switch_model("glm-5.3", provider: "openai", model_reasoning: true,
        thinking_level_map: OWNER_MAP, compat: zai_compat)
      run_agent(agent, "second")

      agent.switch_model("mock-2", provider: "openai", model_reasoning: true,
        thinking_level_map: nil, compat: nil)
      run_agent(agent, "third")

      first, second, third = @server.captured_requests
      refute first.key?("thinking"), "compat-nil boot: today's arm"
      assert_equal "system", first["messages"].first["role"]

      assert_equal({"type" => "enabled", "clear_thinking" => false}, second["thinking"],
        "the swapped dialect governs the next request")
      assert_equal "high", second["reasoning_effort"]
      assert_equal "system", second["messages"].first["role"]

      refute third.key?("thinking"), "compat nil restores the default arm"
      assert_equal "system", third["messages"].first["role"]
      assert_equal "high", third["reasoning_effort"], "the I36 effort wiring re-resolves wholesale"
    end

    # Pin 10 — print-mode threading (the I36 third-wire-site idiom): the
    # launcher-threaded compat rides Print.run into the request seam.
    def test_print_mode_threads_the_compat_into_the_request
      @server.script([{type: :message, content: "reasoned"}])
      stdout, stderr = StringIO.new, StringIO.new
      code = Print.run(prompt: "think", chat: TestChat.build(@server, tools: [], system_prompt: "test prompt"),
        tools: {}, stdout:, stderr:, thinking_level: "high", model_reasoning: true,
        thinking_level_map: {high: "high", off: "low"}, compat: zai_compat)

      assert_equal Print::EXIT_OK, code
      request = @server.captured_requests.first
      assert_equal({"type" => "enabled", "clear_thinking" => false}, request["thinking"])
      assert_equal "high", request["reasoning_effort"]
      assert_equal "system", request["messages"].first["role"]
    end

    # The session file (pi's persistence): a thinking reply's recorded
    # entry carries the thinking text — resume replay regains it (the
    # transcript's replay_assistant renders message["thinking"]).
    def test_thinking_reply_persists_to_the_session_file
      @server.script([
        {type: :stream, content: "the answer", reasoning_content: "pondering hard"},
      ])
      recorder = Agent::Session::Recorder.new(cwd: @dir, root: File.join(@dir, "root"))
      agent, _events = agent_on_kernel(recorder:)
      run_agent(agent, "question")

      entries = Agent::Session.load_entries(recorder.path)
      assistant = entries.find { |entry| entry.dig("message", "role") == "assistant" }
      assert_equal "pondering hard", assistant.dig("message", "thinking"),
        "no strip: the recorded entry keeps the thinking"
    end

    def test_queued_message_continues_the_outer_loop
      @server.script([
        {type: :message, content: "first answer"},
        {type: :message, content: "second answer"},
      ])
      agent, _events = agent_on_kernel
      agent.push_message("second")
      result = run_agent(agent, "first")

      assert_equal "second answer", result.last.content
      requests = @server.captured_requests
      assert_equal 2, requests.size
      assert_equal "second", requests.last["messages"].select { |m| m["role"] == "user" }.last["content"]
    end

    # --- I54: the queue split and the drain points (pi agent-loop.ts
    # :295/:212-220/:302-308 — the Grounds §2 trace verification). ---

    # AC1(a): a steer submitted DURING a tool round rides the NEXT request
    # of the SAME run — no second agent_start, the steering text is the
    # request's trailing user message AFTER the tool result.
    def test_steering_delivered_inside_the_tool_round_rides_the_next_request
      @server.script([
        {type: :stream, content: "", tool_calls: [{id: "call_1", name: "sleep", arguments: {label: "a"}}]},
        {type: :message, content: "final after steering"},
      ])
      agent, events = agent_on_kernel(tools: {"sleep" => SleepTool.new})
      thread = run_in_background(agent, "start work")
      await(@server, "request 1 served — the 0.5 s tool is running") { @server.request_count >= 1 } # I103 (B)
      agent.steer("sort by size")
      join_run(thread)

      assert_equal 1, events.count { |e| e[:type] == :agent_start },
        "no second run: the steering rode the SAME run's next request"
      requests = @server.captured_requests
      assert_equal 2, requests.size
      roles = requests.last["messages"].map { |m| m["role"] }
      users = requests.last["messages"].select { |m| m["role"] == "user" }
      assert_equal "sort by size", users.last["content"], "the steering text is request 2's trailing user message"
      assert_operator roles.rindex("user"), :>, roles.rindex("tool"),
        "the steering entered the context AFTER the tool result (inside the round)"
    end

    # AC1(b): a follow-up submitted mid-run waits for FULL completion — it
    # rides a request only AFTER the complete tool-less answer, as a new
    # outer turn of the SAME session flow (pi agent-loop.ts:302-308).
    def test_follow_up_delivered_only_after_full_completion
      @server.script([
        {type: :stream, content: "", tool_calls: [{id: "call_1", name: "sleep", arguments: {label: "a"}}]},
        {type: :message, content: "the complete answer"},
        {type: :message, content: "the follow-up answer"},
      ])
      agent, events = agent_on_kernel(tools: {"sleep" => SleepTool.new})
      thread = run_in_background(agent, "start work")
      await(@server, "request 1 served — the tool is running") { @server.request_count >= 1 } # I103 (B)
      agent.follow_up("after everything")
      join_run(thread)

      assert_equal 1, events.count { |e| e[:type] == :agent_start }, "one run — the follow-up opened a new OUTER turn"
      requests = @server.captured_requests
      assert_equal 3, requests.size
      users_of_complete = requests[1]["messages"].select { |m| m["role"] == "user" }
      assert_equal "start work", users_of_complete.last["content"],
        "the complete tool-less answer's request carried NO follow-up"
      users = requests.last["messages"].select { |m| m["role"] == "user" }
      assert_equal "after everything", users.last["content"], "the follow-up delivered only at full completion"
    end

    # AC1(c): the session JSONL records the steer as a user message at its
    # DELIVERY point — between the tool result and the final assistant.
    def test_steering_recorded_at_its_delivery_point_in_the_session_jsonl
      recorder = Agent::Session::Recorder.new(cwd: @dir, root: File.join(@dir, "root"))
      @server.script([
        {type: :stream, content: "", tool_calls: [{id: "call_1", name: "sleep", arguments: {label: "a"}}]},
        {type: :message, content: "final after steering"},
      ])
      agent, = agent_on_kernel(tools: {"sleep" => SleepTool.new}, recorder:)
      thread = run_in_background(agent, "start work")
      await(@server, "request 1 served — the tool is running") { @server.request_count >= 1 } # I103 (B)
      agent.steer("sort by size")
      join_run(thread)

      entries = Agent::Session.load_entries(recorder.path)
      messages = entries.select { |entry| entry["message"] } # the session header carries no message
      roles = messages.map { |entry| entry.dig("message", "role") }
      assert_equal %w[user assistant tool user assistant], roles,
        "the steer recorded BETWEEN the tool result and the final assistant"
      assert_equal "sort by size", messages[3].dig("message", "content")
    end

    # AC1(d): clear_queues empties BOTH queues atomically; the snapshot
    # readbacks enumerate; push_message is the documented steer alias.
    def test_clear_queues_empties_both_queues_and_snapshots_read_back
      agent, = agent_on_kernel
      agent.push_message("via alias")
      agent.follow_up("later")

      assert_equal ["via alias"], agent.steering_texts, "push_message appends to the STEERING queue (the alias)"
      assert_equal ["later"], agent.follow_up_texts
      assert agent.queued_messages?, "queued_messages? covers both queues"

      agent.clear_queues
      assert_empty agent.steering_texts
      assert_empty agent.follow_up_texts
      refute agent.queued_messages?
    end

    # The kernel-level interrupt (the trap-net sentinel — the non-raw
    # SIGINT path): the in-flight turn cancels through Task#stop and
    # surfaces through the agent_end event. (Backlog C: the EDITOR-side
    # interrupt is escape — the surface's interrupt_work! call, pinned in
    # loop_test; ctrl+c is app.clear. The kernel's trap net keeps the
    # interrupted?-or-stop contract for real signals.)
    def test_kernel_interrupt_cancels_in_flight_turn
      @server.script([{type: :slow_stream, content: "x" * 12}])
      agent, events = agent_on_kernel

      kernel = Core::Loop.new(session: ScriptedSession.new)
      th = Thread.new do
        # the turn is streaming — the captured request is the mid-stream
        # marker (12 chars × 0.1 s pauses ≈ 1.2 s of stream remain)
        await(@server, "the captured request — the turn is mid-stream") { @server.request_count >= 1 } # I103 (B)
        Process.kill("INT", Process.pid)
      end
      kernel.run { agent.run("long stream") }
      th.join

      assert kernel.interrupted?
      types = events.map { |e| e[:type] }
      assert_includes types, :agent_end
      assert events.find { |e| e[:type] == :agent_end }[:interrupted],
        "interrupt must be observable through the agent_end event"
      assert agent.interrupted?
      refute kernel.poller&.thread&.alive?, "no orphan poller after interrupt"
    end

    # ---- the de-bridge pins (I50 — the gate's -n anchors; names EXACT) -----

    # AC3: with :fibers tool concurrency (armed at Loop#initialize), two
    # 0.5 s sleep tools in ONE scripted batch OVERLAP on the reactor: the
    # batch's wall span (first start → last end) is < 0.9 s — the Bridge-era
    # base ran tools sequentially, span ≈ 1.0 s (this pin is the designed
    # RED at base), and both :tool messages land.
    def test_fibers_tool_concurrency_overlaps_two_interleaved_tools
      @server.script(BATCH_SCRIPT.map(&:dup))
      agent, stamped = stamped_agent_on_kernel(tools: {"sleep" => SleepTool.new})
      run_agent(agent, "sleep twice")

      starts = stamped_events(stamped, :tool_execution_start)
      ends = stamped_events(stamped, :tool_execution_end)
      assert_equal 2, starts.size, "both calls started"
      assert_equal 2, ends.size, "both calls ended"
      span = ends.map { |e| e[:_at] }.max - starts.map { |e| e[:_at] }.min
      assert_operator span, :<, 0.9,
        "the two tool executions must OVERLAP on the reactor (sequential span ≈ 1.0 s); got #{span.round(2)}s"
      assert_equal 2, agent.new_messages.count { |m| m.role == :tool }, "two :tool messages land"
    end

    # AC3 (attribution — Grounds §3 probe4 ARM B): each :tool_execution_end
    # pairs its OWN call by tool_call id (distinct ids, one start per id)
    # and its duration is that tool's OWN runtime (0.4–0.75 s) — the
    # Thread.current keying is fiber-local, so interleaved fibers do not
    # cross-attribute.
    def test_tool_event_attribution_under_interleaved_fibers_tools
      @server.script(BATCH_SCRIPT.map(&:dup))
      agent, stamped = stamped_agent_on_kernel(tools: {"sleep" => SleepTool.new})
      run_agent(agent, "sleep twice")

      starts = stamped_events(stamped, :tool_execution_start)
      ends = stamped_events(stamped, :tool_execution_end)
      start_ids = starts.map { |e| e[:tool_call].id }
      assert_equal 2, start_ids.uniq.size, "distinct tool_call ids"
      assert_equal start_ids.sort, ends.map { |e| e[:tool_call].id }.sort,
        "every end pairs a start by tool_call id — no cross-attribution"
      ends.each do |event|
        assert_instance_of Float, event[:duration]
        assert event[:duration].between?(0.4, 0.75),
          "each duration is its OWN tool's 0.5 s runtime, got #{event[:duration].round(2)}s"
      end
    end

    # AC2 (the interrupt gate): an interrupt during a live stream ABORTS the
    # in-flight request (the Async::Cancel lands in the streaming HTTP read
    # — probe3 ARM1; the full scripted stream would run ≈ 1.2 s) and emits NO
    # error terminal: interrupted? true, last_error nil, agent_end carries
    # interrupted: true and no :error key, no message_end with error: true.
    def test_interrupt_mid_stream_aborts_request_no_error_terminal
      @server.script([{type: :slow_stream, content: "x" * 12}])
      agent, events = agent_on_kernel

      wall = nil
      Async do |root|
        turn = root.async do
          t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          begin
            agent.run("long stream")
          ensure
            wall = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0
          end
        end
        root.async do
          await(@server, "the captured request — mid-stream") { @server.request_count >= 1 } # I103 (B)
          turn.stop
        end
        begin
          turn.wait
        rescue Async::Cancel
          nil # run() re-raises the Cancel after the interrupted bookkeeping
        end
      end

      assert_operator wall, :<, 2.0, "the request ABORTED (the full stream runs ≈ 1.2 s); wall=#{wall.round(2)}s"
      assert agent.interrupted?
      assert_nil agent.last_error
      end_event = events.find { |e| e[:type] == :agent_end }
      assert end_event, "the run reached agent_end"
      assert end_event[:interrupted], "the agent_end carries interrupted: true"
      refute end_event.key?(:error), "NO error key on the interrupted agent_end"
      refute events.any? { |e| e[:type] == :message_end && e[:error] == true },
        "no message_end with error: true — the cancelled shape"
    end

    # AC2 (the belt's residue contract — Grounds §6 OQ-3): the interrupt's
    # chat.cancel flag must not outlive the interrupt. At base the Bridge
    # worker's stream consumed the flag at its next chunk boundary (probe3
    # ARM2); de-bridged, the unwind consumes it (the Cancel arm) — the NEXT
    # run on the same chat makes a FRESH request and completes.
    def test_run_after_an_interrupt_makes_a_fresh_request
      @server.script([{type: :slow_stream, content: "x" * 12}])
      agent, = agent_on_kernel

      Async do |root|
        turn = root.async do
          begin
            agent.run("long stream")
          rescue Async::Cancel
            nil # run() re-raises after the interrupted bookkeeping
          end
        end
        root.async do
          await(@server, "the captured request — mid-stream") { @server.request_count >= 1 } # I103 (B)
          turn.stop
        end
        begin
          turn.wait
        rescue Async::Cancel
          nil
        end
      end

      assert agent.interrupted?
      assert_nil agent.last_error

      @server.script([{type: :message, content: "fresh answer"}])
      result = run_agent(agent, "still there")

      assert_equal "fresh answer", result.last.content, "the next run completed"
      assert_equal 2, @server.captured_requests.size,
        "the post-interrupt run made a FRESH request (the cancel flag did not survive)"
      assert_nil agent.last_error
    end

    # AC1 (the probe6 ARM A residual CLOSED — Grounds D2): a kernel-style
    # interrupt ~0.1 s into a two-call 0.5 s sleep batch ABORTS the run —
    # the batch join re-raises instead of waiting out natural completion
    # (waiting would surface the agent_end ≈0.4 s after the cancel).
    def test_cancel_during_tool_batch_aborts_fast
      @server.script(BATCH_SCRIPT.map(&:dup))
      agent, stamped, stamped_gate = stamped_agent_on_kernel(tools: {"sleep" => SleepTool.new})

      cancel_at = nil
      Async do |root|
        turn = root.async do
          begin
            agent.run("sleep twice")
          rescue Async::Cancel
            nil # run() re-raises after the interrupted bookkeeping
          end
        end
        root.async do
          # ~the first tool's start — the interrupt lands inside the 0.5 s
          # sleep batch (the abort-fast property pins the remaining span)
          await(stamped_gate, "the first tool_execution_start stamped") do
            stamped_events(stamped, :tool_execution_start).any?
          end
          cancel_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          turn.stop
        end
        begin
          turn.wait
        rescue Async::Cancel
          nil
        end
      end

      assert agent.interrupted?, "the interrupt surfaced through run()"
      end_event = stamped_events(stamped, :agent_end).last
      refute_nil end_event, "the interrupted agent_end landed"
      assert end_event[:interrupted], "the interrupted flag rides agent_end"
      span = end_event[:_at] - cancel_at
      assert_operator span, :<, 0.2,
        "the batch ABORTED (natural completion is ≈0.4 s after the cancel); span=#{span.round(2)}s"
    end

    # AC1 (the frozen recorded bytes — Grounds D5): the adapter's recorded
    # projection is the recorded empirical hash, nil/0 conventions included,
    # and the tool-result entry rides its own shape. The next wire-bodies
    # baseline hangs off these bytes.
    def test_recorded_message_shape_matches_the_frozen_bytes
      File.write(File.join(@dir, "fixture.txt"), "x")
      @server.script([
        {type: :stream, content: "the frozen reply"},
        {type: :stream, tool_calls: [{id: "call_1", name: "ls", arguments: {path: "."}}]},
        {type: :message, content: "the listing is above"},
      ])
      recorder = Agent::Session::Recorder.new(cwd: @dir, root: File.join(@dir, "root"))
      tools = Tools::Registry.build(selected: %w[ls], cwd: @dir)
      agent, = agent_on_kernel(tools:, recorder:)
      agent.push_message("list them again")
      run_agent(agent, "list the files")

      entries = Agent::Session.load_entries(recorder.path)
      assistants = entries.select { |entry| entry.dig("message", "role") == "assistant" }
      # I77 RE-PIN (AMENDMENT 2026-10-18T19:56Z, escalation-seat ruling): the
      # identity law projects the running model identity on every MODEL-BEARING
      # assistant — this mock chat's pair rides immediately after tool_calls;
      # the model-less/failure/user/tool shapes stay untouched.
      frozen = {"role" => "assistant", "tool_calls" => {}, "provider" => "mock",
                "model" => "tart-test-model", "finish_reason" => "stop",
                "input_tokens" => 10, "output_tokens" => 5, "cache_write_tokens" => 0}
      assert_equal frozen.merge("content" => "the frozen reply"),
        assistants[0]["message"],
        "the recorded assistant hash is the frozen empirical bytes (exact keys, nil/0 conventions)"
      calls_entry = assistants.find { |entry| entry.dig("message", "finish_reason") == "tool_calls" }
      refute_nil calls_entry, "the tool-call turn recorded"
      assert_equal ["call_1"], calls_entry.dig("message", "tool_calls").keys
      assert_equal frozen.merge("content" => "the listing is above"),
        assistants.last["message"]
      tool_entry = entries.find { |entry| entry.dig("message", "role") == "tool" }
      assert_equal "call_1", tool_entry.dig("message", "tool_call_id")
      assert_includes tool_entry.dig("message", "content"), "fixture.txt"
    end

    def agent_on_kernel(session: ScriptedSession.new, tools: empty_tools,
                        on_event: nil, script_enabled: true, **loop_kwargs)
      events = []
      events_mutex = Mutex.new
      sink = lambda do |event|
        events_mutex.synchronize { events << event }
      end
      chat = TestChat.build(@server, tools: tools.values, system_prompt: "test prompt")
      [Agent::Loop.new(chat:, tools:, on_event: on_event || sink, **loop_kwargs), events]
    end

    # Runs the agent on a BACKGROUND-thread reactor (the I48 inbox tests
    # write files mid-run; the run must proceed while the test thread
    # works). A bare Async reactor — Core::Loop's trap net is main-thread-
    # only; the loop machinery needs a reactor fiber, not the kernel.
    def run_in_background(agent, prompt)
      Thread.new do
        Thread.current.report_on_exception = false
        begin
          Async do |root|
            root.async { agent.run(prompt) }.wait
          end
        rescue Async::Cancel
          nil # the stop-file path: run() re-raises after the interrupted agent_end
        end
      end
    end

    # The bounded join (I103 C): the join's own limit is the belt — a wedged
    # run fails the test instead of hanging it.
    def join_run(thread)
      thread.join(15) or flunk "the run never finished"
    end

    # Runs #wake on the kernel (the reactor fiber — the documented
    # contract for run-shaped calls). Returns wake's return value.
    def run_wake(agent)
      result = nil
      kernel = Core::Loop.new(session: ScriptedSession.new)
      kernel.run { result = agent.wake }
      result
    end

    def empty_tools
      {}
    end

    # Runs the agent as the kernel work subtree (the documented usage).
    def run_agent(agent, prompt)
      result = nil
      kernel = Core::Loop.new(session: ScriptedSession.new)
      kernel.run { result = agent.run(prompt) }
      yield if block_given?
      result
    end

    def agent_newly_complete?(agent)
      agent.new_messages.last.role == :assistant
    end

    # The model-switch seam (I27 AC3): the same chat object re-resolves
    # model + provider in place (the Chat's apply_facts rebuilds the wire model
    # chat.rb:609), and the context window re-resolves (the compaction
    # threshold's denominator follows the switched model).
    def test_switch_model_swaps_the_runtime_chat_and_re_resolves_the_window
      chat = TestChat.build(@server, system_prompt: "test prompt")
      agent = Agent::Loop.new(chat:, tools: empty_tools, context_window: 1000)

      assert_equal "tart-test-model", chat.model.id
      assert_equal 1000, agent.context_window

      agent.switch_model("glm-5.3", provider: "openai", context_window: 200_000)

      assert_equal "glm-5.3", chat.model.id, "the runtime chat model swapped in place"
      assert_equal 200_000, agent.context_window, "the window re-resolved for the compaction math"

      # I29 (the I27 residual): a catalog entry that declares NO window —
      # the kwarg is nil and the loop re-resolves from the switched chat's
      # model instead of keeping the stale 200_000. Under the boot path's
      # assume_model_exists the mock lands on Model.default (no
      # context_window) — nil = threshold disabled, pi's `contextWindow ??
      # 0` (agent-session.ts:2965; pi itself has no cached window:
      # setModel swaps the Model object, :2484).
      agent.switch_model("mock-2", provider: "openai")
      assert_equal "mock-2", chat.model.id
      assert_nil agent.context_window, "no stale window after a no-window switch"
      assert_nil chat.model.context_window, "the re-resolve reads the chat's model"

      # I30 (the I29 residual): a known-models-table entry with no declared
      # window resolves the table's window (Settings::MODEL_CONTEXT_WINDOWS
      # — the boot chain's known-models tier) — the compaction denominator
      # refreshes instead of nil-disabling the threshold trigger.
      agent.switch_model("accounts/fireworks/models/glm-5p3-flash", provider: "openai")
      assert_equal "accounts/fireworks/models/glm-5p3-flash", chat.model.id
      assert_equal Settings::MODEL_CONTEXT_WINDOWS.fetch(chat.model.id), agent.context_window,
        "the table window resolved; the footer denominator readback refreshes"

      # The switched chat still talks to the endpoint (the seam does not
      # strand the connection) — a real request round-trips.
      @server.script([{type: :message, content: "switched"}])
      result = nil
      kernel = Core::Loop.new(session: ScriptedSession.new)
      kernel.run { result = agent.run("hi") }
      assert_equal "switched", result.last.content
    end

    # --- I59 zai_max_tokens: the catalog facts reach the wire on every
    # construction path (AC1; the plan's pin (1) and the Face-1/Face-2
    # discrimination) ---

    # P1 — the boot-shaped ctor threading: the placeholder Chat + the
    # ctor's threaded pair (the interactive boot's construction with a
    # catalog entry behind it) land BOTH facts on the wire model, and the
    # request sends the gem's OWN clamp of that model on the same inputs —
    # min(cap, window − est − 4096) — which is > 1 (the one-token Face-2
    # shape is gone from the entry path).
    def test_zai_max_tokens_ctor_threads_the_entry_pair_onto_the_wire
      chat = TestChat.build(@server, system_prompt: "test prompt")
      @server.script([{type: :message, content: "ok"}])
      agent = Agent::Loop.new(chat:, tools: empty_tools,
        context_window: 131_072, max_tokens: 131_072)

      wire = chat.instance_variable_get(:@model)
      assert_equal 131_072, wire.context_window, "the threaded window rides the wire model"
      assert_equal 131_072, wire.max_tokens, "the threaded cap rides the wire model"

      run_agent(agent, "hello")
      body = @server.captured_requests.first
      max = body["max_completion_tokens"]
      # The gem's own arithmetic on the REQUEST's inputs (the instructions
      # ride the body's system message): exact, path-independent.
      expected = Fast::Completions::Protocol.clamp_max_tokens(
        chat.instance_variable_get(:@model), body["messages"].first["content"],
        body["messages"][1..].map { |m| Struct.new(:content).new(m["content"]) }, nil)
      assert_equal expected, max,
        "the sent max IS the gem's own clamp on the same inputs (exact, path-independent)"
      assert_operator max, :>, 1, "the plan's pin (1): min(cap, available) > 1"
    end

    # P2(i) — the no-entry precedence pin (Grounds §4-a/§4-b; the
    # workaround's verified shape, tmp/repro6_workaround.rb): a set
    # CONTEXT_WINDOW still wins over everything — the wire carries
    # 120_000/120_000 (no cap threaded → wire_model's window fallback)
    # and the clamp sends ≤ 120_000 − 4096 (the safety margin holds).
    # I69 move: the staged key is the one the RESOLVED DEFAULT identity
    # reads (tart → TART_CONTEXT_WINDOW; pre-flip the default was pi).
    def test_zai_max_tokens_env_tier_still_wins_no_entry_window_fallback
      chat = TestChat.build(@server, system_prompt: "test prompt")
      @server.script([{type: :message, content: "ok"}])
      saved = ENV["TART_CONTEXT_WINDOW"]
      ENV["TART_CONTEXT_WINDOW"] = "120000"
      begin
        agent = Agent::Loop.new(chat:, tools: empty_tools)

        wire = chat.instance_variable_get(:@model)
        assert_equal 120_000, wire.context_window, "the env tier wins over the catalog tier"
        assert_equal 120_000, wire.max_tokens, "no cap threaded — the window fallback"

        run_agent(agent, "hello")
        max = @server.captured_requests.first["max_completion_tokens"]
        assert_kind_of Integer, max
        assert_operator max, :<=, 120_000 - 4_096, "the clamp subtracts the safety margin"
        assert_operator max, :>=, 1
      ensure
        saved ? ENV["TART_CONTEXT_WINDOW"] = saved : ENV.delete("TART_CONTEXT_WINDOW")
      end
    end

    # P2(ii) — the DECLARED no-entry fallback (Grounds §4-b, the Face-2
    # shape confined to entry-less boots): no entry, no env, no table row
    # — the wire carries 0/0 and the request sends max_tokens 1.
    def test_zai_max_tokens_no_entry_fallback_sends_one
      chat = TestChat.build(@server, system_prompt: "test prompt")
      @server.script([{type: :message, content: "ok"}])
      saved = %w[PI_CONTEXT_WINDOW TART_CONTEXT_WINDOW].to_h { |key| [key, ENV[key]] }
      saved.each_key { |key| ENV.delete(key) }
      begin
        agent = Agent::Loop.new(chat:, tools: empty_tools)

        wire = chat.instance_variable_get(:@model)
        assert_equal 0, wire.context_window, "the no-entry chain lands the 0 placeholder"
        assert_equal 0, wire.max_tokens, "the cap rides the window fallback into 0"

        run_agent(agent, "hello")
        assert_equal 1, @server.captured_requests.first["max_completion_tokens"],
          "the declared no-entry fallback (the Face-2 shape, pinned at the unit seam)"
      ensure
        saved.each { |key, value| value ? ENV[key] = value : ENV.delete(key) }
      end
    end

    # P4 — the Face-1 bar: the switch seam threads the cap (D5/D6), so
    # the clamped send is bounded by it — the ~985K window-fallback 400
    # can never recur.
    def test_zai_max_tokens_switch_model_threads_the_cap_never_the_window_fallback
      chat = TestChat.build(@server, system_prompt: "test prompt")
      agent = Agent::Loop.new(chat:, tools: empty_tools)
      agent.switch_model("glm-5.3", provider: "zai", context_window: 131_072,
        max_tokens: 131_072, compat: zai_compat)

      wire = chat.instance_variable_get(:@model)
      assert_equal 131_072, wire.context_window, "the raw switch window rides (today's shape)"
      assert_equal 131_072, wire.max_tokens, "the switched cap rides — NOT the window fallback"

      @server.script([{type: :message, content: "ok"}])
      run_agent(agent, "hello")
      body = @server.captured_requests.first
      # The zai dialect renames the max key (pin 6): read whichever the
      # wire carries.
      max = body["max_tokens"] || body["max_completion_tokens"]
      assert_operator max, :<=, 131_072, "the 985K face can never recur"
      assert_operator max, :>, 1
      expected = Fast::Completions::Protocol.clamp_max_tokens(
        chat.instance_variable_get(:@model), body["messages"].first["content"],
        body["messages"][1..].map { |m| Struct.new(:content).new(m["content"]) }, nil)
      assert_equal expected, max, "the gem's own clamp on the same inputs"
    end

    # I41 (AC4, the tier readback): the loop's env tier speaks the
    # identity's namespace — the resolved face decides which CONTEXT_WINDOW
    # var the compaction denominator reads (tart → TART_, pi → PI_).
    # I69 move: the pi leg is now an EXPLICIT pi identity — the default
    # resolves tart, and the pin's discrimination is the namespace
    # CONTRAST between the two faces. Direct readback on the private
    # resolver (the mcp_test send precedent); the print path's forwarding
    # is pinned in print_test.
    def test_env_tier_reads_the_identity_namespaced_context_window
      chat = TestChat.build(@server, system_prompt: "test prompt")
      tart_agent = Agent::Loop.new(chat:, tools: empty_tools, identity: "tart")
      pi_agent = Agent::Loop.new(chat:, tools: empty_tools, identity: "pi")
      saved_tart = ENV["TART_CONTEXT_WINDOW"]
      saved_pi = ENV["PI_CONTEXT_WINDOW"]
      begin
        ENV["TART_CONTEXT_WINDOW"] = "4242"
        ENV.delete("PI_CONTEXT_WINDOW")
        assert_equal 4242, tart_agent.send(:resolved_context_window),
          "the tart face reads TART_CONTEXT_WINDOW"
        assert_nil pi_agent.send(:resolved_context_window),
          "the pi face ignores TART_CONTEXT_WINDOW (namespace isolation)"

        ENV["PI_CONTEXT_WINDOW"] = "77"
        assert_equal 77, pi_agent.send(:resolved_context_window), "the pi face reads PI_CONTEXT_WINDOW"
      ensure
        saved_tart ? ENV["TART_CONTEXT_WINDOW"] = saved_tart : ENV.delete("TART_CONTEXT_WINDOW")
        saved_pi ? ENV["PI_CONTEXT_WINDOW"] = saved_pi : ENV.delete("PI_CONTEXT_WINDOW")
      end
    end

    # I41 (spec item 5): the recorder reader — the launcher's session-env
    # readers expose the current session's id + file through it (a /new or
    # resume swap re-points surface.agent; the reader re-resolves at every
    # spawn).
    def test_recorder_reader_exposes_the_session_recorder
      chat = TestChat.build(@server, system_prompt: "test prompt")
      assert_nil Agent::Loop.new(chat:, tools: empty_tools).recorder, "no recorder wired, nil"

      recorder = Agent::Session::Recorder.new(cwd: @dir, root: File.join(@dir, "root"))
      agent = Agent::Loop.new(chat:, tools: empty_tools, recorder:)
      assert_same recorder, agent.recorder
      assert recorder.id, "the SESSION_ID reader's source is present"
      assert recorder.path, "the SESSION_FILE reader's source is present"
    end

    # AC2: threshold compaction after a completed turn — usage (the mock
    # reports 10+5 tokens) over context_window - reserve compacts; the next
    # request carries [summary message, kept tail, queued message] and none
    # of the summarized-away messages.
    def test_threshold_compaction_replaces_history_after_a_completed_turn
      # The mock's usage is fixed (10+5 every response), so the estimate
      # stays over this small threshold after every turn — pi re-checks per
      # turn (agent-session.ts:1884), hence the second summary.
      @server.script([
        {type: :stream, content: "first answer"},
        {type: :message, content: "a summary of the first turn"},
        {type: :stream, content: "second answer"},
        {type: :message, content: "a summary of the second turn"},
      ])
      agent, events = agent_on_kernel(
        compaction: {reserve_tokens: 1, keep_recent_tokens: 1}, context_window: 14
      )
      agent.push_message("second question")
      run_agent(agent, "first question")

      requests = @server.captured_requests
      assert_equal 4, requests.size

      # The summarization one-shot: system prompt + one user message with
      # the serialized conversation; only the summarized turn is in it.
      summary_request = requests[1]
      assert_equal "You are a context summarization assistant",
        summary_request["messages"].first["content"][0, 41]
      conversation = summary_request["messages"].last["content"]
      assert_includes conversation, "[User]: first question"
      refute_includes conversation, "second question"

      # The next request: [summary message, kept tail, queued message].
      payload = requests[2]["messages"].reject { |m| %w[system developer].include?(m["role"]) }
      assert_equal %w[user assistant user], payload.map { |m| m["role"] }
      assert_includes payload[0]["content"], "a summary of the first turn"
      assert_equal "first answer", payload[1]["content"]
      assert_equal "second question", payload[2]["content"]

      assert_includes events.map { |e| e[:type] }, :compaction
      compaction = events.find { |e| e[:type] == :compaction }
      assert_equal :threshold, compaction[:reason]
    end

    # AC3 (I30, the frozen payload): the :compaction event carries exactly
    # reason/tokens_before/summary/entries — entries the kept
    # post-compaction replay entries, chronological, no system/summary
    # message, the same as-loaded shape load_entries reads back (pi's
    # rebuild source, interactive-mode.ts:3698-3705 — buildContextEntries
    # + renderSessionEntries(entries.slice(1))). The summarization call's
    # usage (the mock's fixed 10+5) persists on the compaction entry in
    # pi's Usage shape; estimated_tokens_after does not.
    def test_compaction_event_carries_the_kept_replay_entries
      @server.script([
        {type: :stream, content: "first answer"},
        {type: :error, status: 400, message: "This model's maximum context length is 8 tokens"},
        {type: :message, content: "a summary of the first turn"},
        {type: :stream, content: "recovered"},
      ])
      recorder = Agent::Session::Recorder.new(cwd: @dir, root: File.join(@dir, "root"))
      agent, events = agent_on_kernel(compaction: {keep_recent_tokens: 5}, recorder:)
      agent.push_message("second question")
      run_agent(agent, "first question")

      # Turn 1, the overflowing turn-2 step, the summarization one-shot,
      # the retry.
      assert_equal 4, @server.captured_requests.size

      compaction = events.find { |e| e[:type] == :compaction }
      assert_equal %i[type reason tokens_before summary entries], compaction.keys
      assert_equal :overflow, compaction[:reason]
      assert_includes compaction[:summary], "a summary of the first turn"

      # The kept tail [first answer, second question, the I60 failure
      # entry] — chronological, no summarized-away turn, no summary
      # message, the recorded (as-loaded) entry hashes exactly. The
      # trailing failure entry is the judge-sanctioned E-1 residue: the
      # overflow arm's synthesized failure message leaves the WIRE chat
      # (loop.rb omit_recovery_attempt — pi _omitRecoveryAttempt,
      # agent-session.ts:3039-3043) but the recorder's context projection
      # keeps it: the port has no pi context_edit projection layer, so
      # the kept payload (and the post-compaction rebuild) carry it where
      # pi's projection excludes it (backlog: the projection port).
      entries = compaction[:entries]
      assert_equal %w[assistant user assistant], entries.map { |e| e["message"]["role"] }
      assert_equal ["first answer", "second question", ""], entries.map { |e| e["message"]["content"] }
      assert_equal "error", entries[2]["message"]["finish_reason"]
      recorded = Agent::Session.load_entries(recorder.path)
      assert_equal recorded[2, 3], entries, "the payload IS the recorded kept slice"

      persisted = recorded.find { |e| e["type"] == "compaction" }
      # The gem's chat_completions mapping reports an unexplained cache
      # write as 0 (protocols/chat_completions/chat.rb:191-195) — the
      # reader's value persists as-is.
      assert_equal({"input" => 10, "output" => 5, "cacheWrite" => 0, "totalTokens" => 15},
        persisted["usage"])
      refute persisted.key?("estimatedTokensAfter")
    end

    # AC1 (I29): the zero-usage fallback — the knob strips the usage
    # payload, so the just-completed message's direct usage is 0 and the
    # trigger fires on the estimate over the messages (pi Case 3,
    # agent-session.ts:3058-3083).
    def test_threshold_compaction_fires_on_the_estimate_under_zero_usage
      @server.suppress_usage!
      @server.script([
        {type: :stream, content: "first answer"},
        {type: :message, content: "a summary of the first turn"},
      ])
      agent, events = agent_on_kernel(
        compaction: {reserve_tokens: 1, keep_recent_tokens: 1}, context_window: 9
      )
      run_agent(agent, "first question")

      # Turn + summarization: the second request IS the compaction proof.
      requests = @server.captured_requests
      assert_equal 2, requests.size
      assert_includes requests[1]["messages"].last["content"], "[User]: first question"
      compaction = events.find { |e| e[:type] == :compaction }
      assert_equal :threshold, compaction[:reason]
    end

    # AC2 (I31): the zero-usage estimate covers the WIRE context — the
    # message text AND the registered tool schemas (pi's system.toolsAdded
    # arm, compaction.ts:302-311), counted once. The window sits between
    # the text-only estimate (10) and the tools-inclusive estimate
    # (10 + the ls definition component): without the threading the
    # trigger never fires and the run stops at 1 request.
    def test_zero_usage_threshold_estimate_covers_the_wire_tools
      @server.suppress_usage!
      @server.script([
        {type: :stream, content: "first answer"},
        {type: :message, content: "a summary of the first turn"},
      ])
      tools = Tools::Registry.build(selected: %w[ls], cwd: @dir)
      agent, events = agent_on_kernel(
        tools:, compaction: {reserve_tokens: 1, keep_recent_tokens: 1}, context_window: 50
      )
      run_agent(agent, "first question")

      # Turn + summarization: the second request proves the tools component
      # pushed the estimate over the window.
      assert_equal 2, @server.captured_requests.size
      compaction = events.find { |e| e[:type] == :compaction }
      assert_equal :threshold, compaction[:reason]
      assert_operator compaction[:tokens_before], :>, 49
    end

    # AC3 (I12): compaction_start fires once per started compaction, with
    # the reason, BEFORE the completed-compaction event (pi
    # agent-session.ts:3119 — after prepare, before the summary call).
    def test_compaction_start_precedes_compaction_on_threshold
      @server.script([
        {type: :stream, content: "first answer"},
        {type: :message, content: "a summary of the first turn"},
        {type: :stream, content: "second answer"},
      ])
      agent, events = agent_on_kernel(
        compaction: {reserve_tokens: 1, keep_recent_tokens: 1}, context_window: 14
      )
      run_agent(agent, "first question")

      starts = events.each_index.select { |i| events[i][:type] == :compaction_start }
      dones = events.each_index.select { |i| events[i][:type] == :compaction }
      assert_equal 1, starts.size
      assert_equal 1, dones.size
      assert_operator starts.first, :<, dones.first, "compaction_start before compaction"
      assert_equal :threshold, events[starts.first][:reason]
      assert_equal :threshold, events[dones.first][:reason]
    end

    # The start event marks the ATTEMPT: a failed summarization call never
    # emits the completed-compaction event — pinning the emission point
    # before the summarize call (pi: the status indicator is cleared by
    # compaction_end/error, agent-session.ts:3119's placement).
    def test_compaction_start_without_completion_when_the_summary_call_fails
      @server.script([
        {type: :stream, content: "first answer"},
        {type: :error, status: 500, message: "summary endpoint down"},
        # I64 re-pin: the I62 request-creation retry (gem default
        # max_retries: 1) consumes ONE script entry PER ATTEMPT — without a
        # second :error the retry succeeds and the compaction completes.
        # The retry default itself is NOT touched (ruled at I62).
        {type: :error, status: 500, message: "summary endpoint down"},
        {type: :stream, content: "second answer"},
      ])
      agent, events = agent_on_kernel(
        compaction: {reserve_tokens: 1, keep_recent_tokens: 1}, context_window: 14
      )
      run_agent(agent, "first question")

      starts = events.select { |e| e[:type] == :compaction_start }
      assert_equal 1, starts.size
      assert_equal :threshold, starts.first[:reason]
      assert_empty events.select { |e| e[:type] == :compaction }
      refute agent.last_error, "a failed compaction never stops the run"
    end

    # Nothing to compact (prepare returns nil — the keep-recent tail is the
    # whole history): no start event, no compaction (pi: no compaction_start
    # when prepareCompaction returns falsy, agent-session.ts:3113-3116).
    def test_no_compaction_start_when_nothing_to_compact
      @server.script([
        {type: :stream, content: "first answer"},
        {type: :stream, content: "second answer"},
      ])
      agent, events = agent_on_kernel(
        compaction: {reserve_tokens: 1, keep_recent_tokens: 10_000}, context_window: 14
      )
      agent.push_message("second question")
      run_agent(agent, "first question")

      assert_equal 2, @server.captured_requests.size, "no summarization call"
      assert_empty events.select { |e| e[:type] == :compaction_start }
      assert_empty events.select { |e| e[:type] == :compaction }
    end

    def test_compaction_disabled_performs_no_compaction
      @server.script([
        {type: :stream, content: "first answer"},
        {type: :stream, content: "second answer"},
      ])
      agent, events = agent_on_kernel(
        compaction: {enabled: false, reserve_tokens: 1, keep_recent_tokens: 1}, context_window: 14
      )
      agent.push_message("second question")
      run_agent(agent, "first question")

      assert_equal 2, @server.captured_requests.size, "no summarization call"
      assert_empty events.select { |e| e[:type] == :compaction }
      assert_empty events.select { |e| e[:type] == :compaction_start }
    end

    # AC3: a context-overflow step failure compacts and retries the turn
    # once; the overflowing attempt is not in the summarized or kept
    # history (the gem never appends the failed response).
    def test_overflow_compacts_and_retries_the_turn_once
      @server.script([
        {type: :error, status: 400, message: "This model's maximum context length is 8 tokens"},
        {type: :message, content: "a summary of the prior turns"},
        {type: :stream, content: "recovered"},
      ])
      agent, events = agent_on_kernel_with_seeds
      result = run_agent(agent, "new question")

      assert_equal "recovered", result.last.content
      refute agent.last_error

      starts = events.each_index.select { |i| events[i][:type] == :compaction_start }
      dones = events.each_index.select { |i| events[i][:type] == :compaction }
      assert_equal 1, starts.size
      assert_equal 1, dones.size
      assert_operator starts.first, :<, dones.first
      assert_equal :overflow, events[starts.first][:reason]

      requests = @server.captured_requests
      assert_equal 3, requests.size
      summary_conversation = requests[1]["messages"].last["content"]
      assert_includes summary_conversation, "[User]: old question"
      refute_includes summary_conversation, "new question"
      retry_payload = requests[2]["messages"].reject { |m| %w[system developer].include?(m["role"]) }
      assert_equal %w[user user], retry_payload.map { |m| m["role"] }
      assert_includes retry_payload[0]["content"], "a summary of the prior turns"
      assert_equal "new question", retry_payload[1]["content"]
    end

    # AC3: the overflow-recovery latch — a second consecutive overflow
    # after compaction does not retry again; the error surfaces.
    def test_second_consecutive_overflow_after_compaction_does_not_retry_again
      @server.script([
        {type: :error, status: 400, message: "This model's maximum context length is 8 tokens"},
        {type: :message, content: "a summary of the prior turns"},
        {type: :error, status: 400, message: "This model's maximum context length is 8 tokens"},
      ])
      agent, events = agent_on_kernel_with_seeds
      run_agent(agent, "new question")

      assert_equal 3, @server.captured_requests.size, "no third LLM call for the same turn"
      assert_kind_of Fast::Completions::ContextLengthExceededError, agent.last_error
      error_end = events.find { |e| e[:type] == :agent_end }
      assert error_end[:error], "the second overflow must surface on agent_end"
    end

    # A clean assistant response after an overflow recovery resets the
    # latch (pi agent-session.ts:1168-1171): a later turn's overflow gets
    # its own compact-and-retry.
    def test_overflow_recovery_latch_resets_on_a_clean_response
      @server.script([
        {type: :error, status: 400, message: "This model's maximum context length is 8 tokens"},
        {type: :message, content: "a summary of the prior turns"},
        {type: :stream, content: "recovered"},
        {type: :error, status: 400, message: "This model's maximum context length is 8 tokens"},
        {type: :message, content: "another summary"},
        {type: :stream, content: "recovered again"},
      ])
      agent, _events = agent_on_kernel_with_seeds
      agent.push_message("second question") # drives the second overflow cycle
      run_agent(agent, "new question")

      requests = @server.captured_requests
      assert_equal 6, requests.size
      assert_equal "recovered again", agent.new_messages.last.content
    end

    # -- I45 step-boundary classification (additive): the Bridge terminal is
    # a Failure typed by the payload class; the three worker-error families
    # surface today's classes through the public readbacks (agent_end[:error]
    # + last_error) unchanged.

    def test_worker_http_error_classifies_as_bad_request
      @server.script([{type: :error, status: 400, message: "Extra inputs are not permitted"}])
      agent, events = agent_on_kernel
      run_agent(agent, "hi")

      assert_kind_of Fast::Completions::BadRequestError, agent.last_error
      end_event = events.find { |e| e[:type] == :agent_end }
      assert_kind_of Fast::Completions::BadRequestError, end_event[:error]
    end

    def test_context_length_error_classifies_with_compaction_disabled
      @server.script([{type: :error, status: 400,
                       message: "This model maximum context length is 8 tokens"}])
      agent, events = agent_on_kernel(compaction: {enabled: false})
      run_agent(agent, "hi")

      assert_kind_of Fast::Completions::ContextLengthExceededError, agent.last_error
      end_event = events.find { |e| e[:type] == :agent_end }
      assert_kind_of Fast::Completions::ContextLengthExceededError, end_event[:error]
    end

    def test_dead_endpoint_classifies_as_connection_failed
      chat = Agent::Chat.new(
        client: Fast::Completions::Client.new(base_url: "http://127.0.0.1:1/v1", api_key: "test", timeout: 2),
        model_id: "tart-test-model", provider_key: "openai")
      agent, events = agent_on_kernel_with_chat(chat)
      run_agent(agent, "hi")

      assert_kind_of Fast::Completions::ConnectionError, agent.last_error
      end_event = events.find { |e| e[:type] == :agent_end }
      assert_kind_of Fast::Completions::ConnectionError, end_event[:error]
    end

    # --- I60 error_transcript (the synthesized failure trace, D2) ---------

    # AC1: a pre-stream 400 synthesizes the pi-shaped failure assistant and
    # runs it through the NORMAL machinery — message_start with the FINAL
    # failure message (no stream ever started), message_end, the recorder,
    # the chat history, new_messages; turn_end/agent_end carry it. The
    # recorded bytes are the D1 family, no token keys.
    def test_error_transcript_pre_stream_failure_synthesizes_the_pi_shaped_message
      @server.script([{type: :error, status: 400, message: "The max_tokens parameter is illegal."}])
      recorder = Agent::Session::Recorder.new(cwd: @dir, root: File.join(@dir, "root"))
      agent, events = agent_on_kernel(recorder:)
      run_agent(agent, "hello")

      failure = agent.new_messages.last
      assert_equal :assistant, failure.role
      assert_equal "", failure.content, "pre-stream: no partial ever streamed"
      assert_empty failure.tool_calls
      assert_equal "error", failure.finish_reason
      assert_equal "400: The max_tokens parameter is illegal.", failure.error_message,
        "error_message carries the exception's message"
      assert_nil failure.tokens, "the unreported-usage convention drops every token key"

      assistant_starts = events.select { |e| e[:type] == :message_start &&
                                        e[:message].respond_to?(:role) && e[:message].role == :assistant }
      assert_equal [failure], assistant_starts.map { |e| e[:message] },
        "the pre-stream message_start carries the FINAL failure message (pi :443-448)"
      synthesized_end = events.find { |e| e[:type] == :message_end && e[:message].equal?(failure) }
      refute synthesized_end[:error], "the synthesized message_end rides the normal arm"
      assert_equal failure, events.find { |e| e[:type] == :turn_end }[:message]
      agent_end = events.find { |e| e[:type] == :agent_end }
      assert_includes agent_end[:messages], failure
      assert agent_end[:error]

      # The recorded bytes: the D1 family, exactly, no token keys.
      entries = File.readlines(recorder.path).map { |line| JSON.parse(line) }
      assert_equal({"role" => "assistant", "content" => "", "tool_calls" => {},
                    "finish_reason" => "error",
                    "error_message" => "400: The max_tokens parameter is illegal."},
        entries.last.dig("message"), "the session file's failure entry is the frozen byte family")

      # The chat history mirrors pi (the in-session retry's context) and the
      # seed is WIRE-NEUTRAL (the gem's empty-assistant skip, Grounds §4):
      # the next turn's request carries no assistant message.
      @server.script([{type: :message, content: "recovered"}])
      run_agent(agent, "again")
      wire = @server.captured_requests.last["messages"].reject { |m| %w[system developer].include?(m["role"]) }
      assert_equal %w[user user], wire.map { |m| m["role"] }
    end

    # I119 AC3/AC4: a key failure resolved at boot rides THIS failure trace —
    # the named error is @last_error, the synthesized failure assistant
    # carries pi's exact message with finish_reason "error", and the keyless
    # client never reaches the wire. The interactive surface renders whatever
    # the loop emits (the I60 D3 pins), so the loop-level pin is the proof.
    def test_env_template_unresolvable_key_rides_the_failure_trace
      error = assert_raises(ConfigValue::UnresolvedError) do
        ConfigValue.resolve!("$FIREWORKS_API_KEY$ZAI_KEY", 'API key for provider "mock"', env: {})
      end
      keyless = Agent::Chat.new(client: Fast::Completions::Client.new(base_url: @server.url, api_key: nil, timeout: 10),
        model_id: "tart-test-model", provider_key: "mock", request_error: error)
      keyless.with_instructions("test prompt")
      agent, events = agent_on_kernel_with_chat(keyless)
      run_agent(agent, "hello")

      failure = agent.new_messages.last
      assert_equal "error", failure.finish_reason
      assert_equal 'Failed to resolve API key for provider "mock" from environment variables: FIREWORKS_API_KEY, ZAI_KEY',
        failure.error_message
      assert_same error, agent.last_error
      assert events.find { |e| e[:type] == :agent_end }[:error], "agent_end carries the error (the I60 arm)"
      assert_equal 0, @server.request_count, "nothing reached the wire"

      # The compaction summary chat inherits the same failure (shared client):
      # its first request raises the same named error before any wire I/O.
      summary = keyless.summary_chat(instructions: "summarize")
      summary.add_message(Agent::Message.user("the tail"))
      raised = assert_raises(ConfigValue::UnresolvedError) { Sync { summary.step } }
      assert_same error, raised
      assert_equal 0, @server.request_count, "the summary request never reached the wire either"
    end

    # I119 -> I120 RE-SEAT (comment only; the asserts hold byte-identically):
    # the loop-level switch seam's client: kwarg is NIL here — the frozen
    # nil-means-keep contract (every injected-client test, the same-provider
    # switch). The ENDPOINT-follows-switch fix lives one seam up: the
    # surface's cross-provider gate threads the registry's client (the
    # provider_swap pins below); at this seat a nil client keeps the boot
    # endpoint and resolved key riding the wire.
    def test_env_template_switch_keeps_the_boot_endpoint_and_resolved_key_held
      @server.script([{type: :message, content: "boot key"}])
      boot = Agent::Chat.new(client: Fast::Completions::Client.new(base_url: @server.url,
        api_key: "boot-resolved-key", timeout: 10), model_id: "tart-test-model", provider_key: "mock")
      boot.with_instructions("test prompt")
      agent, = agent_on_kernel_with_chat(boot)
      agent.switch_model("glm-5.3", provider: "zai", model_reasoning: false)
      run_agent(agent, "hello")

      log = @server.captured_request_logs.first
      assert_equal "Bearer boot-resolved-key", log.fetch(:headers)["authorization"],
        "the boot provider's RESOLVED key keeps riding the wire after the switch (held, not changed)"
      assert_equal "glm-5.3", log.fetch(:body)["model"], "the switch swapped the wire model only"
    end

    # I120 provider-swap — the loop seam: a switch threading client: swaps
    # the chat's client + endpoint facts (the registry's per-provider client)
    # and CLEARS any carried request_error; the wire model swaps with it.
    def test_provider_swap_switch_model_threads_the_client_and_clears_the_request_error
      error = ConfigValue::UnresolvedError.new("boot carried")
      @server.script([{type: :message, content: "swapped"}])
      boot = Agent::Chat.new(client: Fast::Completions::Client.new(base_url: @server.url,
        api_key: "boot-key", timeout: 10), model_id: "a-1", provider_key: "alpha", request_error: error)
      boot.with_instructions("test prompt")
      agent, = agent_on_kernel_with_chat(boot)

      swapped_client = Fast::Completions::Client.new(base_url: @server.url, api_key: "beta-key", timeout: 10)
      agent.switch_model("b-1", provider: "beta", model_reasoning: false,
        client: swapped_client, endpoint: {provider: "beta", api_key: "beta-key", api_base: @server.url})
      assert_same swapped_client, boot.client, "the swap seam replaced the client"
      assert_equal "beta", boot.endpoint.fetch(:provider), "the endpoint facts swapped"
      run_agent(agent, "hello")

      assert_nil boot.instance_variable_get(:@request_error), "the boot-carried error was cleared"
      log = @server.captured_request_logs.first
      assert_equal "Bearer beta-key", log.fetch(:headers)["authorization"], "the SWAPPED key rides the wire"
      assert_equal "b-1", log.fetch(:body)["model"], "the wire model swapped"
    end

    # I120 provider-swap — the two-server routing proof (the AC1 hermetic
    # shape): boot on A, switch to B with the registry's client, the next
    # request lands on B carrying B's key and A sees NOTHING.
    def test_provider_swap_cross_provider_switch_reroutes_the_wire_to_the_target_provider
      server_b = MockLLMServer.new.start
      server_b.script([{type: :message, content: "from b"}])
      begin
        @server.script([{type: :message, content: "from a"}])
        boot = Agent::Chat.new(client: Fast::Completions::Client.new(base_url: @server.url,
          api_key: "alpha-key", timeout: 10), model_id: "a-1", provider_key: "alpha")
        boot.with_instructions("test prompt")
        agent, = agent_on_kernel_with_chat(boot)
        run_agent(agent, "hello")
        assert_equal 1, @server.request_count, "the boot request hit A"

        beta_client = Fast::Completions::Client.new(base_url: server_b.url, api_key: "beta-key", timeout: 10)
        agent.switch_model("b-1", provider: "beta", model_reasoning: false,
          client: beta_client, endpoint: {provider: "beta", api_key: "beta-key", api_base: server_b.url})
        run_agent(agent, "and again")
        assert_equal 1, @server.request_count, "A saw NOTHING after the switch"
        assert_equal 1, server_b.request_count, "the next request landed on B"
        log = server_b.captured_request_logs.first
        assert_equal "Bearer beta-key", log.fetch(:headers)["authorization"], "carrying B's key"
      ensure
        server_b.stop
      end
    end

    # I120 provider-swap — the LIVE pair reader (the subagents Manager's
    # inherited arm + the surface's same/cross discriminator read this).
    def test_provider_swap_current_model_pair_reads_the_live_pair
      chat = TestChat.build(@server, system_prompt: "test prompt")
      agent, = agent_on_kernel_with_chat(chat)
      assert_equal [chat.provider_key, chat.model_id, "medium"], agent.current_model_pair

      agent.switch_model("mock-2", provider: "mock", model_reasoning: true, thinking_level_map: nil)
      agent.set_thinking_level("high")
      assert_equal ["mock", "mock-2", "high"], agent.current_model_pair, "the pair follows the switch"
    end

    # I120 provider-swap — compaction follows the swap (AC6): the summary
    # chat built AFTER a cross-provider swap inherits the CURRENT client —
    # its request lands on the target provider with the target's key (and
    # a boot-carried request_error dies with the swap).
    def test_provider_swap_summary_chat_uses_the_swapped_client
      error = ConfigValue::UnresolvedError.new("boot carried")
      @server.script([{type: :message, content: "ok"}])
      boot = Agent::Chat.new(client: Fast::Completions::Client.new(base_url: @server.url,
        api_key: "boot-key", timeout: 10), model_id: "a-1", provider_key: "alpha", request_error: error)
      boot.with_instructions("test prompt")
      agent, = agent_on_kernel_with_chat(boot)

      swapped_client = Fast::Completions::Client.new(base_url: @server.url, api_key: "beta-key", timeout: 10)
      agent.switch_model("b-1", provider: "beta", model_reasoning: false,
        client: swapped_client, endpoint: {provider: "beta", api_key: "beta-key", api_base: @server.url})

      summary = boot.summary_chat(instructions: "summarize")
      assert_same swapped_client, summary.client, "the summary chat inherits the CURRENT client"
      summary.add_message(Agent::Message.user("the tail"))
      Sync { summary.step }
      log = @server.captured_request_logs.first
      assert_equal "Bearer beta-key", log.fetch(:headers)["authorization"],
        "the compaction request carried the SWAPPED provider's key"
    end

    # AC1: a mid-stream failure accumulates the step's streamed chunks (the
    # same chunks the block receives) into the synthesis, and keeps its
    # existing message_start — never a second one (pi :459-468).
    def test_error_transcript_mid_stream_partial_accumulates_into_the_synthesis
      chat = TestChat.build(@server, system_prompt: "test prompt")
      chat.extend(Module.new do
        define_method(:step) do |&step_block|
          step_block.call(Agent::Chat::Chunk.new(nil, Agent::Thinking.new(text: "pondering")))
          step_block.call(Agent::Chat::Chunk.new("partial answer ", nil))
          raise StandardError, "mid-stream explosion"
        end
      end)
      agent, events = agent_on_kernel_with_chat(chat)
      run_agent(agent, "hello")

      failure = agent.new_messages.last
      assert_equal "partial answer ", failure.content, "the streamed partial accumulated"
      assert_equal "pondering", failure.thinking.text, "the thinking delta accumulated"
      assert_equal "reasoning_content", failure.thinking.signature
      assert_equal "mid-stream explosion", failure.error_message
      assert_equal 1, events.count { |e| e[:type] == :message_start &&
                                       !(e[:message].respond_to?(:role) && e[:message].role == :user) },
        "the mid-stream failure keeps its existing message_start — NO second one"
      synthesized = events.find { |e| e[:type] == :message_end && e[:message].equal?(failure) }
      refute_nil synthesized
      refute synthesized[:error]
    end

    # AC1: the cancel ladder synthesizes NOTHING — Async::Cancel re-raises
    # (the interrupt arm, OQ-2's declared divergence records nothing) and
    # CancelledError returns nil (no @last_error, no message events).
    def test_error_transcript_cancel_ladder_synthesizes_nothing
      cancelled = TestChat.build(@server, system_prompt: "test prompt")
      cancelled.extend(Module.new do
        define_method(:step) do |&step_block|
          raise Fast::Completions::CancelledError, "cancelled"
        end
      end)
      agent, events = agent_on_kernel_with_chat(cancelled)
      result = run_agent(agent, "hello")

      assert_equal %i[user], agent.new_messages.map(&:role), "no failure message on the cancelled shape"
      assert_nil agent.last_error
      assert_equal %i[user], result.map(&:role), "the nil message breaks the loop (the user turn rides)"
      refute events.any? { |e| %i[message_start message_end].include?(e[:type]) &&
                                e[:message].respond_to?(:role) && e[:message].role == :assistant }

      # The Async::Cancel arm: the interrupt's trace stays empty (the D3
      # conversion re-raises; run()'s rescue owns the bookkeeping).
      @server.script([{type: :slow_stream, content: "x" * 12}])
      interruptee, interrupt_events = agent_on_kernel
      Async do |root|
        turn = root.async do
          begin
            interruptee.run("long stream")
          rescue Async::Cancel
            nil # run() re-raises after the interrupted bookkeeping
          end
        end
        root.async do
          await(@server, "the captured request — mid-stream") { @server.request_count >= 1 } # I103 (B)
          turn.stop
        end
        begin
          turn.wait
        rescue Async::Cancel
          nil
        end
      end
      assert interruptee.interrupted?
      assert_equal %i[user], interruptee.new_messages.map(&:role), "the interrupt synthesizes nothing"
      refute interrupt_events.any? { |e| e[:type] == :message_end &&
                                         e[:message].respond_to?(:role) && e[:message].role == :assistant }
    end

    # AC1: a synthesis during the overflow arm does NOT reset the recovery
    # latch (pi's reset is clean-response-only, agent-session.ts:1168-1171):
    # both overflows synthesize, the second still surfaces, and the retry
    # wire stays neutral (the empty-assistant skip — the seeded failure
    # message rides no request).
    def test_error_transcript_overflow_synthesis_does_not_reset_the_recovery_latch
      @server.script([
        {type: :error, status: 400, message: "This model's maximum context length is 8 tokens"},
        {type: :message, content: "a summary of the prior turns"},
        {type: :error, status: 400, message: "This model's maximum context length is 8 tokens"},
      ])
      agent, _events = agent_on_kernel_with_seeds
      run_agent(agent, "new question")

      requests = @server.captured_requests
      assert_equal 3, requests.size, "no third LLM call — the latch survived BOTH syntheses"
      retry_payload = requests[2]["messages"].reject { |m| %w[system developer].include?(m["role"]) }
      assert_equal %w[user user], retry_payload.map { |m| m["role"] },
        "the synthesized failure message is wire-neutral on the retry (Grounds §4)"
      assert_equal %i[user assistant assistant], agent.new_messages.map(&:role),
        "each overflow failure synthesized its trace; the latch still surfaced the second"
      assert_kind_of Fast::Completions::ContextLengthExceededError, agent.last_error
    end

    # AC1: the with-assistant-message arm (a batch executor raised AFTER the
    # assistant recorded) is byte-identical: message_end error: true on the
    # existing message, NO synthesis, no double record.
    def test_error_transcript_with_message_arm_emits_error_true_byte_identically
      chat = TestChat.build(@server, system_prompt: "test prompt")
      chat.extend(Module.new do
        define_method(:step) do
          assistant = Agent::Message.new(role: :assistant, content: nil,
            tool_calls: {"call_1" => Agent::ToolCall.new(id: "call_1", name: "sleep", arguments: {})},
            finish_reason: :tool_use)
          @messages << assistant
          @after_message_hooks.each { |hook| hook.call(assistant) }
          raise StandardError, "the batch executor exploded"
        end
      end)
      agent, events = agent_on_kernel_with_chat(chat)
      run_agent(agent, "go")

      assert_equal %i[user assistant], agent.new_messages.map(&:role),
        "the batch assistant recorded once through the normal :step arm — no synthesized duplicate"
      ends = events.select { |e| e[:type] == :message_end && e[:message].role == :assistant }
      assert_equal 2, ends.size
      refute ends[0][:error], "the normal :step arm's message_end"
      assert ends[1][:error], "the frozen with-message arm emits error: true"
      refute events.any? { |e| e[:type] == :message_start && e[:message].respond_to?(:role) &&
                                e[:message].role == :assistant }, "no synthesized message_start"
    end

    # --- I47 seam pins (the hooks-semantics gate drives the same surface) ---

    # The nextTurn drain: the pending queue injects AFTER the user message
    # — wire order [user, custom-as-user], the :message_start/:message_end
    # events carry the Hooks::CustomMessage, and the session records the
    # custom_message entry between them (pi _handleUserPrompt :2086-2095 +
    # messages.ts:161-170).
    def test_next_turn_drain_injects_after_the_user_message
      recorder_root = File.join(@dir, "agent")
      recorder = Agent::Session::Recorder.new(cwd: @dir, root: recorder_root)
      # The production shape: Hooks HOLDS the surface sink (the loop's emit
      # routes through the seam, which forwards to the base sink).
      events = []
      events_mutex = Mutex.new
      sink = ->(event) { events_mutex.synchronize { events << event } }
      hooks = Hooks.new(on_event: sink)
      hooks.send_next_turn(custom_type: "memory-recall", content: "RECALL-TEXT", display: true)
      @server.script([{type: :message, content: "ok"}])

      agent = Agent::Loop.new(chat: TestChat.build(@server, system_prompt: "test prompt"), tools: empty_tools,
        hooks:, recorder:)
      result = run_agent(agent, "hi")

      request = @server.captured_requests.last
      assert_equal %w[user user], request["messages"].map { |m| m["role"] }.last(2),
        "the recall rides the wire as a user-role message after the prompt"
      assert_includes request["messages"].last["content"], "RECALL-TEXT"
      assert_equal %i[user user assistant], result.map(&:role)

      custom_events = events.select { |event| event[:message].respond_to?(:role) && event[:message].role == :custom }
      assert_equal %i[message_start message_end], custom_events.map { |event| event[:type] }.uniq
      custom = custom_events.first[:message]
      assert_equal :custom, custom.role
      assert_equal "memory-recall", custom.custom_type
      assert_equal "RECALL-TEXT", custom.content
      assert_equal true, custom.display

      entries = File.readlines(recorder.path).map { |line| JSON.parse(line) }
      assert_equal ["session", "user", "custom_message", "assistant"],
        entries.map { |entry| entry["type"] == "message" ? entry.dig("message", "role") : entry["type"] }
      assert_equal({"type" => "custom_message", "customType" => "memory-recall", "content" => "RECALL-TEXT",
                    "display" => true}, entries[2].slice("type", "customType", "content", "display"))
    end

    # The terminate consult: a batch whose every tool call was a
    # terminate-marked block stops the INNER loop — one request total (pi
    # shouldTerminateToolBatch, agent-loop.ts:690-691).
    def test_all_terminate_batch_breaks_the_inner_loop
      File.write(File.join(@dir, "fixture.txt"), "x")
      hooks = Hooks.new
      hooks.on_tool_call { |_event, _ctx| {block: true, reason: "t", terminate: true} }
      @server.script([
        {type: :stream, content: "working", tool_calls: [
          {id: "call_1", name: "ls", arguments: {path: "."}},
          {id: "call_2", name: "read", arguments: {path: "fixture.txt"}}
        ]},
        {type: :message, content: "unreachable"},
      ])

      tools = Tools::Registry.build(selected: %w[ls read], cwd: @dir, hooks: hooks)
      agent, = agent_on_kernel(tools:, hooks:)
      result = run_agent(agent, "go")

      assert_equal 1, @server.captured_requests.size, "the terminated batch never reaches a second request"
      assert_equal %i[user assistant tool tool], result.map(&:role),
        "one blocked tool result per call, then the inner loop breaks"
      assert_equal "t", result.last.content, "the blocked result is the plain reason string"
    end

    # A partial terminate (some call unblocked) keeps the loop running —
    # the model answers on the next step.
    def test_partial_terminate_batch_continues_the_loop
      File.write(File.join(@dir, "fixture.txt"), "x")
      hooks = Hooks.new
      hooks.on_tool_call do |event, _ctx|
        {block: true, reason: "t", terminate: true} if event["tool_call_id"] == "call_1"
      end
      @server.script([
        {type: :stream, content: "working", tool_calls: [
          {id: "call_1", name: "ls", arguments: {path: "."}},
          {id: "call_2", name: "read", arguments: {path: "fixture.txt"}}
        ]},
        {type: :message, content: "the reply after the batch"},
      ])

      tools = Tools::Registry.build(selected: %w[ls read], cwd: @dir, hooks: hooks)
      agent, = agent_on_kernel(tools:, hooks:)
      result = run_agent(agent, "go")

      assert_equal 2, @server.captured_requests.size, "the loop continues after a non-all-terminate batch"
      assert_equal "the reply after the batch", result.last.content
    end

    # hooks: nil = today's path, byte-identical: events flow through
    # on_event and no pending queue drains.
    def test_hooks_nil_keeps_the_on_event_path
      @server.script([{type: :message, content: "ok"}])
      agent, events = agent_on_kernel
      result = run_agent(agent, "hi")

      assert_equal "ok", result.last.content
      assert events.any? { |event| event[:type] == :agent_start }, "the direct sink still receives events"
      assert_nil agent.instance_variable_get(:@hooks), "no hooks object is constructed"
    end

    # --- I48 steering-inbox pins (the async child's file inbox, §5.1) ---

    # A steer request file written mid-stream is consumed at the turn
    # boundary: the message joins the queue (the child's next request
    # carries it as a user message), the consumption log names the
    # requestId, and the file is unlinked (at-least-once).
    def test_steer_inbox_file_is_consumed_at_the_turn_boundary
      inbox = File.join(@dir, "control", "steer-requests")
      FileUtils.mkdir_p(inbox)
      @server.script([
        {type: :slow_stream, content: "x" * 12, chunk_every: 0.1},
        {type: :message, content: "steered reply"},
      ])
      agent, = agent_on_kernel(steer_inbox: inbox)
      thread = run_in_background(agent, "start the work")

      # Mid-stream: the request file lands while the turn runs — the
      # captured request is the marker (12 chars × 0.1 s pauses of stream
      # remain, ≥3× the write+consume action).
      await(@server, "the captured request — the turn is mid-stream") { @server.request_count >= 1 } # I103 (B)
      request_id = "req-#{object_id}"
      File.write(File.join(inbox, "0001700000000000-#{request_id}.json"),
                 JSON.generate({"type" => "steer", "id" => request_id, "ts" => 1_700_000_000_000,
                                "message" => "STEER-INBOX-MARKER", "mode" => "steer", "source" => "tool"}))
      join_run(thread)
      request = @server.captured_requests.last
      users = request["messages"].select { |m| m["role"] == "user" }
      assert users.any? { |m| m["content"].to_s.include?("STEER-INBOX-MARKER") },
             "the steer rides the child's next request as a user message"
      log = File.join(File.dirname(inbox), "steer-log.jsonl")
      entries = File.readlines(log).map { |line| JSON.parse(line) }
      entry = entries.find { |e| e["requestId"] == request_id }
      refute_nil entry, "the consumption log correlates by requestId"
      assert entry["consumedAt"].is_a?(Integer)
      assert_empty Dir.glob(File.join(inbox, "*.json")), "the consumed file is unlinked"
    end

    # A stop request file interrupts the run exactly like a kernel
    # interrupt: Async::Cancel through run() → the interrupted agent_end,
    # the child exits non-zero with the abort message (print's error_exit).
    def test_stop_file_interrupts_the_run_at_the_boundary
      stop_dir = File.join(@dir, "control", "stop-requests")
      FileUtils.mkdir_p(stop_dir)
      @server.script([{type: :slow_stream, content: "x" * 12, chunk_every: 0.1}])
      agent, events = agent_on_kernel(steer_inbox: File.join(@dir, "control", "steer-requests"))
      thread = run_in_background(agent, "long stream")

      # mid-stream (the captured request is the marker)
      await(@server, "the captured request — the turn is mid-stream") { @server.request_count >= 1 } # I103 (B)
      File.write(File.join(stop_dir, "0001700000000000-stop.json"),
                 JSON.generate({"type" => "stop", "ts" => 1_700_000_000_000}))
      join_run(thread)
      assert agent.interrupted?, "the stop file interrupted the run"
      agent_end = events.find { |event| event[:type] == :agent_end }
      assert agent_end[:interrupted], "the interrupted flag rides agent_end"
      assert_empty Dir.glob(File.join(stop_dir, "*.json")), "the consumed stop file is unlinked"
    end

    # A file that fails JSON parse is unlinked and skipped (poison-pill
    # safety) — a valid steer beside it still delivers.
    def test_poison_inbox_file_is_skipped
      inbox = File.join(@dir, "control", "steer-requests")
      FileUtils.mkdir_p(inbox)
      @server.script([
        {type: :slow_stream, content: "x" * 12, chunk_every: 0.1},
        {type: :message, content: "steered reply"},
      ])
      agent, = agent_on_kernel(steer_inbox: inbox)
      thread = run_in_background(agent, "start the work")

      # mid-stream (the captured request is the marker)
      await(@server, "the captured request — the turn is mid-stream") { @server.request_count >= 1 } # I103 (B)
      File.write(File.join(inbox, "0001700000000001-garbage.json"), "{not json")
      File.write(File.join(inbox, "0001700000000002-ok.json"),
                 JSON.generate({"type" => "steer", "id" => "req-ok", "ts" => 1_700_000_000_002,
                                "message" => "POISON-NEIGHBOR-MARKER", "mode" => "steer"}))
      join_run(thread)
      request = @server.captured_requests.last
      assert request["messages"].any? { |m| m["role"] == "user" && m["content"].to_s.include?("POISON-NEIGHBOR-MARKER") }
      assert_empty Dir.glob(File.join(inbox, "*.json")), "the poison file is unlinked too"
    end

    # --- I48 wake pins (§5.3 — pi triggerTurn on the port's seams) ---

    # The wake drains the hooks' pending queue AS the run's opening
    # messages: wire [custom-as-user] first (the §I47 drain path), the
    # CustomMessage events, and the session custom_message entry.
    def test_wake_drains_the_pending_notification_as_the_opening_turn
      recorder_root = File.join(@dir, "agent")
      recorder = Agent::Session::Recorder.new(cwd: @dir, root: recorder_root)
      events = []
      events_mutex = Mutex.new
      sink = ->(event) { events_mutex.synchronize { events << event } }
      hooks = Hooks.new(on_event: sink)
      hooks.send_next_turn(custom_type: "subagent-notify", content: "Background task completed: **worker**", display: false)
      @server.script([{type: :message, content: "post-notify reply"}])

      agent = Agent::Loop.new(chat: TestChat.build(@server, system_prompt: "test prompt"), tools: {},
                              hooks:, recorder:)
      refute agent.running?
      assert run_wake(agent), "the wake ran a turn"

      request = @server.captured_requests.last
      non_system = request["messages"].reject { |m| %w[system developer].include?(m["role"]) }
      assert_equal %w[user], non_system.map { |m| m["role"] }
      assert_includes non_system.first["content"], "Background task completed: **worker**"

      custom_events = events.select { |event| event[:message].respond_to?(:role) && event[:message].role == :custom }
      assert_equal %i[message_start message_end], custom_events.map { |event| event[:type] }.uniq
      entries = File.readlines(recorder.path).map { |line| JSON.parse(line) }
      assert_equal ["session", "custom_message", "message"], entries.map { |entry| entry["type"] }
      assert_equal "subagent-notify", entries[1]["customType"]
      assert_equal "post-notify reply", agent.new_messages.last.content
    end

    # Empty queue + empty steering → NO model call, nothing recorded.
    def test_wake_with_nothing_pending_makes_no_request
      hooks = Hooks.new
      agent = Agent::Loop.new(chat: TestChat.build(@server), tools: {}, hooks:)
      assert_equal false, run_wake(agent), "the empty wake is a no-op"
      assert_empty @server.captured_requests, "no model call"
    end

    # A wake landing mid-run no-ops (race-safe: one Loop one fiber).
    def test_wake_noops_while_a_run_is_in_flight
      @server.script([{type: :slow_stream, content: "x" * 12, chunk_every: 0.1}])
      agent, = agent_on_kernel
      thread = run_in_background(agent, "long stream")
      # I103 (B): the request arrival IS the in-flight marker (Agent::Loop
      # carries no seam) — a mid-stream slow-stream request can only belong
      # to the run.
      await(@server, "the run is in flight — the request is being served") { @server.request_count >= 1 }
      assert agent.running?, "the run is in flight"

      result = nil
      kernel = Core::Loop.new(session: ScriptedSession.new)
      kernel.run { result = agent.wake }
      assert_equal false, result, "the mid-run wake is a no-op"
      join_run(thread)
    end

    # --- I124: the run-end drain (defect A) — a notification queued while
    # a run is in flight (model call / tool call / post-run compaction)
    # opens the next outer round THE MOMENT the run ends, through the
    # §I47 path, with no human message and no re-kick machinery. ---

    # The busy shape 1 — a MODEL call in flight: the slow stream holds the
    # final turn open while the notify lands; the exit check's peek keeps
    # the run alive and the queue opens ONE further round as its opening.
    def test_next_turn_queued_during_a_model_call_opens_the_run_end_round
      agent, hooks, events, recorder = notify_run_harness
      @server.script([
        {type: :slow_stream, content: "x" * 12, chunk_every: 0.1},
        {type: :message, content: "post-notify reply"},
      ])
      thread = run_in_background(agent, "start the work")

      # I103 (B): the request arrival IS the in-flight marker.
      await(@server, "the model call is in flight") { @server.request_count >= 1 }
      assert agent.running?, "the model call is in flight when the notify lands"
      queue_notify(hooks)
      join_run(thread)

      requests = @server.captured_requests
      assert_equal 2, requests.size, "exactly ONE further request: the notify round"
      non_system = requests.last["messages"].reject { |m| %w[system developer].include?(m["role"]) }
      assert_equal %w[user assistant user], non_system.map { |m| m["role"] }
      assert_equal "x" * 12, non_system[1]["content"], "the run's final answer landed first"
      assert_includes non_system.last["content"], NOTIFY_BODY,
        "the notify rides the round as the trailing user message, AFTER the answer"

      assert_notify_delivery(agent:, events:, recorder:, hooks:, final: "post-notify reply")
    end

    # The busy shape 2 — a TOOL call in flight (a real bash-shaped tool):
    # the notify lands while the bash sleep runs; the round opens after
    # the tool round completed.
    def test_next_turn_queued_during_a_tool_call_opens_the_run_end_round
      agent, hooks, events, recorder = notify_run_harness(tools: Tools::Registry.build(selected: %w[bash], cwd: @dir))
      @server.script([
        {type: :stream, content: "checking", tool_calls: [{id: "call_1", name: "bash", arguments: {command: "sleep 0.5"}}]},
        {type: :message, content: "the tool round's answer"},
        {type: :message, content: "post-notify reply"},
      ])
      thread = run_in_background(agent, "run the command")

      await(@server, "request 1 served — the bash tool call is running") { @server.request_count >= 1 }
      assert agent.running?, "the tool call is in flight when the notify lands"
      queue_notify(hooks)
      join_run(thread)

      requests = @server.captured_requests
      assert_equal 3, requests.size, "the tool round, its answer, then ONE notify round"
      non_system = requests.last["messages"].reject { |m| %w[system developer].include?(m["role"]) }
      assert_equal %w[user assistant tool assistant user], non_system.map { |m| m["role"] }
      assert_equal "the tool round's answer", non_system[3]["content"], "the run's final answer landed first"
      assert_includes non_system.last["content"], NOTIFY_BODY,
        "the notify rides the round as the trailing user message, AFTER the answer"

      assert_notify_delivery(agent:, events:, recorder:, hooks:, final: "post-notify reply")
    end

    # The busy shape 3 — the SCHEDULED post-run compaction: the notify
    # lands while the summarization request is in flight; the round opens
    # AFTER the compaction and rides the COMPACTED history (the summary
    # message leads its request).
    def test_next_turn_queued_during_the_post_run_compaction_opens_the_run_end_round
      agent, hooks, events, recorder = notify_run_harness(
        compaction: {keep_recent_tokens: 1},
        seed_messages: [Agent::Message.user("old question"),
                        Agent::Message.new(role: :assistant, content: "old answer")]
      )
      agent.request_manual_compaction
      @server.script([
        {type: :stream, content: "the turn's answer"},
        {type: :slow_stream, content: "the compacted summary", chunk_every: 0.1},
        {type: :message, content: "post-notify reply"},
      ])
      thread = run_in_background(agent, "start the work")

      # Request 2 IS the summarization one-shot (the run is strictly
      # causal: turn, then compaction). Its slow stream holds the
      # compaction open for the notify.
      await(@server, "the summarization request is in flight") { @server.request_count >= 2 }
      assert agent.running?, "the summarization is in flight when the notify lands"
      queue_notify(hooks)
      join_run(thread)

      assert events.any? { |e| e[:type] == :compaction }, "a :compaction event was observed"
      requests = @server.captured_requests
      assert_equal 3, requests.size, "the turn, the summarization, then ONE notify round"
      non_system = requests.last["messages"].reject { |m| %w[system developer].include?(m["role"]) }
      assert_includes non_system.first["content"], "the compacted summary",
        "the notify round rides the COMPACTED history"
      assert_includes non_system.last["content"], NOTIFY_BODY,
        "the notify rides the round as the trailing user message"

      assert_notify_delivery(agent:, events:, recorder:, hooks:, final: "post-notify reply")
    end

    # FIFO + exactly-once: two notifies queued mid-run open ONE round in
    # arrival order; a wake landing mid-run still returns false and
    # touches nothing (the queue it no longer drains-then-restores).
    def test_next_turn_messages_queued_mid_run_drain_fifo_exactly_once
      agent, hooks, events, recorder = notify_run_harness
      @server.script([
        {type: :slow_stream, content: "x" * 12, chunk_every: 0.1},
        {type: :message, content: "post-notify reply"},
      ])
      thread = run_in_background(agent, "start the work")

      await(@server, "the model call is in flight") { @server.request_count >= 1 }
      assert agent.running?
      hooks.send_next_turn(custom_type: "subagent-notify", content: "NOTIFY ONE", display: false)
      hooks.send_next_turn(custom_type: "subagent-notify", content: "NOTIFY TWO", display: false)

      result = nil
      kernel = Core::Loop.new(session: ScriptedSession.new)
      kernel.run { result = agent.wake }
      assert_equal false, result, "the mid-run wake is still a no-op"
      join_run(thread)

      requests = @server.captured_requests
      assert_equal 2, requests.size, "both notifies open ONE round"
      users = requests.last["messages"].select { |m| m["role"] == "user" }
      assert_includes users[-2]["content"], "NOTIFY ONE"
      assert_includes users.last["content"], "NOTIFY TWO", "FIFO: ONE opens before TWO"

      customs = Agent::Session.load_entries(recorder.path).select { |e| e["type"] == "custom_message" }
      assert_equal ["NOTIFY ONE", "NOTIFY TWO"], customs.map { |e| e["content"] },
        "one custom_message session entry per message, in order"
      assert_equal 1, events.count { |e| e[:type] == :agent_start }
      assert_equal 1, events.count { |e| e[:type] == :agent_end }
      refute hooks.next_turn_pending?, "nothing left queued"
      assert_equal "post-notify reply", agent.new_messages.last.content, "the model answered the round"
    end

    # Run-end precedence, steering arm: the steering reaches the exit
    # check (the all-terminate batch ends the inner loop at its consult —
    # the 0.5 s consult is the deterministic window for BOTH queues) and
    # opens the run-end round; the notify follows it through the
    # add_user_message drain. Holds at the base too (both-arms pin).
    def test_run_end_steering_opens_the_round_and_the_next_turn_queue_drains_after_it
      File.write(File.join(@dir, "fixture.txt"), "x")
      events = []
      hooks = Hooks.new(on_event: events_runner(events))
      hooks.on_tool_call do |_event, _ctx|
        sleep 0.5 # the fixture's deterministic wind-down window (SleepTool's idiom)
        {block: true, reason: "t", terminate: true}
      end
      tools = Tools::Registry.build(selected: %w[ls], cwd: @dir, hooks: hooks)
      recorder = Agent::Session::Recorder.new(cwd: @dir, root: File.join(@dir, "agent"))
      chat = TestChat.build(@server, tools: tools.values, system_prompt: "test prompt")
      agent = Agent::Loop.new(chat:, tools:, hooks:, recorder:, on_event: events_runner(events))
      @server.script([
        {type: :stream, content: "working", tool_calls: [{id: "call_1", name: "ls", arguments: {path: "."}}]},
        {type: :message, content: "the steered reply"},
      ])
      thread = run_in_background(agent, "go")

      await(@server, "request 1 served — the terminated batch consult holds the wind-down") { @server.request_count >= 1 }
      agent.steer("sort by size")
      queue_notify(hooks)
      join_run(thread)

      requests = @server.captured_requests
      assert_equal 2, requests.size, "ONE round after the terminated turn"
      users = requests.last["messages"].select { |m| m["role"] == "user" }
      assert_equal "sort by size", users[-2]["content"], "the steering opens the run-end round"
      assert_includes users.last["content"], NOTIFY_BODY,
        "the notify follows the steering through the add_user_message drain"
      assert_equal 1, events.count { |e| e[:type] == :agent_start }
      assert_equal 1, events.count { |e| e[:type] == :agent_end }
      customs = Agent::Session.load_entries(recorder.path).select { |e| e["type"] == "custom_message" }
      assert_equal 1, customs.size, "ONE custom_message session entry"
      refute hooks.next_turn_pending?, "nothing left queued"
      assert_equal "the steered reply", agent.new_messages.last.content, "the model answered the round"
    end

    # Run-end precedence, follow-up arm: the follow-up waits for FULL
    # completion (the base's held-arm idiom) and opens the round; the
    # notify follows it through the add_user_message drain. Holds at the
    # base too (both-arms pin).
    def test_run_end_follow_up_opens_the_round_and_the_next_turn_queue_drains_after_it
      agent, hooks, events = notify_run_harness(tools: {"sleep" => SleepTool.new}, recorder: nil)
      @server.script([
        {type: :stream, content: "", tool_calls: [{id: "call_1", name: "sleep", arguments: {label: "a"}}]},
        {type: :message, content: "the complete answer"},
        {type: :message, content: "the post-notify reply"},
      ])
      thread = run_in_background(agent, "start work")

      await(@server, "request 1 served — the 0.5 s tool is running") { @server.request_count >= 1 }
      agent.follow_up("after everything")
      queue_notify(hooks)
      join_run(thread)

      requests = @server.captured_requests
      assert_equal 3, requests.size, "the tool round, the complete answer, then ONE round"
      users = requests.last["messages"].select { |m| m["role"] == "user" }
      assert_equal "after everything", users[-2]["content"], "the follow-up opens the run-end round"
      assert_includes users.last["content"], NOTIFY_BODY,
        "the notify follows the follow-up through the add_user_message drain"
      assert_equal 1, events.count { |e| e[:type] == :agent_start }
      assert_equal 1, events.count { |e| e[:type] == :agent_end }
      refute hooks.next_turn_pending?, "nothing left queued"
      assert_equal "the post-notify reply", agent.new_messages.last.content, "the model answered the round"
    end

    # The idle contract: a run ending with nothing pending makes NO
    # further request, is not left running, and the peek reads false
    # before and after.
    def test_a_run_ending_with_nothing_pending_makes_no_extra_request
      hooks = Hooks.new
      agent, = agent_on_kernel(hooks:)
      @server.script([{type: :message, content: "the only answer"}])

      refute hooks.next_turn_pending?, "the peek is false before the run"
      run_agent(agent, "a plain turn")

      refute agent.running?, "the run is not left running"
      sleep 0.2 # the settle window: nothing re-kicks the ended run
      assert_equal 1, @server.request_count, "no further request arrived after the run"
      refute hooks.next_turn_pending?, "the peek is still false after the run"
    end

    private

    # The I124 notify body (the §2.6 header bytes the Manager sends).
    NOTIFY_BODY = "Background task completed: **worker**".freeze

    # The event sink (agent_on_kernel's shape, reusable by the direct
    # constructions below).
    def events_runner(events)
      events_mutex = Mutex.new
      ->(event) { events_mutex.synchronize { events << event } }
    end

    # A real Hooks + real Recorder over a prompt-opened run (the §I47
    # session entry is asserted from the FILE, never from memory).
    def notify_run_harness(tools: {}, recorder: :build, compaction: nil, seed_messages: [])
      events = []
      hooks = Hooks.new(on_event: events_runner(events))
      recorder = recorder == :build ? Agent::Session::Recorder.new(cwd: @dir, root: File.join(@dir, "agent")) : recorder
      chat = TestChat.build(@server, tools: tools.values, system_prompt: "test prompt")
      agent = Agent::Loop.new(chat:, tools:, hooks:, recorder:, compaction:, seed_messages:)
      [agent, hooks, events, recorder]
    end

    def queue_notify(hooks)
      hooks.send_next_turn(custom_type: "subagent-notify", content: NOTIFY_BODY, display: false)
    end

    # The §I47 delivery contract shared by every busy shape: the custom
    # event pair, ONE custom_message session entry, ONE agent_start/agent
    # end (the notify round is an outer round of the SAME run), an empty
    # queue, and the model's answer.
    def assert_notify_delivery(agent:, events:, recorder:, hooks:, final:)
      custom_events = events.select { |e| e[:message].respond_to?(:role) && e[:message].role == :custom }
      assert_equal %i[message_start message_end], custom_events.map { |e| e[:type] },
        "the §I47 path: exactly one CustomMessage pair, in order"
      assert_equal "subagent-notify", custom_events.first[:message].custom_type
      assert_equal NOTIFY_BODY, custom_events.first[:message].content
      refute custom_events.first[:message].display

      customs = Agent::Session.load_entries(recorder.path).select { |e| e["type"] == "custom_message" }
      assert_equal 1, customs.size, "ONE custom_message session entry"
      assert_equal "subagent-notify", customs.first["customType"]
      assert_equal NOTIFY_BODY, customs.first["content"]
      assert_equal false, customs.first["display"]

      assert_equal 1, events.count { |e| e[:type] == :agent_start }
      assert_equal 1, events.count { |e| e[:type] == :agent_end }
      refute hooks.next_turn_pending?, "the queue is empty after"
      assert_equal final, agent.new_messages.last.content, "the model answered the notify round"
    end

    # The two-interleaved-tools batch (the de-bridge pins drive it): one
    # streamed response carrying TWO tool calls, then the completion.
    BATCH_SCRIPT = [
      {type: :stream, tool_calls: [
        {id: "call_a", name: "sleep", arguments: {label: "a"}},
        {id: "call_b", name: "sleep", arguments: {label: "b"}}
      ]},
      {type: :message, content: "done"}
    ].freeze

    # agent_on_kernel with a monotonic stamp per event (the overlap/attribution
    # pins' clock — the event hashes themselves stay unmodified). The stamp
    # array's Gate (I103 B) is pinged at every append; the batch-abort pin
    # awaits it.
    def stamped_agent_on_kernel(tools:)
      stamped = []
      stamped_mutex = Mutex.new
      stamped_gate = Gate.new
      sink = lambda do |event|
        stamped_mutex.synchronize do
          stamped << event.merge(_at: Process.clock_gettime(Process::CLOCK_MONOTONIC))
          stamped_gate.ping
        end
      end
      chat = TestChat.build(@server, tools: tools.values, system_prompt: "test prompt")
      agent = Agent::Loop.new(chat:, tools:, on_event: sink)
      [agent, stamped, stamped_gate]
    end

    def stamped_events(stamped, type)
      stamped.select { |e| e[:type] == type }
    end

    # Overflow scripts need more than one summary-able message in the
    # history: the seed turns stand in for prior context (the overflowing
    # attempt itself is never appended by the gem).
    def agent_on_kernel_with_seeds(compaction: {keep_recent_tokens: 1})
      events = []
      events_mutex = Mutex.new
      sink = ->(event) { events_mutex.synchronize { events << event } }
      chat = TestChat.build(@server, system_prompt: "test prompt")
      agent = Agent::Loop.new(chat:, tools: {}, on_event: sink, compaction:,
                              seed_messages: [
                                Agent::Message.user("old question"),
                                Agent::Message.new(role: :assistant, content: "old answer"),
                              ])
      [agent, events]
    end

    # Runs the agent on the kernel in a side thread with the house 5 s
    # deadline (I103 C: the join's own limit is the belt): an unbounded run
    # (the pre-fix error-path hang) fails the test instead of wedging the
    # suite.
    def run_agent_bounded(agent, prompt)
      thread = Thread.new do
        Thread.current.report_on_exception = false
        Core::Loop.new(session: ScriptedSession.new).run { agent.run(prompt) }
      end
      thread.join(5) or flunk "the run never finished"
    end

    # I45: the same kernel harness over a caller-built chat (the
    # dead-endpoint classification pins a transport the mock server can't
    # serve).
    def agent_on_kernel_with_chat(chat)
      events = []
      events_mutex = Mutex.new
      sink = ->(event) { events_mutex.synchronize { events << event } }
      [Agent::Loop.new(chat:, tools: {}, on_event: sink), events]
    end
  end
end

# The de-bridge pins' load (top-level: the gem derives the wire tool name
# from the class name — a namespace-less name stays "sleep"; a nested class
# would carry a tart-- prefix the mock script would have to match).
class SleepTool < Fast::Completions::Tool
  description "Sleeps half a second"

  # The replaced client's schema DSL: one verbatim declaration (the
  # executor's ToolCall lands on #call, the SafeExecute idiom).
  parameters({"type" => "object",
              "properties" => {"label" => {"type" => "string", "description" => "the label"}},
              "required" => ["label"]})

  def name = "sleep"

  def call(tool_call: nil, **arguments)
    execute(label: arguments[:label] || arguments["label"])
  end

  def execute(label:)
    sleep 0.5
    "slept #{label}"
  end
end
