import std/[httpclient, json, monotimes, net, strutils, tables,
            times, unittest]
import ../src/[config, llm_client, types]

const host = "127.0.0.1"
import std/nativesockets
var ready: Channel[Port]

proc serve() {.thread.} =
  let server = newSocket()
  defer: server.close()
  server.bindAddr(Port(0), host)
  server.listen()
  ready.send(server.getLocalAddr()[1])
  var sockets = @[server.getFd()]
  if selectRead(sockets, 10000) != 1: return
  var peer: owned(Socket)
  server.accept(peer)
  defer: peer.close()
  let request = peer.recvLine(timeout = 5000)
  var length = 0
  var authorized = false
  while true:
    let header = peer.recvLine(timeout = 5000)
    if header in ["", "\r\n"]: break
    let name = header.split(':', 1)[0].toLowerAscii()
    if name == "content-length": length = parseInt(header.split(':', 1)[1].strip())
    if name == "authorization": authorized = true
  let body = parseJson(peer.recv(length, timeout = 5000))
  let ok = request == "POST /v1/chat/completions HTTP/1.1" and not authorized and
    body{"model"}.getStr == "free" and body["messages"][^1]{"content"}.getStr == "oi"
  let reply = $(%*{"choices": [{"message": {"content": (if ok: "mock-ok" else: "invalid")}}]})
  peer.send("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nConnection: close\r\n" &
            "Content-Length: " & $reply.len & "\r\n\r\n" & reply)

proc localUrl(port: Port): string = "http://" & host & ":" & $port & "/v1"

suite "Local router":
  test "preset uses the exact keyless endpoint and model":
    let cfg = loadConfig(useRouter = true)
    check cfg.baseUrl == "http://127.0.0.1:20128/v1"
    check cfg.model == "free"
    check cfg.apiKey.len == 0
    check not cfg.yoloMode

  test "explicit settings survive OpenCode detection":
    let env = {"OPENCODE_MODEL": "google/auto"}.toTable
    check resolveConfig(env, true).baseUrl == "opencode"
    let url = "http://127.0.0.1:12345/v1"
    for (endpoint, model) in [(url, ""), ("", "google/test"), (url, "9router/test")]:
      let cfg = resolveConfig(env, true, customModel = model, customBaseUrl = endpoint)
      check cfg == resolveConfig(env, false, customModel = model, customBaseUrl = endpoint)
      if endpoint.len > 0: check cfg.baseUrl == endpoint
      if model.len > 0: check cfg.model == model
    check resolveConfig(env, true, useRouter = true).baseUrl == routerBaseUrl

  test "mock verifies POST, path, prompt, model and absent authorization":
    proc mock(client: HttpClient, url: string, verb: HttpMethod,
              payload: string): tuple[code: HttpCode, body: string] =
      let body = parseJson(payload)
      check url == "http://127.0.0.1:20128/v1/chat/completions"
      check verb == HttpPost
      check not client.headers.hasKey("Authorization")
      check body["messages"][^1]{"content"}.getStr == "oi"
      check body["model"].getStr in ["free", "google/test"]
      result = (Http200, """{"choices":[{"message":{"content":"mock-ok"}}]}""")
    for model in ["free", "google/test"]:
      let cfg = loadConfig(customModel = model, useRouter = true)
      let offline = newLLMClient(cfg)
      defer: offline.httpClient.close()
      let response = offline.createChatCompletion(@[Message(role: "user", content: "oi")],
                                                  transport = mock)
      check response.content == "mock-ok"
    when not defined(inMemoryOnly):
      ready.open()
      var server: Thread[void]
      createThread(server, serve)
      defer:
        joinThread(server)
        ready.close()
      let client = newLLMClient(loadConfig(customBaseUrl = localUrl(ready.recv()), useRouter = true))
      defer: client.httpClient.close()
      let response = client.createChatCompletion(@[Message(role: "user", content: "oi")])
      check response.content == "mock-ok"

  test "offline router reports its endpoint within the retry budget":
    let reserved = newSocket()
    defer: reserved.close()
    reserved.bindAddr(Port(0), host)
    let url = localUrl(reserved.getLocalAddr()[1])
    let client = newLLMClient(loadConfig(customBaseUrl = url, useRouter = true))
    defer: client.httpClient.close()
    let start = getMonoTime()
    try:
      discard client.createChatCompletion(@[])
      check false
    except IOError as e:
      check localAttempts == 1
      check "1 attempt" in e.msg
      check url & "/chat/completions" in e.msg
    check (getMonoTime() - start).inSeconds < 6
