/// The message bus package's public surface: the value types and their codec, the delivery contract, the client capability handle and the ten model-facing tools. Anything a consumer outside `llm.msgbus` needs is reachable through this module. The body (`core.d`), the actor (`actor.d`) and the log stay internal to the package.
module llm.msgbus;

public import llm.msgbus.types;
public import llm.msgbus.endpoint;
public import llm.msgbus.client;
public import llm.msgbus.tools;
