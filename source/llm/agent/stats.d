/// Agent-owned stats and immutable metadata publication.
/// Subscribers receive value snapshots without gaining access to the executing Agent.
module llm.agent.stats;

import logger = std.logger;
import std.algorithm : sort;
import std.exception : collectException;

import llm.agent.protocol : AgentStats;
import llm.skill : Skill;
import my.actor : WeakAddress, dynSend;

struct SkillManifestEntry {
    string name;
    string description;
    bool alwaysApply;
}

struct SkillManifestSnapshot {
    string agentId;
    immutable(SkillManifestEntry)[] entries;
}

struct ModelSelectionSnapshot {
    string agentId;
    long activeCodeModelIndex;
    string model;
}

struct ModelChangeOutcome {
    string oldModel;
    ModelSelectionSnapshot selection;
    bool recomputingPrompt;
    string error;
}

struct ModelChanged {
    string requestId;
    string oldModel;
    ModelSelectionSnapshot selection;
    bool recomputingPrompt;
    AgentStats stats;
}

SkillManifestSnapshot snapshotSkillManifest(string agentId, Skill[] skills) {
    SkillManifestEntry[] entries;
    entries.length = skills.length;
    foreach (index, skill; skills) {
        entries[index].name = skill.name.idup;
        entries[index].description = skill.description.idup;
        entries[index].alwaysApply = skill.alwaysApply;
    }
    entries.sort!((left, right) => left.name < right.name);
    SkillManifestSnapshot snapshot;
    snapshot.agentId = agentId.idup;
    snapshot.entries = cast(immutable(SkillManifestEntry)[]) entries;
    return snapshot;
}

ModelSelectionSnapshot ownedModelSelection(ModelSelectionSnapshot source) {
    source.agentId = source.agentId.idup;
    source.model = source.model.idup;
    return source;
}

AgentStats ownedAgentStats(AgentStats source) {
    source.model = source.model.idup;
    return source;
}

/// Actor-local, on-change stats fanout. Terminal publication is an explicit event, not a heartbeat.
final class AgentStatsPublisher {
    alias Sender = void delegate(WeakAddress subscriber, AgentStats stats);

    private WeakAddress[] subscribers;
    private AgentStats current;
    private bool hasCurrent;
    private Sender sender;

    this(Sender sender = null) {
        if (sender is null) {
            this.sender = (WeakAddress subscriber, AgentStats stats) {
                dynSend(subscriber, "agentStats", stats);
            };
        } else {
            this.sender = sender;
        }
    }

    bool subscribe(WeakAddress subscriber) {
        if (subscriber.empty)
            return false;
        foreach (existing; subscribers) {
            if (existing == subscriber)
                return false;
        }
        subscribers ~= subscriber;
        if (hasCurrent)
            send(subscriber, current);
        return true;
    }

    void publish(AgentStats stats) {
        publishImpl(stats, false);
    }

    void publishTerminal(AgentStats stats) {
        publishImpl(stats, true);
    }

    WeakAddress[] subscriberSnapshot() {
        return subscribers.dup;
    }

    private void publishImpl(AgentStats stats, bool terminal) {
        if (hasCurrent && !terminal && current == stats)
            return;
        current = ownedAgentStats(stats);
        hasCurrent = true;
        foreach (subscriber; subscribers)
            send(subscriber, current);
    }

    private void send(WeakAddress subscriber, AgentStats stats) {
        auto outgoing = ownedAgentStats(stats);
        scope (exit)
            outgoing = AgentStats.init;
        try
            sender(subscriber, outgoing);
        catch (Exception e)
            logger.errorf("agent stats delivery failed: %s", e.msg).collectException;
    }
}

@("stats subscribers receive an immediate value and only changes plus terminal events afterwards")
unittest {
    import my.actor : scopedActor;

    auto recipient = scopedActor;
    AgentStats[] received;
    auto publisher = new AgentStatsPublisher((WeakAddress _, AgentStats stats) {
        received ~= stats;
    });
    const initial = AgentStats(4, 40, 36, 2.5, "model-a");
    publisher.publish(initial);
    assert(publisher.subscribe(recipient.address()));
    assert(received.length == 1 && received[0] == initial);
    assert(!publisher.subscribe(recipient.address()));
    assert(received.length == 1);

    publisher.publish(initial);
    assert(received.length == 1);
    AgentStats changed = initial;
    changed.contextUsed = 5;
    publisher.publish(changed);
    assert(received.length == 2 && received[$ - 1].contextUsed == 5);
    publisher.publishTerminal(changed);
    assert(received.length == 3 && received[$ - 1] == changed);
}

@("dead weak stats subscribers do not fail publication or subsequent subscriptions")
unittest {
    import my.actor : scopedActor;

    WeakAddress departed;
    {
        auto recipient = scopedActor;
        departed = recipient.address();
    }
    auto publisher = new AgentStatsPublisher;
    publisher.publish(AgentStats(1, 10, 9, 1.0, "model-a"));
    assert(publisher.subscribe(departed));
    publisher.publish(AgentStats(2, 10, 9, 2.0, "model-a"));
    publisher.publishTerminal(AgentStats(2, 10, 9, 2.0, "model-a"));
}

@("skill manifests are stable sorted values detached from the SkillManager records")
unittest {
    import llm.skill : Skill;

    auto names = "original".dup;
    auto descriptions = "first description".dup;
    Skill[] skills = [
        Skill("zeta", "last"),
        Skill(cast(string) names, cast(string) descriptions, null, true)
    ];
    auto snapshot = snapshotSkillManifest("agent-a", skills);
    names[] = 'X';
    descriptions[] = 'X';
    skills[0].name = "changed";
    assert(snapshot.agentId == "agent-a");
    assert(snapshot.entries.length == 2);
    assert(snapshot.entries[0].name == "original");
    assert(snapshot.entries[0].description == "first description");
    assert(snapshot.entries[0].alwaysApply);
    assert(snapshot.entries[1].name == "zeta");
}
