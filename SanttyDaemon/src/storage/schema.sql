CREATE TABLE threads (
    id TEXT PRIMARY KEY NOT NULL,
    title TEXT NOT NULL,
    working_directory TEXT NOT NULL,
    normalized_cwd TEXT NOT NULL,
    active_provider_id TEXT NOT NULL,
    active_model_id TEXT,
    active_reasoning_effort TEXT,
    turn_count INTEGER NOT NULL DEFAULT 0,
    last_preview TEXT NOT NULL DEFAULT '',
    created_at REAL NOT NULL,
    updated_at REAL NOT NULL,
    is_pinned INTEGER NOT NULL DEFAULT 0,
    is_archived INTEGER NOT NULL DEFAULT 0
, fork_origin_json TEXT);

CREATE INDEX idx_threads_cwd_order
    ON threads (is_archived, normalized_cwd, is_pinned DESC, updated_at DESC);

CREATE INDEX idx_threads_global_order
    ON threads (is_archived, is_pinned DESC, updated_at DESC);

CREATE TABLE provider_bindings (
    thread_id TEXT NOT NULL REFERENCES threads(id) ON DELETE CASCADE,
    provider_id TEXT NOT NULL,
    native_session_id TEXT NOT NULL,
    last_synced_turn_id TEXT,
    updated_at REAL NOT NULL,
    PRIMARY KEY (thread_id, provider_id)
);

CREATE TABLE turns (
    thread_id TEXT NOT NULL REFERENCES threads(id) ON DELETE CASCADE,
    turn_index INTEGER NOT NULL,
    turn_id TEXT NOT NULL,
    provider_id TEXT,
    model_id TEXT,
    user_text TEXT NOT NULL,
    user_images_json TEXT,
    status_json TEXT NOT NULL,
    items_json TEXT NOT NULL,
    usage_json TEXT,
    searchable_text TEXT NOT NULL DEFAULT '',
    started_at REAL NOT NULL,
    finished_at REAL, changes_summary_json TEXT,
    PRIMARY KEY (thread_id, turn_id)
);

CREATE INDEX idx_turns_order
    ON turns (thread_id, turn_index ASC);

CREATE VIRTUAL TABLE threads_fts USING fts5(
    thread_id UNINDEXED,
    title,
    body,
    provider_id,
    working_directory,
    tokenize = 'unicode61'
);

CREATE TABLE thread_store_maintenance (
    id INTEGER PRIMARY KEY CHECK (id = 1),
    last_index_merge_at REAL NOT NULL
);

CREATE TABLE session_events (
    thread_id TEXT NOT NULL,
    epoch INTEGER NOT NULL,
    seq INTEGER NOT NULL,
    event_json TEXT NOT NULL,
    created_at REAL NOT NULL,
    PRIMARY KEY (thread_id, epoch, seq)
);

CREATE INDEX idx_session_events_lookup
    ON session_events (thread_id, epoch, seq ASC);

PRAGMA user_version = 5;
