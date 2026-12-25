CREATE TABLE turn_costs (
  id INTEGER PRIMARY KEY, host TEXT NOT NULL, account TEXT NOT NULL,
  session_id TEXT NOT NULL, message_id TEXT NOT NULL, at INTEGER, model TEXT,
  input INTEGER NOT NULL, output INTEGER NOT NULL, cache_read INTEGER NOT NULL,
  cache_write INTEGER NOT NULL, subagent TEXT, chain TEXT, cause_kind TEXT NOT NULL,
  cause_id TEXT, tools TEXT NOT NULL, agent TEXT, parent TEXT, project TEXT, branch TEXT,
  worktree TEXT, partial INTEGER NOT NULL, written_at INTEGER NOT NULL,
  UNIQUE (host, account, session_id, message_id));
CREATE INDEX turn_costs_at ON turn_costs (at, id);
CREATE INDEX turn_costs_newest ON turn_costs (host, coalesce(at, 0), id);
CREATE INDEX turn_costs_agent ON turn_costs (agent, at);
CREATE INDEX turn_costs_project ON turn_costs (project, at);
CREATE TABLE turn_tools (
  host TEXT NOT NULL, account TEXT NOT NULL, session_id TEXT NOT NULL,
  message_id TEXT NOT NULL, tool_use_id TEXT NOT NULL, name TEXT NOT NULL,
  result_bytes INTEGER,
  PRIMARY KEY (host, account, session_id, tool_use_id));
CREATE INDEX turn_tools_turn ON turn_tools (host, account, session_id, message_id);
