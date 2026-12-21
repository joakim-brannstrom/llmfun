- integrate internet search, searchxng
- add Z3 as a tool
- add a simple expression execution so the llm can call a tool with e.g. `1+3*4` to calculate 
- add trace logging support to file
- Max timeout when using -p
- deep research
- add a specific /code analyze mode to update the code analysis document
- move choosing a model to the menu
- look at what claude code is doing with .claude/rules and CLAUDE.md
- change the behavior of loading a .llmfun.yaml from the current directory if it exist to only doing it if the project is trusted
- before writing a file check that the file isn't inside a tree of symlinks from the workarea and up
- add more @safe tags
- workarea is not allowed to be a symlink. Security reasons. (Explicitly NOT true yet: until this lands the start-location preflight matches a dangling symlink root under its own name, because realpath reports ENOENT and reveals nothing about the link - `doc/tool_broker.md` section 7.)
- the self improvement of how to use tools should always be injected directly after the system prompt on startup if the chat is empty
- replace "format!" with interpolated strings when possible
- make sound notification configurable in yaml via config.d
- merge the tools listDirectory, removeFile, checksumFile etc to one tool which take a command and then a key/value json string, which is the arguments. This approach should reduce the number of tools that is needed and thus the system prompt. Do a similar thing for sandbox.
- when summarizing the agent context add all messages, excluding the system prompt, to the RAG in one large document under the topic "agent_context". Protect this topic. This should then also be added to the summarized context that all details are saved in the RAG under this topic. Each time an agent is summarized or /new is called the topic is either replaced or deleted.
- Each message that is processed should have their processing time recorded and other useful statistics such as tokens/s, total tokens etc.
- when the context is at 90% only a call to requestCompression should be accepted. Everything else is blocked.
    A nudge has to be feedback to the agent that all other tool calls are blocked. A bit of the history probably need to be rewined.
    An observation also has to be made if the requestCompression mean that the context run out of space. Then rewined more messages from the stack and trigger the same message. Hmm could probably be that easy. Do this loop up to three times, or something like that. If it still fails then do an automatic compression. A "modern LLM" should never fail on this task but "stupid models" maybe could. Should also be a configuration option per model.
- agent.md summary must be executed async in case it is "severly slowed down"
- a /c must also remove all nudges from latest message and up to hmm ten messages back in the history. This is because sometimes a nudge has been added because of a network failure and if the network then comes back online the model/agent becomes confused.
- loadFileToRag should be done async in the DropRagActor. DropRagActor should probably be generic and called RagActor

# ui
- add UI where an agent can query the user for input.
- make it easy to create a simple, straight pipeline from the TUI as a chat message.
- add a tab which show a live stream of tool use
- add a menu item to open a separate window to show more detailed statistic about LLM such as latency, token use in total etc
- add a menu item to navigate the RAG database
- the session sometimes have a system prompt as its description

# pipeline
- must support resuming where a pipeline was last interrupted
- loading prompts from files
    - with fallback to the general agent prompt.
- make it possible to configure in more detail how /code and /plan should work. It can still be a pretty hard coded pipeline but:
1. plan: the review step should be configurable with how many there are and for each one defined it should be possible to configure the prompt.
2. code: same for the review step as for plan.

## plan
- planner
    - Change chain to. First system_design -> criticies plan -> improve -> implementation_guide -> criticies plan -> improve -> done
    - an agent that compare the system design with implementation to find deviations/contradictions

- need a mode when I update the system design and/or implementation_plan. It should then use another type of prompt.

- need to be restructured. First it should analyze the source code to understand the project. This should be written to a file in the run's workarea. Then that is used by the system design step.
- there should be a plan execute
- each implementation task should be written to its own file with enough information for the task to be finished. The current design force the LLM to read the whole implementation plan before it can start on a task.
- there should be a mode where the pipeline execute all tasks and then optionally ask the user for input
- there should be something like /plan update, which goes through the pipeline but with other steering prompt such that the LLM understand that it should fix things in the system design and implementation plan.

# rag
- Add a warning when the DB is wiped. Need to add migration in the future.
- use an actual regulator such as PID och kalman filter for the token window instead of the primitive "5 times and fixed step +/-"
- a tui to inspect the rag DB such as what files are in it, the chunks etc. Look at the GUI for https://github.com/MrDoe/OpenCodeRAG
- add treesitter and grammar for at least c/c++/python
- add a description for a document to the db. It is an optional field
- add a "chunker" for a diff
- add builtin pdf -> text -> rag
- add builtin image -> text -> rag. This should probably be stored as "image path", "description".

# skills
- Consider adding a `skill.load` metric event (tracked by `MetricMonitor`) to identify most-used skills. Deferred — requires designing the metric schema.
- If a skill-related bug prevents agent startup, users can set `disableSkills: true` in their YAML config to bypass all skill logic. This is the primary rollback mechanism.
- Glob-Triggered Skill Activation
- `allowed-tools` Permission Bypass
- skills should be part of the metrics that are collected. How often they are loaded etc
- it should be possible to mark a skill, in the frontmatter, that it should not be shown in the system prompt (xml manifest). Only available for load on demand. But there need to be a way for the model to know there are "hidden tools" that it somehow can request the "frontmatter" for. If possible avoid creating a new tool for this but maybe that is required. Consider different design alternatives.
- all skills should be added to the primary rag upon startup. Removed skills should be removed. But only if the RAG is not in-memory because otherwise it slows down startup. This is because the LLM do not always find the relevant information when it uses knowledge-retrieval because it is inside e.g. a skill's reference.
- when copying scripts also set the executable bit
- the paths that reference where the other files are should be better explained to the agent how to read them. Maybe a listDirectory with the correct path.

# thread modes (the response-owned fold)
- content lifetime differs by mode and which one is wanted is undecided: in maximal a settled batch's content folds away with its batch; in minimal the newest batch's content stays visible until the turn closes. The difference is one line in the shared visibility predicate, so either behavior is a one-line change - picking between them is a UX call, not a technical constraint.

# mcp client
- `notifications/tools/list_changed`: re-run `tools/list` and replace/add/remove the server's names, then announce (seams: `replaceFunction`/`removeFunction`, the owned name set, the announce call). See `doc/mcp_client.md`.
- reconnect with backoff after a child exits (the tools are removed and announced, with no reconnect).
- automatic broker group per server; per-tool tag override.
- HTTP / streamable HTTP transport; MCP resources; prompts; sampling; roots; streaming of tool results; progress notifications; request cancellation.
- magic-word substitution in `mcpServers` values (values are used verbatim).
- registry-change notices for pipeline agents (`AgentExecutionPool` builds plain `Agent` objects; they keep their construction snapshot).
- retries; a per-call timeout distinct from the server `timeout`.

# accepted limitations (decided, not todos)
- The start-location preflight (`startLocation.filter`) is a startup gate and shallow only: it forbids starting at a root, never paths below it. "`.ssh` is off limits inside my workarea" stays a `toolLimits.filesystem` job.
- `execute_command` is outside every path filter - neither `toolLimits.filesystem` nor `startLocation.filter` is a sandbox; real exclusion belongs in the container mount set.
- Configuration is the trust root for every path setting: a project `.llmfun.yaml` may relax a system-level `startLocation.filter` rule. Operator lever: `LLMFUN_SYSTEM_CONFIG` plus `--no-cwd-config`.
