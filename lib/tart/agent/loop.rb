# frozen_string_literal: true

require_relative "../compaction"
require_relative "../hooks"
require_relative "../herdr"
require_relative "../memory"
require_relative "../models"
require_relative "../settings"
# The I95 driver-mode module rides this file's load (the I74 D1 precedent —
# the seam file the module's own compaction threading already touches).
require_relative "../architect_loop"
require_relative "chat"
require_relative "session"
require_relative "status"
require_relative "system_prompt"

module Tart
  module Agent
    # The agent loop (port of pi's agent-loop.ts runAgentLoop/runLoop shape,
    # mapped onto the fast-completions gem via {Chat} and the I02 kernel).
    #
    # pi's shape, preserved:
    # - outer loop: continues while queued user (steering/follow-up) messages
    #   arrive after the agent would stop;
    # - inner loop: model turn, then tool-call batches (the Chat's batch
    #   executor on #step), until the model answers without tool calls; tools
    #   execute unconditionally (pi's agent-loop.ts:832 — no permissions
    #   system);
    # - an aborted turn emits turn_end/agent_end and stops.
    #
    # Kernel mapping: the loop runs as the work block (task subtree) on
    # {Core::Loop}; a kernel interrupt (Ctrl+C or the INT trap net) cancels
    # the in-flight turn — the Async::Cancel lands at the turn fiber's
    # current wait (the streaming HTTP read, or a tool's cooperative wait —
    # the gem's client is fiber-native on the caller's reactor), the Chat
    # converts the gem's CancelledError back to Async::Cancel (Grounds D3),
    # tools kill their subprocess groups at their checkpoints, and the
    # cancel propagates.
    #
    # Events (minimal surface, pi's AgentEvent vocabulary plus the
    # compaction events): :agent_start, :turn_start, :message_start,
    # :message_update (streamed chunks), :message_end,
    # :tool_execution_start, :tool_execution_end, :turn_end,
    # :compaction_start, :compaction, :agent_end — ELEVEN emitted types
    # (Grounds §2 count correction: the :compaction_start border-status
    # event landed with the I30-era compaction work; this comment listed
    # ten until I47).
    #
    # Compaction (pi's auto-compaction, agent-session.ts:3007-3219): after
    # a completed turn, provider-reported context usage over the model's
    # context window minus the reserve compacts ("threshold"); a step that
    # fails with Fast::Completions::ContextLengthExceededError omits the
    # attempt (the chat never appends the failed response), compacts and
    # retries the turn once ("overflow", latched — a second consecutive
    # overflow surfaces as the error). The compaction entry goes to the
    # session recorder; the chat history is replaced in place with [summary
    # message, kept tail].
    class Loop
      # @param chat [Tart::Agent::Chat] the conversation object (client +
      #   model id wired by the caller — bin/tart build_chat / TestChat).
      # @param tools [Hash{String => Fast::Completions::Tool}] the selected
      #   loadout ({Tools::Registry.build}); disabled tools are never
      #   registered.
      # @param system_prompt [String, nil] set as the chat's instructions.
      # @param on_event [Proc, nil] called with each event Hash.
      # @param recorder [Session::Recorder, nil] the optional session
      #   recorder (pi's SessionManager, message subset): every message this
      #   run adds is appended to the session file in order; +nil+ = off.
      # @param seed_messages [Array<Hash, Message>] prior context
      #   messages to seed the chat with before the run (resume:
      #   Agent::Session.context_messages) — the model sees them on the
      #   wire, they are never re-recorded as new messages.
      # @param context_window [Integer, nil] the model's context window,
      #   overriding the resolution order <IDENTITY>_CONTEXT_WINDOW →
      #   chat.model.context_window → nil (nil/<= 0 disables the threshold
      #   trigger only; the overflow trigger always fires).
      # @param max_tokens [Integer, nil] the model's output cap (the
      #   catalog entry's maxTokens — D2): threaded beside the resolved
      #   window into the wire model, whose request seam clamps the sent
      #   max key through it (pi clampMaxTokensToContext); nil = the
      #   no-entry shape (wire_model's window fallback).
      # @param identity [String] the resolved face (Tart::Identity) whose
      #   env namespace the context-window env tier reads (AC4).
      # @param compaction [Hash, Compaction::Settings, nil] compaction
      #   settings ({enabled:, reserve_tokens:, keep_recent_tokens:});
      #   nil = pi's defaults (enabled, reserve 16384, keep-recent 20000).
      # @param thinking_level [String] the session's thinking level (pi
      #   DEFAULT_THINKING_LEVEL "medium"); {set_thinking_level} changes
      #   it mid-session — the next request picks it up (the Chat carries it
      #   onto the wire at request time; no cached state).
      # @param model_reasoning [Boolean] the model's reasoning capability
      #   (pi model.reasoning) — gates whether any reasoning_effort is
      #   ever sent.
      # @param thinking_level_map [Hash, nil] the model's thinkingLevelMap
      #   (pi's Partial Record<level, String|null>, symbolized); nil = the
      #   map-less rule (pi's ladder without xhigh/max, off sends nothing).
      # @param compat [Shapes::ModelCompat, nil] the model's pi-compat
      #   dialect subset (I46); nil = the default dialect (the gem's plain
      #   openai arm). {switch_model} swaps it mid-session — apply_facts
      #   rebuilds the wire model with the new facts wholesale.
      # @param hooks [Tart::Hooks, nil] the extension seam (I47): when
      #   present every emitted event routes through {Hooks#emit}
      #   (registration-order handlers, then the surface sink the Hooks
      #   holds), the tool batch consults the terminate ledger, and the
      #   pending nextTurn queue drains after every user message; nil =
      #   today's direct on_event path, byte-identical.
      # @param hooks_context [Proc, Hash, nil] the emission context the
      #   loop hands {Hooks#emit} ({cwd:, mode:, session:, identity:} —
      #   pi's ctx); a Proc re-reads per event (the boot wiring's seam —
      #   /new swaps the recorder). nil = the loop's own view.
      # @param steer_inbox [String, nil] the steering FILE inbox (I48 —
      #   the async child's `--steer-inbox` dir): drained at the SAME
      #   consumption points as the in-memory queue (§5.1). Steer request
      #   files join the queue + log their correlated consumption
      #   ({requestId, consumedAt} in steer-log.jsonl) + unlink
      #   (at-least-once); a stop request file interrupts the run exactly
      #   like a kernel interrupt (:agent_end interrupted: true); a file
      #   that fails to parse is unlinked and skipped (poison-pill
      #   safety). nil (interactive parents, tests) = today's behavior.
      def initialize(chat:, tools:, system_prompt: nil, on_event: nil,
        recorder: nil, seed_messages: [], context_window: nil, max_tokens: nil, compaction: nil,
        identity: Identity::DEFAULT, thinking_level: "medium",
        model_reasoning: false, thinking_level_map: nil, compat: nil,
        hooks: nil, hooks_context: nil, steer_inbox: nil)
        @chat = chat
        @tools = tools
        @on_event = on_event
        @hooks = hooks
        @hooks_context = hooks_context
        @recorder = recorder
        @identity = identity
        @context_window = context_window
        @max_tokens = max_tokens
        @compaction_settings = Compaction::Settings.resolve(compaction)
        @thinking_level = thinking_level
        @model_reasoning = model_reasoning == true
        @thinking_level_map = thinking_level_map
        @compat = compat
        @overflow_recovery_attempted = false
        @pre_compaction_messages = {}.compare_by_identity
        @entry_ids = {}.compare_by_identity
        @new_messages = []
        @stream_started = false
        # The queue split (I54 — pi's two PendingMessageQueues, agent.ts
        # :191-192): steering delivers after each tool batch / at the round
        # boundaries; follow-up waits for FULL completion. I107 (V4): plain
        # Arrays — the guard Mutex is deleted, not replaced. Every funnel
        # (append, snapshot readback, the shift-drain) is a same-reactor
        # Array operation containing no scheduler-visible suspension, and
        # the readbacks only need enumeration, not blocking.
        @steering_queue = []
        @follow_up_queue = []
        @steer_inbox = steer_inbox
        @wake_opening = false
        # The scheduled-manual compaction slot (I95 — architect_compact's
        # seam): (flag, payload) because a PLAIN compaction's payload is
        # legitimately nil. Single slot — a second request replaces the
        # first; drained at the post-run compaction point on the reactor.
        @manual_compaction_pending = false
        @pending_manual_compaction = nil
        @in_run = false
        @last_error = nil
        @interrupted = false

        @chat.with_tools(*tools.values) unless tools.empty?
        @chat.with_instructions(system_prompt) if system_prompt
        seed_messages.each { |message| @chat.add_message(message) }
        install_chat_callbacks
        # The facts ride the WIRE MODEL (D6): the constructor kwargs thread
        # into the gem Model (reasoning flag, level map, dialect) — no
        # request seam, no payload mutation. The window runs the loop's
        # resolution chain first; unresolvable, the known-tables tier, then
        # pi's zero placeholder (the threshold-disabled shape).
        @chat.apply_facts(model_reasoning: @model_reasoning,
          thinking_level_map: @thinking_level_map, compat: @compat,
          context_window: resolved_context_window ||
            Settings::MODEL_CONTEXT_WINDOWS.fetch(@chat.model_id, 0),
          max_tokens: @max_tokens)
        @chat.thinking_level = @thinking_level
      end

      # Queues a STEERING message (pi Agent.steer, agent.ts:299): consumed
      # at the next tool-batch boundary (after the batch, before the next
      # LLM call of the SAME run — pi agent-loop.ts:295 + :212-220) or at a
      # round boundary; queued messages left after the loop would stop
      # continue it. The I03-era name is retained as the documented alias.
      def steer(text)
        @steering_queue << text
        self
      end

      # Queues a FOLLOW-UP message (pi Agent.followUp, agent.ts:304):
      # delivered only when the agent has no more tool calls and no pending
      # steering — a new outer turn of the same session flow (pi
      # agent-loop.ts:302-308).
      def follow_up(text)
        @follow_up_queue << text
        self
      end

      # The I03-era steering alias (the compat seam — existing callers
      # unchanged); appends to the STEERING queue.
      def push_message(text)
        steer(text)
      end

      # Atomically clears BOTH queues (pi clearQueue + agent.clearAllQueues,
      # agent-session.ts:2402-2410). Returns nothing.
      def clear_queues
        @steering_queue.clear
        @follow_up_queue.clear
        nil
      end

      # Snapshot readbacks (pi getSteeringMessages/
      # getFollowUpMessages, agent-session.ts:2418-2424) — the surface
      # queue mirror's render source.
      def steering_texts
        @steering_queue.dup
      end

      def follow_up_texts
        @follow_up_queue.dup
      end

      # @return [Boolean] whether steering OR follow-up messages are queued
      #   but not yet consumed (thread-safe; the chat surface checks it on
      #   agent_end to close the submit/stop race — pi's continue on either
      #   queue, hasQueuedMessages, agent-session.ts:1898).
      def queued_messages?
        !@steering_queue.empty? || !@follow_up_queue.empty?
      end

      # @return [Boolean] whether a run is in flight (I48 — one Loop one
      #   fiber: #wake no-ops while true, so a completion kick that lands
      #   mid-run is dropped — and the queued notification is NOT stranded:
      #   the run's END delivers it, the outer exit check peeking the
      #   nextTurn queue and opening the next round with it, I124).
      def running?
        @in_run
      end

      # The subagents completion wake (I48 §5.3 — pi triggerTurn on the
      # port's existing seams): run-shaped with NO prompt — when no
      # steering message opens the run, the hooks' pending_next_turn
      # queue drains AS the turn's opening messages (the §I47 drain path:
      # user-role wire text, :message_start/:message_end with the
      # CustomMessage, the session custom_message entry). Nothing pending
      # (next-turn AND queued messages AND the file inbox) → returns
      # immediately with NO model call — the check is the PURE peek
      # (next_turn_pending?), so a queue observed non-empty here cannot
      # race empty inside the run's own opening arm. NO-OP when a run is
      # in flight (race-safe: the loop's own running flag guards it —
      # never two fibers driving one Loop; a notification queued mid-run
      # opens its round at that run's END, I124). Must be called on the
      # kernel reactor fiber, like #run. Returns whether a run was
      # started.
      def wake
        return false if @in_run

        if !@hooks&.next_turn_pending? && !queued_messages? && !steer_inbox_pending?
          return false
        end

        @wake_opening = true
        begin
          run(nil)
        ensure
          @wake_opening = false
        end
        true
      end

      # The resolved context window (the compaction threshold's
      # denominator) — the test/launcher readback for the switch seam.
      attr_reader :context_window

      # pi getContextUsage (the ctx.getContextUsage the architect-loop's
      # driving-cadence guard reads): the I29/I31 usage estimate over the
      # flat history + the resolved context window — no new estimation
      # machinery, both inputs already maintained by the compaction
      # trigger path. nil when the window is unresolvable (usage
      # unmeasurable — the cadence guard skips, never compacts blind).
      def context_usage
        window = resolved_context_window
        return nil unless window.is_a?(Integer) && window.positive?

        tokens = Compaction.estimate_context_tokens(@chat.messages, tools: @chat.tools)[:tokens]
        {tokens: tokens, context_window: window, percent: (tokens * 100.0 / window).round}
      end

      # The session's thinking level (pi agent.state.thinkingLevel) — the
      # surface's readback ({Render::Chat#apply_thinking_selection} drives
      # it through {set_thinking_level}).
      attr_reader :thinking_level

      # The session recorder (pi SessionManager) — the launcher's session-env
      # readers expose the CURRENT session's id + file through it (I41: the
      # bash tool's <IDENTITY>_SESSION_ID/_SESSION_FILE; /new and resume
      # swap the loop, and the readers re-resolve at every spawn).
      attr_reader :recorder

      # The thinking level's session state (pi setThinkingLevel :5163-5172 →
      # session state): stored on the loop (the surface readback) and on
      # the Chat — the request carries it at stream time, so the NEXT
      # request applies the new level (pi's per-request clampThinkingLevel,
      # streamSimple :749; the gem resolves the effort through the model's
      # map). The surface calls it.
      def set_thinking_level(level)
        @thinking_level = level
        @chat.thinking_level = level
        self
      end

      # The model-switch seam (I27, /model + the selector menus): swaps the
      # runtime wire model in place — the Chat rebuilds it through
      # {Chat#apply_facts} with the NEW facts — and re-resolves the context
      # window the compaction math uses.
      #
      # I36: the reasoning facts re-resolve alongside (pi setModel swaps
      # the Model object, so its reasoning/thinkingLevelMap come from the
      # switched entry): +model_reasoning:+/+thinking_level_map:+ carry the
      # switched entry's composed facts ({Settings.thinking_facts}'s rule
      # — the surface passes them; nil = the entry declares none, the
      # map-less rule). I46: +compat:+ rides the same wholesale re-resolve
      # (nil IS "the switched model declares none" — the default dialect —
      # not "keep the previous"). I59: +max_tokens:+ rides it too (the
      # switched entry's maxTokens — D5; nil = the window fallback, the
      # no-entry shape).
      def switch_model(model_id, provider:, context_window: nil, max_tokens: nil, model_reasoning: nil,
        thinking_level_map: nil, compat: nil, client: nil, endpoint: nil)
        # pi has no cached window to go stale: setModel swaps the Model
        # object (agent-session.ts:2484) and every check reads
        # model.contextWindow live (:2965). The port's cache re-resolves
        # instead, through the boot chain's resolution (Settings
        # .resolve_context_window, settings tier excluded — the loop holds
        # no settings; bin/tart resolves them at boot): the explicit kwarg,
        # else <IDENTITY>_CONTEXT_WINDOW, else the known-models table (I30:
        # a table entry with no declared window keeps the threshold armed
        # instead of nil-disabling it). nil still = threshold disabled, pi's
        # `contextWindow ?? 0`.
        @model_reasoning = model_reasoning == true
        @thinking_level_map = thinking_level_map
        @compat = compat
        @max_tokens = max_tokens
        # I120 provider-swap: a cross-provider switch threads the registry's
        # client through the Chat's swap seam (nil = keep the current
        # client — the same-provider switch and every injected-client test);
        # the swap lands BEFORE the wire model so the new pair is never
        # served on the old endpoint.
        @chat.swap_endpoint(client:, endpoint: endpoint || {}) if client
        @chat.apply_facts(model_id: model_id, provider_key: provider,
          model_reasoning: @model_reasoning, thinking_level_map: @thinking_level_map,
          compat: @compat, context_window: context_window, max_tokens: @max_tokens)
        @context_window = Settings.resolve_context_window(explicit: context_window, model: @chat.model)
        # The wire model re-builds once more with the RESOLVED window (its
        # max-tokens fallback reads it); apply_facts is idempotent.
        @chat.apply_facts(model_id: model_id, provider_key: provider,
          model_reasoning: @model_reasoning, thinking_level_map: @thinking_level_map,
          compat: @compat, max_tokens: @max_tokens,
          context_window: @context_window || Settings::MODEL_CONTEXT_WINDOWS.fetch(model_id, 0))
        self
      end

      # I120 provider-swap — the LIVE pair reader (pi's children follow the
      # parent's current model; the subagents Manager's inherited arm reads
      # this in place of the frozen boot env, and the surface's switch gate
      # reads it to tell same-provider from cross-provider): the CHAT's
      # current wire pair + the session's thinking level — [provider,
      # model_id, level], nils preserved (a placeholder chat before the
      # first apply_facts answers its construction pair).
      # @return [Array(String, String, String)] the current [provider, model, level].
      def current_model_pair
      [@chat.provider_key, @chat.model_id, @thinking_level]
    end

    # Runs the agent to completion of the prompt and every queued message.
      # Must be called on the kernel reactor fiber (as the Core::Loop work
      # block): every model/tool step runs INLINE on this fiber — the LLM
      # HTTP I/O and tool execution are fiber-scheduler-cooperative, so the
      # reactor keeps scheduling while the step runs.
      #
      # @return [Array<Message>] the messages added by this run.
      def run(prompt = nil)
        @new_messages = []
        @last_error = nil
        @interrupted = false
        @in_run = true
        emit(type: :agent_start)

        begin
          run_loop(prompt)
        rescue Async::Cancel
          @interrupted = true
          emit(type: :turn_end, interrupted: true)
          emit(type: :agent_end, interrupted: true, messages: new_messages)
          raise
        ensure
          @in_run = false
        end

        emit(type: :agent_end, interrupted: false, messages: new_messages) unless @last_error
        new_messages
      end

      # @return [Boolean] whether a kernel interrupt cancelled the run.
      def interrupted?
        @interrupted
      end

      # @return [Fast::Completions::Error, StandardError, nil] the error that stopped
      #   the last run, if any (pi's stopReason "error").
      def last_error
        @last_error
      end

      # @return [Array<Message>] messages added by the last run.
      def new_messages
        @new_messages.dup
      end

      # Manual compaction (pi session.compact, agent-session.ts:2764 — the
      # /compact command's seam): runs the I08 machinery now, on demand.
      # Like #run, it must be called on the kernel reactor fiber (the
      # summarization call runs inline — cooperative I/O). @return [Boolean]
      # whether a compaction happened — false when there is nothing to
      # compact (pi raises "Nothing to compact (session too small)"); pi
      # aborts a running turn first — the port dispatches /compact only when
      # idle. I95: +custom_instructions+ threads pi's compaction carry (the
      # architect_compact arm when called inline is the direct seam; the
      # mid-turn tool surface schedules through {request_manual_compaction}
      # instead — compact never runs on a tool worker).
      def compact(custom_instructions: nil)
        run_compaction(reason: :manual, custom_instructions:)
      end

      # The scheduled-manual request (I95 — the sanctioned no-abort
      # re-expression of pi's ctx.compact abort-the-turn scheduling,
      # Grounds OQ 1): records a pending request drained at the EXISTING
      # post-run compaction point (the turn's tool result returns, the run
      # ends, the compaction lands, the in-flight child's wake resumes the
      # session). Single slot: a second call replaces the first.
      def request_manual_compaction(custom_instructions: nil)
        @manual_compaction_pending = true
        @pending_manual_compaction = custom_instructions
        nil
      end

      # The !-prefix bash execution record (pi recordBashResult
      # agent-session.ts:3879): a bashExecution message entry on the same
      # leaf chain — the chat surface calls this when the executor
      # completes. +message+ is the pi-shaped hash
      # ({Session.bash_execution_message}).
      def record_bash_execution(message)
        @recorder&.append_bash_execution(message)
      end

      private

      # Session recording (pi SessionManager.appendMessage): the recorder
      # appends each new message as a message entry, in conversation order.
      # The entry id is kept for the message so a later compaction can name
      # its first-kept entry (pi's firstKeptEntryId).
      def record(message)
        entry_id = @recorder&.append_message(message)
        @entry_ids[message] = entry_id if entry_id
        entry_id
      end

      def run_loop(prompt)
        # Outer loop (pi): keep going while queued messages keep arriving.
        # pi also polls the steering queue at loop start (agent-loop.ts:175:
        # "user may have typed while waiting"); the port consumes pre-run
        # queued messages there only when no prompt opens the run — with a
        # prompt they are consumed at the first turn boundary (I03-locked:
        # test_queued_message_continues_the_outer_loop, two requests), a
        # recorded parity deviation.
        first = true
        held = [] # pi's pendingMessages: the outer polls consume-and-HOLD
        loop do
          emit(type: :turn_start)
          if first && prompt
            add_user_message(prompt)
          else
            before = @new_messages.size
            steering = held + steering_messages
            held = []
            steering.each { |text| add_user_message(text) }
            # pi continue()'s precedence (agent.ts:392-405): the steering
            # arm delivers and leaves follow-ups queued; only an EMPTY
            # steering drain opens with follow-ups — never both in one
            # opening (the queue drains; held leftovers ride `steering` in
            # their arrival order, pi's pendingMessages processing).
            follow_up_messages.each { |text| add_user_message(text) } if steering.empty?
            # I48 wake: with no prompt and no steering opening the run, the
            # pending nextTurn queue IS the opening turn (each pending
            # rides the §I47 drain path). Same arm at the run's END (I124):
            # a notification queued while the previous outer round ran is
            # the round's opening — the exit check only kept the loop
            # alive because the peek saw it. Nothing added (the queue
            # raced empty between the check and here) → no model call.
            opening = first ? @wake_opening : next_turn_pending?
            drain_next_turn_messages if opening
            break if opening && @new_messages.size == before
          end
          first = false
          inner_loop
          # The port's final-check race-closer now covers BOTH queues (pi's
          # outer follow-up poll, agent-loop.ts:302-308). The check CONSUMES
          # (the inbox + stop-file check rides the steering drain) and
          # HANDS the texts to the next opening — pi holds its poll result
          # in pendingMessages (:295→:212-220, :302-308); discarding here
          # would eat a message that landed in the wind-down window.
          held = steering_messages + follow_up_messages
          # I124: the run-end drain — a nextTurn notification queued while
          # the round ran keeps the loop alive and opens the next round as
          # its opening messages (the arm above); raced empty there, the
          # loop breaks with no model call. pi's precedence stands:
          # steering opens, follow-ups open on an empty steering drain,
          # and in both arms the queue drains AFTER the opening through
          # add_user_message.
          break if held.empty? && !next_turn_pending?
        end
      end

      # Inner loop (pi): model turn, then tool-call batches, until the model
      # answers without tool calls and no steering messages wait.
      def inner_loop
        loop do
          message = step_on_reactor
          next if recover_overflow?

          # The error check precedes the nil-message break: a step the worker
          # failed before producing a message (e.g. the request itself 400s)
          # must surface through the error path, not stop silently.
          return if stopped_on_error?
          break if message.nil?

          if message.role == :tool
            # The batch's terminate consult (I47 — pi
            # shouldTerminateToolBatch, agent-loop.ts:690-691: non-empty AND
            # every): an all-terminate blocked batch stops the INNER loop;
            # the outer steering loop is untouched. The ledger clears per
            # batch (stale ids never leak into the next consult).
            if @hooks && batch_terminated?
              @hooks.clear_terminate_ledger
              return
            end
            # THE tool-batch arm (I54 — pi's post-turn steering poll,
            # agent-loop.ts:295, processed before the next request at
            # :212-220): steering submitted while the batch ran rides the
            # NEXT step_on_reactor request of the SAME run — never a new
            # round. Terminate comes first (pi's end-decision precedes the
            # poll, L:288-291).
            steering_messages.each { |text| add_user_message(text) }
            next # tool batch executed; the model responds on the next step
          elsif @chat.complete?
            # pi _handlePostAgentRun checks compaction after EVERY
            # completed turn, queued steering or not (agent-session.ts:
            # 1861-1885); the run then continues with the queued messages.
            # I95: a scheduled-manual request drains FIRST (one compaction
            # per post-run point — the threshold check is skipped behind a
            # just-run compaction, whose smaller history would not
            # trigger it anyway).
            run_threshold_compaction(message) unless run_pending_manual_compaction
            pending = steering_messages
            if pending.empty?
              emit(type: :turn_end, message:)
              break
            end

            pending.each { |text| add_user_message(text) }
          end
          # Assistant message with tool calls: the batch executes on the
          # next step.
        end
      end

      # pi _checkCompaction's overflow branch (agent-session.ts:3007-3047):
      # a context-overflow step failure compacts and retries the turn once;
      # the second consecutive overflow surfaces as the error
      # (_overflowRecoveryAttempted, :3040). The latch resets on a clean
      # assistant response (:1168-1171). False here lets
      # stopped_on_error? surface it.
      def recover_overflow?
        return false unless @last_error.is_a?(Fast::Completions::ContextLengthExceededError)
        return false if @overflow_recovery_attempted

        @overflow_recovery_attempted = true
        # pi _omitRecoveryAttempt (:3039-3043, :1237): the failed attempt is
        # PERSISTENTLY OMITTED from the context before the recovery
        # compaction — the synthesized failure message rides no retry
        # request (the in-session context mirrors pi's POST-OMISSION shape;
        # pi holds it as _failedResponse and surfaces it if the recovery
        # fails — here agent_end[:error]). The message itself stays recorded
        # and in new_messages: the omission is the context projection, not
        # the trace.
        omit_recovery_attempt
        return false unless run_compaction(reason: :overflow)

        @last_error = nil
        true
      end

      # The overflow-retry context projection (pi _omitRecoveryAttempt,
      # agent-session.ts:1237): the just-synthesized failure message leaves
      # the CHAT history (the wire context) before the recovery compaction.
      # Without it the empty failure assistant would trail the history —
      # the Chat's complete? gate reads a trailing tool-call-less assistant
      # as a finished turn and the retry would silently no-op. The public
      # messages= setter, the same seam run_compaction's rebuild uses.
      def omit_recovery_attempt
        message = @last_message
        return unless message&.role == :assistant && message.finish_reason == "error"

        @chat.messages = @chat.messages.reject { |candidate| candidate.equal?(message) }
      end

      # pi _checkCompaction Case 3 (agent-session.ts:3050-3090): after a
      # completed turn, the direct usage of that turn's final assistant
      # message vs the model's context window and the reserve; zero/absent
      # usage falls back to the estimate (Compaction.trigger_tokens).
      def run_threshold_compaction(message)
        return unless threshold_exceeded?(message)

        run_compaction(reason: :threshold)
      end

      # The I95 scheduled-manual drain at the post-run compaction point:
      # pending → run_compaction(reason: :manual) with the carried custom
      # instructions, then clear. Returns whether it ran (the caller skips
      # the threshold check behind it).
      def run_pending_manual_compaction
        return false unless @manual_compaction_pending

        @manual_compaction_pending = false
        run_compaction(reason: :manual, custom_instructions: @pending_manual_compaction)
      end

      def threshold_exceeded?(message)
        window = resolved_context_window
        return false unless window.is_a?(Integer) && window.positive?

        tokens = Compaction.trigger_tokens(@chat.messages, message,
          pre_compaction_messages: @pre_compaction_messages, tools: @chat.tools)
        return false if tokens.nil?

        Compaction.should_compact?(tokens, window, @compaction_settings)
      end

      # Explicit kwarg → <IDENTITY>_CONTEXT_WINDOW → chat.model.context_
      # window → nil. The Chat's model view reads the placeholder's
      # zero window as nil (the gem Model cannot carry one — the view is
      # the nil-rule seam), so an unresolvable window disables the
      # threshold trigger only. The env
      # tier speaks the identity's namespace (AC4); +identity+ defaults to
      # pi — the launcher threads the resolved face (print.rb's frozen
      # construction cannot).
      def resolved_context_window
        return @context_window if @context_window

        env = ENV[Identity.env_key(@identity, "CONTEXT_WINDOW")]
        return Integer(env, 10) if env&.match(/\A\d+\z/)

        @chat.model&.context_window
      end

      # pi _runAutoCompaction (agent-session.ts:3097-3219) on the flat chat
      # history: prepare → summarize (the standalone one-shot call) →
      # replace the history with [summary message, kept tail] → record the
      # compaction entry → emit the compaction event. Returns whether a
      # compaction happened. I95: +custom_instructions+ threads the carry
      # into the summarization prompt (nil everywhere = today's bytes).
      def run_compaction(reason:, custom_instructions: nil)
        preparation = Compaction.prepare(@chat.messages, @compaction_settings, tools: @chat.tools)
        return false unless preparation

        # pi emits compaction_start once per started compaction, after
        # prepare returns truthy and before the summarization call
        # (agent-session.ts:3119, the auto path's placement, unified across
        # reasons) — the surface's "Compacting context..." border status
        # keys off it; the completed-compaction event below clears it.
        emit(type: :compaction_start, reason:)
        summarized = summarize(preparation, custom_instructions:)
        return false unless summarized

        lists = Compaction.compute_file_lists(
          Compaction.extract_file_ops(preparation.messages_to_summarize)
        )
        summary = summarized.content + Compaction.format_file_operations(lists[:read_files], lists[:modified_files])
        # pi CompactionResult.usage — the summarization call's own usage
        # (compaction.ts:1085, populated) — data only: the render is the
        # compaction-panel fast-follow's.
        preparation.usage = summarized.tokens

        keep_from = preparation.first_kept_index
        system_messages = @chat.messages.select { |message| message.role == :system }
        kept = @chat.messages[keep_from..] || []
        summary_message = Message.user(compaction_summary_content(summary))
        @chat.add_message(summary_message)
        @chat.messages = [*system_messages, summary_message, *kept]

        # pi CompactionResult.estimatedTokensAfter (agent-session.ts:2850):
        # the pure estimateMessagesTokens over the post-compaction history
        # (:366-371 — chars/4, never usage-backed). Data only.
        preparation.estimated_tokens_after = Compaction.full_estimate(@chat.messages, tools: @chat.tools)[:tokens]
        @recorder&.append_compaction(
          summary:,
          first_kept_entry_id: @entry_ids[kept.first],
          tokens_before: preparation.tokens_before,
          # pi CompactionDetails (compaction.ts:37-40).
          details: {"readFiles" => lists[:read_files], "modifiedFiles" => lists[:modified_files]},
          usage: Session.compaction_usage(preparation.usage),
        )
        @pre_compaction_messages = @chat.messages.each_with_object({}.compare_by_identity) { |message, set| set[message] = true }
        # pi's rebuild source (interactive-mode.ts:3698-3705):
        # buildContextEntries + renderSessionEntries(entries.slice(1)) —
        # the recorder's context projection minus the leading compaction
        # entry: the kept post-compaction replay entries, chronological,
        # no system/summary message. No recorder, nothing recorded,
        # nothing to replay.
        entries = @recorder ? @recorder.context_entries.drop(1) : []
        emit(type: :compaction, reason:, tokens_before: preparation.tokens_before, summary:, entries:)
        true
      end

      def compaction_summary_content(summary)
        "#{Compaction::COMPACTION_SUMMARY_PREFIX}#{summary}#{Compaction::COMPACTION_SUMMARY_SUFFIX}"
      end

      # The standalone summarization call (pi generateSummaryWithUsage on
      # buildSummarizationContext, compaction.ts:637-647 + :671-741): a
      # fresh one-shot chat on the same context/endpoint — system =
      # SUMMARIZATION_SYSTEM_PROMPT, one user message carrying the serialized
      # conversation; not the chat history, no tools. NO per-call output cap
      # (v1.6.0 #9512: compaction.ts:603-605 createSummarizationOptions sets
      # no maxTokens; :647/:699 reserveTokens is unused for the cap —
      # summaries use the model's output limit; reserveTokens' surviving job
      # is the START-TIME trigger, never the cap). The wire cap is the gem's
      # clamp of the wire model's own max_tokens (clamp_max_tokens, the pi
      # clampMaxTokensToContext port). Runs INLINE on the turn fiber
      # (cooperative I/O — a kernel interrupt cancels it natively: the
      # Chat's CancelledError→Async::Cancel conversion unwinds the stream,
      # this frame never swallows a Cancel). nil (compaction aborted) when
      # the call fails. The full reply Message is returned — its usage is
      # pi's CompactionResult.usage (compaction.ts :1085).
      def summarize(preparation, custom_instructions: nil)
        prompt = Compaction.summarization_prompt(preparation.messages_to_summarize,
          previous_summary: preparation.previous_summary, custom_instructions:)
        summary_chat = @chat.summary_chat(instructions: Compaction::SUMMARIZATION_SYSTEM_PROMPT)
        summary_chat.add_message(Message.user(prompt))
        summary_chat.step
      rescue Fast::Completions::CancelledError, StandardError
        nil # compaction aborts, the run continues (today's ANY-Failure rule)
      end

      # One Chat #step INLINE on the turn fiber (the de-bridged seam — the
      # gem's client is fiber-native: the streaming I/O runs on THIS
      # reactor fiber). Returns the step's message (assistant message or
      # tool result), or nil when the step produced no message (chat
      # pause).
      def step_on_reactor
        @last_message = nil
        @stream_started = false
        # The step's streamed chunks accumulate here (the SAME chunks the
        # block hands handle_item): a terminal failure synthesizes them into
        # the failure message (pi's stream encodes failures in the final
        # assistant, content = whatever blocks streamed, none pre-stream).
        # Reset per step — step-local in effect; the frozen one-arg
        # record_terminal_error/synthesize_failure_message seam reads them
        # from the loop object (the stream runs inline on THIS reactor
        # fiber — no cross-fiber writes).
        @step_streamed_text = +""
        @step_streamed_thinking = +""
        message = @chat.step do |chunk|
          @step_streamed_text << chunk.content if chunk.content.is_a?(String) && !chunk.content.empty?
          thinking = chunk.thinking&.text
          @step_streamed_thinking << thinking if thinking.is_a?(String) && !thinking.empty?
          handle_item({type: :chunk, chunk:})
        end
        handle_item({type: :step, message:}) if message
        @last_message
      rescue Async::Cancel
        # The cancelled step's stream unwinds with THIS fiber (the Chat's
        # D3 conversion re-raised it); run()'s rescue owns the interrupted
        # bookkeeping and Core::Loop teardown relies on the raise. No belt:
        # nothing lingers (the I50 5th pin's fresh-request contract).
        raise
      rescue Fast::Completions::CancelledError
        # Defensive arm (D3 — the Chat converts, so this is rare): the
        # cancelled shape — no @last_error, no error emit; the nil message
        # breaks the loop.
        nil
      rescue StandardError => e
        # The step's error lands in @last_error with the same assistant
        # message_end error emit as before (the flow contract's
        # no-silent-swallow discipline).
        record_terminal_error(e)
        @last_message
      end

      # The error terminal's recording (the arm that used to sit behind the
      # terminal-Hash check): the payload becomes @last_error — the loop's
      # existing error branches (stopped_on_error?, recover_overflow?)
      # classify it by class. The with-assistant-message arm (a batch
      # executor raised after the assistant recorded) is frozen byte-identical;
      # the no-message arm (pre-stream or mid-stream API failure — the step
      # never completed) synthesizes pi's failure message (D2).
      def record_terminal_error(error)
        @last_error = error
        message = @last_message
        if message&.role == :assistant
          emit(type: :message_end, message:, error: true) # frozen arm, byte-identical
        else
          synthesize_failure_message(error) # D2's new arm
        end
      end

      # The pi-shaped failure trace (pi agent.ts:532-548 handleRunFailure +
      # agent-loop.ts:443-468): an API failure that killed the step still
      # leaves pi's trace — the failure assistant message rides the NORMAL
      # machinery: message_start ONLY when no stream ever started (a
      # mid-stream failure already had its message_start from the first
      # chunk), then handle_item's :step-arm bookkeeping — @last_message,
      # @new_messages, message_end, record, and @chat.add_message (pi
      # pushes the failure message into agent state AND the loop context at
      # message_end — the in-session retry's context mirrors pi; the
      # gem's empty-assistant wire-skip keeps the seed wire-neutral).
      # Deliberately NOT handle_item itself: the :step arm resets the
      # overflow-recovery latch on assistant messages, and pi's reset is
      # clean-response-only (agent-session.ts:1168-1171) — a synthesis
      # during the overflow arm must not defeat the latch.
      def synthesize_failure_message(error)
        message = Message.error_failure(error_message: error.message,
          content: @step_streamed_text, thinking: @step_streamed_thinking)
        emit(type: :message_start, message:) unless @stream_started
        @last_message = message
        @new_messages << message
        emit(type: :message_end, message:)
        record(message)
        @chat.add_message(message)
      end

      def stopped_on_error?
        return false unless @last_error

        emit(type: :turn_end, message: @last_message, error: true)
        emit(type: :agent_end, interrupted: false, error: @last_error, messages: new_messages)
        true
      end

      # Drains queued steering messages (thread-safe consumer side). The
      # I48 file inbox (steer_inbox:) folds into the SAME seam: drained at
      # every consumption point (the outer-loop boundary, the tool-batch
      # arm, the inner loop's complete branch, and this outer break
      # condition) — a stop request found here interrupts the run exactly
      # like a kernel interrupt.
      def steering_messages
        drain_steer_inbox
        drain_queue(@steering_queue)
      end

      # Drains queued follow-up messages (I54 — pi getFollowUpMessages,
      # agent-loop.ts:302-308). The file inbox steers only; no inbox read.
      def follow_up_messages
        drain_queue(@follow_up_queue)
      end

      def drain_queue(queue)
        messages = []
        messages << queue.shift until queue.empty?
        messages
      end

      # @return [Boolean] whether any request file waits in the steer
      #   inbox or the stop-requests inbox (the wake's emptiness check
      #   reads it).
      def steer_inbox_pending?
        return false unless @steer_inbox

        steer_inbox_files(@steer_inbox).any? || steer_inbox_files(stop_inbox_dir).any?
      end

      # The file inbox drain (I48 §5.1 — pi's control-channel discipline,
      # consumed child-side): sorted (the ts-padded names make
      # lexicographic = temporal); each steer file → queue + steer-log
      # entry + unlink (read → queue → log → unlink: a crash before the
      # unlink re-delivers — at-least-once, never lost); a stop request
      # (written to the SIBLING control/stop-requests/ dir per §2.4 —
      # read at the same consumption points) interrupts the run exactly
      # like a kernel interrupt (Async::Cancel — run() turns it into the
      # interrupted :agent_end, the child exits non-zero with the abort
      # message); a file that fails JSON parse is unlinked and skipped
      # (poison-pill safety).
      def drain_steer_inbox
        return unless @steer_inbox

        steer_inbox_files(@steer_inbox).each do |path|
          request = parse_request_file(path)
          if request.nil?
            File.unlink(path) rescue nil # poison: unlink + skip, never crash the run
            next
          end
          next unless request["type"] == "steer"

          steer(request["message"].to_s)
          append_steer_consumption(request)
          File.unlink(path) rescue nil # LAST — a crash before this re-delivers
        end
        steer_inbox_files(stop_inbox_dir).each do |path|
          request = parse_request_file(path)
          File.unlink(path) rescue nil # the interrupt must not re-fire
          next unless request.is_a?(Hash) && request["type"] == "stop"

          raise Async::Cancel, "stop request"
        end
      end

      # The stop-requests inbox: the SIBLING of the steer-requests dir
      # (the §2.4 write path), read at the same consumption points.
      def stop_inbox_dir
        File.expand_path("../stop-requests", @steer_inbox)
      end

      def steer_inbox_files(dir)
        Dir.glob(File.join(dir, "*.json")).sort
      end

      def parse_request_file(path)
        JSON.parse(File.read(path))
      rescue StandardError
        nil
      end

      # The correlated-consumption log (T1): {requestId, consumedAt} per
      # consumed request — the receipt source the parent's steer call
      # polls for THAT request id (never mere inbox acceptance).
      def append_steer_consumption(request)
        log = File.join(File.dirname(@steer_inbox), "steer-log.jsonl")
        File.open(log, "a") do |io|
          io.write(JSON.generate({"requestId" => request["id"], "consumedAt" =>
            (Process.clock_gettime(Process::CLOCK_REALTIME) * 1000).round}))
          io.write("\n")
        end
      rescue StandardError
        nil # the log never blocks delivery (the message is already queued)
      end

      def add_user_message(text)
        message = Message.user(text)
        @chat.add_message(message)
        @new_messages << message
        emit(type: :message_start, message:)
        emit(type: :message_end, message:)
        record(message)
        drain_next_turn_messages
        message
      end

      # The nextTurn drain (I47 — pi _handleUserPrompt, agent-session.ts
      # :2086-2095): AFTER the user message is added/emitted/recorded, the
      # pending queue drains FIFO — each message is a user-role chat
      # message carrying the text (pi convertToLlm, messages.ts:161-170),
      # emits :message_start/:message_end carrying a Hooks::CustomMessage
      # (pi agent-loop.ts:105-126, message_start/end per initial message),
      # and records a custom_message session entry. Wire order
      # [system…, user prompt, *customs-as-user].
      def drain_next_turn_messages
        return unless @hooks

        @hooks.pending_next_turn.each do |pending|
          content = pending[:content]
          chat_message = Message.user(content)
          @chat.add_message(chat_message)
          @new_messages << chat_message
          custom = Hooks::CustomMessage.new(role: :custom, custom_type: pending[:custom_type],
            content:, display: pending[:display])
          emit(type: :message_start, message: custom)
          emit(type: :message_end, message: custom)
          @recorder&.append_custom_message(custom_type: pending[:custom_type], content:, display: pending[:display])
        end
      end

      # The run-end drain's peek (I124): the loop's exit check consults
      # the hooks queue WITHOUT draining it — the drain family stays
      # #drain_next_turn_messages alone, so nothing is duplicated or
      # dropped, and a queue observed here cannot race empty inside the
      # opening arm undetected (that arm breaks before any model call).
      def next_turn_pending?
        @hooks ? @hooks.next_turn_pending? : false
      end

      # The batch consult (pi shouldTerminateToolBatch, agent-loop.ts
      # :690-691): the ids are the PRECEDING assistant message's tool_call
      # ids; TRUE iff the batch is non-empty AND every call was a
      # terminate-marked block.
      def batch_terminated?
        messages = @chat.messages
        tool_index = messages.rindex { |message| message.role == :tool }
        return false unless tool_index

        assistant = messages[0...tool_index].reverse.find { |message| message.role == :assistant }
        return false unless assistant&.tool_calls.is_a?(Hash)

        @hooks.batch_terminate?(assistant.tool_calls.keys.map(&:to_s))
      end

      def install_chat_callbacks
        # The Chat's hook seams re-register the executor's observable
        # events: attribution rides the tool_call id through the per-task
        # closures (the executor closes over ITS call — no Thread/fiber-
        # local pairing anywhere).
        @chat.before_tool_call do |tool_call|
          handle_item({type: :tool_execution_start, tool_call:})
        end
        @chat.after_tool_result do |tool_call, result, duration:|
          handle_item({type: :tool_execution_end, tool_call:, result:, duration:})
        end
        @chat.after_message do |message|
          # Tool result messages appear atomically (the executor's append
          # path); the batch's assistant-with-calls rides ITS append — the
          # step's return is the LAST tool result under the frozen step
          # contract, so this append is the assistant's only recording
          # signal. Streamed final assistants keep the step-return path.
          if message.role == :tool
            handle_item({type: :tool_message, message:})
          else
            handle_item({type: :step, message:})
          end
        end
      end

      def handle_item(item)
        case item[:type]
        when :chunk
          chunk = item[:chunk]
          unless @stream_started
            @stream_started = true
            emit(type: :message_start, message: chunk)
          end
          emit(type: :message_update, chunk:)
        when :step
          @stream_started = false
          message = item[:message]
          @last_message = message
          # A clean assistant response resets the overflow-recovery latch
          # (pi agent-session.ts:1168-1171).
          @overflow_recovery_attempted = false if message.role == :assistant
          # Tool results are recorded by the :tool_message item (the Chat's
          # after_message); the step's own return would double-count them.
          unless message.role == :tool
            @new_messages << message
            emit(type: :message_end, message:) if message.role == :assistant
            record(message)
          end
        when :tool_message
          @new_messages << item[:message]
          emit(type: :message_start, message: item[:message])
          emit(type: :message_end, message: item[:message])
          record(item[:message])
        when :tool_execution_start
          emit(type: :tool_execution_start, tool_call: item[:tool_call])
        when :tool_execution_end
          emit(type: :tool_execution_end, tool_call: item[:tool_call], result: item[:result],
               duration: item[:duration])
        end
      end

      # The event sink: hooks present → the seam (registration-order
      # handlers, then the surface sink the Hooks holds — the loop never
      # double-delivers through its own on_event); nil → today's direct
      # path, byte-identical.
      def emit(event)
        if @hooks
          @hooks.emit(event, context: hooks_context)
        else
          @on_event&.call(event)
        end
      end

      # The emission context (pi's ctx, {cwd:, mode:, session:, identity:}):
      # built by the boot wiring (a Proc re-read per event — /new swaps the
      # recorder), defaulting to the loop's own view (the tests/gates).
      def hooks_context
        return @hooks_context.call if @hooks_context.is_a?(Proc)

        session = @recorder ? {path: @recorder.path, id: @recorder.id} : nil
        {cwd: Dir.pwd, mode: nil, session:, identity: @identity}
      end
    end
  end
end
