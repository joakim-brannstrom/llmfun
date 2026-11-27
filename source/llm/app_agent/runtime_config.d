/// Shared runtime configuration for the application entries.
///
/// The agent has exactly one runtime: the actor runtime. This module carries
/// the pool capacity both of its entries give their worker pool, so neither
/// entry owns a private copy of the number.
module llm.app_agent.runtime_config;

/// Worker-pool capacity for the actor entries. The interactive entry's pool
/// carries the shell host, the main agent, the TUI and the dialogue worker,
/// among other dependent owners; the one-shot entry uses the same capacity for
/// its own owners. The main-thread supervisor blocks outside the pool.
enum runtimePoolSize = 4;
