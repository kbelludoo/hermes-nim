import std/[os, json, times, strutils, algorithm]
import types, state_store
export SessionInfo, SearchHit

proc getSessionsDir*(hermesHome: string): string =
  result = hermesHome / "sessions"
  if not dirExists(result):
    createDir(result)

proc saveSession*(hermesHome: string, sessionId: string, messages: seq[Message]) =
  let sDir = getSessionsDir(hermesHome)
  let sFile = sDir / (sessionId & ".json")
  
  var arr = newJArray()
  for m in messages:
    arr.add(m.toJson())

  var root = newJObject()
  root["id"] = %sessionId
  let updated = now().format("yyyy-MM-dd'T'HH:mm:ss.fffffffffzzz")
  root["updated"] = %updated
  root["messages"] = arr
  
  try:
    writeFile(sFile, pretty(root, 2))
    writeFile(sDir / "last_session.txt", sessionId)
  except CatchableError:
    discard

  discard writeSession(hermesHome, sessionId, updated, messages)

proc loadSession*(hermesHome: string, targetId: string): tuple[found: bool, id: string, messages: seq[Message]] =
  let sDir = getSessionsDir(hermesHome)
  var realId = targetId.strip()
  if realId == "last" or realId.len == 0:
    let lastFile = sDir / "last_session.txt"
    if fileExists(lastFile):
      try:
        realId = readFile(lastFile).strip()
      except CatchableError:
        discard
        
  let stored = readSession(hermesHome, realId)
  if stored.ok and stored.data.found: return stored.data
  let sFile = sDir / (realId & ".json")
  if not fileExists(sFile):
    return (false, "", @[])

  try:
    let parsed = parseJson(readFile(sFile))
    return (true, realId, decodeMessages(parsed))
  except CatchableError:
    return (false, "", @[])

proc listSessions*(hermesHome: string): seq[SessionInfo] =
  let stored = listStored(hermesHome)
  if stored.ok: return stored.data
  result = @[]
  let sDir = getSessionsDir(hermesHome)
  if not dirExists(sDir): return

  for kind, path in walkDir(sDir):
    if kind == pcFile and path.endsWith(".json"):
      try:
        let parsed = parseJson(readFile(path))
        if parsed.kind != JObject: continue
        var info: SessionInfo
        info.id = parsed.getOrDefault("id").getStr(extractFilename(path).replace(".json", ""))
        info.updated = parsed.getOrDefault("updated").getStr("")
        if parsed.hasKey("messages") and parsed["messages"].kind == JArray:
          info.messageCount = parsed["messages"].len
          for m in parsed["messages"]:
            if m.getOrDefault("role").getStr() == "user":
              let c = m.getOrDefault("content").getStr()
              info.preview = if c.len > 50: c[0 ..< 50] & "..." else: c
              break
        result.add(info)
      except CatchableError:
        discard

proc searchSessions*(hermesHome, term: string, limit = 20): seq[SearchHit] =
  let stored = searchStored(hermesHome, term, limit)
  if stored.ok: return stored.data
  let needle = term.toLowerAscii
  var matches: seq[tuple[date: string, hit: SearchHit]]
  for kind, path in walkDir(getSessionsDir(hermesHome)):
    if kind != pcFile or not path.endsWith(".json"): continue
    try:
      let root = parseFile(path)
      for msg in decodeMessages(root):
        if needle in msg.content.toLowerAscii:
          let updated = root{"updated"}.getStr
          matches.add (sortableDate(updated), (root{"id"}.getStr(splitFile(path).name),
            updated, excerpt(msg.content, term)))
          break
    except CatchableError:
      discard
  matches.sort(proc(a, b: tuple[date: string, hit: SearchHit]): int =
    if a.date == b.date: cmp(a.hit.id, b.hit.id) else: cmp(b.date, a.date))
  for i in 0..<min(limit, matches.len):
    result.add matches[i].hit
