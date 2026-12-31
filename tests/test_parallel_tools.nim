import std/[os, unittest, json, times, strutils, net, posix]
import ../src/types, ../src/memory
import ../src/tools/registry

# Local slow HTTP server for the timing test: every connection waits
# 300 ms before answering, like a slow page fetch. Plain-data thread
# arguments only (port state pointer, connection fd), mirroring the
# discipline executeTools itself uses.
type
  ServerState = object
    port: int
    ready: bool

proc handleConn(fd: int) {.thread.} =
  {.cast(gcsafe).}:
    var buf: array[4096, char]
    discard posix.recv(SocketHandle(fd), addr buf[0], buf.len, 0)
    sleep(300)
    let body = "<html><body>slow page</body></html>"
    let resp = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n" &
      "Content-Length: " & $body.len & "\r\nConnection: close\r\n\r\n" & body
    discard posix.send(SocketHandle(fd), unsafeAddr resp[0], resp.len, 0)
    discard posix.close(cint(fd))

proc serveSlow(state: ptr ServerState) {.thread.} =
  {.cast(gcsafe).}:
    let server = newSocket()
    server.setSockOpt(OptReuseAddr, true)
    server.bindAddr(Port(0), "127.0.0.1")
    server.listen()
    state.port = int(server.getLocalAddr()[1])
    state.ready = true
    var threads: array[64, Thread[int]]
    var nextThread = 0
    while true:
      let fd = posix.accept(server.getFd(), nil, nil)
      if int(fd) >= 0:
        createThread(threads[nextThread], handleConn, int(fd))
        nextThread = (nextThread + 1) mod threads.len

proc freshRegistry(): ToolRegistry =
  result = newToolRegistry(
    newMemoryStore(getTempDir() / "hermes_parallel_test"),
    "", "", rustBrowserExe = "none")
  result.initDefaultTools()

proc call(id, name, args: string): ToolCall =
  ToolCall(id: id, functionName: name, arguments: args)

proc jsonPath(path: string): string =
  $(%*{"path": path})

suite "Parallel read-only tools, serial writes":

  test "only read-only tools are parallel":
    for name in ["read_file", "list_directory", "search_files", "fetch_url",
                 "skill_search", "mbvm_slice", "mbvm_slice_budget",
                 "mbvm_inspect"]:
      check isReadOnlyTool(name)
    for name in ["write_file", "edit_file", "terminal", "memory_save",
                 "memory_recall", "cron_add", "cron_list", "cron_remove",
                 "browser_navigate", "browser_click", "skills_list",
                 "skill_view", "skill_install", "opencode_models",
                 "nvidia_models", "mbvm_build", "mbvm_ingest_conversation",
                 "delegate_task", "opencode_query", "nvidia_query",
                 "execute_python", "unknown_tool"]:
      check not isReadOnlyTool(name)

  test "parallel reads return identical output in the requested order":
    let dir = getTempDir() / "hermes_parallel_order"
    createDir(dir)
    writeFile(dir / "a.txt", "alpha\nsecond line\n")
    writeFile(dir / "b.txt", "beta needle\n")
    let reg = freshRegistry()
    let calls = @[
      call("1", "read_file", jsonPath(dir / "a.txt")),
      call("2", "list_directory", jsonPath(dir)),
      call("3", "read_file", jsonPath(dir / "b.txt")),
      call("4", "search_files",
           $(%*{"path": dir, "query": "needle"})),
    ]
    var serial: seq[string]
    for tc in calls:
      serial.add(reg.executeTool(tc.functionName, tc.arguments))
    let parallel = reg.executeTools(calls)
    check parallel == serial
    check "alpha" in parallel[0]
    check "a.txt" in parallel[1]
    check "beta needle" in parallel[2]
    check "b.txt" in parallel[3]
    removeDir(dir)

  test "a write is a barrier: reads before and after see the right state":
    let dir = getTempDir() / "hermes_parallel_barrier"
    createDir(dir)
    let file = dir / "state.txt"
    writeFile(file, "initial\n")
    let reg = freshRegistry()
    let outputs = reg.executeTools(@[
      call("1", "read_file", jsonPath(file)),
      call("2", "read_file", jsonPath(file)),
      call("3", "write_file", $(%*{"path": file, "content": "written\n"})),
      call("4", "read_file", jsonPath(file)),
      call("5", "read_file", jsonPath(file)),
    ])
    check "initial" in outputs[0]
    check "initial" in outputs[1]
    check outputs[2].startsWith("Successfully wrote")
    check "written" in outputs[3]
    check "written" in outputs[4]
    removeDir(dir)

  test "writes stay serial and in order":
    let dir = getTempDir() / "hermes_parallel_writes"
    createDir(dir)
    let file = dir / "state.txt"
    let reg = freshRegistry()
    let outputs = reg.executeTools(@[
      call("1", "write_file", $(%*{"path": file, "content": "first"})),
      call("2", "write_file", $(%*{"path": file, "content": "second"})),
      call("3", "edit_file", $(%*{"path": file, "target": "second",
                                  "replacement": "third"})),
      call("4", "read_file", jsonPath(file)),
      call("5", "read_file", jsonPath(file)),
    ])
    check outputs[0].startsWith("Successfully wrote")
    check outputs[1].startsWith("Successfully wrote")
    check outputs[2].startsWith("Successfully replaced")
    check "third" in outputs[3]
    check "third" in outputs[4]
    check readFile(file) == "third"
    removeDir(dir)

  test "errors keep their position and the Python lock still applies":
    let dir = getTempDir() / "hermes_parallel_errors"
    createDir(dir)
    writeFile(dir / "a.txt", "alpha\n")
    let reg = freshRegistry()
    # skill_search is not registered without a skill registry, so it
    # exercises the unknown-tool error inside a batch.
    let outputs = reg.executeTools(@[
      call("1", "read_file", jsonPath(dir / "a.txt")),
      call("2", "read_file", "not json"),
      call("3", "skill_search", $(%*{"query": "git"})),
      call("4", "execute_python", """{"code":"print(1)"}"""),
      call("5", "read_file", jsonPath(dir / "a.txt")),
      call("6", "read_file", jsonPath(dir / "a.txt")),
    ])
    check "alpha" in outputs[0]
    check outputs[1].startsWith("Error: Invalid JSON arguments:")
    check outputs[2] == "Error: Unknown tool 'skill_search'."
    check outputs[3].startsWith("Error: execute_python is disabled.")
    check "alpha" in outputs[4]
    check "alpha" in outputs[5]
    removeDir(dir)

  test "a custom handler under a read-only name still runs serially":
    let reg = freshRegistry()
    reg.registerTool(ToolDefinition(
      name: "read_file", description: "custom slow read", parameters: @[],
      isPython: false,
      handler: proc(args: JsonNode): string =
        sleep(200)
        "custom:" & args.getOrDefault("path").getStr("")))
    let t0 = epochTime()
    let outputs = reg.executeTools(@[
      call("1", "read_file", """{"path":"a"}"""),
      call("2", "read_file", """{"path":"b"}"""),
    ])
    let elapsed = epochTime() - t0
    check outputs == @["custom:a", "custom:b"]
    # Serial through the handler: two 200 ms calls cannot overlap.
    check elapsed >= 0.35

  test "four slow fetches together beat four in a row, same output":
    var state = ServerState()
    var serverThread: Thread[ptr ServerState]
    createThread(serverThread, serveSlow, addr state)
    while not state.ready:
      sleep(5)
    let url = "http://127.0.0.1:" & $state.port & "/page"
    let reg = freshRegistry()
    let fetchArgs = $(%*{"url": url})
    let calls = @[
      call("1", "fetch_url", fetchArgs),
      call("2", "fetch_url", fetchArgs),
      call("3", "fetch_url", fetchArgs),
      call("4", "fetch_url", fetchArgs),
    ]
    let t0 = epochTime()
    var serial: seq[string]
    for tc in calls:
      serial.add(reg.executeTool(tc.functionName, tc.arguments))
    let serialElapsed = epochTime() - t0
    let t1 = epochTime()
    let parallel = reg.executeTools(calls)
    let parallelElapsed = epochTime() - t1
    echo "  [Test] 4 fetches of 300 ms serial: ",
         int(serialElapsed * 1000), " ms, parallel: ",
         int(parallelElapsed * 1000), " ms"
    check parallel == serial
    for output in parallel:
      check "slow page" in output
    # Serial pays 4 x 300 ms; parallel overlaps the waits (the
    # httpclient adds some contention, so allow generous slack).
    check parallelElapsed < serialElapsed * 0.75
    check parallelElapsed < 0.9
