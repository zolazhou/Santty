use super::*;
use rusqlite::{Connection, OptionalExtension, Row, params, params_from_iter};
use santty_daemon_proto::{SwiftRefDate, UnixSecsF64};
use std::time::{SystemTime, UNIX_EPOCH};

pub struct Threads(pub Connection);
fn date(seconds: f64) -> SwiftRefDate {
    UnixSecsF64(seconds).into()
}
fn unix(date: SwiftRefDate) -> f64 {
    UnixSecsF64::from(date).0
}
fn summary(r: &Row) -> rusqlite::Result<AgentThreadSummary> {
    Ok(AgentThreadSummary {
        id: r.get::<_, String>("id")?.parse().map_err(|e| {
            rusqlite::Error::FromSqlConversionFailure(0, rusqlite::types::Type::Text, Box::new(e))
        })?,
        title: r.get("title")?,
        workingDirectory: r.get("working_directory")?,
        activeProviderID: r.get("active_provider_id")?,
        activeModelID: r.get("active_model_id")?,
        activeReasoningEffort: r.get("active_reasoning_effort")?,
        turnCount: r.get("turn_count")?,
        lastPreview: r.get("last_preview")?,
        createdAt: date(r.get("created_at")?),
        updatedAt: date(r.get("updated_at")?),
        isPinned: r.get("is_pinned")?,
        isArchived: r.get("is_archived")?,
    })
}
fn optional<T: serde::de::DeserializeOwned>(row: &Row, name: &str) -> Result<Option<T>> {
    Ok(row
        .get::<_, Option<String>>(name)?
        .map(|v| serde_json::from_str(&v))
        .transpose()?)
}
fn encoded<T: serde::Serialize>(value: &Option<T>) -> Result<Option<String>> {
    Ok(value.as_ref().map(serde_json::to_string).transpose()?)
}
pub(super) fn normalized(path: &Path) -> Result<String> {
    let mut out = PathBuf::new();
    for part in std::path::absolute(path)?.components() {
        if part == std::path::Component::ParentDir {
            out.pop();
        } else {
            out.push(part);
        }
    }
    Ok(out.display().to_string())
}
impl Threads {
    pub fn open(data: &Path) -> Result<Self> {
        let path = data.join("threads.sqlite");
        let file = std::fs::OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(false)
            .mode(0o600)
            .custom_flags(libc::O_NOFOLLOW)
            .open(&path)?;
        file.set_permissions(fs::Permissions::from_mode(0o600))?;
        let mut db = Connection::open(path)?;
        let version: i64 = db.query_row("PRAGMA user_version", [], |r| r.get(0))?;
        ensure!(
            version == 5
                || version == 0
                    && db.query_row("SELECT count(*) FROM sqlite_master", [], |r| r
                        .get::<_, i64>(0))?
                        == 0,
            "Unsupported thread schema {version}"
        );
        if version == 0 {
            db.execute_batch("PRAGMA auto_vacuum=INCREMENTAL;")?;
        }
        // Apple's read-only SQLite cannot open a WAL database without its sidecars.
        #[cfg(target_os = "macos")]
        {
            use rusqlite::ffi;
            let mut persist = 1_i32;
            // SAFETY: the connection is exclusively held and SQLite only borrows the flag during this call.
            let rc = unsafe {
                ffi::sqlite3_file_control(
                    db.handle(),
                    c"main".as_ptr(),
                    ffi::SQLITE_FCNTL_PERSIST_WAL,
                    (&raw mut persist).cast(),
                )
            };
            ensure!(rc == ffi::SQLITE_OK, "Cannot persist SQLite WAL: {rc}");
        }
        db.execute_batch(
            "PRAGMA foreign_keys=ON; PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL;",
        )?;
        if version == 0 {
            let t = db.transaction()?;
            t.execute_batch(include_str!("schema.sql"))?;
            t.commit()?;
        }
        Ok(Self(db))
    }
    pub fn list(&self, q: DaemonThreadListParams) -> Result<Vec<AgentThreadSummary>> {
        let mut sql = "SELECT t.* FROM threads t WHERE is_archived=0".to_owned();
        let mut args = vec![];
        if !q.includeAllDirectories
            && let Some(path) = q.workingDirectory
        {
            sql.push_str(" AND normalized_cwd=?");
            args.push(normalized(Path::new(&path))?);
        }
        for word in q.query.to_lowercase().split_whitespace() {
            sql.push_str(" AND (");
            if word.chars().any(char::is_alphanumeric) {
                sql.push_str(
                    "t.id IN (SELECT thread_id FROM threads_fts WHERE threads_fts MATCH ?) OR ",
                );
                args.push(format!(
                    "\"{}\"*",
                    word.replace('"', "\"\"").replace('\0', "")
                ));
            }
            sql.push_str("instr(lower(title),?) OR instr(lower(last_preview),?) OR instr(lower(working_directory),?) OR instr(lower(active_provider_id),?) OR EXISTS(SELECT 1 FROM turns u WHERE u.thread_id=t.id AND instr(lower(u.searchable_text),?)))");
            args.extend(std::iter::repeat_n(word.to_string(), 5));
        }
        sql.push_str(" ORDER BY is_pinned DESC,updated_at DESC,id ASC");
        Ok(self
            .0
            .prepare(&sql)?
            .query_map(params_from_iter(args), summary)?
            .collect::<rusqlite::Result<_>>()?)
    }
    pub fn load(&self, id: SwiftUuid) -> Result<Option<PersistedAgentThread>> {
        let db = &self.0;
        let key = id.to_string();
        let Some((summary, origin)) = db
            .query_row("SELECT * FROM threads WHERE id=?", [&key], |r| {
                Ok((summary(r)?, r.get::<_, Option<String>>("fork_origin_json")?))
            })
            .optional()?
        else {
            return Ok(None);
        };
        let mut thread = PersistedAgentThread {
            version: 1,
            summary,
            forkOrigin: origin.map(|s| serde_json::from_str(&s)).transpose()?,
            providerBindings: Default::default(),
            turns: vec![],
        };
        let mut stmt = db.prepare("SELECT * FROM provider_bindings WHERE thread_id=?")?;
        let mut rows = stmt.query([&key])?;
        while let Some(r) = rows.next()? {
            let b = ProviderSessionBinding {
                providerID: r.get("provider_id")?,
                nativeSessionID: r.get("native_session_id")?,
                lastSyncedTurnID: r.get("last_synced_turn_id")?,
                updatedAt: date(r.get("updated_at")?),
            };
            thread.providerBindings.insert(b.providerID.clone(), b);
        }
        let mut stmt = db.prepare("SELECT * FROM turns WHERE thread_id=? ORDER BY turn_index")?;
        let mut rows = stmt.query([&key])?;
        while let Some(r) = rows.next()? {
            thread.turns.push(PersistedAgentTurn {
                id: r.get("turn_id")?,
                providerID: r.get("provider_id")?,
                modelID: r.get("model_id")?,
                userText: r.get("user_text")?,
                userImages: optional(r, "user_images_json")?,
                status: serde_json::from_str(&r.get::<_, String>("status_json")?)?,
                items: serde_json::from_str(&r.get::<_, String>("items_json")?)?,
                usage: optional(r, "usage_json")?,
                changesSummary: optional(r, "changes_summary_json")?,
                startedAt: date(r.get("started_at")?),
                finishedAt: r.get::<_, Option<f64>>("finished_at")?.map(date),
            });
        }
        Ok(Some(thread))
    }
    pub fn save(&mut self, thread: &PersistedAgentThread) -> Result<()> {
        ensure!(thread.version == 1, "Invalid thread version");
        let tx = self.0.transaction()?;
        let s = &thread.summary;
        let id = s.id.to_string();
        tx.execute("INSERT OR REPLACE INTO threads(id,title,working_directory,normalized_cwd,active_provider_id,active_model_id,active_reasoning_effort,turn_count,last_preview,created_at,updated_at,is_pinned,is_archived,fork_origin_json) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?)",params![id,s.title,s.workingDirectory,normalized(Path::new(&s.workingDirectory))?,s.activeProviderID,s.activeModelID,s.activeReasoningEffort,s.turnCount,s.lastPreview,unix(s.createdAt),unix(s.updatedAt),s.isPinned,s.isArchived,encoded(&thread.forkOrigin)?])?;
        for b in thread.providerBindings.values() {
            tx.execute("INSERT INTO provider_bindings(thread_id,provider_id,native_session_id,last_synced_turn_id,updated_at) VALUES(?,?,?,?,?)",params![id,b.providerID,b.nativeSessionID,b.lastSyncedTurnID,unix(b.updatedAt)])?;
        }
        let mut body = vec![];
        for (i, t) in thread.turns.iter().enumerate() {
            let text = render::searchable(t);
            tx.execute("INSERT INTO turns(thread_id,turn_index,turn_id,provider_id,model_id,user_text,user_images_json,status_json,items_json,usage_json,searchable_text,started_at,finished_at,changes_summary_json) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?)",params![id,i as i64,t.id,t.providerID,t.modelID,t.userText,encoded(&t.userImages)?,serde_json::to_string(&t.status)?,serde_json::to_string(&t.items)?,encoded(&t.usage)?,text,unix(t.startedAt),t.finishedAt.map(unix),encoded(&t.changesSummary)?])?;
            if !text.is_empty() {
                body.push(text)
            }
        }
        tx.execute("DELETE FROM threads_fts WHERE thread_id=?", [&id])?;
        tx.execute("INSERT INTO threads_fts(thread_id,title,body,provider_id,working_directory) VALUES(?,?,?,?,?)",params![id,s.title,body.join("\n"),s.activeProviderID,s.workingDirectory])?;
        tx.commit()?;
        Ok(())
    }
    pub fn pin(&self, id: SwiftUuid) -> Result<Option<bool>> {
        Ok(self
            .0
            .query_row(
                "SELECT is_pinned FROM threads WHERE id=?",
                [id.to_string()],
                |r| r.get(0),
            )
            .optional()?)
    }
    pub fn delete(&mut self, id: SwiftUuid) -> Result<()> {
        let tx = self.0.transaction()?;
        for sql in [
            "DELETE FROM session_events WHERE thread_id=?",
            "DELETE FROM threads_fts WHERE thread_id=?",
            "DELETE FROM threads WHERE id=?",
        ] {
            tx.execute(sql, [id.to_string()])?;
        }
        tx.commit()?;
        Ok(())
    }
    pub fn fork(&mut self, p: DaemonThreadForkParams) -> Result<AgentThreadSummary> {
        let mut thread = self.load(p.threadID)?.context(NOT_FOUND)?;
        let index = thread
            .turns
            .iter()
            .position(|t| t.id == p.throughTurnID)
            .context("Invalid fork turn")?;
        thread.turns.truncate(index + 1);
        let last = &mut thread.turns[index];
        ensure!(
            matches!(&last.status,PersistedTurnStatus::Completed{_0:reason} if !matches!(reason,AgentStopReason::Cancelled)),
            "Invalid fork turn"
        );
        last.items
            .retain(|i| !matches!(i, PersistedTimelineItem::Handoff { .. }));
        let s = &mut thread.summary;
        thread.forkOrigin = Some(AgentThreadForkOrigin {
            threadID: s.id,
            turnID: last.id.clone(),
            title: s.title.clone(),
            turnNumber: index as i64 + 1,
        });
        thread.providerBindings.clear();
        s.id = SwiftUuid::random();
        s.title = format!("Fork · {}", s.title);
        s.isPinned = false;
        s.isArchived = false;
        s.turnCount = index as i64 + 1;
        s.updatedAt = date(SystemTime::now().duration_since(UNIX_EPOCH)?.as_secs_f64());
        s.createdAt = s.updatedAt;
        s.lastPreview = last
            .items
            .iter()
            .rev()
            .find_map(|i| match i {
                PersistedTimelineItem::AssistantText { text, .. } if !text.trim().is_empty() => {
                    Some(text.trim())
                }
                _ => None,
            })
            .unwrap_or(last.userText.trim())
            .chars()
            .take(140)
            .collect();
        self.save(&thread)?;
        Ok(thread.summary)
    }
    pub fn read(&self, p: AgentThreadReadRequest) -> Result<Value> {
        let thread = self.load(p.threadID)?.context(NOT_FOUND)?;
        Ok(json!(render::read(&thread, p)?))
    }
}

// Event rows are independent of saved turns. An epoch change invalidates
// replay from an older incarnation of the same thread.
impl Threads {
    pub fn append_event(&self, e: &AgentSessionEventEnvelope) -> Result<()> {
        if matches!(e.event, AgentSessionEvent::SubscriptionUsageUpdated { .. }) {
            return Ok(());
        }
        self.0.execute("INSERT OR REPLACE INTO session_events(thread_id,epoch,seq,event_json,created_at) VALUES(?,?,?,?,?)",params![e.threadID.to_string(),e.epoch as i64,e.seq as i64,serde_json::to_string(&e.event)?,SystemTime::now().duration_since(UNIX_EPOCH)?.as_secs_f64()])?;
        Ok(())
    }
    pub fn replay(
        &self,
        id: SwiftUuid,
        epoch: u64,
        after: u64,
        limit: i64,
    ) -> Result<Vec<AgentSessionEventEnvelope>> {
        let mut stmt=self.0.prepare("SELECT seq,event_json FROM session_events WHERE thread_id=? AND epoch=? AND seq>? ORDER BY seq LIMIT ?")?;
        let mut rows = stmt.query(params![
            id.to_string(),
            epoch as i64,
            after as i64,
            limit.max(1)
        ])?;
        let mut events = vec![];
        while let Some(row) = rows.next()? {
            events.push(AgentSessionEventEnvelope {
                threadID: id,
                epoch,
                seq: row.get::<_, i64>(0)? as u64,
                event: serde_json::from_str(&row.get::<_, String>(1)?)?,
            })
        }
        Ok(events)
    }
    pub fn prune(&self, id: SwiftUuid, epoch: u64, keep: i64) -> Result<()> {
        self.0.execute("DELETE FROM session_events WHERE thread_id=?1 AND (epoch!=?2 OR seq NOT IN (SELECT seq FROM session_events WHERE thread_id=?1 AND epoch=?2 ORDER BY seq DESC LIMIT ?3))",params![id.to_string(),epoch as i64,keep.max(0)])?;
        Ok(())
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    fn schema(db: &Connection) -> Vec<String> {
        db.prepare("SELECT sql FROM sqlite_master WHERE sql IS NOT NULL AND name NOT LIKE 'threads_fts_%' ORDER BY name").unwrap().query_map([],|r|r.get(0)).unwrap().collect::<rusqlite::Result<_>>().unwrap()
    }
    #[test]
    fn schema_and_replay() -> Result<()> {
        let seed = tempfile::tempdir()?;
        let fresh = tempfile::tempdir()?;
        fs::write(
            seed.path().join("threads.sqlite"),
            include_bytes!("../../../contracts/corpus/sqlite/threads.sqlite"),
        )?;
        let swift = Threads::open(seed.path())?;
        let mut rust = Threads::open(fresh.path())?;
        assert_eq!(schema(&swift.0), schema(&rust.0));
        assert_eq!(
            rust.0
                .query_row("PRAGMA auto_vacuum", [], |r| r.get::<_, i64>(0))?,
            2
        );
        assert_eq!(
            rust.0
                .query_row("PRAGMA user_version", [], |r| r.get::<_, i64>(0))?,
            5
        );
        assert_eq!(
            rust.0
                .query_row("PRAGMA journal_mode", [], |r| r.get::<_, String>(0))?,
            "wal"
        );
        assert_eq!(
            rust.0
                .query_row("PRAGMA foreign_keys", [], |r| r.get::<_, i64>(0))?,
            1
        );
        let expected: Value = serde_json::from_str(include_str!(
            "../../../contracts/corpus/sqlite/expected.json"
        ))?;
        for key in ["thread1", "thread2"] {
            let thread: PersistedAgentThread = serde_json::from_value(expected[key].clone())?;
            rust.save(&thread)?;
            assert_eq!(json!(rust.load(thread.summary.id)?), expected[key]);
        }
        let id = serde_json::from_value(expected["thread1"]["summary"]["id"].clone())?;
        let events = swift.replay(id, 1, 0, 4096)?;
        assert_eq!(json!(events), expected["thread1SessionEvents"]);
        for e in &events {
            rust.append_event(e)?
        }
        assert_eq!(json!(rust.replay(id, 1, 1, 1)?), json!([events[1]]));
        rust.prune(id, 1, 1)?;
        assert_eq!(rust.replay(id, 1, 0, 4096)?.len(), 1);
        rust.prune(id, 2, 1)?;
        assert!(rust.replay(id, 1, 0, 4096)?.is_empty());
        if let Some(dir) = env::var_os("SANTTY_VERIFY_RUST_ROUNDTRIP_DIR") {
            drop(rust);
            let dir = Path::new(&dir).join("sqlite");
            fs::DirBuilder::new().mode(0o700).create(&dir)?;
            for entry in fs::read_dir(fresh.path())? {
                let entry = entry?;
                fs::copy(entry.path(), dir.join(entry.file_name()))?;
            }
        }
        Ok(())
    }
}
