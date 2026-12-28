import std/[json, monotimes, os, strutils, tempfiles, times, unittest, unicode]
import ../src/[sessions, state_store, types]

proc fixture(): seq[Message] =
  result = @[Message(role: "user", content: "start"),
    Message(role: "assistant", toolCalls: @[ToolCall(id: "call1",
      functionName: "lookup", arguments: """{"q":"hello"}""")]),
    Message(role: "tool", name: "lookup", toolCallId: "call1", content: "done")]
  for i in 3 ..< 50:
    result.add Message(role: "user", content: "line " & $i)

suite "SQLite session state":
  setup:
    let home = createTempDir("hermes-state-", "")

  test "save and read identical messages from SQLite including tool_calls":
    require sqliteAvailable()
    let messages = fixture()
    let start = getMonoTime()
    saveSession(home, "chat", messages)
    let elapsed = getMonoTime() - start
    echo "50-message save: ", elapsed
    check elapsed.inMilliseconds < 200
    check fileExists(home / "sessions/chat.json")
    # Isolate the database from automatic JSON import.
    moveDir(home / "sessions", home / "backup")
    let stored = readSession(home, "chat")
    check stored.ok and stored.data.found
    check stored.data.messages == messages
    check loadSession(home, "chat").messages == messages
    saveSession(home, "chat", messages[0..1])
    check readSession(home, "chat").data.messages == messages[0..1]
    check searchSessions(home, "done").len == 0

  test "legacy JSON migrates twice without duplicate sessions or messages":
    let folder = getSessionsDir(home)
    let messages = fixture()[0..2]
    var nodes = newJArray()
    for msg in messages: nodes.add msg.toJson()
    for i in 0..<100:
      let id = "legacy" & $i
      writeFile(folder / (id & ".json"), $(%*{"id": id,
        "updated": "2025-01-01", "messages": nodes}))
    let start = getMonoTime()
    require migrateJson(home, folder)
    let elapsed = getMonoTime() - start
    echo "100-session migration: ", elapsed
    check elapsed.inMilliseconds < 5000
    require migrateJson(home, folder)
    let rows = listStored(home)
    require rows.ok and rows.data.len == 100
    for row in rows.data: check row.messageCount == messages.len
    let searchStart = getMonoTime()
    let hits = searchSessions(home, "start")
    let duration = getMonoTime() - searchStart
    echo "100-session search: ", duration
    check duration.inMilliseconds < 500
    check hits.len == 20
    check searchStored(home, "done", 100).data.len == 100
    moveDir(folder, home / "backup")
    for i in 0..<100:
      check readSession(home, "legacy" & $i).data.messages == messages

  test "snippet uses the lexicographically first matching message":
    require writeSession(home, "later", "2025-01-01", @[
      Message(role: "user", content: "absent"),
      Message(role: "assistant", content: "second needle%_"),
      Message(role: "user", content: "first needle%_")])
    for term in ["needle", "%_"]:
      let hits = searchStored(home, term)
      require hits.ok and hits.data.len == 1
      check hits.data[0].snippet == "first needle%_"

  test "search old messages newest first with limit and absent term":
    for i, id in ["a", "b", "c"]:
      require writeSession(home, id, "2025-01-0" & $(i+1), @[
        Message(role: "user", content: "é".repeat(100) & "needle%_" & "x".repeat(100)),
        Message(role: "assistant", content: "needle"),
        Message(role: "user", content: "last")])
    let hits = searchSessions(home, "needle", 2)
    require hits.len == 2
    check hits[0].id == "c" and hits[1].id == "b"
    for hit in hits:
      check hit.snippet.runeLen <= 80 and "needle" in hit.snippet
    check searchSessions(home, "missing").len == 0
    check searchSessions(home, "%_").len == 3
    check searchSessions(home, "_%").len == 0
    writeFile(getSessionsDir(home) / "c.json", """{"id":"c","messages":[]}""")
    check readSession(home, "c").data.messages.len == 3
    let precise = @[Message(role: "user", content: "precise")]
    require writeSession(home, "d", "2025-01-01T00:00:00Z", precise)
    require writeSession(home, "e", "2025-01-01T00:00:00.000100000Z", precise)
    check searchSessions(home, "precise", 1)[0].id == "e"

  test "missing SQLite falls back to JSON for save and load":
    # This switch simulates a missing shared library before opening state.db.
    let previous = getEnv("HERMES_DISABLE_SQLITE")
    putEnv("HERMES_DISABLE_SQLITE", "1")
    defer:
      if previous.len == 0: delEnv("HERMES_DISABLE_SQLITE")
      else: putEnv("HERMES_DISABLE_SQLITE", previous)
    let messages = fixture()
    saveSession(home, "offline", messages)
    check not fileExists(home / "state.db")
    check loadSession(home, "last").messages == messages
    check searchSessions(home, "done").len == 1
    check listSessions(home).len == 1
    for id, date in ["2025-01-01T10:00:00+03:00", "2025-01-01T09:00:00Z"]:
      writeFile(getSessionsDir(home) / ($id & ".json"), $(%*{"id": $id,
        "updated": date, "messages": [{"role": "user", "content": "offset"}]}))
    check searchSessions(home, "offset", 1)[0].id == "1"
