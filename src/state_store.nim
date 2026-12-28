## Session persistence concept adapted from Nous Research's Hermes Agent (MIT).
import std/[dynlib, json, os, strutils, times, unicode]
import types

type
  SessionInfo* = object
    id*, created*, updated*, preview*: string
    messageCount*: int
  SearchHit* = tuple[id, updated, snippet: string]
  Session* = tuple[found: bool, id: string, messages: seq[Message]]
  StoreError = object of CatchableError
  Api = object
    open: proc(path: cstring, db: var pointer): cint {.cdecl.}
    close: proc(db: pointer): cint {.cdecl.}
    prepare_v2: proc(db: pointer, sql: cstring, n: cint, stmt: var pointer,
                     tail: pointer): cint {.cdecl.}
    bind_text: proc(stmt: pointer, i: cint, s: cstring, n: cint, d: pointer): cint {.cdecl.}
    step, finalize, reset: proc(stmt: pointer): cint {.cdecl.}
    column_text: proc(stmt: pointer, i: cint): cstring {.cdecl.}
    column_bytes: proc(stmt: pointer, i: cint): cint {.cdecl.}
  Store = object
    db: pointer
    fts: bool

proc loadApi(): Api =
  when defined(windows):
    const names = ["sqlite3.dll"]
  else:
    const names = ["libsqlite3.so.0", "libsqlite3.so"]
  for name in names:
    let lib = loadLib(name)
    if lib == nil: continue
    var complete = true
    for field, fn in fieldPairs(result):
      fn = cast[type(fn)](lib.symAddr("sqlite3_" & field))
      if fn == nil: complete = false
    if complete: return
    unloadLib(lib)
    result = Api()

let api = loadApi()

proc sqliteAvailable*(): bool =
  api.open != nil and getEnv("HERMES_DISABLE_SQLITE") != "1"

proc ensure(ok: bool) =
  if not ok: raise newException(StoreError, "SQLite operation failed")

proc advance(stmt: pointer): bool =
  let rc = api.step(stmt)
  ensure(rc in [100.cint, 101.cint])
  rc == 100

template statement(db: pointer, sql: string, stmt, body: untyped) =
  block:
    var stmt: pointer
    ensure(api.prepare_v2(db, sql.cstring, -1, stmt, nil) == 0)
    defer: discard api.finalize(stmt)
    body

proc params(stmt: pointer, args: openArray[string]) =
  for i, arg in args:
    ensure(api.bind_text(stmt, cint(i+1), arg.cstring, cint(arg.len), cast[pointer](-1)) == 0)

proc col(stmt: pointer, i: cint): string =
  let s = api.column_text(stmt, i)
  if s != nil:
    result = newString(api.column_bytes(stmt, i))
    if result.len > 0: copyMem(addr result[0], s, result.len)

proc run(db: pointer, sql: string, args: varargs[string]) =
  statement(db, sql, q):
    q.params(args)
    ensure(not q.advance())

proc exists(db: pointer, sql: string, args: varargs[string]): bool =
  statement(db, sql, q):
    q.params(args)
    result = q.advance()

proc init(store: var Store, home: string) =
  ensure(sqliteAvailable())
  createDir(home)
  let path = home / "state.db"
  ensure(api.open(path.cstring, store.db) == 0)
  store.db.run("BEGIN")
  let db = store.db
  db.run("CREATE TABLE IF NOT EXISTS sessions(id TEXT PRIMARY KEY, created TEXT, updated TEXT, title TEXT)")
  db.run("""CREATE TABLE IF NOT EXISTS messages(session_id TEXT, idx INTEGER,
    role TEXT, content TEXT, tool_call_id TEXT, name TEXT, tool_calls_json TEXT,
    PRIMARY KEY(session_id, idx))""")
  # A database can move between SQLite builds. Probe the actual tokenizer
  # and rebuild after writes made while the virtual table was unavailable.
  db.run("SAVEPOINT indexing")
  try:
    let present = db.exists("SELECT 1 FROM sqlite_master WHERE name='message_search'")
    if present:
      discard db.exists("SELECT 1 FROM message_search WHERE message_search MATCH 'probe' LIMIT 1")
    else:
      db.run("CREATE VIRTUAL TABLE message_search USING fts5(session_id UNINDEXED, content, tokenize='trigram')")
    var dirty = false
    statement(db, "PRAGMA user_version", q):
      dirty = q.advance() and q.col(0) == "1"
    if not present or dirty:
      db.run("DELETE FROM message_search")
      db.run("INSERT INTO message_search SELECT session_id, content FROM messages")
      db.run("PRAGMA user_version=0")
    store.fts = true
  except StoreError:
    db.run("ROLLBACK TO indexing")
  db.run("RELEASE indexing")

proc decodeCalls(node: JsonNode): seq[ToolCall] =
  if node != nil and node.kind == JArray:
    for call in node:
      result.add ToolCall(id: call{"id"}.getStr,
        functionName: call{"function", "name"}.getStr,
        arguments: call{"function", "arguments"}.getStr)

proc decodeMessages*(root: JsonNode): seq[Message] =
  let nodes = root{"messages"}
  if nodes == nil or nodes.kind != JArray:
    raise newException(ValueError, "Invalid session messages")
  for m in nodes:
    result.add Message(role: m{"role"}.getStr("user"), content: m{"content"}.getStr,
      toolCallId: m{"tool_call_id"}.getStr, name: m{"name"}.getStr,
      toolCalls: decodeCalls(m{"tool_calls"}))

proc replaceSession(store: Store, id, updated: string, messages: seq[Message],
                    created = "", title = "") =
  let db = store.db
  db.run("INSERT OR IGNORE INTO sessions VALUES(?,?,?,?)", id,
    if created.len > 0: created else: updated, updated, title)
  db.run("UPDATE sessions SET updated=? WHERE id=?", updated, id)
  db.run("DELETE FROM messages WHERE session_id=?", id)
  if store.fts:
    db.run("DELETE FROM message_search WHERE session_id=?", id)
  statement(db, "INSERT INTO messages VALUES(?,?,?,?,?,?,?)", q):
    for i, m in messages:
      let calls = if m.toolCalls.len > 0: $m.toJson()["tool_calls"] else: "[]"
      q.params([id, $i, m.role, m.content, m.toolCallId, m.name, calls])
      ensure(not q.advance())
      ensure(api.reset(q) == 0)
  if store.fts:
    db.run("INSERT INTO message_search SELECT session_id, content FROM messages WHERE session_id=?", id)
  else:
    db.run("PRAGMA user_version=1")

proc sortableDate*(value: string): string =
  # Normalize offsets and fractional seconds from legacy and current JSON.
  if value.len < 20: return value
  var suffix = 19
  var fraction = ""
  if value[suffix] == '.':
    inc suffix
    while suffix < value.len and value[suffix] in Digits:
      fraction.add value[suffix]
      inc suffix
  try:
    let instant = parseTime(value[0..<19] & value[suffix..^1],
      "yyyy-MM-dd'T'HH:mm:sszzz", utc())
    result = instant.utc.format("yyyy-MM-dd'T'HH:mm:ss") & "." & alignLeft(fraction, 9, '0')
  except ValueError:
    result = value

# SQLite rounds fractional seconds to milliseconds. Sort UTC whole seconds
# and the fractional part separately to preserve the JSON timestamp precision.
const recentFirst = """ ORDER BY
  datetime(CASE WHEN substr(updated,20,1)='.' THEN substr(updated,1,19) ||
    ltrim(substr(updated,21),'0123456789') ELSE updated END) DESC,
  CASE WHEN substr(updated,20,1)='.' THEN
    CAST('0.' || substr(updated,21) AS REAL) ELSE 0 END DESC, updated DESC, id"""


proc migrate(store: Store, folder, skipFile: string) =
  if not dirExists(folder): return
  for kind, path in walkDir(folder):
    if kind != pcFile or path == skipFile or not path.endsWith(".json"): continue
    try:
      let root = parseFile(path)
      let id = root{"id"}.getStr(splitFile(path).name)
      let updated = root{"updated"}.getStr
      statement(store.db, "SELECT updated FROM sessions WHERE id=?", q):
        q.params([id])
        if q.advance():
          let current = q.col(0)
          if updated == current or sortableDate(current) >= sortableDate(updated): continue
      store.replaceSession(id, updated, decodeMessages(root),
        root{"created"}.getStr, root{"title"}.getStr)
    except ValueError, IOError, OSError:
      continue

template withStore(home, folder, skipFile, store, success, body: untyped) =
  var store: Store
  try:
    defer:
      if store.db != nil: discard api.close(store.db)
    store.init(home)
    store.migrate(folder, skipFile)
    body
    store.db.run("COMMIT")
    success = true
  except CatchableError:
    # Closing the connection rolls back any uncommitted changes.
    result = default(type(result))

proc migrateJson*(home, folder: string): bool =
  withStore(home, folder, "", store, result): discard

proc writeSession*(home, id, updated: string, messages: seq[Message]): bool =
  let folder = home / "sessions"
  withStore(home, folder, folder / (id & ".json"), store, result):
    store.replaceSession(id, updated, messages)

proc readSession*(home, id: string): tuple[ok: bool, data: Session] =
  withStore(home, home / "sessions", "", store, result.ok):
    if store.db.exists("SELECT 1 FROM sessions WHERE id=?", id):
      result.data = (true, id, newSeq[Message]())
      statement(store.db, """SELECT role,content,tool_call_id,name,tool_calls_json
        FROM messages WHERE session_id=? ORDER BY idx""", q):
        q.params([id])
        while q.advance():
          result.data.messages.add Message(role: q.col(0), content: q.col(1),
            toolCallId: q.col(2), name: q.col(3), toolCalls: decodeCalls(parseJson(q.col(4))))

proc listStored*(home: string): tuple[ok: bool, data: seq[SessionInfo]] =
  withStore(home, home / "sessions", "", store, result.ok):
    statement(store.db, """SELECT id, created, updated,
      (SELECT count(*) FROM messages WHERE session_id=id),
      (SELECT content FROM messages WHERE session_id=id AND role='user' ORDER BY idx LIMIT 1)
      FROM sessions""" & recentFirst, q):
      while q.advance():
        let preview = q.col(4)
        result.data.add SessionInfo(id: q.col(0), created: q.col(1), updated: q.col(2),
          messageCount: parseInt(q.col(3)), preview:
          if preview.runeLen > 50: preview.runeSubStr(0, 50) & "..." else: preview)

func excerpt*(content, term: string): string =
  let folded = content.toLower
  let pos = folded.find(term.toLower)
  let start = max(0, runeLen(folded[0 ..< max(0, pos)]) - max(0, min(25, 80-term.runeLen)))
  content.runeSubStr(start, 80).replace('\n', ' ').replace('\r', ' ')

proc searchStored*(home, term: string, limit = 20): tuple[ok: bool, data: seq[SearchHit]] =
  if term.len == 0 or limit <= 0: return (true, @[])
  withStore(home, home / "sessions", "", store, result.ok):
    let indexed = store.fts and term.runeLen >= 3
    let source = if indexed: "message_search" else: "messages"
    let predicate = if indexed: "message_search MATCH ?" else: "content LIKE ? ESCAPE '!'"
    let pattern = if indexed: "\"" & term.replace("\"", "\"\"") & "\""
                  else: "%" & term.multiReplace(("!", "!!"), ("%", "!%"), ("_", "!_")) & "%"
    let sql = "SELECT id,updated,MIN(content) FROM sessions JOIN " & source &
      " ON session_id=id WHERE " & predicate & " GROUP BY id" & recentFirst & " LIMIT ?"
    statement(store.db, sql, q):
      q.params([pattern, $limit])
      while q.advance():
        result.data.add (q.col(0), q.col(1), excerpt(q.col(2), term))
