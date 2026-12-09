/// Resumable Agent execution with an unchanged synchronous facade.
module llm.agent.run_driver;

import logger = std.logger;

import llm.agent;
import llm.config : LlmConfig, NudgeKind;
import llm.summary_agent : SummaryAgent;
import llm.types : ProcessResult;

final class AgentRunDriver {
    private Agent agent;
    private ProcessResult result;
    private ProcessResult.Status lastStatus;
    private size_t consecutiveSameStatus;
    private size_t consecutiveNoToolCallOk;

    private enum MaxConsecutiveSameStatus = 3;
    private enum MaxConsecutiveNoToolCallOk = 5;

    this(Agent agent) {
        this.agent = agent;
    }

    void beginRun() {
        agent.taskDone_ = false;
        agent.taskDoneMessage_ = null;
        result = ProcessResult.init;
        lastStatus = ProcessResult.Status.unknownFailure;
        consecutiveSameStatus = 0;
        consecutiveNoToolCallOk = 0;
        resetStrikes();
    }

    ProcessResult advance(out bool keepRunning, void delegate(ProcessResult) step = null,
            SummaryAgent.ProgressCallback compressCallback = null, bool delegate() interrupt = null) @trusted {
        result = agent.process(interrupt);
        if (step)
            step(result);
        if (agent.taskDone_ || (interrupt && interrupt())) {
            keepRunning = false;
            return result;
        }
        // A step that left a batch open is suspended, not finished: the answers arrive as messages, and the delivery that fills the last slot resumes the turn.
        // No nudge, no compression and no next request while it waits, whatever the step's status says - the resumed step re-detects an overflow or a retry from the same state, and compressing mid-batch would be the worse trade.
        if (agent.hasOpenBatch()) {
            keepRunning = false;
            return result;
        }
        keepRunning = result.hasToolCall;

        final switch (result.status) with (ProcessResult.Status) {
        case ok:
            if (!result.hasToolCall && agent.waitingForVisionResponse) {
                agent.waitingForVisionResponse = false;
                keepRunning = true;
                resetStrikes();
            } else if (!result.hasToolCall) {
                // No tool call: continue the turn via the configurable
                // recovery ladder
                if (!agent.addEscalatedNudge(NudgeKind.recovery)) {
                    result.status = ProcessResult.Status.agentStuckInLoop;
                    keepRunning = false;
                    break;
                }
                keepRunning = true;
            } else {
                // ok WITH tool calls
                keepRunning = true;
                resetStrikes();
            }
            break;
        case needCompression:
            agent.compress(force: true, callback: compressCallback);
            keepRunning = true;
            resetStrikes();
            break;
        case unknownFailure:
            keepRunning = false;
            break;
        case retryLater:
            keepRunning = true;
            break;
        case networkFailure:
            keepRunning = false;
            break;
        case needMoreThinking:
            if (!agent.addEscalatedNudge(NudgeKind.keepReasoning)) {
                result.status = ProcessResult.Status.agentStuckInLoop;
                keepRunning = false;
                break;
            }
            keepRunning = true;
            break;
        case agentStuckInLoop:
            // unreachable: the only place this status is set is inside this
            // very switch (ladder exhaustion), which ends the turn in the
            // same pass (keepRunning = false).
            keepRunning = false;
        }

        if (result.status == lastStatus && result.status != ProcessResult.Status.ok) {
            consecutiveSameStatus++;
            if (consecutiveSameStatus > MaxConsecutiveSameStatus) {
                logger.warningf("Agent stuck in loop with status %s after %s iterations, breaking",
                        result.status, consecutiveSameStatus);
                result.status = ProcessResult.Status.agentStuckInLoop;
                keepRunning = false;
            }
        } else {
            lastStatus = result.status;
            consecutiveSameStatus = 1;
        }
        if (result.status == ProcessResult.Status.ok && !result.hasToolCall) {
            consecutiveNoToolCallOk++;
            if (consecutiveNoToolCallOk > MaxConsecutiveNoToolCallOk) {
                logger.warningf("Agent stuck in continue loop without tool calls after %s iterations, breaking",
                        consecutiveNoToolCallOk);
                result.status = ProcessResult.Status.agentStuckInLoop;
                keepRunning = false;
            }
        } else {
            consecutiveNoToolCallOk = 0;
        }

        if (agent.needCompression || agent.toolCtx.agentCompressionRequest) {
            // compress at the end because it could be filled with junk
            agent.compress(callback: compressCallback);
        } else {
            agent.addCompressionNudge();
        }
        return result;
    }

    ProcessResult runToCompletion(void delegate(ProcessResult) step = null,
            SummaryAgent.ProgressCallback compressCallback = null, bool delegate() interrupt = null) @trusted {
        beginRun();
        bool keepRunning;
        do {
            advance(keepRunning, step, compressCallback, interrupt);
        }
        while (keepRunning);
        return result;
    }

    private void resetStrikes() @safe nothrow {
        agent.keepReasoningStrikes = 0;
        agent.continueStrikes = 0;
    }
}

version (unittest) {
    private final class CannedRunAgent : Agent {
        ProcessResult[] canned;
        size_t served;
        size_t taskDoneAt = size_t.max;
        size_t compressionCalls;
        string[] trace;

        this(string name, LlmConfig conf) {
            super(name, conf, null, null);
        }

        override ProcessResult process(bool delegate() interrupt) @trusted nothrow {
            assert(served < canned.length, "the driver requested an unconfigured result");
            auto next = canned[served++];
            trace ~= "process";
            if (served == taskDoneAt) {
                taskDone_ = true;
                taskDoneMessage_ = "finished";
            }
            return next;
        }

        override SummaryAgent.CompressResult compress(double threshold = 0.9,
                bool force = false, SummaryAgent.ProgressCallback callback = null) {
            compressionCalls++;
            trace ~= force ? "compress:force" : "compress:auto";
            if (callback !is null)
                callback(1, 1, "fixture");
            return SummaryAgent.CompressResult.init;
        }
    }

    private CannedRunAgent makeDriverAgent(ProcessResult[] canned) {
        auto agent = new CannedRunAgent("run-driver", makeAgentTestConfig("llmfun/config/prompt"));
        agent.canned = canned;
        return agent;
    }

    @("an interrupted advance observes its result before stopping without compression")
    @system unittest {
        import std.conv : text;

        auto agent = makeDriverAgent([
            ProcessResult(status: ProcessResult.Status.needCompression),
            ProcessResult(status: ProcessResult.Status.unknownFailure)
        ]);
        agent.toolContext.agentRequestCompression("sentinel");
        auto driver = new AgentRunDriver(agent);
        driver.beginRun();

        bool keepRunning = true;
        auto result = driver.advance(keepRunning, (stepResult) {
            agent.trace ~= "observe:" ~ stepResult.status.text;
        }, interrupt: () { agent.trace ~= "interrupt"; return true; });

        assert(result.status == ProcessResult.Status.needCompression);
        assert(!keepRunning);
        assert(agent.served == 1);
        assert(agent.trace == [
            "process", "observe:needCompression", "interrupt"
        ]);
        assert(agent.compressionCalls == 0);
        assert(agent.toolContext.agentCompressionRequest);
        assert(agent.toolContext.agentCompressionMessageToSelf == "sentinel");
    }

    @("beginning a new run clears completion, strike and repeated-status state")
    @system unittest {
        ProcessResult[] canned;
        canned.length = 6;
        foreach (ref next; canned)
            next.status = ProcessResult.Status.retryLater;
        auto agent = makeDriverAgent(canned);
        auto driver = new AgentRunDriver(agent);

        driver.beginRun();
        foreach (_; 0 .. 3) {
            bool keepRunning;
            auto result = driver.advance(keepRunning);
            assert(keepRunning);
            assert(result.status == ProcessResult.Status.retryLater);
        }

        agent.toolContext.taskDone("stale answer");
        agent.keepReasoningStrikes = 2;
        agent.continueStrikes = 3;
        driver.beginRun();
        assert(agent.takeTaskDoneMessage().length == 0);
        assert(agent.keepReasoningStrikes == 0);
        assert(agent.continueStrikes == 0);

        foreach (_; 0 .. 3) {
            bool keepRunning;
            auto result = driver.advance(keepRunning);
            assert(keepRunning, "a new run must not inherit the previous repeated-status count");
            assert(result.status == ProcessResult.Status.retryLater);
        }
        assert(agent.served == 6);
    }

    @("the no-tool safety limit stops above five advances rather than at five")
    @system unittest {
        ProcessResult[] canned;
        canned.length = 6;
        foreach (ref next; canned)
            next.status = ProcessResult.Status.ok;
        auto conf = makeAgentTestConfig("llmfun/config/prompt");
        conf.nudges.recovery.enabled = false;
        auto agent = new CannedRunAgent("run-driver", conf);
        agent.canned = canned;
        auto driver = new AgentRunDriver(agent);
        driver.beginRun();

        size_t advances;
        bool keepRunning;
        ProcessResult result;
        do {
            result = driver.advance(keepRunning);
            advances++;
            if (advances < 6) {
                assert(keepRunning);
                assert(result.status == ProcessResult.Status.ok);
            }
        }
        while (keepRunning);

        assert(advances == 6);
        assert(!keepRunning);
        assert(result.status == ProcessResult.Status.agentStuckInLoop);
        assert(agent.served == 6);
    }
}
