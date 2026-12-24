CREATE TABLE IF NOT EXISTS records (
  id INTEGER PRIMARY KEY, kind TEXT NOT NULL, number INTEGER NOT NULL, project TEXT,
  title TEXT NOT NULL, body TEXT, status TEXT, blocked_from TEXT, priority INTEGER, meta TEXT,
  created_by TEXT NOT NULL, created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL,
  deleted_at INTEGER, UNIQUE (kind, number));
CREATE TABLE IF NOT EXISTS records_facts (
  id INTEGER PRIMARY KEY, record INTEGER NOT NULL, fact TEXT NOT NULL, from_status TEXT,
  to_status TEXT, priority INTEGER, mover TEXT, by TEXT NOT NULL, reason TEXT,
  at INTEGER NOT NULL);
CREATE INDEX IF NOT EXISTS records_facts_record ON records_facts (record);
CREATE TABLE IF NOT EXISTS record_links (
  id INTEGER PRIMARY KEY, from_id INTEGER NOT NULL, to_id INTEGER NOT NULL, type TEXT NOT NULL,
  by TEXT NOT NULL, at INTEGER NOT NULL, UNIQUE (from_id, to_id, type));
CREATE INDEX IF NOT EXISTS record_links_to ON record_links (to_id);
CREATE TABLE IF NOT EXISTS record_aliases (
  alias TEXT PRIMARY KEY, record INTEGER NOT NULL, at INTEGER NOT NULL);
CREATE TABLE IF NOT EXISTS record_sequences (kind TEXT PRIMARY KEY, next INTEGER NOT NULL);
CREATE TABLE IF NOT EXISTS record_marks (
  source TEXT PRIMARY KEY, agent TEXT NOT NULL, account TEXT, session_id TEXT, text TEXT,
  at INTEGER NOT NULL,
  record INTEGER, no_request TEXT, by TEXT, marked_at INTEGER);
CREATE INDEX IF NOT EXISTS record_marks_open ON record_marks (agent, at)
  WHERE record IS NULL AND no_request IS NULL;
CREATE TABLE IF NOT EXISTS record_places (source TEXT PRIMARY KEY, place INTEGER NOT NULL);
CREATE TABLE IF NOT EXISTS record_events (
  source TEXT PRIMARY KEY, outcome TEXT NOT NULL, record INTEGER, at INTEGER NOT NULL);
CREATE INDEX IF NOT EXISTS record_events_pending ON record_events (source)
  WHERE outcome = 'pending';
