# frozen_string_literal: true

require "fast/uuid"
require "fileutils"
require "json"
require "rbconfig"
require "time"

require_relative "../agent/session"
require_relative "../child_env"
require_relative "../identity"
# The box seam's retention/observation-key law lives with the renderer
# (Law 1's frozen constants); the sweep diffs through it (Law 2).
require_relative "../render/subagent_box"
# I78 Law 4: the validation seat loads the model catalog from the same
# staged root the Manager carries (`Models.load(root: @root)`).
# I120: the spawn seat resolves a PINNED provider's key through the same
# registry the child's own boot uses (the named refusal at the spawn).
require_relative "../models"
require_relative "../endpoints"

# I74: the session-sink module rides THIS require site — the sink is
# coupled to the child-capture law (child_env's five picks feed the
# sink's env law), and the frozen `require "tart"` gate legs
# (session-sink-config-units / -projection-units) reach Tart::SessionSink
# only through this chain: lib/tart.rb and agent/loop.rb (herdr's
# require site) are hard-frozen by the scope gate, and the touch set
# carries no other require-"tart"-reachable path. bin/tart also requires
# the file directly.
require_relative "../session_sink"

module Tart
  module Subagents
    # The run registry (I48 §2): thread-safe — called from tool workers,
    # the watcher thread, the deadline supervisors, and tests.
    #
    # On-disk lifecycle (T3 discipline): every run owns
    # `<home>/<uuidv7>/{status.json, result.json, runner.stdout.log,
    # runner.stderr.log, system-prompt.md, control/{steer-requests/,
    # stop-requests/, steer-log.jsonl}, sessions/}`. status.json is
    # written atomically (temp+rename — pi control-channel's idiom) at
    # spawn and at every transition; result.json is written BEFORE the
    # terminal status flip; status.task carries the RAW spawn task
    # verbatim (I81 Law 3 — taskChars the raw char count; the I79 box
    # never renders a task row). Process.detach owns every child reap (no
    # waitpid anywhere here — no early reap, no zombie); a run settles
    # only on observed exit (EOF on the child-held sentinel fd, or ESRCH
    # on both pid and pgid), and status reads reconcile from disk so a
    # run found terminal is reported terminal even when the watcher never
    # saw it live. The registry never deletes run dirs.
    #
    # The child harness is ONE path for both modes (Grounds §4's
    # decision): a `bin/tart -p` subprocess (§4's exact argv/env, built by
    # the public {spawn_argv_and_env}) — foreground = the spawning tool
    # worker blocks on the child's sentinel pipe; async = the watcher
    # (a transient reactor task — I107) pops its exit-event queue at the
    # POLL_INTERVAL cadence (pi POLL_INTERVAL_MS 250) and on terminal
    # delivers the I47 notification + the interactive wake.
    class Manager
      # The scheduler-ready rider (Notification::Signal's mechanism — async
      # clone lib/async/notification.rb): the selector processes its ready
      # list by calling #transfer, which pushes the same queue.
      # pi's 30-minute single-run default (DEFAULT_ASYNC_TIMEOUT_MS);
      # 0/nil = unbounded (T2's first kind, settable per call).
      DEFAULT_TIMEOUT_MS = 1_800_000

      # pi's inbox bounds (control-channel.js): the 128KB steer message
      # cap, the 250ms poll, the graceful-stop ladder (§2.4: file → 5s →
      # TERM → 2s → KILL).
      STEER_MESSAGE_CAP_BYTES = 128 * 1024
      POLL_INTERVAL = 0.25
      STOP_GRACE_SECONDS = 5.0
      TERM_GRACE_SECONDS = 2.0

      DEFAULT_ACK_MS = 3_000

      # pi notify.js:17 — the completion preview bound + marker.
      PREVIEW_MAX_BYTES = 2_000
      PREVIEW_TRUNCATION_MARKER = "...[preview truncated]"

      TERMINAL_STATES = %w[completed failed stopped].freeze

      # I101 L1 — the succession registry's bounds, pi's own numbers
      # (session-succession.js :6/:9): a chain holds the 8 newest real
      # predecessors; the registry and the kept set cap at 64 recorded
      # sessions (a long-lived host can replace sessions for days).
      MAX_INHERITED_SESSIONS = 8
      MAX_RECORDED_SESSIONS = 64

      # I80 encoding hygiene — Law 1's floor value (the owner's measured
      # machine locale): set as LC_ALL (overriding a present non-UTF-8
      # value, which would mask LC_CTYPE) or LC_CTYPE (masking a non-UTF-8
      # LANG) whenever the child's effective charset key is not UTF-8 —
      # MRI's default_external follows LC_ALL > LC_CTYPE > LANG, and a
      # locale-less child boots US-ASCII (the devstral-docs failure class).
      UTF8_LOCALE = "en_US.UTF-8".freeze

      # pi fleet-view.js:391, byte-exact — the empty-fleet status line.
      FLEET_EMPTY_LINE = "No active subagent fleet. Background runs that already finished are available " \
                         "through completion notifications or subagent({ action: \"status\", id: \"...\" }).".freeze

      attr_reader :cwd, :home, :identity, :root
      # I81 Law 2 — this session's own depth facts (read at construction;
      # the spawn check + the child env picks ride them).
      attr_reader :subagent_depth, :subagent_max_depth
      # The parent-side supervisor channel (I49): register() constructs and
      # arms it; #shutdown stops it; the `subagent` tool's reply/pending
      # actions read it (a bare Manager — tests — carries nil, and the
      # tool answers the empty-state texts).
      attr_accessor :supervisor_channel

      # @param cwd [String] the children's working directory (the parent's).
      # @param home [String] the runs root ({Subagents.home}).
      # @param env [Hash] the parent's environment (the child env's source).
      # @param identity [String] the resolved face (the env namespace).
      # @param hooks [Tart::Hooks] the I47 seam (the notification channel).
      # @param kernel [Object, nil] the interactive wake bridge (a duck
      #   #async; {Subagents::KernelBridge} from the boot wiring). nil in
      #   print boots and tests.
      # @param agent [Proc, Agent::Loop, nil] the current parent loop (or a
      #   callable returning it) — the wake target and the :fork seeding
      #   source. nil in print boots (the drain path) and tests.
      # @param arm_deadline_supervisor [Boolean] the parent-side deadline
      #   backstop thread (default true). Tests disarm it to prove the
      #   child self-deadline alone enforces (T2 both-sides; PHASE 0: an
      #   additive defaulted kwarg beside the frozen §2.7 surface).
      # @param root [String] the agent root for the I49 profile tier's
      #   user scan (`<root>/agents/**/*.md`; Profiles). Additive defaulted
      #   kwarg — default {Agent::Session.default_root}.
      def initialize(cwd:, home:, env:, identity:, hooks:, kernel: nil, agent: nil, arm_deadline_supervisor: true,
                     root: Agent::Session.default_root)
        @cwd = File.expand_path(cwd)
        @home = home
        @env = env
        @identity = identity
        @root = root
        @hooks = hooks
        # I81 Law 2 — the depth ladder, read ONCE at construction from
        # this session's env (pi resolveCurrentSubagentDepth /
        # resolveCurrentMaxSubagentDepth): own depth (absent/invalid → 0)
        # and max (absent/invalid → the default 2).
        @subagent_depth = Subagents.resolve_subagent_depth(env: @env, identity: @identity)
        @subagent_max_depth = Subagents.resolve_subagent_max_depth(env: @env, identity: @identity)
        @kernel = kernel
        @agent = agent
        @arm_deadline_supervisor = arm_deadline_supervisor
        @supervisor_channel = nil
        # S2 — the per-boot identity (I99): minted ONCE in initialize and
        # returned (never memoized) until a live recorder resolves. The
        # pre-loop window matches nothing on disk by construction — this
        # process has spawned nothing — and owner ids are unique per
        # process, so the two windows cannot disagree observably (D2).
        @boot_session_id = Agent::Session.uuidv7
        @session_owner_id = nil
        # I101 L1 — the succession registry (pi session-succession.js at
        # the Manager seat, D1): id => inherited chain Array
        # (insertion-ordered Hash = pi's Map) + the kept-work ordered set
        # (Array). In-process state only — it dies with the process, so a
        # fresh startup inherits nothing (I99 D7 stands).
        @session_chains = {}
        @kept_work = []
        # I107 (V4/M4): the registry guard Mutex dies — every funnel is a
        # same-reactor Array/Hash operation with no scheduler-visible
        # suspension (spawn/settle/stop/reconcile ride the host reactor's
        # fibers; the bare-seat callers — the print tail — cannot
        # interleave with fibers).
        @runs = []
        @supervisors = []
        @watcher = nil
        @shutdown = false
        # The I103 state-signal seam's V1 wake (I107): the plain-Integer
        # version + the Thread::Queue timed-pop park.
        @ready = Async::Queue.new
        @state_version = 0
        FileUtils.mkdir_p(@home)
      end

      # Spawns one child (§2.2). async:true returns the run record
      # immediately (the watcher owns it); async:false BLOCKS on the
      # tool's worker thread until the child exits and the terminal
      # status is written — the returned record already carries the
      # settled state.
      def spawn_run(agent:, task:, async:, model: nil, timeout_ms: nil, tool_timeout_ms: nil,
                    tool_call_id: nil, parent_session: nil)
        # I81 Law 2 — the depth check FIRST (pi checkSubagentDepth,
        # subagent-executor.js:6983-6993): before ANY disk resolution, a
        # session at its own max cannot spawn — the raise rides the
        # existing raise→{error:} tool-result path (the unknown-agent
        # precedent).
        if Subagents.subagent_depth_blocked?(depth: @subagent_depth, max: @subagent_max_depth)
          raise ArgumentError, Subagents.nested_subagent_blocked_message(depth: @subagent_depth,
                                                                        max: @subagent_max_depth)
        end

        # I49: the merged table (builtins < user < project profiles),
        # resolved fresh from disk EVERY spawn (no cache); raises the
        # unknown-agent ArgumentError (the retired unknown_agent_message's
        # shape lives in Profiles.resolve now).
        spec = Profiles.resolve(agent.to_s, cwd: @cwd, root: @root, env: @env)

        # The model tier (I49 Spec §3b): call `model:` > the profile's
        # `model:` > the parent's current pair — the profile rides the
        # SAME resolve_model path (`provider/id[:level]`).
        source = model || spec[:model]
        # I78 Law 4: an EXPLICIT model (the call arg OR the profile's
        # `model:`) validates against the registry — the catalog loads
        # fresh from disk per spawn (the same staged root, hermetic by
        # construction); the inherited arm (nil source) never loads,
        # never validates (pi's law — the parent is running on it).
        catalog = source ? Models.load(root: @root) : nil
        provider, model_id, level =
          source ? Subagents.resolve_model(source, catalog: catalog, fallback: parent_model_pair) : parent_model_pair
        # I120 provider-swap — the spawn-seat refusal (the same named-failure
        # law as I119, at this seat): a child PINNED (call `model:` or
        # profile `model:`) to a provider whose key would not resolve at
        # the child's OWN boot refuses the spawn up front — the raise rides
        # the existing raise → {error:} tool-result path and NO child
        # process is spawned. The pre-flight mirrors the child's boot chain
        # exactly (Endpoints.boot_facts over the SAME scrubbed env tier
        # child_env picks, the same catalog the I78 validation just loaded,
        # the same settings files the child reads — HOME/cwd ride the child
        # env unchanged), refusal on the KEY only (the child's boot never
        # refuses on a base — it falls to the settings view's tier, today's
        # law): the parent names NOW the failure the child's first request
        # would name. The inherited arm never validates (I78 Law 4 — the
        # parent is running on it).
        if source && provider
          scrubbed = ChildEnv.scrub(@env.to_h)
          child_resolved = Shapes::ResolvedSettings.from_load(Settings.load(cwd: @cwd),
            identity: @identity, env: scrubbed)
          facts = Endpoints.boot_facts(catalog,
            Shapes::ModelRef.new(provider: provider, id: model_id.to_s),
            identity: @identity, resolved: child_resolved, env: scrubbed)
          raise facts.fetch(:api_key_error) if facts[:api_key_error]
          raise Endpoints::Error, "No API key for provider \"#{provider}\"" if facts[:api_key].nil?
        end
        # I49 D5: every gate-on child gets the intercom bridge —
        # contact_supervisor appended to its tools and the instruction
        # appended to its prompt (pi applyIntercomBridgeToAgent, mode
        # "always"; never mutates the resolved spec).
        spec = Supervisor.apply_bridge(spec)
        # pi's implicit-fork fallback (tool-reference.md "Fork context
        # details"): a :fork agent with no parent session available runs
        # fresh — no preamble, no --resume.
        forked = spec[:context] == :fork && !parent_session.to_s.empty?
        task_text = forked ? "#{DEFAULT_FORK_PREAMBLE}\n\nTask:\n#{task}" : task.to_s
        deadline = normalize_deadline(timeout_ms)
        tool_deadline = positive_int(tool_timeout_ms)

        id = Agent::Session.uuidv7
        dir = File.join(@home, id)
        FileUtils.mkdir_p([dir,
                           File.join(dir, "control", "steer-requests"),
                           File.join(dir, "control", "stop-requests"),
                           File.join(dir, "control", "supervisor-requests"),
                           File.join(dir, "control", "supervisor-replies"),
                           File.join(dir, "sessions")])
        File.write(File.join(dir, "system-prompt.md"), spec[:system_prompt])

        exit_rd, exit_wr = IO.pipe
        # Law 3 — the additive box facts, recorded at spawn (the I71/I78
        # resolution seat): `model` is the resolved provider/id string,
        # `context` is pi's badge law ("fork" when the spawn resumes the
        # parent session, else "fresh"). Plus the box snapshot's flip
        # facts (ended_at/error/last_update — nil until a settle/reap).
        spawned_model = provider && model_id ? "#{provider}/#{model_id}" : nil
        spawned_at = now_ms
        record = {
          id:, agent: spec[:name], state: :running, dir:, pid: nil, pgid: nil, async: !!async,
          owned: true, # I78 Law 3: true exactly when THIS process spawned it
          # S1 — the ownership stamp's internal seat (I99): the spawning
          # session's id (S2). base_status rides it onto status.json's
          # additive "sessionId" key; it never rides box_snapshot rows or
          # any wire/tool surface (S7).
          session_id: session_owner_id,
          timed_out: false, started_at: spawned_at, tool_call_id:,
          # Port-internal keys (beyond the §2.2 public contract) that
          # #spawn_argv_and_env derives the child harness from. I81 Law 3:
          # `task` carries the RAW spawn task verbatim (the fork preamble
          # is excluded — it lives on task_text) for the status write.
          task: task.to_s,
          task_chars: task.to_s.length, tools: spec[:tools], provider:, model_id:, level:,
          timeout_ms: deadline, tool_timeout_ms: tool_deadline, parent_session: parent_session.to_s,
          fork: forked, task_text:, exit_pipe: exit_rd, exit_reader: nil, stopped: false, deadline_due: false,
          signaled: nil,
          # The I79 box seam's snapshot facts (nil-tolerant; historical dirs
          # adopted from disk without them render no badge/model).
          model: spawned_model, context: forked ? "fork" : "fresh",
          last_update: spawned_at, ended_at: nil, error: nil
        }
        write_status(record)

        begin
          argv, env = spawn_argv_and_env(record)
          out = File.open(File.join(dir, "runner.stdout.log"), "w")
          err = File.open(File.join(dir, "runner.stderr.log"), "w")
          pid = Process.spawn(env, *argv, chdir: @cwd, pgroup: true, in: File::NULL,
                              out: out, err: err, 3 => exit_wr, unsetenv_others: true)
          out.close
          err.close
          # T3: the detach thread owns the reap — the parent never
          # waitpids, so there is no early reap and no zombie.
          Process.detach(pid)
          record[:pid] = pid
          record[:pgid] = pid
          signal_state_change
          write_status(record)
          @runs << record
          signal_state_change
        rescue StandardError
          close_exit_pipe(record)
          raise
        ensure
          # The parent drops its write end NOW: the only remaining copy
          # lives in the child, so EOF on exit_rd means the child exited.
          exit_wr.close rescue nil
        end

        # The channel poller's deferred arm (I107): the boot register runs
        # at the bare seat (it can only MARK the arm), so the first
        # on-reactor seat — every spawn_run is one — starts the poll task.
        # No owned ask can exist before the first local run dir is minted,
        # so the deferred start is observably equivalent to base's
        # boot-time poller thread.
        @supervisor_channel&.ensure_poller
        arm_deadline_supervisor(record)
        unless record[:async]
          wait_for_exit(record)
          settle_run(record)
        end
        ensure_watcher if record[:async]
        record
      end

      # §2.3 — the steering inbox write + the correlated-consumption wait
      # (T1): the receipt reports :delivered ONLY on the CHILD's
      # steer-log.jsonl entry for THIS request id — never mere inbox
      # acceptance.
      def steer(id:, message:, mode: "auto", ack_timeout_ms: DEFAULT_ACK_MS)
        unless %w[steer follow_up auto].include?(mode)
          raise ArgumentError, "steer mode must be steer, follow_up, or auto (got #{mode.inspect})"
        end

        request_id = Fast::UUID.uuid_v4
        # An UNKNOWN id errors naming the active ids (§3's management
        # rule); a TERMINAL target misses (§2.3 — follow_up-on-terminal
        # is ENTRY 7's resume, cut here).
        record = find_run!(id.to_s)
        return receipt(:missed, id, request_id) if terminal?(record[:state])

        if message.to_s.bytesize > STEER_MESSAGE_CAP_BYTES
          return receipt(:failed, id, request_id,
                         "steer message exceeds #{STEER_MESSAGE_CAP_BYTES} UTF-8 bytes")
        end

        # Write the request FIRST (all modes — follow_up's file waits for
        # the child's next resume/boundary), then follow_up returns
        # queued immediately.
        ts = now_ms
        request = {"type" => "steer", "id" => request_id, "ts" => ts, "message" => message.to_s,
                   "mode" => mode, "source" => "tool"}
        begin
          atomic_write_json(File.join(steer_requests_dir(record[:dir]),
                                      "#{ts.to_s.rjust(13, "0")}-#{request_id}.json"), request)
        rescue SystemCallError => e
          return receipt(:failed, id, request_id, e.message)
        end
        return receipt(:queued, id, request_id) if mode == "follow_up"

        return receipt(:delivered, id, request_id) if consumed?(record, request_id)

        deadline = monotonic + ack_timeout_ms.to_f / 1000
        while monotonic < deadline
          return receipt(:delivered, id, request_id) if consumed?(record, request_id)
          return receipt(:missed, id, request_id) if terminal?(reconcile_run(record)[:state])
          sleep 0.05
        end
        receipt(:queued, id, request_id)
      end

      # §2.4 — stop: the request file, ≤5s graceful wait, TERM the pgroup,
      # ≤2s, KILL. The receipt text is pi byte-exact (async-stop-action.js
      # :198).
      def stop(id:)
        record = find_run!(id.to_s)
        raise ArgumentError, "async run #{record[:id]} already #{record[:state]}" if terminal?(record[:state])

        ts = now_ms
        atomic_write_json(File.join(stop_requests_dir(record[:dir]),
                                    "#{ts.to_s.rjust(13, "0")}-#{Fast::UUID.uuid_v4}.json"),
                          {"type" => "stop", "ts" => ts})
        record[:stopped] = true
        signal_state_change
        await_exit(record, STOP_GRACE_SECONDS)
        escalate(record, "TERM", TERM_GRACE_SECONDS)
        escalate(record, "KILL", POLL_INTERVAL)
        settle_run(record)
        "Stop requested for async run #{record[:id]}."
      end

      # §2.5 — disk-first status (reconcile). With id: the §7 lines for
      # one run; without: the fleet (running first, newest first).
      def status(id: nil)
        return render_status(reconcile_run(find_run!(id.to_s))) if id

        sweep_home
        list = @runs.dup
        list.each { |record| reconcile_run(record) }
        ordered = list.sort_by { |record| [record[:state] == :running ? 0 : 1, -(record[:started_at] || 0)] }
        return FLEET_EMPTY_LINE if ordered.empty?

        "Active async runs: #{ordered.size}\n\n" +
          ordered.map { |record| "- #{record[:id]} | #{record[:state]} | single | #{record[:agent]}" }.join("\n")
      end

      # The result.json Hash (or nil — unknown id / not settled yet).
      def result(id:)
        record = find_run(id.to_s)
        return nil unless record

        read_json(result_path(record))
      end

      # The registry snapshot (the §2.2 record hashes, spawn order).
      def runs
        @runs.map(&:dup)
      end

      # Any non-terminal OWNED run — the print drain's predicate (I78
      # Law 3: a foreign run adopted from disk never gates the adopter's
      # drain).
      def outstanding?
        @runs.any? { |record| record[:owned] && record[:state] == :running }
      end

      # --- I103 state-signal seam (I107 V1 mechanics) ---------------------
      # The await-loop's version read + the test-only park, riding the V1
      # wake: a plain-Integer version and a Thread::Queue timed-pop park
      # (parks a reactor FIBER; blocks a plain thread). The footprint is
      # these two methods, signal_state_change, and its call sites:
      # deleting them restores base behavior byte-for-byte (a ping with
      # no waiter is a no-op; production never waits).
      def state_version
        @state_version
      end

      # Parks until the version moves past from_version, belt-bounded (nil
      # on belt expiry with no change). Production never calls this.
      def wait_state_change(from_version, belt: 60)
        loop do
          return @state_version if @state_version > from_version

          return nil if @ready.pop(timeout: belt).nil?
        end
      end

      # §5.4 — the print agent-end drain: waits for every outstanding run
      # (each bounded by its own deadline — the supervisors enforce it),
      # the watcher recording each completion notification on the hooks
      # queue as it settles. Returns when nothing is outstanding. The
      # reconcile pass runs every sweep: at the BARE post-reactor seat
      # (bin/tart's print tail) the watcher task no longer exists (its
      # host reactor completed — I107/V2), so the drain drives settlement
      # itself through the disk-first reconcile (the dead-child leg
      # settles through the FULL processor — the notification queues
      # exactly as the watcher's live settle does).
      def drain
        ensure_watcher
        until !outstanding?
          reconcile_outstanding
          # The bare-tail scan carrier (I107): the drain runs
          # off-reactor (bin/tart's print tail), so its passes tick the
          # channel directly — the ask file pending on a still-running
          # child surfaces here when the watcher already exited.
          @supervisor_channel&.poll_once
          sleep(POLL_INTERVAL / 5.0) if outstanding?
        end
        nil
      end

      # One reconcile sweep over the still-running records (the drain's
      # settlement engine at every seat).
      def reconcile_outstanding
        @runs.select { |record| record[:owned] && record[:state] == :running }
             .each { |record| reconcile_run(record) }
      rescue StandardError
        nil # a transient read/probe error never kills the drain
      end

      # Test teardown: stop every running run (the full graceful ladder),
      # then join the watcher + supervisor threads; the I49 supervisor
      # channel stops LAST (its terminal sweep sees the settled runs).
      def shutdown
        @shutdown = true
        signal_state_change
        # I78 Law 3: the stop ladder arms ONLY owned runs — stopping a
        # foreign child from teardown would signal another session's run.
        ids = @runs.select { |record| record[:owned] && record[:state] == :running }.map { |record| record[:id] }
        ids.each do |id|
          begin
            stop(id:)
          rescue StandardError
            nil
          end
        end
        watcher = @watcher
        stop_task_quietly(watcher) # in-reactor seat: bounded cancel at the watcher's park
        timers = @supervisors
        @supervisors = []
        timers.each { |timer| stop_task_quietly(timer) }
        begin
          @supervisor_channel&.stop
        rescue StandardError
          nil
        end
        nil
      end

      # §4 — the child harness builder, PUBLIC (the gate's pin target):
      # `[argv, env]`. The argv is exactly the frozen shape; the env is
      # CLOSED (spawned with unsetenv_others — OQ-7): the parent's
      # PATH/HOME, the identity + resolved model facts, the child knobs
      # (timeouts, the runs root), nil keys omitted, NO subagents gate
      # row (the child's gate resolves ON from the settings default —
      # the I70 flip), NO MCP config. I81 Law 2: the env adds the
      # nested-grant depth picks (see child_env).
      def spawn_argv_and_env(run)
        argv = [RbConfig.ruby, bin_tart_path, "-p", run[:task_text],
                "--tools", Array(run[:tools]).join(","),
                "--system-prompt-file", File.join(run[:dir], "system-prompt.md"),
                # I81 Law 3 — the transcript path cure (argv-side ONLY;
                # agent/session.rb's <root>/sessions composition is
                # hard-frozen): the run dir ITSELF, so the Recorder lands
                # the transcript at <run-dir>/sessions/<cwd-slug>/….
                "--session-root", run[:dir],
                "--steer-inbox", steer_requests_dir(run[:dir])]
        argv += ["--resume", run[:parent_session]] if run[:fork]
        [argv, child_env(run)]
      end

      # The current parent session path (the :fork seeding source via the
      # live loop's recorder). nil when unavailable (print parents pass
      # neither kernel nor agent — their fork children fall back to
      # fresh, pi's implicit-fork fallback).
      def current_session_path
        loop = @agent.respond_to?(:call) ? @agent.call : @agent
        loop&.recorder&.path
      rescue StandardError
        nil
      end

      # The live parent recorder ID (I74 — the child sink's
      # X-Parent-Session-Id plumbing). The same @agent resolution as
      # current_session_path; nil when unavailable.
      def parent_session_id
        loop = @agent.respond_to?(:call) ? @agent.call : @agent
        loop&.recorder&.id
      rescue StandardError
        nil
      end

      # S2/D3 — the session owner id (I99 + I101): the LIVE recorder's id,
      # pi's sessionId vocabulary at tart's value seat (D1 — the recorder
      # id is tart's one cross-process session identity). The consult
      # re-resolves on every call: within one recorder's window the id is
      # stable and memoized (the I99 freeze, generalized to a
      # per-identity-window freeze); a window change (a /new or resume
      # swap — every replacement mints a FRESH recorder id,
      # agent/session.rb:402, never revisited in-process) IS the
      # replacement, recorded lazily HERE (D2 — pi records at the
      # session_start event, but tart's replacement seams live in
      # bin/tart, outside this iteration's touch set; every ownership/
      # stamping decision consults THIS method, so the chain is recorded
      # before any decision that could depend on it, by construction).
      # A nil resolution (no agent, or a transiently raising callable —
      # parent_session_id rescues) is NEVER a replacement: the memoized
      # id when one exists, else the per-boot mint, unchanged. No agent
      # threaded (print boots, bare test Managers): the boot mint
      # byte-held (the I99 fast path). The resolution itself takes no
      # lock (the standing discipline: arbitrary callable code never runs
      # under a registry lock).
      def session_owner_id
        return @boot_session_id unless @agent

        resolved = parent_session_id
        memo = @session_owner_id
        return memo || @boot_session_id unless resolved
        return memo if memo == resolved

        pruned_ids = nil
        # Re-read the memo first: consults of one swap record exactly once
        # (the loser finds the memo already moved).
        previous = @session_owner_id
        return previous if previous == resolved

        if previous
          record_session_replacement_locked(resolved, previous)
          # L4 — the prune: forget every run the new owner set does not
          # own (a normal replacement prunes nothing — the chain owns
          # the predecessors; a keep-marked replacement prunes the
          # declared session's records). The set reads the just-recorded
          # chain directly — owner_session_ids would re-enter the mutex.
          owner_set = [resolved, *@session_chains.fetch(resolved, [])]
          pruned_ids = @runs.reject { |record| owner_set.include?(record[:session_id]) }
            .map { |record| record[:id] }
          @runs.delete_if { |record| !owner_set.include?(record[:session_id]) }
        else
          # First-ever resolution arms the registry (pi's startup arm —
          # on a fresh registry this is a no-op). No prune: L4 rides
          # replacements only, and pi's start arm never prunes.
          record_session_start_locked(resolved, startup: true)
        end
        @session_owner_id = resolved
        signal_state_change
        # The channel drop runs STRICTLY AFTER the manager mutex is
        # released (the standing ordering law — no manager→channel
        # nesting ever exists under the manager lock). NO files are
        # touched: pruned asks stay on disk, examinable, never answered
        # (D5).
        @supervisor_channel&.drop_pending(pruned_ids) if pruned_ids
        resolved
      end

      # --- I101 L1 — the succession registry (pi session-succession.js
      # --- verbatim laws at the Manager seat, D1; public API, all
      # --- mutex-guarded, no callable code under the lock) ---

      # Records that new_id replaced previous_id in this process: the
      # successor inherits previous_id's chain UNLESS previous_id's work
      # was kept there (the /leave-work mark — D4), and keeps its own
      # recorded chain only when ITS work is kept (a kept session reopens
      # with its own chain). The de-dup law (pi :41-42): the chain is
      # distinct and free of the successor itself, so the bound holds real
      # predecessors. Recency + FIFO at pi's bounds; then the mark on
      # previous_id is released — the mark is spent (D4).
      def record_session_replacement(new_id, previous_id)
        record_session_replacement_locked(new_id, previous_id)
      end

      # Records a session start: with startup, the session drops its own
      # chain AND its kept mark (a startup replaces no session — whoever
      # replaced it took those runs over); ALWAYS the session is removed
      # from every chain — a session live in this process is inherited by
      # no one (pi recordSessionStart, verbatim).
      def record_session_start(id, startup:)
        record_session_start_locked(id, startup:)
      end

      # The operator leaves THIS session's work behind (/leave-work, D4):
      # its successor inherits nothing, and the session keeps its own
      # chain when it is reopened. The mark lasts until it is released (a
      # replacement spends it).
      def keep_session_work(id)
        @kept_work.delete(id)
        @kept_work << id
        @kept_work.shift while @kept_work.size > MAX_RECORDED_SESSIONS
        signal_state_change
        nil
      end

      # The not-left arm (pi releaseSessionWork): whoever replaces this
      # session next inherits as usual.
      def release_session_work(id)
        @kept_work.delete(id)
        signal_state_change
        nil
      end

      # The sessions this process replaced on the way to id, newest first
      # (pi inheritedSessionIds); their runs belong to id.
      def inherited_session_ids(id)
        @session_chains.fetch(id, []).dup
      end

      # The owner SET (pi run-ownership.js): the session itself, then its
      # inherited chain — membership, not scalar equality, is the
      # admission law (L3).
      def owner_session_ids
        current = session_owner_id
        [current, *inherited_session_ids(current)].uniq.freeze
      end

      # I100 L1 — the awaited-window consult (pi's blockingWorkflowChildren):
      # the only spawn path for a foreground run is the subagent tool
      # call's blocking wait, so an async:false record in @runs with state
      # :running IS the parent's blocked await — exactly for that window
      # (spawn_run appends the record then blocks in wait_for_exit;
      # interrupts settle the record stopped inside the wait's rescue).
      # The registry read is a plain no-lock read since I107; the CALLER
      # (the channel's poll task, via register's predicate) invokes it
      # OUTSIDE every lock.
      def foreground_run_awaited?(run_id)
        id = run_id.to_s
        @runs.any? { |record| record[:id] == id && record[:async] == false && record[:state] == :running }
      end

      private

      # I103 — the state-signal broadcast (additive observability): the
      # tail of every observed run-record mutation funnel (the spawn
      # registrations, the pid/pgid stamp, stopped/signaled flags, the
      # settle's terminal flip + notification, every reap leg, the
      # deadline flags, the watcher/shutdown lifecycle, the succession
      # registry writes). The V1 wake: bump the plain-Integer version,
      # then ping BOTH paths — the direct queue push (the proven
      # cross-thread wake) and, when a scheduler is present on the
      # producer's thread, the scheduler-ready rider (Notification::Signal
      # 's mechanism) — honoring the standing same-thread lost-wakeup
      # claim. A ping with no waiter is a no-op.
      def signal_state_change
        @state_version += 1
        @ready.push(:wake)
        Fiber.scheduler&.push(::Tart::Wake.new(@ready, :wake))
        nil
      end

      # --- I101 — the registry's internals (the public API and
      # --- the identity consult drive these as same-reactor funnels —
      # --- no scheduler-visible suspension inside any funnel, the V4
      # --- no-yield law; no public method nests a funnel)

      def record_session_replacement_locked(new_id, previous_id)
        inherited = kept_work?(previous_id) ? [] : [previous_id, *@session_chains.fetch(previous_id, [])]
        own = kept_work?(new_id) ? @session_chains.fetch(new_id, []) : []
        # pi :41-42 — Resuming back and forth can revisit a session: keep
        # the chain distinct and free of the session itself, so the bound
        # holds real predecessors and discovery never scans one session
        # twice. (Unreachable through the lazy consult — recorder ids are
        # never revisited in-process — kept for law-faithfulness, D2.)
        chain = (inherited + own).uniq.reject { |id| id == new_id }.first(MAX_INHERITED_SESSIONS)
        @session_chains.delete(new_id)
        @session_chains[new_id] = chain
        @session_chains.shift while @session_chains.size > MAX_RECORDED_SESSIONS
        @kept_work.delete(previous_id) # the mark is spent (D4)
        signal_state_change
      end

      def record_session_start_locked(id, startup:)
        if startup
          @session_chains.delete(id)
          @kept_work.delete(id)
        end
        @session_chains.each_key do |key|
          chain = @session_chains[key]
          @session_chains[key] = chain - [id] if chain.include?(id)
        end
        signal_state_change
      end

      def kept_work?(id)
        @kept_work.include?(id)
      end

      # --- spawn internals ---

      def child_env(run)
        key = ->(suffix) { Identity.env_key(@identity, suffix) }
        # I73: the pick source is the scrubbed parent env — under a
        # bundle-exec'd parent the raw PATH carries bundler's bin dir
        # PREPENDED (shared_helpers.rb#set_path); the scrub restores the
        # user's shell PATH from bundler's own BUNDLER_ORIG_* records.
        # The pick list is byte-unchanged, and the law touches bundler
        # keys only, so every <IDENTITY>_* pick reads identically to the
        # pre-I73 @env reads (the child still re-bundles itself —
        # bin/tart's BUNDLE_GEMFILE ||= boot).
        source = ChildEnv.scrub(@env.to_h)
        env = {}
        env["PATH"] = source["PATH"] if source["PATH"]
        env["HOME"] = source["HOME"] if source["HOME"]
        # The bootstrap key rides LITERALLY TART_IDENTITY (identity.rb: the
        # identity key cannot depend on its own output — the child's
        # resolve_identity reads only this literal before any namespace is
        # knowable). The pre-I69 namespaced <IDENTITY>_IDENTITY write was a
        # dead key nothing read — it only worked while DEFAULT was "pi";
        # the I69 flip exposed it (the child clean-aborted on TART_API_KEY).
        env[Identity::ENV_KEY] = @identity
        # I120: the parent's BOOT endpoint facts NO LONGER ride the child
        # env — the fallback tier DEFEATED the child's own block resolution
        # at its boot (an openrouter-pinned child under a zai parent posted
        # the openrouter id to api.z.ai with the zai key; both directions
        # broken — the I49 §3b pick-list shape superseded, itemized). The
        # EXPLICIT parent-env tier still propagates and still wins (a
        # legitimate user override); otherwise the child resolves its own
        # pinned provider's block through the same registry at its own boot.
        api_key = source[key.("API_KEY")]
        env[key.("API_KEY")] = api_key if api_key
        api_base = source[key.("API_BASE")]
        env[key.("API_BASE")] = api_base if api_base
        env[key.("MODEL")] = run[:model_id] if run[:model_id]
        env[key.("PROVIDER")] = run[:provider] if run[:provider]
        env[key.("MODEL_REASONING")] = source[key.("MODEL_REASONING")] if source[key.("MODEL_REASONING")]
        env[key.("THINKING_LEVEL")] = run[:level] if run[:level]
        env[key.("CONTEXT_WINDOW")] = source[key.("CONTEXT_WINDOW")] if source[key.("CONTEXT_WINDOW")]
        env[key.("TOOL_TIMEOUT_MS")] = run[:tool_timeout_ms].to_s if run[:tool_timeout_ms]
        # The child self-deadline (T2 both-sides): the deadline EPOCH —
        # Print.run arms sleep(remaining) → TERM on its own pgroup.
        env[key.("RUN_DEADLINE_MS")] = (run[:started_at] + run[:timeout_ms]).to_s if run[:timeout_ms]
        env[key.("SUBAGENTS_HOME")] = @home
        # I49 — the intercom channel (Spec §3d): the run-dir control dir +
        # the agent label for the surfaced ask. UNCONDITIONAL: the run-dir
        # mkdir always creates the channel dirs, so the child's tool is
        # never inert in a real child.
        env[key.("SUPERVISOR_CHANNEL")] = File.join(run[:dir], "control")
        env[key.("SUBAGENTS_AGENT")] = run[:agent]
        # I81 Law 2 — the nested-grant depth picks, written ALWAYS (the
        # closed pick list grows EXACTLY these two keys; the nil-omission
        # rules don't apply): the child's own depth is the parent's + 1
        # and it inherits the parent's max (pi resolveChildDepth /
        # resolveChildMaxSubagentDepth — types.js:196-201).
        env[key.("SUBAGENTS_DEPTH")] = (@subagent_depth + 1).to_s
        env[key.("SUBAGENTS_MAX_DEPTH")] = @subagent_max_depth.to_s
        # I74 — the session-sink child capture (AC4): the pi extension's
        # known boundary (foreground subagent children never load ambient
        # extensions) closed natively — the child IS a full tart boot, and
        # these five identity-namespaced picks arm its own sink. HOST/
        # TOKEN/DISABLED are present-non-empty pass-throughs from the
        # scrubbed source env (env-configured parents propagate;
        # FILE-configured parents need no pick — the child reads the same
        # file via its HOME); AGENT_NAME is the run's agent label
        # (unconditional — pi-subagents tags prompts, the port plumbs the
        # label, keeping the child LLM wire untouched); PARENT_SESSION_ID
        # is the live parent recorder id (the same @agent resolution
        # current_session_path uses; nil → key omitted).
        sink_host = source[key.("SESSION_SINK_HOST")]
        env[key.("SESSION_SINK_HOST")] = sink_host if sink_host && !sink_host.empty?
        sink_token = source[key.("SESSION_SINK_TOKEN")]
        env[key.("SESSION_SINK_TOKEN")] = sink_token if sink_token && !sink_token.empty?
        sink_disabled = source[key.("SESSION_SINK_DISABLED")]
        env[key.("SESSION_SINK_DISABLED")] = sink_disabled if sink_disabled && !sink_disabled.empty?
        env[key.("SESSION_SINK_AGENT_NAME")] = run[:agent]
        parent_id = parent_session_id
        env[key.("SESSION_SINK_PARENT_SESSION_ID")] = parent_id if parent_id
        # I80 encoding hygiene — Law 1, the child locale law. pi-subagents
        # passes the FULL parent env to its children
        # (async-execution.js:503); this closed pick list (the I73/I48 OQ-7
        # design) was the ONE child-spawn arm that dropped LANG/LC_*, so a
        # locale-less parent chain booted the child runner with
        # Encoding.default_external = US-ASCII and every non-ASCII byte
        # crossing the boundary mangled. The pick list grows ONLY these
        # keys (the CLOSED-env design stays; the I73 scrub above strips
        # bundler keys only — locale keys pass through it untouched).
        source.each do |locale_key, locale_value|
          next unless locale_key == "LANG" || locale_key.match?(/\ALC_/)
          next if locale_value.nil? || locale_value.empty?

          env[locale_key] = locale_value
        end
        # The UTF-8 floor (the declared BRIEF §5.1 mechanism deviation —
        # pi never needed it, node is UTF-8-native): MRI/setlocale charset
        # precedence is LC_ALL > LC_CTYPE > LANG, so when the effective
        # charset key is absent or non-UTF-8, a present LC_ALL is itself
        # overridden (it would mask LC_CTYPE), else LC_CTYPE is set (it
        # masks a non-UTF-8 LANG, which stays untouched). LANG is never
        # invented.
        effective = env["LC_ALL"] || env["LC_CTYPE"] || env["LANG"]
        unless effective&.match?(/UTF-?8\z/i)
          env[env.key?("LC_ALL") ? "LC_ALL" : "LC_CTYPE"] = UTF8_LOCALE
        end
        env
      end


      def bin_tart_path
        File.expand_path("../../../bin/tart", __dir__)
      end

      # I120 provider-swap: the LIVE parent pair first (pi's children follow
      # the parent's current model) — the threaded agent callable's
      # current_model_pair reader, so an unpinned child of a parent that
      # switched mid-session spawns on the CURRENT pair, not the frozen
      # boot env. The env read stays as the fallback (print parents pass no
      # agent; bare test Managers; the pre-loop window) — byte-held there.
      def parent_model_pair
        loop = @agent.respond_to?(:call) ? @agent.call : @agent
        pair = loop&.current_model_pair if loop&.respond_to?(:current_model_pair)
        return pair if pair && pair[0] && pair[1]

        key = ->(suffix) { Identity.env_key(@identity, suffix) }
        [@env[key.("PROVIDER")], @env[key.("MODEL")], @env[key.("THINKING_LEVEL")]]
      end

      def normalize_deadline(value)
        int = value.nil? ? DEFAULT_TIMEOUT_MS : Integer(value)
        int.positive? ? int : nil # 0/nil = unbounded (T2's first kind)
      rescue ArgumentError, TypeError
        raise ArgumentError, "timeout_ms must be an integer (got #{value.inspect})"
      end

      def positive_int(value)
        return nil if value.nil?

        int = Integer(value)
        raise ArgumentError, "tool_timeout_ms must be an integer (got #{value.inspect})" if int.negative?

        int.positive? ? int : nil
      rescue ArgumentError, TypeError
        raise ArgumentError, "tool_timeout_ms must be an integer (got #{value.inspect})"
      end

      # --- lifecycle internals ---

      def terminal?(state)
        TERMINAL_STATES.include?(state.to_s)
      end

      # The foreground tool worker's blocking wait (§2.2): bounded select
      # on the child-held sentinel pipe — EOF means the child exited —
      # with the cancellation checkpoints (a parent-interrupt kills the
      # child's pgroup, the Bash-tool discipline). Process.detach owns
      # the reap; this loop never waitpids.
      def wait_for_exit(record)
        pipe = record[:exit_pipe]
        loop do
          Fast::Completions::Cancellation.check
          break if pipe.nil? || pipe.wait_readable(0.05)
        end
      rescue Fast::Completions::CancelledError, Async::Cancel
        # A parent-interrupt cancels the delegation: kill the child's
        # pgroup, settle the run stopped, and propagate (the bash tool's
        # cancellation discipline).
        kill_process_group(record[:pid], "KILL")
        record[:stopped] = true
        begin
          await_exit(record, TERM_GRACE_SECONDS)
          settle_run(record)
        rescue StandardError
          nil
        end
        raise
      end

      def await_exit(record, seconds)
        deadline = monotonic + seconds
        sleep 0.05 while monotonic < deadline && !exited?(record) && !terminal?(record[:state])
      end

      def escalate(record, signal, grace)
        return if exited?(record) || terminal?(record[:state])

        kill_process_group(record[:pid], signal)
        record[:signaled] = signal == "TERM" ? 15 : 9
        signal_state_change
        await_exit(record, grace)
      end

      # Negative-pid kill hits the whole group; fall back to the child
      # alone if the group is gone (the bash tool's idiom).
      def kill_process_group(pid, signal)
        Process.kill("-#{signal}", pid)
      rescue Errno::ESRCH, Errno::EPERM
        begin
          Process.kill(signal, pid)
        rescue Errno::ESRCH, Errno::EPERM
          nil
        end
      end

      # Observed exit (T3): ESRCH on BOTH pid and pgid — the detach
      # thread reaped, so the pid is unrecoverably gone. A live pid (or
      # an unkillable one — EPERM) keeps the run running.
      def exited?(record)
        return true unless record[:pid]

        [record[:pid], record[:pgid]].all? do |pid|
          Process.kill(0, pid)
          false
        rescue Errno::ESRCH
          true
        rescue Errno::EPERM
          false
        end
      end

      # The terminal processor (§2.1/§2.2): read the child's output,
      # write result.json BEFORE the terminal status flip, then flip the
      # in-memory state; async runs notify (§2.6) under the SAME mutex as
      # the flip so `outstanding? == false` implies the notification is
      # queued (no observation window between the two).
      def settle_run(record)
        return record if terminal?(record[:state])

        output = read_output(record)
        error_line = first_error_line(record)
        # The deadline flag rides BOTH sides (T2): the parent supervisor
        # sets it explicitly; when only the CHILD self-deadline fired,
        # the settle observes it from the clock (the child may die by
        # its own TERM a hair before the parent flags).
        timed_out = record[:deadline_due] == true || deadline_expired?(record)
        if timed_out && !record[:deadline_due]
          record[:deadline_due] = true
          record[:timed_out] = true
        end
        parent_killed = record[:stopped] == true || timed_out || record[:signaled]
        # The print-mode invariant stands in for the unreadable exit
        # status (the detach owns the reap — no waitpid): the final
        # response reaches stdout only on a clean run; errors go to
        # stderr and stdout stays empty.
        success = !parent_killed && !output.empty?
        state = parent_killed ? :stopped : (success ? :completed : :failed)

        result = {"output" => output, "success" => success, "timedOut" => timed_out}
        result["error"] = error_line if !success && error_line
        result["signal"] = record[:signaled] if record[:signaled]
        atomic_write_json(result_path(record), result) # BEFORE the flip

        payload = base_status(record).merge(
          "state" => state.to_s,
          "lastUpdate" => now_ms,
          "endedAt" => now_ms,
          "timedOut" => timed_out,
          "outputFile" => result_path(record)
        )
        payload["error"] = error_line if !success && error_line
        payload["signal"] = record[:signaled] if record[:signaled]
        atomic_write_json(status_path(record), payload)

        record[:state] = state
        record[:timed_out] = timed_out
        # Law 3 — the box snapshot's flip facts, recorded at the settle.
        now = now_ms
        record[:last_update] = now
        record[:ended_at] = now
        record[:error] = error_line
        # JUDGE FIX (post-merge, recorded in the verdict): the notification
        # must queue INSIDE this mutex — the state flip above was observable
        # before send_next_turn ran, so `drain`'s outstanding? poll could
        # return in that window and the print flush would see an empty
        # queue (leg B flaked 1-in-3 under the loaded rake suite exactly
        # here). Hooks#send_next_turn is a leaf queue-append (own mutex, no
        # callbacks) — safe under this lock. With this, `outstanding? ==
        # false` REALLY implies the notification is queued, as the comment
        # below always claimed.
        notify_completion(record) if record[:owned] && record[:async]
        # I103 — the settle's broadcast (the terminal flip + the
        # notification are both visible; THE reap/terminal event).
        signal_state_change
        close_exit_pipe(record)
        kick_box_draw
        record
      end

      # Disk-first reconcile (§2.1/§2.5 — T3): a non-terminal run whose
      # result.json + terminal status.json are BOTH on disk adopts the
      # terminal state even if the watcher never saw it live; an observed
      # exit settles through the full processor. I78 Law 2/3: a NON-OWNED
      # record routes through the reap seam instead — never settle_run,
      # never a notification into the adopter's session.
      def reconcile_run(record)
        return reap_run(record) unless record[:owned]

        return record if terminal?(record[:state])

        disk = read_json(status_path(record))
        if disk.is_a?(Hash) && TERMINAL_STATES.include?(disk["state"]) && File.file?(result_path(record))
          record[:state] = disk["state"].to_sym
          record[:timed_out] = disk["timedOut"] == true
          signal_state_change
          adopt_box_facts(record, disk)
          close_exit_pipe(record)
        elsif exited?(record)
          settle_run(record)
        end
        record
      end

      def close_exit_pipe(record)
        # I124 (M3): the record's exit reader stops FIRST, then the pipe —
        # every settle funnel (the watcher's re-scan, the stop ladder, the
        # deadline backstop, the reconcile pass, shutdown) leaves no parked
        # reader behind, and a terminal record is never re-armed.
        stop_task_quietly(record[:exit_reader])
        record[:exit_reader] = nil
        record[:exit_pipe]&.close rescue nil
        record[:exit_pipe] = nil
      end

      # --- the watcher (§2.6) ---

      # I107 (T8/V2): the watcher is a TRANSIENT task on the host reactor
      # (never holds the reactor open; the teardown cancel is its unwind).
      # I124 (M3): each watcher instance carries ONE exit-event queue (the
      # bash tool's reaper handoff idiom — Async::Queue): ONE transient
      # reader task per RUNNING record, armed ONCE and tracked on the
      # record, pushes the record at the child's death EOF, and the
      # watcher pops. The deadline backstop rides the same loop's sweep
      # (the deadline supervisors arm their own timer tasks below). An
      # off-reactor seat (the bare print tail) spawns nothing — the
      # drain's reconcile pass covers settlement there.
      def ensure_watcher
        return if @shutdown || @watcher&.alive?

        task = Async::Task.current? or return
        @exits = Async::Queue.new
        @watcher = task.async(transient: true) { watch_loop }
        signal_state_change
      end

      def watch_loop
        loop do
          records = @runs.select { |record| record[:state] == :running }
          break if records.empty?

          # One reader per running record, armed ONCE (tracked on the
          # record — re-arming returns early while the reader is alive).
          records.each { |record| arm_exit_reader(record) }

          # The event-queue park (I124 M3): the FIRST exit EOF pushes its
          # record and wakes the pop at once, regardless of sibling pipes
          # still open; POLL_INTERVAL bounds the pop as the sweep cadence
          # (the deadline backstop + the belt-and-braces exit sweep ride
          # the re-scan below, exactly the base cadence). The popped value
          # is only the wake — the re-scan decides (a record that settled
          # by another path is skipped; a push that raced a settle is a
          # stale wake, never a settle). Async::Cancel lands HERE when the
          # host reactor completes around a parked watcher (the transient
          # task outlives its run task as a root child, and the scheduler
          # close cancels it at the park): the rescue turns the cancel
          # into the FINAL settle pass instead of a lost settle (M8) —
          # the re-scan below observes the exit through exited? and
          # settles it on this fiber, exactly the base's behavior, whose
          # wait park swallowed the same cancel through wait_task_quietly.
          # Async::Cancel is an Exception, never a StandardError — a bare
          # rescue would unwind the watcher and drop the settle.
          begin
            @exits.pop(timeout: POLL_INTERVAL)
          rescue Async::Cancel
            nil # the host's teardown cancel: the re-scan below is the final pass
          end

          # Re-scan: exited records settle through the full processor; the
          # sweep covers exits whose push was lost (a cancelled reader) and
          # the deadline backstop (both-sides T2). The channel's scan
          # rides every pass too (the I107 drain-phase carrier): the
          # loop reactor's poll task is reaped at the root's completion,
          # so the watcher's cadence is what scans a child's ask file
          # through the run's remaining life (pending asks surface —
          # a terminal run's ask never does, pi's lifecycle).
          @supervisor_channel&.poll_once
          records = @runs.select { |record| record[:state] == :running }
          records.each do |record|
            # Deadline backstop (arms here too when the §2.2 supervisor
            # task is absent/disarmed — both-sides T2). I78 Law 2/3: a
            # non-owned record routes through the reaper — disk-only
            # convergence, no notification.
            enforce_deadline(record) if deadline_due?(record)
            next unless record[:state] == :running && exited?(record)

            record[:owned] ? settle_run(record) : reap_run(record)
          end
        end
      rescue StandardError
        sleep 0.05 # a transient IO error never kills the watcher
        retry
      end

      # The record's ONCE-armed exit reader (I124 M3): one transient task
      # per running record, tracked on the record — re-arming returns
      # early while the reader is alive (never per pass). It parks on the
      # exit pipe's readpartial (the I78 evented wake — the child's death
      # EOFs the pipe, raising EOFError here) and pushes the record into
      # the watcher's event queue. IOError (a pipe closed by a settle
      # path) pushes too — a stale wake is harmless: the watcher's
      # re-scan skips terminal records. A reader left behind by a
      # COMPLETED host reactor is a dead task — alive? is false for it,
      # so the next live watcher re-arms and settles the exited record
      # itself (M8; a dead reactor's task is not "alive" for re-arm
      # purposes).
      def arm_exit_reader(record)
        return if record[:exit_reader]&.alive?
        return unless record[:exit_pipe]

        exits = @exits
        record[:exit_reader] = Async::Task.current.async(transient: true) do
          begin
            record[:exit_pipe].readpartial(1)
          rescue EOFError, Errno::EIO, IOError
            nil
          end
          exits.push(record)
        end
      end

      # Wait on a task being stopped; a failed/cancelled unwind never
      # kills the caller (the StandardError rescue stays the discipline).
      def wait_task_quietly(task)
        task.wait
      rescue Async::Cancel, StandardError
        nil
      end

      # Bounded stop of a still-parked reader/timer task: the Cancel lands
      # at its park (the pipe read or the sleep — the D2 unwind discipline).
      def stop_task_quietly(task)
        return unless task&.alive?
        # A cross-thread Task#stop is structurally impossible (async raises
        # through Fiber.scheduler, which is nil at the bare seat): the task
        # belongs to a foreign host reactor, and that reactor's own
        # teardown cancel is its unwind (the D2 discipline). Only the
        # on-reactor seat stops.
        return unless Fiber.scheduler

        task.stop
        wait_task_quietly(task)
      end

      def deadline_due?(record)
        record[:timeout_ms] && !record[:deadline_due] && deadline_expired?(record)
      end

      def deadline_expired?(record)
        !!(record[:timeout_ms] && now_ms >= record[:started_at] + record[:timeout_ms])
      end

      # The deadline path (§2.2): stop request → 5s → TERM → 2s → KILL;
      # state stopped + timedOut (pi's terminal vocabulary — OQ-6).
      def enforce_deadline(record)
        record[:deadline_due] = true
        record[:timed_out] = true
        signal_state_change
        write_stop_request(record)
        await_exit(record, STOP_GRACE_SECONDS)
        escalate(record, "TERM", TERM_GRACE_SECONDS)
        escalate(record, "KILL", POLL_INTERVAL)
        settle_run(record)
      end

      # The bounded ladder's cooperative waits: the checkpoint sleeps park
      # the fiber (cooperative under the reactor; the bare seat blocks its
      # own thread exactly as today's tail does — bin/tart:366). Kept as
      # the seat-portable ladder: task timers cannot run at the bare
      # manager.shutdown seat, and the ladder's observable (grace → TERM
      # → grace → KILL timings) is frozen behavior.
      def arm_deadline_supervisor(record)
        return unless @arm_deadline_supervisor && record[:timeout_ms]

        task = Async::Task.current? or return # off-reactor: the watcher's sweep is the backstop
        timer = task.async(transient: true) do
          remaining = record[:started_at] + record[:timeout_ms] - now_ms
          sleep(remaining / 1000.0) if remaining.positive?
          next if terminal?(record[:state]) || exited?(record)

          enforce_deadline(record)
        end
        @supervisors << timer
      end

      def write_stop_request(record)
        ts = now_ms
        atomic_write_json(File.join(stop_requests_dir(record[:dir]),
                                    "#{ts.to_s.rjust(13, "0")}-#{Fast::UUID.uuid_v4}.json"),
                          {"type" => "stop", "ts" => ts})
      rescue SystemCallError
        nil
      end

      # --- the reaper (I78 — pi stale-run-reconciler.js, read-path synchronous) ---

      # Law 1 — the fleet sweep (pi async-status.js :373/:436): the fleet
      # read reconciles the runs root BEFORE listing. Best-effort
      # discipline: an unreadable status.json / a non-run dir is skipped,
      # never fatal; terminal foreign history is NOT adopted (the fleet
      # must not flood); a NON-TERMINAL unknown dir is adopted via the
      # existing disk_find (dedupe unchanged) and reaped synchronously,
      # in-line, once per fleet read. I124 (M1): an OWNED record is never
      # handed to the reaper — disk_find returns this process's own live
      # record for its own dirs, and an owned run converges through the
      # watcher / reconcile_run → settle_run → notify_completion only
      # (the ≤5 s box sweep can no longer fabricate a stale-run failure
      # for a child that finished its work). NO new thread — the sweep
      # lives on the read path only; the watcher stays the one background
      # task.
      def sweep_home
        Dir.children(@home).sort.each do |child|
          dir = File.join(@home, child)
          next unless File.directory?(dir)

          disk = read_json(File.join(dir, "status.json"))
          next unless disk.is_a?(Hash) && disk["state"].is_a?(String)
          next if TERMINAL_STATES.include?(disk["state"])

          # S3 — session-scoped discovery (pi async-status.js :445-456,
          # "session-scoped discovery does not own foreign runs"): a
          # FOREIGN or unstamped dir is skipped BEFORE any adoption — no
          # in-memory record, no disk write, ever (the reaper never
          # touches another session's run; the two-parents-one-dir race is
          # unreachable because owner ids are unique per process, D3/D6).
          next unless owned_status?(disk)

          record = disk_find(child)
          # I124 (M1): the guard is the fix — an owned record (disk_find's
          # return-existing dedupe) rides the watcher / reconcile_run (the
          # owned path), never the reaper.
          reap_run(record) if record && !record[:owned]
        end
      rescue StandardError
        nil # a broken runs root never blocks the fleet list
      end

      # Law 2 — the convergence seam for NON-OWNED records (a foreign run
      # this process never spawned, adopted from disk). pi's exact order:
      # (d) already-terminal-on-disk adopts the state, writes nothing;
      # (a) an existing result.json is AUTHORITATIVE (result-derive —
      # write ONLY the atomic status flip, the crash-between-writes
      # recovery); (b) a dead pid (ESRCH on BOTH pid and pgid — the
      # existing exited? law; EPERM = live, never converged) fabricates
      # the failed repair, result BEFORE the flip; (c) a live or
      # unprobeable pid is left byte-identical. Never settle_run — no
      # notification, no first-stderr-line story: the adopter never
      # speaks for a run it did not spawn.
      def reap_run(record)
        # I124 (M2): an OWNED record is refused UP FRONT — it routes to
        # reconcile_run (the owned path: the disk-first adoption or the
        # full settle processor), never a reaper leg. I78 Law 2/3: the
        # legs below stay VERBATIM and reachable only for NON-OWNED
        # records (an adopter never speaks for a run it did not spawn;
        # a run this process spawned settles through settle_run and
        # speaks for itself). reconcile_run's own
        # `return reap_run(record) unless record[:owned]` is the mirror:
        # the two never recurse for one ownership value.
        return reconcile_run(record) if record[:owned]

        return record if terminal?(record[:state])

        disk = read_json(status_path(record))
        if disk.is_a?(Hash) && TERMINAL_STATES.include?(disk["state"]) && File.file?(result_path(record))
          return adopt_terminal_disk(record, disk)
        end

        if File.file?(result_path(record))
          result = read_json(result_path(record))
          # An UNREADABLE result is not authority — fall through to the
          # pid probe (a live pid is never converged, never fabricated
          # over; a dead one gets the honest repair).
          return reap_from_result(record, disk, result) if result.is_a?(Hash)
        end

        return record unless exited?(record)

        reap_dead_repair(record)
      end

      # Leg (d): the existing reconcile_run first leg, unchanged — adopt
      # the terminal disk state, write nothing.
      def adopt_terminal_disk(record, disk)
        record[:state] = disk["state"].to_sym
        record[:timed_out] = disk["timedOut"] == true
        signal_state_change
        adopt_box_facts(record, disk)
        close_exit_pipe(record)
        kick_box_draw
        record
      end

      # Law 3 — pass the disk status's additive box facts onto the record
      # (nil/legacy tolerance: absent keys leave the record's values — a
      # historical dir without the fields renders no badge/model, never
      # raises). Read-path only; the on-disk vocabulary is untouched.
      def adopt_box_facts(record, disk)
        record[:model] = disk["model"] if disk["model"]
        record[:context] = disk["context"] if disk["context"]
        record[:last_update] = disk["lastUpdate"] if disk["lastUpdate"]
        record[:ended_at] = disk["endedAt"] if disk["endedAt"]
        record[:error] = disk["error"] if disk["error"]
        record
      end

      # Leg (a) — pi terminalStatusFromResult: derive the terminal state
      # from the authoritative result (success → completed; !success &&
      # timedOut → stopped; else failed) and write ONLY the status flip
      # (lastUpdate/endedAt now, error from the result's error when
      # present, timedOut from the result). result.json is NEVER
      # rewritten on this leg. The flip merges over the on-disk status
      # (pi's spread) so legacy/unknown fields pass through untouched.
      def reap_from_result(record, disk, result)
        state = if result["success"] then "completed"
                elsif result["timedOut"] == true then "stopped"
                else "failed"
                end
        now = now_ms
        base = disk.is_a?(Hash) ? disk : base_status(record)
        payload = base.merge("state" => state, "lastUpdate" => now, "endedAt" => now,
                             "timedOut" => result["timedOut"] == true)
        payload["error"] = result["error"] if result["error"]
        atomic_write_json(status_path(record), payload)
        record[:state] = state.to_sym
        record[:timed_out] = result["timedOut"] == true
        record[:last_update] = now
        record[:ended_at] = now
        record[:error] = result["error"]
        signal_state_change
        kick_box_draw
        record
      end

      # Leg (b) — pi writeFailedRepair: the dead-pid repair. result.json
      # FIRST (atomic temp+rename — the frozen watcher-compatible
      # discipline), THEN the atomic status.json flip to "failed" — a
      # poller watching status.json observes running → failed. The
      # message is pi's BYTE-PINNED base + the stderr-tail diagnostics;
      # nil/legacy status fields (startedAt: null, missing keys) ride
      # base_status's nil-tolerant shape and never raise; pid stays
      # recorded verbatim (pi keeps it; a nil pid reads "unknown", pi's
      # own interpolation fallback).
      def reap_dead_repair(record)
        pid = record[:pid] || "unknown"
        message = "Async runner process #{pid} exited or disappeared before writing a result. " \
                  "Marked run failed by stale-run reconciliation."
        diagnostics = stderr_tail_diagnostics(record)
        message = "#{message}\n\nRunner stderr tail:\n#{diagnostics}" if diagnostics

        result = {"output" => read_output(record), "success" => false, "timedOut" => false, "error" => message}
        atomic_write_json(result_path(record), result) # BEFORE the flip

        now = now_ms
        payload = base_status(record).merge(
          "state" => "failed",
          "lastUpdate" => now,
          "endedAt" => now,
          "timedOut" => false,
          "error" => message
        )
        atomic_write_json(status_path(record), payload)
        record[:state] = :failed
        record[:timed_out] = false
        record[:last_update] = now
        record[:ended_at] = now
        record[:error] = message
        signal_state_change
        kick_box_draw
        record
      end

      # pi readRunnerStartupDiagnostics (stale-run-reconciler.js :27-52):
      # read ≤64KB from the END of runner.stderr.log, take the LAST 30
      # lines, truncate past 4000 chars to the last 4000 + the marker.
      # nil when the log is absent/empty/unreadable — diagnostics are
      # best-effort, never fatal.
      def stderr_tail_diagnostics(record)
        path = File.join(record[:dir], "runner.stderr.log")
        return nil unless File.file?(path)

        size = File.size(path)
        return nil if size <= 0

        content = File.open(path, "r") do |file|
          file.seek([0, size - 64 * 1024].max)
          file.read(64 * 1024)
        end.to_s.strip
        return nil if content.empty?

        lines = content.split(/\r?\n/).last(30).join("\n")
        return "#{lines.chars.last(4000).join}\n[stderr tail truncated]" if lines.length > 4000

        lines
      rescue StandardError
        nil
      end

      # --- registry lookup ---

      def find_run(id)
        hit = @runs.find { |record| record[:id] == id }
        return hit if hit

        disk_find(id)
      end

      def find_run!(id)
        find_run(id) || begin
          known = @runs.map { |record| record[:id] }
          raise ArgumentError,
                "unknown subagent run #{id.inspect}. Active runs: #{known.empty? ? "(none)" : known.join(", ")}."
        end
      end

      # A run unknown to this process's registry but present on disk (the
      # stale-run-reconciler discipline — T3): synthesized from its
      # status.json and adopted into the registry. I78 Law 3: the
      # synthesis carries owned: false — the adopter never speaks for a
      # run it did not spawn.
      # S3/S4 — the ownership guard (pi run-ownership.js ownsRun): the
      # on-disk status must carry a String "sessionId" in THIS Manager's
      # owner SET — the live session plus its inherited chain (I101 L3:
      # membership, not scalar equality, so a predecessor's stamped runs
      # stay owned across a replacement). An unstamped dir is foreign to
      # everyone (D6 — legacy dirs are tolerated, never rewritten).
      def owned_status?(status)
        status["sessionId"].is_a?(String) && owner_session_ids.include?(status["sessionId"])
      end

      def disk_find(id)
        dir = File.join(@home, id)
        status = read_json(File.join(dir, "status.json"))
        return nil unless status.is_a?(Hash)
        # S4 — scoped admission (pi resolveTargetedAsyncRun :134-138): a
        # foreign or unstamped id is an UNKNOWN id — nil here makes
        # targeted status/result/steer/stop take the existing unknown-id
        # path (find_run!'s ArgumentError) before any write or signal (D4).
        return nil unless owned_status?(status)

        record = {
          id: status["id"].to_s, agent: status["agent"].to_s,
          state: status["state"].to_s.to_sym, dir:, pid: status["pid"], pgid: status["pid"],
          async: true, owned: false,
          timed_out: status["timedOut"] == true, started_at: status["startedAt"],
          tool_call_id: status["toolCallId"], exit_pipe: nil, exit_reader: nil, stopped: false,
          deadline_due: false, signaled: nil,
          # Law 3 — the additive box facts ride the synthesis (nil-tolerant:
          # a historical dir without them renders no badge/model).
          model: status["model"], context: status["context"],
          # S1 — the stamp rides the synthesis from disk, so the settle/reap
          # flips (base_status merges) preserve it verbatim.
          session_id: status["sessionId"],
          last_update: status["lastUpdate"], ended_at: status["endedAt"], error: status["error"]
        }
        existing = @runs.find { |candidate| candidate[:id] == record[:id] }
        return existing if existing

        @runs << record
        record
      end

      # --- notifications (§2.6 + §7) ---

      def notify_completion(record)
        state = record[:state].to_s
        output = read_json(result_path(record))&.[]("output").to_s
        preview = output.strip.empty? ? "(no output)" : truncate_utf8_head(output)
        body = ["Background task #{state}: **#{record[:agent]}**", ""]
        error_line = first_error_line(record)
        body += ["Error: #{error_line}", ""] if state != "completed" && error_line
        body += [preview, "", "Run dir: #{record[:dir]}", "Session file: #{find_session_file(record) || "(none)"}"]
        @hooks&.send_next_turn(custom_type: NOTIFY_CUSTOM_TYPE, content: body.join("\n"),
                               display: state != "completed")
        kick_wake
      end

      # The interactive wake (§2.6 — pi triggerTurn on the port's seams):
      # the bridge lands `agent.wake` on the reactor (Loop#wake no-ops
      # when a run is in flight — race-safe by construction). I124: the
      # kick is only the IDLE session's door — the notification is
      # already queued (inside the settle's critical section) and, when
      # a run is in flight, rides the run-end drain as the next outer
      # round's opening; an in-flight wake changes nothing.
      def kick_wake
        return unless @kernel

        @kernel.async { loop_for_wake&.wake }
      rescue StandardError => e
        warn "subagents: completion wake failed: #{e.message}"
      end

      def loop_for_wake
        loop = @agent.respond_to?(:call) ? @agent.call : @agent
        loop
      end

      # --- the box snapshot (I79 Law 3) ---

      # The Law-3 seam is PUBLIC: the Chat surface's per-frame read and the
      # chat sweep task's ≤5s call. The §7 status rendering below stays
      # private (the `private` marker resumes after this section).
      public

      # The box-facing snapshot (Law 3 — the Chat surface's per-frame read):
      # a mutex-guarded, allocation-bounded array of plain row hashes over
      # the in-memory records. Reads never block the render frame beyond
      # this lock (the worst case is one watcher tick stale). Zero runs →
      # the frozen empty rows without touching the supervisor channel — the
      # absent box allocates nothing.
      def box_snapshot
        return { rows: [] } if @runs.empty?

        rows = @runs.map do |record|
          { id: record[:id], agent: record[:agent], state: record[:state].to_s,
            started_at: record[:started_at], last_update: record[:last_update],
            ended_at: record[:ended_at], model: record[:model], context: record[:context],
            dir: record[:dir], error: record[:error] }
        end
        attention_ids = @supervisor_channel&.pending&.filter_map { |request| request[:run_id] }
        marks = @supervisor_channel&.foreground_attention || {}
        rows.each do |row|
          mark = marks[row[:id]]
          # I100 L4 — the facts through the snapshot: attention widens to
          # the foreground marks (pending run-ids ∪ marks keys);
          # attention_tool rides the mark's asking tool, nil otherwise
          # (async asks' pending-derived attention keeps today's bytes —
          # no tool, no prefix). Both keys additive, nil-tolerant,
          # always-present-with-nil-default beside attention (the I79
          # row-fact law).
          row[:attention] = !!(attention_ids&.include?(row[:id]) || mark)
          row[:attention_tool] = mark && mark[:tool]
        end
        { rows: rows }
      end

      # The box's ≤5s sweep (Law 2 — pi DEFAULT_LIVENESS_INTERVAL_MS): the
      # I78 fleet sweep adopts non-terminal foreign dirs, the reaper's
      # result-derive/dead-pid legs reconcile the known records. Returns
      # whether any box-observable fact changed (the caller requests the
      # draw through the kernel bridge).
      def box_sweep
        before = box_observation_key
        sweep_home
        records = @runs.dup
        records.each { |record| reconcile_run(record) if record[:state] == :running }
        box_observation_key != before
      end

      # The observation key the sweep diffs (no glyph-frame bucket — the
      # sweep never draws for animation frames): the visible rows' facts.
      def box_observation_key
        now = now_ms
        Render::SubagentBox.stable_key(Render::SubagentBox.visible(box_snapshot.fetch(:rows), now))
      end

      # The box draw kick (Law 2 — the existing kernel bridge): a state
      # transition pushes one synthetic event; the pushed block executes on
      # the reactor (Chat#on_agent_event dereferences `event[:type]` — the
      # I48 wake-bridge pattern) and the event itself marks the frame dirty
      # (Loop#process). No-op without the bridge (print boots/tests).
      def kick_box_draw
        @kernel&.async {}
      rescue StandardError
        nil # a dead bridge never blocks the watcher's settle path
      end

      private

      # --- status rendering (§7) ---

      def render_status(record)
        disk = read_json(status_path(record)) || {}
        lines = ["Run: #{disk["id"] || record[:id]}",
                 "State: #{disk["state"] || record[:state]}",
                 "Mode: #{disk["mode"] || "single"}",
                 "Started: #{render_time(disk["startedAt"] || record[:started_at])}",
                 "Updated: #{disk["lastUpdate"] ? render_time(disk["lastUpdate"]) : "n/a"}",
                 "Dir: #{disk["asyncDir"] || record[:dir]}"]
        lines << "Output: #{disk["outputFile"]}" if disk["outputFile"]
        lines << "Error: #{disk["error"]}" if disk["error"]
        lines << "Timed out: true" if disk["timedOut"]
        lines.join("\n")
      end

      def render_time(ms)
        return "n/a" unless ms

        Time.at(ms / 1000.0).utc.iso8601
      end

      # --- disk helpers ---

      def base_status(record)
        payload = {
          "id" => record[:id],
          "agent" => record[:agent],
          # I81 Law 3 — the raw task text verbatim (the run's own launch
          # artifact, pi async-execution.js:1254 analog; the fork
          # preamble is excluded — it rides task_text only). The I79 box
          # still renders NO task row; legacy task:null dirs stay
          # tolerated (adoption reads disk, never rewrites it).
          "task" => record[:task],
          "taskChars" => record[:task_chars],
          "mode" => "single",
          "state" => record[:state].to_s,
          "pid" => record[:pid],
          "cwd" => @cwd,
          "asyncDir" => record[:dir],
          "sessionRoot" => File.join(record[:dir], "sessions"),
          "startedAt" => record[:started_at],
          "lastUpdate" => now_ms,
          "toolCallId" => record[:tool_call_id]
        }
        # Law 3 — the additive box fields, recorded at spawn: key-present
        # only when the record carries them, so historical/legacy shapes
        # stay byte-unchanged and the nil/legacy tolerance holds.
        payload["model"] = record[:model] if record[:model]
        payload["context"] = record[:context] if record[:context]
        payload["timeoutMs"] = record[:timeout_ms] if record[:timeout_ms]
        payload["toolTimeoutMs"] = record[:tool_timeout_ms] if record[:tool_timeout_ms]
        # S1 — the ownership stamp (pi async-execution.js :1437's key
        # name), appended LAST so every existing key, their order, and
        # every legacy/nil-tolerant shape stay byte-unchanged; the
        # settle/reap flips merge over base_status, so the stamp is
        # preserved verbatim on every transition.
        payload["sessionId"] = record[:session_id] if record[:session_id]
        payload
      end

      def write_status(record)
        atomic_write_json(status_path(record), base_status(record))
      end

      def status_path(record)
        File.join(record[:dir], "status.json")
      end

      def result_path(record)
        File.join(record[:dir], "result.json")
      end

      def steer_requests_dir(dir)
        File.join(dir, "control", "steer-requests")
      end

      def stop_requests_dir(dir)
        File.join(dir, "control", "stop-requests")
      end

      # I80 encoding hygiene — Law 3, the byte-hygienic artifact readers
      # (the port's own established idiom: output_accumulator.rb:41,
      # read.rb:85 — binread + force_encoding(UTF_8) + scrub): a
      # locale-blind text-mode read of the child's byte-exact non-ASCII
      # output tags it US-ASCII with invalid bytes and String#sub then
      # RAISES, whose rescue swallowed the answer to "" and settled the
      # run failed (the exact devstral-docs failure class). Byte-identical
      # for valid UTF-8 (scrub is identity there), never-raise for
      # arbitrary child bytes.
      def read_output(record)
        path = File.join(record[:dir], "runner.stdout.log")
        File.file?(path) ? File.binread(path).force_encoding(Encoding::UTF_8).scrub.sub(/\n\z/, "") : ""
      rescue StandardError
        ""
      end

      def first_error_line(record)
        path = File.join(record[:dir], "runner.stderr.log")
        return nil unless File.file?(path)

        File.binread(path).force_encoding(Encoding::UTF_8).scrub.each_line do |line|
          stripped = line.strip
          return stripped unless stripped.empty?
        end
        nil
      rescue StandardError
        nil
      end

      def find_session_file(record)
        Dir.glob(File.join(record[:dir], "sessions", "**", "*.jsonl")).first
      end

      def consumed?(record, request_id)
        log = File.join(record[:dir], "control", "steer-log.jsonl")
        return false unless File.file?(log)

        File.readlines(log).any? do |line|
          entry = JSON.parse(line)
          entry.is_a?(Hash) && entry["requestId"] == request_id
        rescue JSON::ParserError
          false
        end
      rescue StandardError
        false
      end

      def read_json(path)
        return nil unless File.file?(path)

        JSON.parse(File.read(path))
      rescue JSON::ParserError, StandardError
        nil
      end

      # Atomic temp+rename (the control-channel idiom; rename over an
      # existing path is atomic on POSIX).
      def atomic_write_json(path, payload)
        # I107 (I1): the temp name's uniqueness source is the Fast::UUID
        # uuid_v7 (the old thread-identity source died with the reader
        # threads).
        temp = "#{path}.#{Process.pid}.#{Fast::UUID.uuid_v7}.tmp"
        File.write(temp, JSON.generate(payload))
        File.rename(temp, path)
      ensure
        File.delete(temp) if defined?(temp) && temp && File.exist?(temp)
      end

      # pi notify.js truncateUtf8Head: UTF-8-head truncation to the byte
      # bound with the marker, never splitting a multibyte character.
      def truncate_utf8_head(value, max_bytes = PREVIEW_MAX_BYTES)
        bytes = value.b
        return value if bytes.bytesize <= max_bytes

        content_bytes = max_bytes - PREVIEW_TRUNCATION_MARKER.bytesize
        end_index = content_bytes
        end_index -= 1 while end_index.positive? && (bytes.getbyte(end_index) & 0xC0) == 0x80
        "#{bytes.byteslice(0, end_index).force_encoding(Encoding::UTF_8)}#{PREVIEW_TRUNCATION_MARKER}"
      end

      def now_ms
        (Process.clock_gettime(Process::CLOCK_REALTIME) * 1000).round
      end

      def monotonic
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end

      def receipt(state, id, request_id, error = nil)
        text =
          case state
          when :delivered then "Steering delivered to async run #{id} (request #{request_id})."
          when :queued then "Steering queued for async run #{id} (request #{request_id})."
          when :missed then "Steering missed async run #{id} (request #{request_id}): the run ended before consumption."
          else "Failed to queue steering for async run #{id}: #{error}."
          end
        {state:, request_id:, text:}
      end
    end
  end
end
