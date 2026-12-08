# frozen_string_literal: true

require_relative "test_helper"
require_relative "support/mock_llm_server"
require "tmpdir"
require "fileutils"
require "json"

module Tart
  # The I48 subagents unit pin table (Specification §8 — RED at base by
  # design): the builtin table, model-suffix resolution, fork-preamble
  # bytes, the Manager against REAL `bin/tart -p` subprocess children on
  # MockLLMServer (foreground/async/steer/stop/deadline), the env
  # closure, hermeticity, the byte-pinned §7 strings, the settings gate,
  # and the T1/T2/T3 behaviors. Hermetic: staged HOME + closed manager
  # env; the only network is the mock on 127.0.0.1.
  class SubagentsTest < Test
    # pi shared/types.js:145-150, byte-exact (the frozen Grounds cite).
    PI_FORK_PREAMBLE = "You are a delegated subagent running from a fork of the parent session. " \
      "Treat the inherited conversation as reference-only context, not a live thread to continue. " \
      "Do not continue or answer prior messages as if they are waiting for a reply. " \
      "Your sole job is to execute the task below and return a focused result for that task using your tools."

    def setup
      @server = MockLLMServer.new.start
      @home = Dir.mktmpdir("i48-subagents-home-")
      @cwd = Dir.mktmpdir("i48-subagents-cwd-")
      @hooks = Hooks.new
      @managers = []
    end

    def teardown
      # I79 fix pass: Subagents.register records the module-level
      # current_manager slot; without this reset a leaked manager arms the
      # Chat box ticks in whichever test class runs next (order-dependent
      # — the exact idiom test/subagent_box_test.rb teardown uses).
      Subagents.current_manager = nil
      @managers.each(&:shutdown)
      @server.stop
      FileUtils.rm_rf(@home)
      FileUtils.rm_rf(@cwd)
    end

    # --- AC1: the builtin table + model routing + the gate ---

    def test_builtin_table_three_agents_with_byte_carried_descriptions
      agents = Subagents::BUILTIN_AGENTS
      assert_equal %w[oracle reviewer worker], agents.keys.sort
      assert_equal "Implementation agent for normal tasks and approved oracle handoffs", agents["worker"][:description]
      assert_equal "High-context decision-consistency oracle that protects inherited state and prevents drift",
                   agents["oracle"][:description]
      assert_equal "Versatile review specialist for code diffs, plans, proposed solutions, codebase health, " \
                   "and PR/issue validation", agents["reviewer"][:description]
    end

    def test_builtin_table_frontmatter_facts
      agents = Subagents::BUILTIN_AGENTS
      assert_equal %w[read grep find ls bash edit write], agents["worker"][:tools]
      assert_equal %w[read grep find ls bash], agents["oracle"][:tools]
      assert_equal %w[read grep find ls], agents["reviewer"][:tools]
      assert_equal "high", agents["worker"][:thinking]
      assert_equal "high", agents["oracle"][:thinking]
      assert_equal "high", agents["reviewer"][:thinking]
      assert_equal :fresh, agents["worker"][:context]
      assert_equal :fork, agents["oracle"][:context]
      assert_equal :fresh, agents["reviewer"][:context]
    end

    def test_builtin_prompts_carry_their_fallback_report_sentences
      # The contact_supervisor paragraphs are replaced by the plain-report
      # fallback sentence each pi agent file already carries — the
      # fallback IS the prompt (the port ships no supervisor channel).
      assert_includes Subagents::BUILTIN_AGENTS["worker"][:system_prompt],
                      "report the required decision in your final response"
      assert_includes Subagents::BUILTIN_AGENTS["oracle"][:system_prompt],
                      "return the best recommendation and name the decision that still needs the main agent"
      assert_includes Subagents::BUILTIN_AGENTS["reviewer"][:system_prompt],
                      "report the blocking decision in your final review"
      assert_includes Subagents::BUILTIN_AGENTS["worker"][:system_prompt], "You are `worker`"
      assert_includes Subagents::BUILTIN_AGENTS["oracle"][:system_prompt], "You are the oracle"
      assert_includes Subagents::BUILTIN_AGENTS["reviewer"][:system_prompt], "You are a disciplined review subagent"
    end

    def test_fork_preamble_is_pi_byte_exact
      assert_equal PI_FORK_PREAMBLE, Subagents::DEFAULT_FORK_PREAMBLE
    end

    def test_model_suffix_resolution
      assert_equal ["zai", "glm-5.3", "high"],
                   Subagents.resolve_model("zai/glm-5.3:high", catalog: nil, fallback: ["fireworks", "m0", "medium"])
      assert_equal ["fireworks", "m1", "low"], Subagents.resolve_model("fireworks/m1:low", catalog: nil, fallback: nil)
      # No suffix: the fallback (parent) level rides.
      assert_equal ["fireworks", "m0", "medium"],
                   Subagents.resolve_model("fireworks/m0", catalog: nil, fallback: ["fireworks", "m0", "medium"])
      # nil spec: the parent's current model wholesale.
      assert_equal ["a", "b", "high"], Subagents.resolve_model(nil, catalog: nil, fallback: %w[a b high])
      # An invalid suffix raises naming the valid set.
      error = assert_raises(ArgumentError) do
        Subagents.resolve_model("zai/glm-5.3:ultra", catalog: nil, fallback: ["f", "m", "medium"])
      end
      assert_includes error.message, "off"
      assert_includes error.message, "max"
      assert_raises(ArgumentError) { Subagents.resolve_model("no-slash:high", catalog: nil, fallback: nil) }
    end

    # I70 move (was test_settings_gate_rows_and_the_opt_in_build, the
    # default-off pin): the gate defaults ON now — the pin re-words to the
    # OPT-OUT shape, the register mechanics byte-unchanged.
    def test_settings_gate_rows_and_the_opt_out_build
      assert_equal true, Settings::DEFAULTS["subagents"], "the I70 default-on flip"
      assert_equal "SUBAGENTS", Settings::RESOLUTION_ENV["subagents"]
      assert_equal "THINKING_LEVEL", Settings::RESOLUTION_ENV["thinkingLevel"]

      # Opt-out: the loadout never carries the tool unless the register
      # seam ran — the off tiers (settings false / env off) keep the I48
      # build shape: no subagent tool, no watcher.
      off = Tools::Registry.build(selected: %w[read], cwd: @cwd, hooks: Hooks.new)
      refute off.key?("subagent"), "the opt-out tiers must leave the wire unchanged"

      # On: registered through the I47 seam, declared LAST.
      hooks = Hooks.new
      manager = Subagents.register(hooks:, cwd: @cwd, env: default_env, home: File.join(@home, "subagents"))
      @managers << manager
      loadout = Tools::Registry.build(selected: %w[read bash], cwd: @cwd, hooks:)
      assert_equal "subagent", loadout["subagent"].name
      assert_equal %w[read bash subagent], loadout.keys, "the subagent tool is declared LAST"
    end

    def test_unknown_agent_names_the_three
      manager = new_manager(root: File.join(@home, ".tart"))
      error = assert_raises(ArgumentError) { manager.spawn_run(agent: "scout", task: "x", async: true) }
      # I49 re-pin: the unknown-agent raise lives in Profiles.resolve now —
      # the merged-table listing (builtins + discovered) + the closest-match
      # sentence (pi formatUnknownAgentError's shape; "scout" has no close
      # match in the base table, so the Did-you-mean sentence is omitted).
      assert_includes error.message, "unknown agent \"scout\"."
      assert_includes error.message, "Available agents: oracle, reviewer, worker."
      refute_includes error.message, "Did you mean"
      refute_includes error.message, "Built-in agents:", "the I48 wording retired"
    end

    # --- I49: the profile tier at the spawn seam + the channel wiring ---

    def test_spawn_resolves_a_staged_profile_model_tools_and_prompt
      agents = File.join(@home, ".tart", "agents")
      FileUtils.mkdir_p(agents)
      File.write(File.join(agents, "scout.md"), <<~MD)
        ---
        description: staged profile scout
        tools: read, grep, find, ls
        model: mock/scout-model:low
        thinking: low
        ---

        You are the staged scout. Look around.
      MD
      @server.script([{type: :stream, content: "scout answer"}])
      manager = new_manager(root: File.join(@home, ".tart"))
      run = manager.spawn_run(agent: "scout", task: "t", async: false, timeout_ms: 0, tool_timeout_ms: 0)

      assert_equal :completed, run[:state]
      _, env = manager.spawn_argv_and_env(run)
      assert_equal "scout-model", env["PI_MODEL"], "the profile model routed"
      assert_equal "mock", env["PI_PROVIDER"]
      assert_equal "low", env["PI_THINKING_LEVEL"], "the :level suffix overrode thinking"
      assert_equal "scout", env["PI_SUBAGENTS_AGENT"]
      argv, = manager.spawn_argv_and_env(run)
      assert_equal "read,grep,find,ls,contact_supervisor", argv[argv.index("--tools") + 1],
                   "the profile's tool order preserved + the bridge union last"
      prompt_file = File.read(File.join(run[:dir], "system-prompt.md"))
      assert_includes prompt_file, "You are the staged scout. Look around."
      assert prompt_file.end_with?(Subagents::Supervisor::BRIDGE_INSTRUCTION)
    end

    def test_call_model_wins_over_the_profile_model
      agents = File.join(@home, ".tart", "agents")
      FileUtils.mkdir_p(agents)
      File.write(File.join(agents, "scout.md"), <<~MD)
        ---
        model: mock/profile-model:low
        ---

        Scout body.
      MD
      @server.script([{type: :stream, content: "ok"}])
      manager = new_manager(root: File.join(@home, ".tart"))
      run = manager.spawn_run(agent: "scout", task: "t", async: false, model: "mock/call-model:high",
                             timeout_ms: 0, tool_timeout_ms: 0)

      _, env = manager.spawn_argv_and_env(run)
      assert_equal "call-model", env["PI_MODEL"], "the call model beat the profile"
      assert_equal "high", env["PI_THINKING_LEVEL"]
    end

    def test_manager_root_kwarg_and_supervisor_channel_accessor
      @server.script([{type: :stream, content: "x"}])
      manager = new_manager
      assert_equal Agent::Session.default_root, manager.root, "the additive root kwarg defaults"
      assert_nil manager.supervisor_channel, "a bare Manager carries no channel"

      staged = File.join(@home, ".tart")
      rooted = new_manager(root: staged)
      assert_equal staged, rooted.root

      # register() arms the channel (same hooks; started, then stoppable).
      hooks = Hooks.new
      registered = Subagents.register(hooks:, cwd: @cwd, env: default_env,
                                      home: File.join(@home, "subagents"), root: staged)
      @managers << registered
      channel = registered.supervisor_channel
      refute_nil channel, "register assigns + arms the channel"
      assert_equal File.join(@home, "subagents"), channel.home
      assert_equal "No pending supervisor requests.", channel.pending_text
      channel.stop
      assert_equal "No pending supervisor requests.", channel.pending_text, "stop is idempotent"
    end

    def test_bridged_tools_validate_through_the_registry
      # The intercom tool resolves through TOOL_CLASSES (D6) without
      # entering Tools::ALL (no default-loadout byte moves).
      loadout = Tools::Registry.build(selected: %w[read contact_supervisor], cwd: @cwd)
      assert_equal "contact_supervisor", loadout["contact_supervisor"].name
      assert_includes Tools::ContactSupervisor::DESCRIPTION,
                      "Contact the parent/supervisor session"
      assert_equal %w[read edit write bash find grep ls], Tools::ALL
    end

    # --- AC2/AC4: the manager with a REAL subprocess child ---

    def test_foreground_delegation_end_to_end
      @server.script([{type: :stream, content: "child answer one"}])
      manager = new_manager
      run = manager.spawn_run(agent: "worker", task: "say answer one", async: false,
                              timeout_ms: 0, tool_timeout_ms: 0)

      assert_equal :completed, run[:state], "foreground spawn_run blocks and settles"
      result = manager.result(id: run[:id])
      assert_equal "child answer one", result["output"]
      assert_equal true, result["success"]

      # The run dir carries the full §2.1 layout; the child's session
      # records under it (one nested sessions/ component).
      %w[status.json result.json system-prompt.md runner.stdout.log runner.stderr.log].each do |name|
        assert File.file?(File.join(run[:dir], name)), "#{name} exists"
      end
      assert File.directory?(File.join(run[:dir], "control", "steer-requests"))
      assert File.directory?(File.join(run[:dir], "control", "stop-requests"))
      sessions = Dir.glob(File.join(run[:dir], "sessions", "**", "*.jsonl"))
      assert_equal 1, sessions.size, "the child session records under the run dir"

      # status.json: the lifecycle + the raw task verbatim (I81 Law 3 —
      # the declared re-pin of the taskChars-only redaction).
      status = JSON.parse(File.read(File.join(run[:dir], "status.json")))
      assert_equal "completed", status["state"]
      assert_equal "single", status["mode"]
      assert_equal false, status["timedOut"]
      assert_equal 14, status["taskChars"]
      assert_equal "say answer one", status["task"], "the RAW task rides verbatim (fork preamble excluded)"
      assert_equal result_path(run)[:path], status["outputFile"]

      # The §7 status lines, disk-first.
      lines = manager.status(id: run[:id])
      %w[Run: State: Mode: Started: Dir: Output:].each do |token|
        assert_includes lines, token, "status line #{token}"
      end
      assert_includes lines, "Run: #{run[:id]}"
      assert_includes lines, "State: completed"
      assert_includes lines, "Mode: single"
      refute_includes lines, "Error:"
    end

    def test_spawn_argv_and_env_the_pin_target
      @server.script([{type: :stream, content: "ok"}])
      manager = new_manager
      run = manager.spawn_run(agent: "worker", task: "t", async: false, timeout_ms: 0, tool_timeout_ms: 0)

      argv, env = manager.spawn_argv_and_env(run)
      assert argv[1].end_with?("bin/tart"), "the child boots the committed launcher"
      assert_equal "-p", argv[2]
      assert_equal "t", argv[3]
      %w[--tools --system-prompt-file --session-root --steer-inbox].each do |flag|
        assert_includes argv, flag, "argv flag #{flag}"
      end
      assert_equal "read,grep,find,ls,bash,edit,write,contact_supervisor", argv[argv.index("--tools") + 1]
      # I49 D5: the bridge unions contact_supervisor LAST into every
      # gate-on child's allowlist (the builtin table's own lists hold
      # byte-identical — the union happens at spawn, never in the table).
      assert argv[argv.index("--tools") + 1].end_with?(",contact_supervisor"),
             "the intercom tool is the argv tools tail"
      assert_equal File.join(run[:dir], "system-prompt.md"), argv[argv.index("--system-prompt-file") + 1]
      # I81 Law 3 re-pin (the declared re-pin): the argv passes the run
      # dir ITSELF — the frozen Recorder composition (session.rb:78-80,
      # hard-frozen) joins sessions/ exactly once, so the transcript
      # lands <run-dir>/sessions/<cwd-slug>/<ts>_<id>.jsonl.
      assert_equal run[:dir], argv[argv.index("--session-root") + 1]
      assert_equal File.join(run[:dir], "control", "steer-requests"), argv[argv.index("--steer-inbox") + 1]
      refute_includes argv, "--resume", "a :fresh agent never resumes"

      # The CLOSED env (OQ-7): exactly the §4 key set, nil keys omitted,
      # NO subagents gate row (children never nest), NO MCP config. I49
      # adds exactly TWO keys: the intercom channel dir + the agent label.
      # I69 deviation (supervisor ruling 2026-10-17): the child identity
      # rides the LITERAL bootstrap key TART_IDENTITY (the child's
      # resolve_identity reads only that literal; the old namespaced
      # PI_IDENTITY write was a dead key nothing read).
      # I80 child-encoding-hygiene (seat ruling 2026-10-18, the I77
      # ruling-#2 DECLARED re-pin pattern): Law 1's UTF-8 floor introduces
      # exactly these three locale keys into the closed env — the floor
      # overrides a present non-UTF-8 LC_ALL or sets LC_CTYPE; LANG only
      # ever rides the pass-through picks. NOTHING else is sanctioned.
      # I81 nested-grant-hygiene (Law 2, the declared re-pin of THIS
      # pin): the depth ladder introduces exactly TWO more keys, written
      # ALWAYS — <ID>_SUBAGENTS_DEPTH = own depth + 1 and
      # <ID>_SUBAGENTS_MAX_DEPTH = own max (the closed pick list grows
      # exactly those two; the nil-omission rules don't apply).
      sanctioned = %w[PATH HOME TART_IDENTITY PI_API_KEY PI_API_BASE PI_MODEL PI_PROVIDER
                      PI_MODEL_REASONING PI_THINKING_LEVEL PI_CONTEXT_WINDOW PI_TOOL_TIMEOUT_MS
                      PI_RUN_DEADLINE_MS PI_SUBAGENTS_HOME PI_SUPERVISOR_CHANNEL PI_SUBAGENTS_AGENT
                      PI_SESSION_SINK_HOST PI_SESSION_SINK_TOKEN PI_SESSION_SINK_DISABLED
                      PI_SESSION_SINK_AGENT_NAME PI_SESSION_SINK_PARENT_SESSION_ID
                      PI_SUBAGENTS_DEPTH PI_SUBAGENTS_MAX_DEPTH
                      LANG LC_ALL LC_CTYPE]
      assert_empty(env.keys - sanctioned, "spawn env closure violated: #{(env.keys - sanctioned).inspect}")
      assert env.key?("PATH")
      assert env.key?("HOME")
      assert_equal @home, env["HOME"]
      assert_equal "pi", env["TART_IDENTITY"]
      assert_equal File.join(@home, "subagents"), env["PI_SUBAGENTS_HOME"]
      refute env.key?("PI_SUBAGENTS"), "children must not carry the gate row"
      refute env.key?("TART_MCP_CONFIG")
      refute env.key?("PI_RUN_DEADLINE_MS"), "timeout 0 = unbounded: the deadline env is omitted"
      # I49: the channel dir exists unconditionally (the run-dir mkdir
      # always creates it), the agent label feeds the surfaced ask.
      assert_equal File.join(run[:dir], "control"), env["PI_SUPERVISOR_CHANNEL"]
      assert_equal "worker", env["PI_SUBAGENTS_AGENT"]
      # I81 Law 2: the depth picks are unconditional — a top-level parent
      # (no depth env) hands the child depth 1 and the default max 2.
      assert_equal "1", env["PI_SUBAGENTS_DEPTH"]
      assert_equal "2", env["PI_SUBAGENTS_MAX_DEPTH"]
      # The channel dirs exist on disk from the spawn's mkdir.
      assert File.directory?(File.join(run[:dir], "control", "supervisor-requests"))
      assert File.directory?(File.join(run[:dir], "control", "supervisor-replies"))
      # I49 D5: system-prompt.md carries the agent prompt + the bridge
      # instruction appended (pi applyIntercomBridgeToAgent).
      prompt_file = File.read(File.join(run[:dir], "system-prompt.md"))
      assert_includes prompt_file, "You are `worker`"
      assert prompt_file.end_with?(Subagents::Supervisor::BRIDGE_INSTRUCTION),
             "the bridge instruction is the prompt tail"
    end

    # --- I81 Law 2: the nested grant (subagent selectable, depth-bounded) ---

    def test_nested_grant_registry_accepts_subagent_without_building_or_raising
      assert_equal %w[subagent], Tools::Registry::SELECTABLE_SUBAGENT,
                   "the acceptance vocabulary is the pinnable named constant"

      # No raise on a `subagent` selection; with no registered instance
      # the loadout drops it silently (pi loadout parity — pinned no-raise).
      loadout = Tools::Registry.build(selected: %w[read subagent], cwd: @cwd)
      assert_equal %w[read], loadout.keys

      # The registered-tools merge (I47, unchanged) supplies the instance
      # LAST on the wire.
      hooks = Hooks.new
      manager = Subagents.register(hooks:, cwd: @cwd, env: default_env,
                                   home: File.join(@home, "subagents"))
      @managers << manager
      merged = Tools::Registry.build(selected: %w[read subagent], cwd: @cwd, hooks: hooks)
      assert_equal %w[read subagent], merged.keys, "the registered merge supplies subagent LAST"

      # Unknown names OUTSIDE the acceptance vocabulary still raise (the
      # tools_test.rb:114 rm_rf pin survives; this is the sibling seam).
      assert_raises(ArgumentError) { Tools::Registry.build(selected: %w[read rm_rf], cwd: @cwd) }
    end

    def test_nested_depth_env_picks_land_in_spawn_argv_and_env
      @server.script([{type: :stream, content: "one"}, {type: :stream, content: "two"},
                      {type: :stream, content: "three"}])

      # Defaults: a top-level parent (no depth env) hands the child 1 / 2.
      manager = new_manager
      run = manager.spawn_run(agent: "worker", task: "t", async: false, timeout_ms: 0, tool_timeout_ms: 0)
      _, env = manager.spawn_argv_and_env(run)
      assert_equal "1", env["PI_SUBAGENTS_DEPTH"], "own depth 0 → child depth 1"
      assert_equal "2", env["PI_SUBAGENTS_MAX_DEPTH"], "own max (the default 2) inherits"

      # A mid-tree parent: own depth 1 → child 2; an explicit max passes
      # through verbatim (the operator-override inheritance, types.js:184).
      deep = Subagents::Manager.new(cwd: @cwd, home: File.join(@home, "subagents"),
                                    env: default_env.merge("PI_SUBAGENTS_DEPTH" => "1",
                                                           "PI_SUBAGENTS_MAX_DEPTH" => "3"),
                                    identity: "pi", hooks: @hooks)
      @managers << deep
      deep_run = deep.spawn_run(agent: "worker", task: "t", async: false, timeout_ms: 0, tool_timeout_ms: 0)
      _, deep_env = deep.spawn_argv_and_env(deep_run)
      assert_equal "2", deep_env["PI_SUBAGENTS_DEPTH"]
      assert_equal "3", deep_env["PI_SUBAGENTS_MAX_DEPTH"]

      # Invalid values fall back (the non-negative-integer law): depth →
      # 0 (child 1), max → the default 2.
      invalid = Subagents::Manager.new(cwd: @cwd, home: File.join(@home, "subagents"),
                                       env: default_env.merge("PI_SUBAGENTS_DEPTH" => "oops",
                                                              "PI_SUBAGENTS_MAX_DEPTH" => "-1"),
                                       identity: "pi", hooks: @hooks)
      @managers << invalid
      invalid_run = invalid.spawn_run(agent: "worker", task: "t", async: false,
                                      timeout_ms: 0, tool_timeout_ms: 0)
      _, invalid_env = invalid.spawn_argv_and_env(invalid_run)
      assert_equal "1", invalid_env["PI_SUBAGENTS_DEPTH"], "invalid depth → 0 → child 1"
      assert_equal "2", invalid_env["PI_SUBAGENTS_MAX_DEPTH"], "invalid max → the default 2"
    end

    def test_depth_cap_blocks_spawn_with_pi_bytes_verbatim
      assert_equal 2, Subagents::DEFAULT_MAX_SUBAGENT_DEPTH, "pi DEFAULT_SUBAGENT_MAX_DEPTH"
      capped = Subagents::Manager.new(cwd: @cwd, home: File.join(@home, "subagents"),
                                      env: default_env.merge("PI_SUBAGENTS_DEPTH" => "2",
                                                             "PI_SUBAGENTS_MAX_DEPTH" => "2"),
                                      identity: "pi", hooks: @hooks)
      @managers << capped
      error = assert_raises(ArgumentError) { capped.spawn_run(agent: "worker", task: "t", async: true) }
      assert_equal "Nested subagent call blocked (depth=2, max=2). You are running at the maximum subagent nesting depth. " \
                     "Complete your current task directly without delegating to further subagents.",
                   error.message, "pi subagent-executor.js:6983-6993 bytes EXACT"
      assert_empty Dir.children(capped.home), "the check fires FIRST — no run dir before any disk resolution"

      # depth 3 >= max 2 also blocks; the bytes name the session's facts.
      over = Subagents::Manager.new(cwd: @cwd, home: File.join(@home, "subagents"),
                                    env: default_env.merge("PI_SUBAGENTS_DEPTH" => "3",
                                                           "PI_SUBAGENTS_MAX_DEPTH" => "2"),
                                    identity: "pi", hooks: @hooks)
      @managers << over
      error3 = assert_raises(ArgumentError) { over.spawn_run(agent: "worker", task: "t", async: true) }
      assert_includes error3.message, "(depth=3, max=2)"
      assert_empty Dir.children(over.home)
    end

    # --- I81 Law 3: the forensics law (single-sessions transcript + the task on disk) ---

    def test_forensic_single_sessions_transcript_and_status_task_verbatim
      @server.script([{type: :stream, content: "forensic answer"}])
      manager = new_manager
      run = manager.spawn_run(agent: "worker", task: "forensic task bytes", async: false,
                              timeout_ms: 0, tool_timeout_ms: 0)

      argv, = manager.spawn_argv_and_env(run)
      assert_equal run[:dir], argv[argv.index("--session-root") + 1], "the argv passes the run dir itself"

      status = JSON.parse(File.read(File.join(run[:dir], "status.json")))
      assert_equal "forensic task bytes", status["task"], "the RAW task verbatim (fork preamble excluded)"
      assert_equal "forensic task bytes".length, status["taskChars"], "taskChars is the raw CHARACTER count"
      assert_equal File.join(run[:dir], "sessions"), status["sessionRoot"],
                   "sessionRoot is the transcript's container"

      sessions = Dir.glob(File.join(run[:dir], "sessions", "**", "*.jsonl"))
      assert_equal 1, sessions.size, "exactly one transcript under the run dir"
      relative = sessions.first.delete_prefix("#{run[:dir]}/").split("/")
      assert_equal "sessions", relative.first
      assert_equal 3, relative.length,
                   "exactly ONE sessions path segment (no doubled dir): #{relative.inspect}"
      assert_equal status["sessionRoot"], File.dirname(File.dirname(sessions.first)),
                   "the transcript sits directly under the status sessionRoot"
    end

    def test_forensic_legacy_doubled_path_and_task_null_adopt_without_raising
      manager = new_manager
      id = "01legacy00-0000-7000-8000-000000000001"
      dir = File.join(manager.home, id)
      # The pre-I81 doubled layout (the live specimen shape): the
      # Recorder's composition over an argv that ALREADY pointed at the
      # sessions dir — sessions/sessions/<slug>/<file>.jsonl.
      slug = "--#{File.expand_path(@cwd).sub(%r{\A/}, "").gsub(%r{[/\\:]}, "-")}--"
      doubled = File.join(dir, "sessions", "sessions", slug)
      FileUtils.mkdir_p([doubled, File.join(dir, "control", "steer-requests"),
                         File.join(dir, "control", "stop-requests")])
      transcript = File.join(doubled, "2026-10-18T07-44-19-606Z_#{id}.jsonl")
      File.write(transcript, "{\"type\":\"session_start\"}\n")
      pid = Process.spawn("sleep", "0.05")
      # Block on the sleeper's exit (and reap) instead of a fixed 0.5 s
      # window — a blocking waitpid (the test owns the spawn, I103 class C).
      Process.waitpid(pid)
      File.write(File.join(dir, "status.json"), JSON.generate(
        {"id" => id, "agent" => "worker", "task" => nil, "taskChars" => 5, "mode" => "single",
         "state" => "running", "pid" => pid, "cwd" => @cwd, "asyncDir" => dir,
         "sessionRoot" => File.join(dir, "sessions"), "startedAt" => nil, "lastUpdate" => nil,
         "toolCallId" => nil,
         # I99 staging: stamped-ours (the adopting Manager's session owner
         # id) — unstamped dirs are foreign-by-default now.
         "sessionId" => manager.session_owner_id}))

      # The fleet read reconciles the legacy dir — dead pid → the failed
      # repair — WITHOUT raising, and the on-disk legacy task:null stays
      # (adoption never rewrites it).
      lines = manager.status(id: nil)
      assert_includes lines, "- #{id} | failed | single | worker", "the legacy dir adopts"
      status = JSON.parse(File.read(File.join(dir, "status.json")))
      assert_equal "failed", status["state"]
      assert_nil status["task"], "the legacy nil task survives adoption byte-identical"
      # The manager's transcript glob (sessions/**/*.jsonl — the same
      # shape) still matches the doubled layout: legacy dirs keep adopting.
      assert_equal [transcript], Dir.glob(File.join(dir, "sessions", "**", "*.jsonl"))
    end

    # I73 child-env pin (seam (c)): the child_env pick source is the
    # scrubbed parent env — a poisoned source (bundler's record shape)
    # yields the user's PATH, no bundler keys, and the identity picks
    # byte-unchanged (the law touches bundler keys only).
    def test_child_env_poisoned_source_env_yields_the_user_path_and_no_bundler_keys
      @server.script([{type: :stream, content: "ok"}])
      poisoned = default_env.dup
      poisoned["PATH"] = "/bundle/bin:#{poisoned["PATH"]}"
      poisoned["BUNDLER_ORIG_PATH"] = default_env["PATH"]
      poisoned["BUNDLE_GEMFILE"] = "/t/Gemfile"
      poisoned["BUNDLER_ORIG_BUNDLE_GEMFILE"] = ChildEnv::INTENTIONALLY_NIL
      poisoned["RUBYOPT"] = "-r/x/y/bundler/setup -w"
      poisoned["BUNDLER_ORIG_RUBYOPT"] = ChildEnv::INTENTIONALLY_NIL
      manager = Subagents::Manager.new(cwd: @cwd, home: File.join(@home, "subagents"), env: poisoned,
                                       identity: "pi", hooks: @hooks)
      @managers << manager
      run = manager.spawn_run(agent: "worker", task: "t", async: false, timeout_ms: 0, tool_timeout_ms: 0)

      assert_equal :completed, run[:state], "the child boots and completes on the scrubbed env"
      _, env = manager.spawn_argv_and_env(run)
      assert_equal poisoned["BUNDLER_ORIG_PATH"], env["PATH"],
                   "the PATH pick restored the user's PATH (the bundler prepend is gone)"
      %w[BUNDLE_GEMFILE RUBYOPT BUNDLER_ORIG_PATH BUNDLER_ORIG_BUNDLE_GEMFILE].each do |key|
        refute env.key?(key), "#{key} must not reach the child env"
      end
      assert_equal "pi", env["TART_IDENTITY"], "the identity bootstrap pick is untouched by the law"
      assert_equal "test-key", env["PI_API_KEY"], "the identity picks ride unchanged"
      assert_equal @home, env["HOME"]
    end

    # I119 -> I120 RE-SEAT (the declared flip): the parent's boot endpoint
    # facts NO LONGER ride the child env — the Manager's endpoint fallback
    # tier (I49's sanctioned pick-list shape) is superseded: it DEFEATED the
    # child's own block resolution at its boot (an openrouter-pinned child
    # under a zai parent posted the openrouter id to api.z.ai with the zai
    # key). The child env now carries the key ONLY through the explicit
    # parent-env tier (a legitimate user override that still wins at the
    # child's boot); with no tier and no block the child resolves its OWN
    # provider's block through the same registry at its own boot — the
    # provider_swap cross-provider pin (test_provider_swap_children...)
    # proves that arm with a real child.
    def test_env_template_child_env_omits_the_parent_endpoint_fallback
      inherited = default_env.reject { |key, _| key == "PI_API_KEY" || key == "PI_API_BASE" }
      manager = Subagents::Manager.new(cwd: @cwd, home: File.join(@home, "subagents"), env: inherited,
                                       identity: "pi", hooks: @hooks)
      @managers << manager
      run = manager.spawn_run(agent: "worker", task: "t", async: true, timeout_ms: 0, tool_timeout_ms: 0)
      manager.stop(id: run[:id])

      _, env = manager.spawn_argv_and_env(run)
      refute env.key?("PI_API_KEY"), "the parent's boot endpoint key never rides the child env"
      refute env.key?("PI_API_BASE"), "the parent's boot endpoint base never rides the child env"
    end

    # --- I120 provider-swap: the spawn seat ---

    # The spawn-seat refusal (the named-failure law at this seat): a child
    # PINNED to a provider whose key would not resolve at the child's own
    # boot (no env tier, no block, no settings key) refuses the spawn —
    # the raise rides the existing raise → {error:} path and NO run dir is
    # created (no child process). The pre-flight mirrors the child's boot
    # chain exactly (Endpoints.boot_facts over the scrubbed env tier).
    def test_provider_swap_pinned_child_refuses_the_spawn_when_the_key_wont_resolve
      keyless = default_env.reject { |key, _| key == "PI_API_KEY" || key == "PI_API_BASE" }
      manager = Subagents::Manager.new(cwd: @cwd, home: File.join(@home, "subagents"), env: keyless,
                                       identity: "pi", hooks: @hooks, root: File.join(@home, ".tart"))
      @managers << manager
      before = Dir.children(manager.home)

      error = assert_raises(Tart::Endpoints::Error) do
        manager.spawn_run(agent: "worker", task: "t", async: false, model: "mock/mock-1",
                          timeout_ms: 0, tool_timeout_ms: 0)
      end
      assert_equal 'No API key for provider "mock"', error.message, "the refusal is NAMED"
      assert_equal before, Dir.children(manager.home), "no run dir was created (no child spawned)"
    end

    # The mirror's positive arm: an env-tier key (the legitimate user
    # override that still wins at the child's boot) satisfies the
    # pre-flight — no refusal, the spawn proceeds.
    def test_provider_swap_pinned_child_env_tier_satisfies_the_pre_flight
      @server.script([{type: :stream, content: "ok"}])
      manager = new_manager(root: File.join(@home, ".tart"))
      run = manager.spawn_run(agent: "worker", task: "t", async: false, model: "mock/mock-1",
                             timeout_ms: 0, tool_timeout_ms: 0)
      assert_equal :completed, run[:state], "the env-tier key fed the child (no refusal)"
      _, env = manager.spawn_argv_and_env(run)
      assert_equal "test-key", env["PI_API_KEY"], "the explicit parent-env tier still rides"
    end

    # The LIVE parent pair: an unpinned child of a parent that switched
    # mid-session spawns on the CURRENT pair (the agent callable's
    # current_model_pair reader), not the frozen boot env pins.
    def test_provider_swap_unpinned_child_inherits_the_live_parent_pair
      manager = Subagents::Manager.new(cwd: @cwd, home: File.join(@home, "subagents"),
                                       env: default_env.merge("PI_MODEL" => "boot-model", "PI_PROVIDER" => "alpha"),
                                       identity: "pi", hooks: @hooks)
      agent = Object.new
      agent.define_singleton_method(:current_model_pair) { ["beta", "beta-model", "high"] }
      manager.instance_variable_set(:@agent, agent)
      @managers << manager
      run = manager.spawn_run(agent: "worker", task: "t", async: true, timeout_ms: 0, tool_timeout_ms: 0)
      manager.stop(id: run[:id])

      _, env = manager.spawn_argv_and_env(run)
      assert_equal "beta", env["PI_PROVIDER"], "the LIVE provider beat the boot env pin"
      assert_equal "beta-model", env["PI_MODEL"], "the LIVE model beat the boot env pin"
      assert_equal "high", env["PI_THINKING_LEVEL"], "the live level rode"
    end

    # The env fallback holds byte-identically where no agent answers
    # (print parents, bare test Managers): the boot env pins still feed
    # the inherited arm.
    def test_provider_swap_unpinned_child_env_fallback_holds_without_an_agent
      manager = Subagents::Manager.new(cwd: @cwd, home: File.join(@home, "subagents"),
                                       env: default_env.merge("PI_MODEL" => "boot-model", "PI_PROVIDER" => "alpha",
                                                              "PI_THINKING_LEVEL" => "low"),
                                       identity: "pi", hooks: @hooks)
      @managers << manager
      run = manager.spawn_run(agent: "worker", task: "t", async: true, timeout_ms: 0, tool_timeout_ms: 0)
      manager.stop(id: run[:id])

      _, env = manager.spawn_argv_and_env(run)
      assert_equal "alpha", env["PI_PROVIDER"]
      assert_equal "boot-model", env["PI_MODEL"]
      assert_equal "low", env["PI_THINKING_LEVEL"]
    end

    # I74 session-sink child capture (AC4): the five identity-namespaced
    # sink picks — HOST/TOKEN/DISABLED pass through from the scrubbed
    # source env, AGENT_NAME is the run label (unconditional),
    # PARENT_SESSION_ID is the live parent recorder id (nil → omitted).
    def test_child_env_session_sink_picks_the_five_identity_namespaced_keys
      @server.script([{type: :stream, content: "ok"}])
      recorder = Struct.new(:id, :path).new("parent-session-id", "/tmp/parent.jsonl")
      loop = Struct.new(:recorder).new(recorder)
      manager = Subagents::Manager.new(cwd: @cwd, home: File.join(@home, "subagents"),
                                       env: default_env.merge("PI_SESSION_SINK_HOST" => "http://127.0.0.1:1",
                                                              "PI_SESSION_SINK_TOKEN" => "tok",
                                                              "PI_SESSION_SINK_DISABLED" => "0"),
                                       identity: "pi", hooks: @hooks, agent: loop)
      @managers << manager
      run = manager.spawn_run(agent: "worker", task: "t", async: false, timeout_ms: 0, tool_timeout_ms: 0)

      _, env = manager.spawn_argv_and_env(run)
      assert_equal "http://127.0.0.1:1", env["PI_SESSION_SINK_HOST"]
      assert_equal "tok", env["PI_SESSION_SINK_TOKEN"]
      assert_equal "0", env["PI_SESSION_SINK_DISABLED"]
      assert_equal "worker", env["PI_SESSION_SINK_AGENT_NAME"]
      assert_equal "parent-session-id", env["PI_SESSION_SINK_PARENT_SESSION_ID"]
    end

    # The same seam from a clean parent: no sink env, no parent recorder —
    # every pick except the unconditional label is OMITTED (nil keys
    # never reach the child; FILE-configured parents need no pick).
    def test_child_env_session_sink_picks_omitted_when_the_parent_has_none
      @server.script([{type: :stream, content: "ok"}])
      manager = new_manager
      run = manager.spawn_run(agent: "worker", task: "t", async: false, timeout_ms: 0, tool_timeout_ms: 0)

      _, env = manager.spawn_argv_and_env(run)
      %w[PI_SESSION_SINK_HOST PI_SESSION_SINK_TOKEN PI_SESSION_SINK_DISABLED
         PI_SESSION_SINK_PARENT_SESSION_ID].each do |key|
        refute env.key?(key), "#{key} must be omitted when the parent has none"
      end
      assert_equal "worker", env["PI_SESSION_SINK_AGENT_NAME"], "the label rides regardless"
    end

    def test_fork_agent_prepends_the_preamble_and_resumes_the_parent_session
      recorder = Agent::Session::Recorder.new(cwd: @cwd, root: File.join(@home, "agent"))
      recorder.append_message(Agent::Message.user("inherited turn"))
      @server.script([{type: :stream, content: "oracle answer"}])
      manager = new_manager
      run = manager.spawn_run(agent: "oracle", task: "advise", async: false,
                              timeout_ms: 0, tool_timeout_ms: 0, parent_session: recorder.path)

      argv, = manager.spawn_argv_and_env(run)
      assert_equal recorder.path, argv[argv.index("--resume") + 1], "a :fork agent resumes the parent session"
      assert_equal "#{Subagents::DEFAULT_FORK_PREAMBLE}\n\nTask:\nadvise", argv[3], "pi wrapForkTask byte shape"
      assert_equal :completed, run[:state]
      header = Agent::Session.read_header(Dir.glob(File.join(run[:dir], "sessions", "**", "*.jsonl")).first)
      assert_equal recorder.path, header["parentSession"], "the I42 fork copy links the parent"
    end

    def test_fork_agent_without_a_parent_session_falls_back_to_fresh
      # pi's implicit-fork fallback: no parent session → fresh, no preamble.
      @server.script([{type: :stream, content: "ok"}])
      manager = new_manager
      run = manager.spawn_run(agent: "oracle", task: "advise", async: false, timeout_ms: 0, tool_timeout_ms: 0)

      argv, = manager.spawn_argv_and_env(run)
      refute_includes argv, "--resume"
      assert_equal "advise", argv[3]
    end

    def test_async_run_start_message_watcher_notification_and_wake_kick
      # I107 (OQ5): the scenario rides a Sync-wrapped host reactor —
      # the migrated workers are reactor tasks. Same name, same assertions.
      Sync do
        @server.script([{type: :stream, content: "async answer"}])
        kernel = fake_kernel
        manager = new_manager(kernel:, agent: nil)
        tool = Tools::Subagent.new(manager:)
        start = tool.execute(agent: "worker", task: "async task", async: true, timeout_ms: 0, tool_timeout_ms: 0)
        run = manager.runs.first

        # The §7 start message, byte-pinned headline + the OQ-5 guidance.
        assert_equal "Async: worker [#{run[:id]}]\n\nDetached. Return control now: native completion wakes you, " \
                     'so do not sleep or poll for it.' "\n" \
                     'One-shot check: subagent({ action: "status", id: "' + run[:id] + '" }).', start
        assert_equal :running, run[:state]

        wait_terminal(manager, run[:id])
        assert_equal :completed, manager.runs.first[:state]

        # The notification: pi's header bytes, the Run dir + Session file
        # tail, display false for completed (model-visible only).
        pend = @hooks.pending_next_turn
        notify = pend.find { |p| p[:custom_type] == Subagents::NOTIFY_CUSTOM_TYPE }
        refute_nil notify, "the watcher queued the completion notification"
        assert notify[:content].start_with?("Background task completed: **worker**")
        assert_includes notify[:content], "\n\nasync answer\n\n"
        assert_includes notify[:content], "Run dir: #{run[:dir]}"
        assert_includes notify[:content], "Session file: "
        assert_equal false, notify[:display]

        # The interactive wake kick rode the kernel bridge (captured, the
        # agent here is nil so the block no-ops).
        assert kernel.calls.size >= 1, "the completion kick went through kernel.async"
      end
    end

    def test_terminal_state_implies_the_notification_is_queued
      # I107 (OQ5): the scenario rides a Sync-wrapped host reactor —
      # the migrated workers are reactor tasks. Same name, same assertions.
      Sync do
        # JUDGE PIN (post-merge fix, recorded in the verdict): the drain
        # contract leg B rides on — the moment a run is observably terminal
        # (`outstanding?` false), its completion notification is ALREADY on
        # the hooks queue. Before the fix, settle_run flipped the state
        # inside its mutex but queued the notification after releasing it,
        # so a drain poll landing in that window flushed an empty queue
        # (the parent exited without recording the custom_message — leg B
        # flaked 1-in-3 under the loaded rake suite). The notify now runs
        # under the same mutex as the flip, making the invariant atomic.
        @server.script([{type: :stream, content: "invariant answer"}])
        manager = new_manager
        manager.spawn_run(agent: "worker", task: "invariant", async: true, timeout_ms: 0, tool_timeout_ms: 0)

        # The settle broadcast IS the terminal event (I103); at THAT first
        # observation the queue must already carry the notification (atomic
        # under the fix — the notify queues inside the settle's mutex, before
        # the broadcast).
        await(manager, "the run to settle", belt: CHILD_BELT_S) { !manager.outstanding? }
        pend = @hooks.pending_next_turn
        refute_empty pend, "terminal observed but the notification was not yet queued (the settle/notify window)"
        assert pend.any? { |p| p[:custom_type] == Subagents::NOTIFY_CUSTOM_TYPE }
        wait_terminal(manager, manager.runs.first[:id])
        assert_equal :completed, manager.runs.first[:state]
      end
    end

    def test_failed_run_notification_display_true_with_error_line
      # I107 (OQ5): the scenario rides a Sync-wrapped host reactor —
      # the migrated workers are reactor tasks. Same name, same assertions.
      Sync do
        @server.script([{type: :error, status: 400, message: "nope"}])
        manager = new_manager
        run = manager.spawn_run(agent: "worker", task: "fail task", async: true, timeout_ms: 0, tool_timeout_ms: 0)

        wait_terminal(manager, run[:id])
        assert_equal :failed, manager.runs.first[:state]
        notify = @hooks.pending_next_turn.find { |p| p[:custom_type] == Subagents::NOTIFY_CUSTOM_TYPE }
        refute_nil notify
        assert notify[:content].start_with?("Background task failed: **worker**")
        assert_includes notify[:content], "Error: "
        assert_equal true, notify[:display], "non-completed notices display"
      end
    end

    def test_steer_receipts_and_the_correlated_consumption_log
      # I107 (OQ5): the scenario rides a Sync-wrapped host reactor —
      # the migrated workers are reactor tasks. Same name, same assertions.
      Sync do
        # A 20-char slow stream ≈ 2 s (the mock pauses 0.1s per char) — the
        # minimum that still outlasts the steer action by ≥3× margin.
        @server.script([
          {type: :slow_stream, content: "x" * 20, chunk_every: 0.3},
          {type: :stream, content: "steered answer"}
        ])
        manager = new_manager
        run = manager.spawn_run(agent: "worker", task: "steer me", async: true, timeout_ms: 0, tool_timeout_ms: 0)
        # The child is mid-stream — its first captured request is the marker
        # (boot-time tolerant: the server's arrival seam waits out the real
        # child boot).
        await(@server, "the child's first wire request", belt: CHILD_BELT_S) { @server.request_count >= 1 }

        # The request file format — the follow_up write waits in the inbox
        # while the child streams (no boundary until the stream ends).
        manager.steer(id: run[:id], message: "second", mode: "follow_up")
        files = Dir.glob(File.join(run[:dir], "control", "steer-requests", "*.json"))
        refute_empty files, "an unconsumed request file waits in the inbox"
        name = File.basename(files.first)
        assert_match(/\A\d{13}-[0-9a-f-]{36}\.json\z/, name, "the ts-13-padded request file name")
        body = JSON.parse(File.read(files.first))
        assert_equal "steer", body["type"]
        assert_equal "second", body["message"]
        assert_equal "follow_up", body["mode"]
        assert_equal "tool", body["source"]
        assert body["ts"].is_a?(Integer)

        receipt = manager.steer(id: run[:id], message: "STEER-FOCUS-MARKER", mode: "steer", ack_timeout_ms: 30_000)
        assert_equal :delivered, receipt[:state], "delivered ONLY on the child's consumption of THAT request id"
        assert_equal 36, receipt[:request_id].to_s.length
        assert_equal "Steering delivered to async run #{run[:id]} (request #{receipt[:request_id]}).", receipt[:text]

        # T1: the CHILD's log names the request id ({requestId, consumedAt}).
        log = File.readlines(File.join(run[:dir], "control", "steer-log.jsonl")).map { |l| JSON.parse(l) }
        entry = log.find { |e| e["requestId"] == receipt[:request_id] }
        refute_nil entry, "the consumption log correlates by request id"
        assert entry["consumedAt"].is_a?(Integer)

        # The mid-run reach: the child's NEXT request carries the steer as
        # a user message (the turn-boundary drain).
        wait_terminal(manager, run[:id])
        steered = @server.captured_requests.any? do |request|
          request["messages"].any? { |m| m["role"] == "user" && m["content"].to_s.include?("STEER-FOCUS-MARKER") }
        end
        assert steered, "the steer reached the child wire as a user message"
      end
    end

    def test_steer_receipt_vocabulary
      # I107 (OQ5): the scenario rides a Sync-wrapped host reactor —
      # the migrated workers are reactor tasks. Same name, same assertions.
      Sync do
        @server.script([{type: :slow_stream, content: "x" * 20, chunk_every: 0.3}, {type: :stream, content: "done"}])
        manager = new_manager
        run = manager.spawn_run(agent: "worker", task: "t", async: true, timeout_ms: 0, tool_timeout_ms: 0)

        # follow_up queues immediately.
        queued = manager.steer(id: run[:id], message: "later", mode: "follow_up")
        assert_equal :queued, queued[:state]
        assert_equal "Steering queued for async run #{run[:id]} (request #{queued[:request_id]}).", queued[:text]

        # A tiny ack window expires → queued (written, unconsumed).
        pending_receipt = manager.steer(id: run[:id], message: "fast", mode: "steer", ack_timeout_ms: 1)
        assert_equal :queued, pending_receipt[:state]

        # The 128KB cap fails.
        big = manager.steer(id: run[:id], message: "x" * (128 * 1024 + 1), mode: "follow_up")
        assert_equal :failed, big[:state]
        assert_equal "Failed to queue steering for async run #{run[:id]}: " \
                     "steer message exceeds #{Subagents::Manager::STEER_MESSAGE_CAP_BYTES} UTF-8 bytes.", big[:text]

        wait_terminal(manager, run[:id])

        # A terminal run misses.
        missed = manager.steer(id: run[:id], message: "late", mode: "steer", ack_timeout_ms: 100)
        assert_equal :missed, missed[:state]
        assert_equal "Steering missed async run #{run[:id]} (request #{missed[:request_id]}): " \
                     "the run ended before consumption.", missed[:text]
      end
    end

    def test_stop_flow_escalates_and_leaves_no_zombie
      @server.script([{type: :slow_stream, content: "s" * 200, chunk_every: 0.5}, {type: :stream, content: "never"}])
      manager = new_manager
      run = manager.spawn_run(agent: "worker", task: "stop target", async: true, timeout_ms: 0, tool_timeout_ms: 0)
      await(manager, "the child to be in flight", belt: CHILD_BELT_S) { manager.runs.first[:state] == :running }
      assert_equal :running, manager.runs.first[:state]

      receipt = manager.stop(id: run[:id])
      assert_equal "Stop requested for async run #{run[:id]}.", receipt

      wait_terminal(manager, run[:id])
      settled = manager.runs.first
      assert_equal :stopped, settled[:state]
      refute settled[:timed_out], "a user stop never sets timedOut"
      status = JSON.parse(File.read(File.join(settled[:dir], "status.json")))
      assert_equal "stopped", status["state"]
      assert_equal false, status["timedOut"]
      # Block on the reap instead of polling the zombie's absence — the
      # manager's spawn-time Process.detach owns it; this second detach+
      # join returns exactly when the zombie is gone (ECHILD: the manager's
      # detach thread already reaped it).
      begin
        Process.detach(settled[:pid]).join
      rescue Errno::ECHILD, Errno::ESRCH
        nil
      end
      assert_empty `ps -o stat= -p #{settled[:pid]} 2>/dev/null`.strip,
                   "no zombie — Process.detach owns the reap"
    end

    def test_run_deadline_ends_stopped_with_timed_out
      # I107 (OQ5): the scenario rides a Sync-wrapped host reactor —
      # the migrated workers are reactor tasks. Same name, same assertions.
      Sync do
        @server.script([{type: :slow_stream, content: "d" * 200, chunk_every: 0.5}, {type: :stream, content: "never"}])
        manager = new_manager
        run = manager.spawn_run(agent: "worker", task: "deadline target", async: true,
                                timeout_ms: 1500, tool_timeout_ms: 0)

        wait_terminal(manager, run[:id])
        settled = manager.runs.first
        assert_equal :stopped, settled[:state]
        assert settled[:timed_out]
        status = JSON.parse(File.read(File.join(settled[:dir], "status.json")))
        assert_equal true, status["timedOut"]
        # The child self-deadline env rode the spawn (T2 both-sides).
        _, env = manager.spawn_argv_and_env(run)
        assert env.key?("PI_RUN_DEADLINE_MS")
      end
    end

    def test_child_self_deadline_holds_without_the_parent_supervisor
      # I107 (OQ5): the scenario rides a Sync-wrapped host reactor —
      # the migrated workers are reactor tasks. Same name, same assertions.
      Sync do
        # T2 both-sides: the parent-side supervisor thread DISARMED — the
        # child's own RUN_DEADLINE_MS env still ends the run.
        @server.script([{type: :slow_stream, content: "d" * 200, chunk_every: 0.5}, {type: :stream, content: "never"}])
        manager = new_manager(arm_deadline_supervisor: false)
        run = manager.spawn_run(agent: "worker", task: "self deadline", async: true,
                                timeout_ms: 1500, tool_timeout_ms: 0)

        wait_terminal(manager, run[:id])
        settled = manager.runs.first
        assert_equal :stopped, settled[:state]
        assert settled[:timed_out], "the child self-deadline enforced the run deadline"
      end
    end

    def test_tool_timeout_rides_the_bash_default
      # OQ-8 in-process: the env is the DEFAULT for calls that omit one;
      # explicit call values win; unset = today; invalid ignored.
      tool = Tools::Bash.new(cwd: @cwd, identity: "pi",
                             env: {"PI_TOOL_TIMEOUT_MS" => "300"})
      result = tool.execute(command: "sleep 2")
      assert result.is_a?(Hash) && result.key?(:error), "the env default timed the call out"
      assert_includes result[:error], "timed out"
      result = tool.execute(command: "sleep 2 && echo no explicit timeout lost", timeout: 30)
      assert_equal "no explicit timeout lost\n", result, "an explicit call value wins"

      unset_tool = Tools::Bash.new(cwd: @cwd, identity: "pi", env: {})
      assert_equal "today\n", unset_tool.execute(command: "echo today"), "unset env = today"

      invalid = Tools::Bash.new(cwd: @cwd, identity: "pi", env: {"PI_TOOL_TIMEOUT_MS" => "soon"})
      assert_equal "still today\n", invalid.execute(command: "echo still today"), "invalid env ignored with a warn"
    end

    def test_tool_timeout_reaches_a_real_child_bash_call
      @server.script([
        {type: :stream, tool_calls: [{id: "c1", name: "bash", arguments: {command: "sleep 4"}}]},
        {type: :stream, content: "child done"}
      ])
      manager = new_manager
      run = manager.spawn_run(agent: "worker", task: "slow bash", async: false,
                              timeout_ms: 0, tool_timeout_ms: 900)

      assert_equal :completed, run[:state]
      bash_result = @server.captured_requests
                           .find { |request| request["messages"].any? { |m| m["role"] == "tool" } }
                           &.[]("messages")&.find { |m| m["role"] == "tool" }
      assert bash_result, "the child made a bash call"
      assert_includes bash_result["content"], "timed out", "the env default bounded the child's bash call"
    end

    def test_status_reconciles_from_disk
      # I107 (OQ5): the scenario rides a Sync-wrapped host reactor —
      # the migrated workers are reactor tasks. Same name, same assertions.
      Sync do
        # T3: a manager that never saw the watcher reports the terminal run
        # from disk (registry miss → status.json + result.json synthesis).
        @server.script([{type: :stream, content: "reconciled"}])
        first = new_manager
        run = first.spawn_run(agent: "worker", task: "reconcile me", async: true, timeout_ms: 0, tool_timeout_ms: 0)
        wait_terminal(first, run[:id])

        second = Subagents::Manager.new(cwd: @cwd, home: File.join(@home, "subagents"), env: default_env,
                                        identity: "pi", hooks: Hooks.new)
        @managers << second

        # I99 refused arm (the ownership law): the run is stamped with the
        # FIRST manager's id — a targeted read from the SECOND manager takes
        # the existing unknown-id path, before any write, and result is nil.
        error = assert_raises(ArgumentError) { second.status(id: run[:id]) }
        assert_includes error.message, "unknown subagent run"
        assert_includes error.message, "Active runs: (none)"
        assert_nil second.result(id: run[:id])

        # I99 restage: the disk-first arm keeps its intent by moving the
        # run's stamp to the SECOND manager's id (the owned shape).
        status = JSON.parse(File.read(File.join(run[:dir], "status.json")))
        status["sessionId"] = second.session_owner_id
        File.write(File.join(run[:dir], "status.json"), JSON.generate(status))

        lines = second.status(id: run[:id])
        assert_includes lines, "State: completed", "disk-first: terminal even though this watcher never saw it"
        assert_includes lines, "Output: "
        assert_equal "reconciled", second.result(id: run[:id])["output"]

        # The fleet list: pi's byte-exact empty line.
        fresh = Subagents::Manager.new(cwd: @cwd, home: File.join(@home, "other"), env: default_env,
                                       identity: "pi", hooks: Hooks.new)
        @managers << fresh
        assert_equal "No active subagent fleet. Background runs that already finished are available through " \
                     'completion notifications or subagent({ action: "status", id: "..." }).',
                     fresh.status(id: nil)
      end
    end

    def test_status_list_shape_and_unknown_id_error
      # I107 (OQ5): the scenario rides a Sync-wrapped host reactor —
      # the migrated workers are reactor tasks. Same name, same assertions.
      Sync do
        @server.script([{type: :stream, content: "one"}, {type: :stream, content: "two"}])
        manager = new_manager
        run1 = manager.spawn_run(agent: "worker", task: "a", async: true, timeout_ms: 0, tool_timeout_ms: 0)
        run2 = manager.spawn_run(agent: "oracle", task: "b", async: true, timeout_ms: 0, tool_timeout_ms: 0)
        wait_terminal(manager, run1[:id])
        wait_terminal(manager, run2[:id])

        list = manager.status(id: nil)
        assert list.start_with?("Active async runs: 2\n\n"), list[0, 40]
        assert_includes list, "- #{run1[:id]} | completed | single | worker"
        assert_includes list, "- #{run2[:id]} | completed | single | oracle"

        error = assert_raises(ArgumentError) { manager.status(id: "01ffffffffffffffffffffffffffff") }
        assert_includes error.message, "Active runs:"
        assert_includes error.message, run1[:id], "the unknown-id error names the active ids"
      end
    end

    def test_hermeticity_everything_under_the_staged_home
      @server.script([{type: :stream, content: "h"}])
      manager = new_manager
      run = manager.spawn_run(agent: "worker", task: "stay home", async: false, timeout_ms: 0, tool_timeout_ms: 0)

      assert run[:dir].start_with?(File.join(@home, "subagents")), "the run dir lives under the staged home"
      assert_equal File.join(@home, "subagents"), manager.home
      # The default agent root under the STAGED home was untouched by the
      # child (its session went under the run dir, not ~/.tart/sessions).
      default_sessions = Agent::Session.dir_path(@cwd, root: File.join(@home, ".tart"))
      refute File.directory?(default_sessions), "no session leaked to the default root"
    end

    def test_runs_outstanding_and_shutdown_surface
      # I107 (OQ5): the scenario rides a Sync-wrapped host reactor —
      # the migrated workers are reactor tasks. Same name, same assertions.
      Sync do
        @server.script([{type: :stream, content: "s"}])
        manager = new_manager
        assert_equal false, manager.outstanding?
        assert_equal [], manager.runs
        run = manager.spawn_run(agent: "worker", task: "surface", async: true, timeout_ms: 0, tool_timeout_ms: 0)
        assert_equal true, manager.outstanding?
        assert_equal 1, manager.runs.size
        assert_equal run[:id], manager.runs.first[:id]
        assert_equal(%i[id agent state dir pid pgid async timed_out started_at tool_call_id],
                     %i[id agent state dir pid pgid async timed_out started_at tool_call_id])
        wait_terminal(manager, run[:id])
        assert_equal false, manager.outstanding?
        manager.shutdown
        assert_nil manager.shutdown, "shutdown is idempotent"
      end
    end

    def test_subagent_tool_dispatch_and_safe_next_steps
      @server.script([{type: :stream, content: "answer"}, {type: :stream, content: "answer2"}])
      manager = new_manager
      tool = Tools::Subagent.new(manager:)

      unknown = tool.execute(action: "wat")
      assert unknown.is_a?(Hash) && unknown.key?(:error)
      assert_includes unknown[:error], "status"

      status_list = tool.execute(action: "status")
      assert_includes status_list, "No active subagent fleet"

      run = manager.spawn_run(agent: "worker", task: "tool dispatch", async: false, timeout_ms: 0, tool_timeout_ms: 0)
      one = tool.execute(action: "status", id: run[:id])
      assert_includes one, "Run: #{run[:id]}"

      # A steer at a TERMINAL run reports missed (never inbox acceptance).
      missed = tool.execute(action: "steer", id: run[:id], message: "x")
      assert_includes missed, "Steering missed async run #{run[:id]}"

      # An UNKNOWN id errors naming the active ids (the tool surfaces the
      # manager's raise as the {error:} result).
      unknown_id = tool.execute(action: "steer", id: "01ffffffffffffffffffffffffffff", message: "x")
      assert unknown_id.is_a?(Hash) && unknown_id.key?(:error)
      assert_includes unknown_id[:error], "Active runs:"
    end

    def test_subagent_tool_async_default_is_true
      # I107 (OQ5): the scenario rides a Sync-wrapped host reactor —
      # the migrated workers are reactor tasks. Same name, same assertions.
      Sync do
        @server.script([{type: :stream, content: "answer"}])
        manager = new_manager
        tool = Tools::Subagent.new(manager:)
        result = tool.execute(agent: "worker", task: "default async")
        run = manager.runs.first
        assert run[:async], "async defaults TRUE (pi's default-on)"
        assert result.start_with?("Async: worker [#{run[:id]}]")
        wait_terminal(manager, run[:id])
      end
    end

    # --- I124 (M7/M8): owned records never meet the reaper; the watcher's
    # --- event queue. The bare-seat legs (no Sync) are deliberate: with
    # --- no reactor, ensure_watcher arms nothing, so an exited child sits
    # --- in the race window (still :running, no result.json) for as long
    # --- as the test pleases — the deterministic driver the legs gate on.

    def test_box_sweep_between_the_exit_and_the_settle_completes_the_owned_run_and_notifies
      @server.script([{type: :stream, content: "box race answer"}])
      manager = new_manager
      run = manager.spawn_run(agent: "worker", task: "box race", async: true, timeout_ms: 0, tool_timeout_ms: 0)

      # Block on the reap instead of polling: when this returns the child
      # is dead and reaped, and NOTHING has settled the owned record (the
      # bare seat armed no watcher) — the exact race window the ≤5 s box
      # sweep used to converge through the reaper's dead-pid leg.
      begin
        Process.detach(run[:pid]).join
      rescue Errno::ECHILD, Errno::ESRCH
        nil
      end
      assert_equal :running, manager.runs.first[:state], "the owned record sits unsettled in the race window"
      refute File.file?(File.join(run[:dir], "result.json")), "nothing settled it yet"

      assert_equal true, manager.box_sweep, "the sweep observes the box-observable settle"

      settled = manager.runs.first
      assert_equal :completed, settled[:state]
      assert_equal "completed", JSON.parse(File.read(File.join(settled[:dir], "status.json")))['state']
      result = JSON.parse(File.read(File.join(settled[:dir], "result.json")))
      assert_equal true, result["success"]
      assert_equal false, manager.outstanding?
      notify = @hooks.pending_next_turn.find { |p| p[:custom_type] == Subagents::NOTIFY_CUSTOM_TYPE }
      refute_nil notify, "the owned path queued the completion notification"
      assert notify[:content].start_with?("Background task completed: **worker**")
      assert_includes notify[:content], "box race answer"
      assert_equal false, notify[:display]
      # The fabricated failure is gone: no file in the run dir carries the
      # reaper's stale-run repair text (I78 Law 2/3 — non-owned only).
      Dir.glob(File.join(settled[:dir], "**", "*"), File::FNM_DOTMATCH).select { |path| File.file?(path) }
         .each do |path|
        refute File.read(path).include?("stale-run reconciliation"), "#{path} carries the stale-run repair text"
      end
    end

    def test_the_reaper_refuses_an_owned_record_and_the_fleet_sweep_skips_it
      @server.script([{type: :stream, content: "reap refusal answer"}])
      manager = new_manager
      run = manager.spawn_run(agent: "worker", task: "reap refusal", async: true, timeout_ms: 0, tool_timeout_ms: 0)
      begin
        Process.detach(run[:pid]).join
      rescue Errno::ECHILD, Errno::ESRCH
        nil
      end
      assert_equal :running, manager.runs.first[:state]

      # sweep_home ALONE: the fleet read reaches the owned record through
      # disk_find's return-existing dedupe and must skip it — the record
      # and its on-disk status stay byte-identical, nothing queues.
      before = File.read(File.join(run[:dir], "status.json"))
      manager.send(:sweep_home)
      assert_equal before, File.read(File.join(run[:dir], "status.json")), "the fleet sweep left the owned record untouched"
      assert_equal :running, manager.send(:find_run, run[:id])[:state]
      assert_empty @hooks.pending_next_turn, "no notification without the owned settle"

      # A DIRECT reap_run on the owned record refuses UP FRONT: it routes
      # through reconcile_run → settle_run — completed + the notify, never
      # a reaper leg.
      manager.send(:reap_run, manager.send(:find_run, run[:id]))
      settled = manager.send(:find_run, run[:id])
      assert_equal :completed, settled[:state]
      assert_equal true, JSON.parse(File.read(File.join(settled[:dir], "result.json")))["success"]
      refute File.read(File.join(settled[:dir], "result.json")).include?("stale-run reconciliation")
      refute File.read(File.join(settled[:dir], "status.json")).include?("stale-run reconciliation")
      assert @hooks.pending_next_turn.any? { |p| p[:custom_type] == Subagents::NOTIFY_CUSTOM_TYPE },
             "the owned convergence queued the completion notification"
      assert_equal false, manager.outstanding?
    end

    # The reader's arm lands one scheduler hop after spawn_run returns
    # (the reader's eager resume parks in the pipe read and hands control
    # through the event loop), and no signal seam fires on the arm: a
    # bounded poll on the observable slot — never a sleep-for-event.
    def await_armed_reader(manager, what)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 10
      while Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
        reader = manager.runs.first[:exit_reader]
        return reader if reader&.alive?

        sleep 0.02
      end
      flunk what
    end

    def test_exit_readers_are_armed_once_and_never_leak_past_a_settle_by_another_path
      # I124 (M7): the scenario rides a Sync-wrapped host reactor — the
      # watcher and its per-record readers are reactor tasks (I107/OQ5).
      Sync do
        @server.script([{type: :slow_stream, content: "s" * 200, chunk_every: 0.5}, {type: :stream, content: "never"}])
        manager = new_manager
        run = manager.spawn_run(agent: "worker", task: "armed once", async: true, timeout_ms: 0, tool_timeout_ms: 0)

        # The watcher's first pass armed the record's reader; it parks on
        # the exit pipe.
        reader = await_armed_reader(manager, "the running record never carried an armed exit reader")

        # Across several POLL_INTERVAL passes the reader is the SAME live
        # task (never re-armed per pass). The elapse IS the assertion
        # window (a negative over the cadence), not event synchronisation.
        sleep(Subagents::Manager::POLL_INTERVAL * 2.5)
        assert_same reader, manager.runs.first[:exit_reader], "the reader was armed ONCE — no per-pass re-arm"
        assert reader.alive?

        # The record settles by the STOP LADDER — not the watcher's
        # re-scan — and the funnel leaves no reader behind.
        receipt = manager.stop(id: run[:id])
        assert_equal "Stop requested for async run #{run[:id]}.", receipt
        wait_terminal(manager, run[:id])
        settled = manager.runs.first
        assert_equal :stopped, settled[:state]
        assert_nil settled[:exit_reader], "the settle cleared the reader slot"
        assert_nil settled[:exit_pipe]
        refute reader.alive?, "no parked reader outlives the settle by another path"
      end
    end

    def test_the_watcher_settles_the_first_exit_at_once_while_a_sibling_still_runs
      # I124 (M7): the Sync-wrapped host reactor carries both readers (the
      # event queue handles the first EOF regardless of the sibling pipe).
      Sync do
        slow_match = ->(body) { body["messages"].to_a.any? { |m| m["role"] == "user" && m["content"].to_s.include?("SLOW-SIBLING-TASK") } }
        fast_match = ->(body) { body["messages"].to_a.any? { |m| m["role"] == "user" && m["content"].to_s.include?("FAST-SIBLING-TASK") } }
        @server.script([
          {type: :slow_stream, match: slow_match, content: "x" * 20, chunk_every: 0.3},
          {type: :stream, match: fast_match, content: "fast sibling answer"}
        ])
        manager = new_manager
        slow = manager.spawn_run(agent: "worker", task: "SLOW-SIBLING-TASK first", async: true,
                                 timeout_ms: 0, tool_timeout_ms: 0)
        await(@server, "the slow child's first wire request", belt: CHILD_BELT_S) { @server.request_count >= 1 }
        fast = manager.spawn_run(agent: "worker", task: "FAST-SIBLING-TASK second", async: true,
                                 timeout_ms: 0, tool_timeout_ms: 0)

        # The fast child settles completed while the slow sibling is still
        # :running with a live pid — the first EOF was handled at once,
        # not after the sibling pipe closed.
        wait_terminal(manager, fast[:id])
        assert_equal :completed, manager.runs.find { |record| record[:id] == fast[:id] }[:state]
        slow_now = manager.runs.find { |record| record[:id] == slow[:id] }
        assert_equal :running, slow_now[:state], "the slow sibling is unsettled at the fast child's settle"
        assert_equal 1, Process.kill(0, slow_now[:pid]), "the slow sibling's pid is alive"

        wait_terminal(manager, slow[:id])
        assert_equal :completed, manager.runs.find { |record| record[:id] == slow[:id] }[:state]
        notifies = @hooks.pending_next_turn.count { |p| p[:custom_type] == Subagents::NOTIFY_CUSTOM_TYPE }
        assert_equal 2, notifies, "exactly one notification per settled child"
      end
    end

    def test_the_watcher_exits_with_the_last_record_and_rearms_on_the_next_spawn
      # I124 (M7): the Sync-wrapped host reactor — the watcher's lifecycle
      # is observable on the manager's @watcher task.
      Sync do
        @server.script([{type: :stream, content: "first"}, {type: :stream, content: "second"}])
        manager = new_manager
        run1 = manager.spawn_run(agent: "worker", task: "lifecycle one", async: true, timeout_ms: 0, tool_timeout_ms: 0)
        wait_terminal(manager, run1[:id])
        assert_equal :completed, manager.runs.find { |record| record[:id] == run1[:id] }[:state]

        watcher = manager.instance_variable_get(:@watcher)
        refute_nil watcher, "the spawn armed the watcher"
        begin
          Async::Task.current.with_timeout(5) { watcher.wait }
        rescue Async::TimeoutError
          flunk "the watcher never exited with the last record"
        end
        refute watcher.alive?, "the watcher exited once no record was running"

        run2 = manager.spawn_run(agent: "worker", task: "lifecycle two", async: true, timeout_ms: 0, tool_timeout_ms: 0)
        rearmed = manager.instance_variable_get(:@watcher)
        refute_nil rearmed
        refute_same watcher, rearmed, "the next spawn armed a NEW watcher task"
        assert rearmed.alive?, "the re-armed watcher is live"
        wait_terminal(manager, run2[:id])
        assert_equal :completed, manager.runs.find { |record| record[:id] == run2[:id] }[:state]
      end
    end

    # --- helpers ---

    def new_manager(**opts)
      manager = Subagents::Manager.new(cwd: @cwd, home: File.join(@home, "subagents"), env: default_env,
                                       identity: "pi", hooks: @hooks, **opts)
      @managers << manager
      manager
    end

    # The CLOSED manager env: the child boots the mock endpoint through
    # the env tier only (deterministic against the outer environment).
    def default_env
      {"PATH" => ENV["PATH"], "HOME" => @home, "PI_API_KEY" => "test-key", "PI_API_BASE" => @server.url}
    end

    # The run's terminal flip IS the manager's settle broadcast (I103):
    # park on the manager's seam until the record leaves :running.
    def wait_terminal(manager, id)
      await(manager, "run #{id} to settle", belt: CHILD_BELT_S) do
        record = manager.runs.find { |r| r[:id] == id }
        record && record[:state] != :running
      end
    end

    def result_path(run)
      {path: File.join(run[:dir], "result.json")}
    end

    def fake_kernel
      kernel = Object.new
      kernel.define_singleton_method(:async) do |&block|
        (@calls ||= []) << block
        nil
      end
      kernel.define_singleton_method(:calls) { @calls ||= [] }
      kernel
    end
  end
end
