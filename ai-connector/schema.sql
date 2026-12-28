CREATE TABLE focus_sessions (
  id TEXT PRIMARY KEY, owner TEXT NOT NULL, task TEXT NOT NULL, target_minutes INTEGER NOT NULL,
  started_at TEXT NOT NULL, ended_at TEXT, status TEXT NOT NULL CHECK(status IN ('active','completed','cancelled'))
);
CREATE UNIQUE INDEX one_active_focus ON focus_sessions(owner) WHERE status='active';
CREATE INDEX focus_history_owner ON focus_sessions(owner,started_at);
CREATE TABLE focus_presets (
  owner TEXT NOT NULL, name TEXT NOT NULL, work INTEGER NOT NULL, rest INTEGER NOT NULL,
  PRIMARY KEY(owner,name)
);
