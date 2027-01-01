import std/[unittest, os, strutils, json, httpclient, tempfiles]
import ../src/[agent, types, llm_client, mbvm_native, memory]
import ../src/tools/registry

# A real agent turn with the existing HTTP transport seam; never use a
# live endpoint, tool, account, or provider. Graph/session are isolated.
proc reply(client: HttpClient, url: string, verb: HttpMethod,
           payload: string): tuple[code: HttpCode, body: string] =
  (Http200, """{"choices":[{"message":{"content":"private-response"},"finish_reason":"stop"}]}""")
proc rejected(client: HttpClient, url: string, verb: HttpMethod,
              payload: string): tuple[code: HttpCode, body: string] =
  (Http400, """{"error":{"message":"private-error"}}""")

proc makeAgent(home: string, pressure: bool, longHistory: bool): AIAgent =
  let cfg = AgentConfig(hermesHome: home, baseUrl: "http://127.0.0.1:1",
    apiKey: "private-token", model: "test", maxTurns: 1,
    maxMemoryMB: (if pressure: -1.0 else: 1e9))
  let store = newMemoryStore(home)
  result = AIAgent(config: cfg, client: newLLMClient(cfg),
    memoryStore: store, registry: newToolRegistry(store, "", "", "none"),
    graph: newConversationGraph(), sessionId: "test",
    messages: @[Message(role: "system", content: "private-system")])
  if longHistory:
    for i in 1..15:
      result.messages.add(Message(role: "user", content: repeat("a", 5000)))
  else:
    result.messages.add(Message(role: "user", content: "private-history"))

let root = createTempDir("hermes-observe-", "")
let cwd = getCurrentDir()
setCurrentDir(root)
let filename = "mini_ia.observations.jsonl"
proc events(home: string): seq[JsonNode] =
  if fileExists(home / filename):
    for line in lines(home / filename): result.add(parseJson(line))

suite "Hermes actual conversation path with mock transport":
  test "normal request is logged, no private payload":
    let home = root / "normal"
    let ag = makeAgent(home, false, false)
    check ag.runConversation("private-prompt", transport=reply) == "private-response"
    let rows = events(home)
    require rows.len == 1
    check rows[0]["schema"].getInt == 1
    check rows[0]["llm_returned"].getBool
    check not rows[0]["pressure"].getBool
    check not rows[0]["pruning_applied"].getBool
    check rows[0]["reward"].kind == JNull
    check rows[0]["latency_ms"].getFloat >= 0
    check "private-" notin readFile(home / filename)

  test "pressure without actual reduction is not an applied action":
    let home = root / "short"
    let ag = makeAgent(home, true, false)
    discard ag.runConversation("private-prompt", transport=reply)
    let rows = events(home)
    require rows.len == 1
    check rows[0]["pressure"].getBool
    check not rows[0]["pruning_applied"].getBool
    check rows[0]["chars_before"].getInt == rows[0]["chars_after"].getInt
    check rows[0]["reward"].kind == JNull
    check not fileExists(root / "mini_ia.log")

  test "actual pruning measured and request error is not a reward":
    let home = root / "long"
    let ag = makeAgent(home, true, true)
    check ag.runConversation("private-prompt", transport=rejected).startsWith("Error calling LLM")
    let rows = events(home)
    require rows.len == 1
    check rows[0]["pressure"].getBool
    check rows[0]["pruning_applied"].getBool
    check rows[0]["chars_after"].getInt < rows[0]["chars_before"].getInt
    check not rows[0]["llm_returned"].getBool
    check rows[0]["reward"].kind == JNull
    check "private-" notin readFile(home / filename)
    check not fileExists(root / "mini_ia.log")

  test "successful actual pruning still has no causal reward":
    let home = root / "success"
    let ag = makeAgent(home, true, true)
    check ag.runConversation("private-prompt", transport=reply) == "private-response"
    let rows = events(home)
    require rows.len == 1
    check rows[0]["pruning_applied"].getBool
    check rows[0]["llm_returned"].getBool
    check rows[0]["reward"].kind == JNull
    check not fileExists(root / "mini_ia.log")

  test "failed request without pressure also recorded":
    let home = root / "failure"
    let ag = makeAgent(home, false, false)
    check ag.runConversation("private-prompt", transport=rejected).startsWith("Error calling LLM")
    let rows = events(home)
    require rows.len == 1
    check not rows[0]["pressure"].getBool
    check not rows[0]["llm_returned"].getBool
    check rows[0]["reward"].kind == JNull

  test "new agent resumes observation file, legacy log untouched":
    let home = root / "normal"
    writeFile(home / "mini_ia.log", "legacy")
    discard makeAgent(home, false, false).runConversation("private-prompt", transport=reply)
    check events(home).len == 2
    check readFile(home / "mini_ia.log") == "legacy"

  test "log at cap does not prevent a request":
    let home = root / "cap"
    createDir(home)
    writeFile(home / filename, repeat("x", 16 * 1024 * 1024))
    check makeAgent(home, false, false).runConversation("private-prompt", transport=reply) == "private-response"
    check getFileSize(home / filename) == 16 * 1024 * 1024

  test "log unavailable does not prevent a request":
    let home = root / "unavailable"
    createDir(home / filename)
    check makeAgent(home, false, false).runConversation("private-prompt", transport=reply) == "private-response"

setCurrentDir(cwd)
removeDir(root)
