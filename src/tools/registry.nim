import std/[tables, json, strutils]
import ../types, ../memory, ../skills, ../cron, ../subagent
import native_tools, python_bridge, rust_browser, mbvm_db

type
  ToolRegistry* = ref object
    tools*: Table[string, ToolDefinition]
    memoryStore*: MemoryStore
    pythonExe*: string
    workerScript*: string
    rustBrowserExe*: string
    skillRegistry*: SkillRegistry
    cronScheduler*: CronScheduler
    hermesHome*: string
    yoloMode*: bool
    allowPython*: bool

proc newToolRegistry*(memStore: MemoryStore, pythonExe: string, workerScript: string,
                      rustBrowserExe: string = "", skillReg: SkillRegistry = nil,
                      cronSched: CronScheduler = nil, hermesHome: string = "", yoloMode: bool = true,
                      allowPython: bool = false): ToolRegistry =
  new(result)
  result.tools = initTable[string, ToolDefinition]()
  result.memoryStore = memStore
  result.pythonExe = pythonExe
  result.workerScript = workerScript
  result.rustBrowserExe = if rustBrowserExe.len > 0: rustBrowserExe else: findRustBrowserExe()
  result.skillRegistry = skillReg
  result.cronScheduler = cronSched
  result.hermesHome = hermesHome
  result.yoloMode = yoloMode
  result.allowPython = allowPython

proc invokesPython*(command: string): bool =
  ## True when a shell command mentions the Python interpreter, a .py/.pyw
  ## script, a Python package runner, or the --allow-python exception flag
  ## anywhere in the command. Deliberately strict (Nim always): wrappers
  ## like `bash -c`, `env`, `$(...)` or relaunching Hermes with the flag
  ## must not bypass the lock, so every token is scanned, not just the first.
  # Scan the raw command and a de-quoted/de-escaped copy, so shell
  # concatenation like pyt''hon3 or --allow\-python cannot slip through.
  # Shell expansion can assemble forbidden words from fragments
  # (a=pyt; b=hon3; $a$b), so expansion syntax itself is refused while
  # the lock is on. Native tools cover the legitimate uses.
  if '$' in command or '%' in command:
    return true
  var lowered = command.toLowerAscii()
  var dequoted = ""
  for c in lowered:
    if c notin {'\'', '"', '\\'}:
      dequoted.add(c)
  lowered &= " " & dequoted
  if "--allow-python" in lowered or "--eval-py" in lowered:
    return true
  for rawToken in lowered.split(
      {' ', '\t', '\n', ';', '&', '|', '(', ')', '$', '`', '"', '\'', '=', '<', '>'}):
    var token = rawToken.strip(chars = {',', ':'})
    if token.len == 0:
      continue
    let slash = max(token.rfind('/'), token.rfind('\\'))
    if slash >= 0:
      token = token[(slash + 1) .. ^1]
    if token in ["py", "py.exe", "pyw", "pyw.exe", "uv", "uv.exe", "uvx",
                 "uvx.exe", "pipx", "pipx.exe", "cpython", "micropython",
                 "graalpy"] or
       token.startsWith("python") or token.startsWith("pypy") or
       token.startsWith("ipython") or token.startsWith("pip") or
       token.endsWith(".py") or token.endsWith(".pyw"):
      return true
  return false

proc registerTool*(reg: ToolRegistry, def: ToolDefinition) =
  reg.tools[def.name] = def

proc getOpenAIToolsSchema*(reg: ToolRegistry): seq[JsonNode] =
  result = @[]
  for _, def in reg.tools:
    result.add(def.toolToJsonSchema())

proc executeTool*(reg: ToolRegistry, name: string, argsJsonStr: string): string =
  if name == "execute_python" and not reg.allowPython:
    return "Error: execute_python is disabled. User directive: always use Nim " &
      "and native tools. Python is only allowed as an explicitly approved " &
      "exception via --allow-python."
  if not reg.tools.hasKey(name):
    return "Error: Unknown tool '" & name & "'."
    
  var argsNode = newJObject()
  if argsJsonStr.strip().len > 0:
    try:
      argsNode = parseJson(argsJsonStr)
    except CatchableError as e:
      return "Error: Invalid JSON arguments: " & e.msg

  let def = reg.tools[name]
  try:
    return def.handler(argsNode)
  except CatchableError as e:
    return "Error executing tool '" & name & "': " & e.msg

proc isReadOnlyTool*(name: string): bool =
  ## Tools that only read (files, directories, web pages, catalogs)
  ## and never mutate shared state, so independent calls requested
  ## together may run in parallel. Everything else stays serial:
  ## writes, terminal, browser, memory, cron, subagents, skill and
  ## model lists (shared tables), queries that spawn an agent, and
  ## execute_python. A call only actually runs in parallel when its
  ## registered definition carries a ParallelKind (the defaults in
  ## initDefaultTools); a custom handler under a read-only name
  ## still runs serially through that handler.
  name in ["read_file", "list_directory", "search_files", "fetch_url",
           "skill_search", "mbvm_slice", "mbvm_slice_budget",
           "mbvm_inspect"]

type
  ToolJob = object
    # Plain data only. Worker threads must never touch the registry,
    # its table or handler closures: under ORC those main-thread
    # refs are not safe to copy or call from another thread. The
    # caller extracts plain arguments on the main thread, keeps the
    # argument strings alive until the join, and the worker reads
    # only their bytes (no string copy, no refcount traffic) and
    # returns its output through shared memory.
    kind: ParallelKind
    arg1: string
    arg2: string
    num1: int
    num2: int
    outPtr: pointer
    outLen: int

proc bytesToString(data: pointer, len: int): string =
  result = newString(len)
  if len > 0:
    copyMem(addr result[0], data, len)

proc runToolJob(job: ptr ToolJob) {.thread.} =
  # Each dispatched implementation only reads files or the network
  # with its own client/process and mutates no shared state, which
  # is why the gcsafe cast is sound here.
  {.cast(gcsafe).}:
    let arg1 = bytesToString(
      if job.arg1.len > 0: unsafeAddr job.arg1[0] else: nil, job.arg1.len)
    let arg2 = bytesToString(
      if job.arg2.len > 0: unsafeAddr job.arg2[0] else: nil, job.arg2.len)
    var output: string
    try:
      # Same implementations and defaults as the serial handlers in
      # initDefaultTools; keep the two in sync.
      case job.kind
      of pkReadFile: output = readFileTool(arg1, job.num1, job.num2)
      of pkListDirectory: output = listDirTool(arg1)
      of pkSearchFiles: output = searchFilesTool(arg1, arg2)
      of pkFetchUrl: output = fetchUrlTool(arg1)
      of pkSkillSearch: output = skillSearchTool(arg1)
      of pkMbvmSlice: output = mbvmSliceTool(arg1, arg2, job.num1)
      of pkMbvmSliceBudget: output = mbvmSliceBudgetTool(arg1, arg2, job.num1)
      of pkMbvmInspect: output = mbvmInspectTool(arg1)
      of pkNone: output = ""
    except CatchableError as e:
      let name = case job.kind
        of pkReadFile: "read_file"
        of pkListDirectory: "list_directory"
        of pkSearchFiles: "search_files"
        of pkFetchUrl: "fetch_url"
        of pkSkillSearch: "skill_search"
        of pkMbvmSlice: "mbvm_slice"
        of pkMbvmSliceBudget: "mbvm_slice_budget"
        of pkMbvmInspect: "mbvm_inspect"
        of pkNone: ""
      output = "Error executing tool '" & name & "': " & e.msg
    if output.len > 0:
      job.outPtr = allocShared(output.len)
      copyMem(job.outPtr, unsafeAddr output[0], output.len)
      job.outLen = output.len

const MaxParallelReads = 8

proc planParallelJob(reg: ToolRegistry, tc: ToolCall,
                     job: var ToolJob): bool =
  ## True when this call may run on a worker thread, with its plain
  ## arguments extracted into `job` on the main thread. False means
  ## the caller runs it serially with executeTool, which reproduces
  ## the exact same errors (unknown tool, invalid JSON, Python lock)
  ## and handler behavior.
  if not isReadOnlyTool(tc.functionName) or
     not reg.tools.hasKey(tc.functionName):
    return false
  let kind = reg.tools[tc.functionName].parallelKind
  if kind == pkNone:
    return false
  var argsNode = newJObject()
  if tc.arguments.strip().len > 0:
    try:
      argsNode = parseJson(tc.arguments)
    except CatchableError:
      return false
  job = ToolJob(kind: kind)
  # Argument names and defaults mirror the serial handlers in
  # initDefaultTools; keep the two in sync.
  case kind
  of pkReadFile:
    job.arg1 = argsNode.getOrDefault("path").getStr("")
    job.num1 = argsNode.getOrDefault("start_line").getInt(1)
    job.num2 = argsNode.getOrDefault("end_line").getInt(0)
  of pkListDirectory:
    job.arg1 = argsNode.getOrDefault("path").getStr(".")
  of pkSearchFiles:
    job.arg1 = argsNode.getOrDefault("path").getStr(".")
    job.arg2 = argsNode.getOrDefault("query").getStr("")
  of pkFetchUrl:
    job.arg1 = argsNode.getOrDefault("url").getStr("")
  of pkSkillSearch:
    job.arg1 = argsNode.getOrDefault("query").getStr("")
  of pkMbvmSlice:
    job.arg1 = argsNode.getOrDefault("target_path").getStr(".")
    job.arg2 = argsNode.getOrDefault("symbol").getStr("")
    job.num1 = argsNode.getOrDefault("depth").getInt(1)
  of pkMbvmSliceBudget:
    job.arg1 = argsNode.getOrDefault("target_path").getStr(".")
    job.arg2 = argsNode.getOrDefault("symbol").getStr("")
    job.num1 = argsNode.getOrDefault("budget_tokens").getInt(500)
  of pkMbvmInspect:
    job.arg1 = argsNode.getOrDefault("target_path").getStr("")
  of pkNone:
    return false
  true

proc executeTools*(reg: ToolRegistry, calls: seq[ToolCall]): seq[string] =
  ## Execute one model turn of tool calls, preserving the requested
  ## order in the results. Consecutive read-only calls run in
  ## parallel (at most MaxParallelReads at a time); any other call is
  ## a barrier that runs alone, in order, after the reads before it
  ## have finished and before the reads after it start. Outputs are
  ## identical to running every call serially with executeTool.
  result = newSeq[string](calls.len)
  var jobs = newSeq[ToolJob](calls.len)
  var parallel = newSeq[bool](calls.len)
  for i, tc in calls:
    parallel[i] = reg.planParallelJob(tc, jobs[i])
  var i = 0
  while i < calls.len:
    if not parallel[i]:
      result[i] = reg.executeTool(calls[i].functionName, calls[i].arguments)
      inc i
      continue
    var j = i
    while j < calls.len and parallel[j] and j - i < MaxParallelReads:
      inc j
    if j - i == 1:
      result[i] = reg.executeTool(calls[i].functionName, calls[i].arguments)
    else:
      var threads = newSeq[Thread[ptr ToolJob]](j - i)
      for k in i ..< j:
        createThread(threads[k - i], runToolJob, addr jobs[k])
      for k in i ..< j:
        joinThread(threads[k - i])
        if jobs[k].outLen > 0:
          result[k] = bytesToString(jobs[k].outPtr, jobs[k].outLen)
          deallocShared(jobs[k].outPtr)
          jobs[k].outPtr = nil
          jobs[k].outLen = 0
    i = j

proc initDefaultTools*(reg: ToolRegistry) =
  # 1. terminal / bash
  let isYolo = reg.yoloMode
  let allowPy = reg.allowPython
  reg.registerTool(ToolDefinition(
    name: "terminal",
    description: "Execute a command in the local shell/terminal. Use this for running build scripts, system commands, git, tests, etc.",
    parameters: @[
      ToolParam(name: "command", paramType: "string", description: "The shell command to execute", required: true),
      ToolParam(name: "working_dir", paramType: "string", description: "Directory to execute command in (default current dir)", required: false)
    ],
    isPython: false,
    handler: proc(args: JsonNode): string =
      let cmd = args.getOrDefault("command").getStr("")
      let wd = args.getOrDefault("working_dir").getStr("")
      if not allowPy and invokesPython(cmd):
        return "Error: Python via terminal is disabled. User directive: " &
          "always use Nim and native tools. Python requires the explicitly " &
          "approved exception: --allow-python."
      return execTerminal(cmd, wd, isYolo)
  ))

  # 2. read_file
  reg.registerTool(ToolDefinition(
    name: "read_file",
    description: "Read contents of a file with optional line range pagination.",
    parameters: @[
      ToolParam(name: "path", paramType: "string", description: "Absolute or relative file path", required: true),
      ToolParam(name: "start_line", paramType: "integer", description: "First line to read (1-based, default 1)", required: false),
      ToolParam(name: "end_line", paramType: "integer", description: "Last line to read (inclusive, default all)", required: false)
    ],
    isPython: false,
    handler: proc(args: JsonNode): string =
      let path = args.getOrDefault("path").getStr("")
      let sl = args.getOrDefault("start_line").getInt(1)
      let el = args.getOrDefault("end_line").getInt(0)
      return readFileTool(path, sl, el)
  ))

  # 3. write_file
  reg.registerTool(ToolDefinition(
    name: "write_file",
    description: "Create a new file or completely overwrite an existing file with the given content.",
    parameters: @[
      ToolParam(name: "path", paramType: "string", description: "File path to create or overwrite", required: true),
      ToolParam(name: "content", paramType: "string", description: "Complete content to write to the file", required: true)
    ],
    isPython: false,
    handler: proc(args: JsonNode): string =
      let path = args.getOrDefault("path").getStr("")
      let content = args.getOrDefault("content").getStr("")
      return writeFileTool(path, content)
  ))

  # 4. edit_file
  reg.registerTool(ToolDefinition(
    name: "edit_file",
    description: "Search for an exact target string in a file and replace it with replacement content.",
    parameters: @[
      ToolParam(name: "path", paramType: "string", description: "File path to edit", required: true),
      ToolParam(name: "target", paramType: "string", description: "Exact string in the file to find and replace", required: true),
      ToolParam(name: "replacement", paramType: "string", description: "Replacement string", required: true)
    ],
    isPython: false,
    handler: proc(args: JsonNode): string =
      let path = args.getOrDefault("path").getStr("")
      let target = args.getOrDefault("target").getStr("")
      let repl = args.getOrDefault("replacement").getStr("")
      return editFileTool(path, target, repl)
  ))

  # 5. list_directory
  reg.registerTool(ToolDefinition(
    name: "list_directory",
    description: "List the files and directories in a given path.",
    parameters: @[
      ToolParam(name: "path", paramType: "string", description: "Directory path (default current dir)", required: false)
    ],
    isPython: false,
    handler: proc(args: JsonNode): string =
      let path = args.getOrDefault("path").getStr(".")
      return listDirTool(path)
  ))

  # 6. search_files
  reg.registerTool(ToolDefinition(
    name: "search_files",
    description: "Search for files by name or search for text content inside files.",
    parameters: @[
      ToolParam(name: "path", paramType: "string", description: "Directory path to start search in", required: false),
      ToolParam(name: "query", paramType: "string", description: "Search query or pattern", required: true)
    ],
    isPython: false,
    handler: proc(args: JsonNode): string =
      let path = args.getOrDefault("path").getStr(".")
      let query = args.getOrDefault("query").getStr("")
      return searchFilesTool(path, query)
  ))

  # 7. fetch_url
  reg.registerTool(ToolDefinition(
    name: "fetch_url",
    description: "Fetch web content from a URL via HTTP/HTTPS and return the stripped text content.",
    parameters: @[
      ToolParam(name: "url", paramType: "string", description: "Full URL to fetch (http:// or https://)", required: true)
    ],
    isPython: false,
    handler: proc(args: JsonNode): string =
      let url = args.getOrDefault("url").getStr("")
      return fetchUrlTool(url)
  ))

  # 8. memory_save
  let mem = reg.memoryStore
  reg.registerTool(ToolDefinition(
    name: "memory_save",
    description: "Save a key-value fact, preference, or context into long-term persistent memory.",
    parameters: @[
      ToolParam(name: "key", paramType: "string", description: "Identifier key for the memory", required: true),
      ToolParam(name: "content", paramType: "string", description: "The content/fact to remember", required: true)
    ],
    isPython: false,
    handler: proc(args: JsonNode): string =
      let key = args.getOrDefault("key").getStr("")
      let content = args.getOrDefault("content").getStr("")
      return mem.remember(key, content)
  ))

  # 9. memory_recall
  reg.registerTool(ToolDefinition(
    name: "memory_recall",
    description: "Recall saved memories matching a search query or view all memories.",
    parameters: @[
      ToolParam(name: "query", paramType: "string", description: "Query to match against memories (empty for all)", required: false)
    ],
    isPython: false,
    handler: proc(args: JsonNode): string =
      let query = args.getOrDefault("query").getStr("")
      return mem.recall(query)
  ))

  # 10. execute_python: DISABLED by default (user directive: Nim always).
  # Only registered as an explicitly approved exception via --allow-python.
  if reg.allowPython:
    let pyExe = reg.pythonExe
    let wScript = reg.workerScript
    reg.registerTool(ToolDefinition(
      name: "execute_python",
      description: "Execute Python code or scripts via an ultra-lightweight transient runner (<12MB RAM). Use this when Python calculation, scripting, or Python library execution is strictly required.",
      parameters: @[
        ToolParam(name: "code", paramType: "string", description: "Python code to execute", required: false),
        ToolParam(name: "script", paramType: "string", description: "Optional path to a python script file", required: false),
        ToolParam(name: "args", paramType: "object", description: "Optional arguments dict passed into the script/code", required: false)
      ],
      isPython: true,
      handler: proc(args: JsonNode): string =
        let code = args.getOrDefault("code").getStr("")
        let script = args.getOrDefault("script").getStr("")
        let pargs = args.getOrDefault("args")
        if script.len > 0:
          return runPythonScript(pyExe, wScript, script, pargs)
        elif code.len > 0:
          return runPythonCode(pyExe, wScript, code, pargs)
        else:
          return "Error: Neither 'code' nor 'script' was provided to execute_python."
    ))

  # 11. AI Rust Browser Tools (Ultra-lightweight headless browser, ~4-10MB RAM)
  let bExe = reg.rustBrowserExe
  if bExe.len > 0:
    reg.registerTool(ToolDefinition(
      name: "browser_navigate",
      description: "Navigate to any URL using the native AI Rust Browser (<10MB RAM). Returns status and page title.",
      parameters: @[
        ToolParam(name: "url", paramType: "string", description: "Destination URL to open", required: true),
        ToolParam(name: "render_js", paramType: "boolean", description: "Whether to render dynamic JavaScript (optional)", required: false)
      ],
      isPython: false,
      handler: proc(args: JsonNode): string =
        return callRustBrowserMcp(bExe, "browser_navigate", args)
    ))

    reg.registerTool(ToolDefinition(
      name: "browser_snapshot",
      description: "Capture a token-optimized Markdown snapshot with deterministic #ref action markers for autonomous web interaction.",
      parameters: @[
        ToolParam(name: "compact", paramType: "boolean", description: "If true, returns only essential text and primary targets", required: false)
      ],
      isPython: false,
      handler: proc(args: JsonNode): string =
        return callRustBrowserMcp(bExe, "browser_snapshot", args)
    ))

    reg.registerTool(ToolDefinition(
      name: "browser_click",
      description: "Click an interactive element by reference marker (#ref:N) with self-healing fallback.",
      parameters: @[
        ToolParam(name: "ref", paramType: "string", description: "The reference ID or marker to click", required: true)
      ],
      isPython: false,
      handler: proc(args: JsonNode): string =
        return callRustBrowserMcp(bExe, "browser_click", args)
    ))

    reg.registerTool(ToolDefinition(
      name: "browser_type",
      description: "Type text into an input field by reference marker (#ref:N).",
      parameters: @[
        ToolParam(name: "ref", paramType: "string", description: "The reference ID of the input field", required: true),
        ToolParam(name: "text", paramType: "string", description: "The text to type into the field", required: true)
      ],
      isPython: false,
      handler: proc(args: JsonNode): string =
        return callRustBrowserMcp(bExe, "browser_type", args)
    ))

    reg.registerTool(ToolDefinition(
      name: "browser_search",
      description: "Fast web search powered by the AI Rust Browser engine.",
      parameters: @[
        ToolParam(name: "query", paramType: "string", description: "Search query", required: true)
      ],
      isPython: false,
      handler: proc(args: JsonNode): string =
        return callRustBrowserMcp(bExe, "browser_search", args)
    ))

  # 12. MBVM-DB Tools (Code Graph, Smart Slicing & 95%+ Token Reduction)
  reg.registerTool(ToolDefinition(
    name: "mbvm_slice",
    description: "Extract an intelligent subgraph code slice around a target symbol using MBVM-DB (-93% tokens over raw code).",
    parameters: @[
      ToolParam(name: "target_path", paramType: "string", description: "Path to .mbvmdb binary database or codebase directory", required: true),
      ToolParam(name: "symbol", paramType: "string", description: "Target function, struct, method or interface to slice", required: true),
      ToolParam(name: "depth", paramType: "integer", description: "Traversal depth in call-graph (default 1)", required: false)
    ],
    isPython: false,
    handler: proc(args: JsonNode): string =
      let tp = args.getOrDefault("target_path").getStr("")
      let sym = args.getOrDefault("symbol").getStr("")
      let depth = args.getOrDefault("depth").getInt(1)
      return mbvmSliceTool(tp, sym, depth)
  ))

  reg.registerTool(ToolDefinition(
    name: "mbvm_slice_budget",
    description: "Extract a token-bounded slice around a symbol with noise penalty and hard token ceiling using MBVM-DB.",
    parameters: @[
      ToolParam(name: "target_path", paramType: "string", description: "Path to .mbvmdb file or codebase directory", required: true),
      ToolParam(name: "symbol", paramType: "string", description: "Target symbol name", required: true),
      ToolParam(name: "token_budget", paramType: "integer", description: "Strict token budget limit (e.g. 300, 500)", required: true)
    ],
    isPython: false,
    handler: proc(args: JsonNode): string =
      let tp = args.getOrDefault("target_path").getStr("")
      let sym = args.getOrDefault("symbol").getStr("")
      let b = args.getOrDefault("token_budget").getInt(500)
      return mbvmSliceBudgetTool(tp, sym, b)
  ))

  reg.registerTool(ToolDefinition(
    name: "mbvm_inspect",
    description: "Inspect the symbols, types, files and opcode status of a .mbvmdb database.",
    parameters: @[
      ToolParam(name: "target_path", paramType: "string", description: "Path to .mbvmdb file (optional, default codebase.mbvmdb)", required: false)
    ],
    isPython: false,
    handler: proc(args: JsonNode): string =
      let tp = args.getOrDefault("target_path").getStr("")
      return mbvmInspectTool(tp)
  ))

  reg.registerTool(ToolDefinition(
    name: "mbvm_build",
    description: "Compile and index a directory or repository into a persistent high-performance .mbvmdb binary database.",
    parameters: @[
      ToolParam(name: "dir_path", paramType: "string", description: "Root directory of codebase to index", required: true),
      ToolParam(name: "output_file", paramType: "string", description: "Output filename (default codebase.mbvmdb)", required: false)
    ],
    isPython: false,
    handler: proc(args: JsonNode): string =
      let dp = args.getOrDefault("dir_path").getStr(".")
      let outF = args.getOrDefault("output_file").getStr("codebase.mbvmdb")
      return mbvmBuildTool(dp, outF)
  ))

  reg.registerTool(ToolDefinition(
    name: "mbvm_ingest_conversation",
    description: "Compile an AI conversation transcript (JSONL) into a lean MBVM-DB sub-graph database for instant sub-microsecond slicing.",
    parameters: @[
      ToolParam(name: "transcript_path", paramType: "string", description: "Path to transcript.jsonl", required: true),
      ToolParam(name: "output_file", paramType: "string", description: "Output .mbvmdb file path (default conversation.mbvmdb)", required: false)
    ],
    isPython: false,
    handler: proc(args: JsonNode): string =
      let tp = args.getOrDefault("transcript_path").getStr("")
      let outP = args.getOrDefault("output_file").getStr("conversation.mbvmdb")
      return mbvmIngestConversationTool(tp, outP)
  ))

  # 13. Skills System Tools
  let sReg = reg.skillRegistry
  if sReg != nil:
    reg.registerTool(ToolDefinition(
      name: "skills_list",
      description: "List all loaded skills and their descriptions.",
      parameters: @[],
      isPython: false,
      handler: proc(args: JsonNode): string =
        return sReg.listSkills()
    ))

    reg.registerTool(ToolDefinition(
      name: "skill_view",
      description: "Read the complete instructions and prompts of a specific skill.",
      parameters: @[
        ToolParam(name: "skill_name", paramType: "string", description: "The name of the skill to view", required: true)
      ],
      isPython: false,
      handler: proc(args: JsonNode): string =
        let sName = args.getOrDefault("skill_name").getStr("")
        return sReg.viewSkill(sName)
    ))

    reg.registerTool(ToolDefinition(
      name: "skill_search",
      description: "Search the Hermes Community Skills Catalog for plugins and capabilities (Obsidian-style git marketplace).",
      parameters: @[
        ToolParam(name: "query", paramType: "string", description: "Search keyword, tag, or category (leave empty to list all)", required: false)
      ],
      isPython: false,
      handler: proc(args: JsonNode): string =
        let q = args.getOrDefault("query").getStr("")
        return skillSearchTool(q)
    ))

    let hHome = reg.hermesHome
    reg.registerTool(ToolDefinition(
      name: "skill_install",
      description: "Install a community skill directly from GitHub releases/manifest into ~/.hermes/skills/.",
      parameters: @[
        ToolParam(name: "skill_id", paramType: "string", description: "Unique ID of skill to install (e.g. 'git-master', 'code-review', 'docker-compose')", required: true)
      ],
      isPython: false,
      handler: proc(args: JsonNode): string =
        let sid = args.getOrDefault("skill_id").getStr("")
        return skillInstallTool(sid, hHome)
    ))

  # 14. Cron & Recurring Task Scheduler Tools
  let cSched = reg.cronScheduler
  if cSched != nil:
    reg.registerTool(ToolDefinition(
      name: "cron_add",
      description: "Schedule a recurring background prompt/task at fixed minute intervals.",
      parameters: @[
        ToolParam(name: "name", paramType: "string", description: "Unique name identifier for the job", required: true),
        ToolParam(name: "interval_minutes", paramType: "integer", description: "Interval in minutes between runs", required: true),
        ToolParam(name: "prompt", paramType: "string", description: "Prompt or instruction to execute periodically", required: true)
      ],
      isPython: false,
      handler: proc(args: JsonNode): string =
        let name = args.getOrDefault("name").getStr("")
        let im = args.getOrDefault("interval_minutes").getInt(60)
        let prompt = args.getOrDefault("prompt").getStr("")
        return cSched.addJob(name, im, prompt)
    ))

    reg.registerTool(ToolDefinition(
      name: "cron_list",
      description: "List all currently scheduled background cron tasks.",
      parameters: @[],
      isPython: false,
      handler: proc(args: JsonNode): string =
        return cSched.listJobs()
    ))

    reg.registerTool(ToolDefinition(
      name: "cron_remove",
      description: "Cancel and remove a scheduled cron job by name.",
      parameters: @[
        ToolParam(name: "name", paramType: "string", description: "Name of the job to cancel", required: true)
      ],
      isPython: false,
      handler: proc(args: JsonNode): string =
        let name = args.getOrDefault("name").getStr("")
        return cSched.removeJob(name)
    ))

  # 15. Subagent Delegation Tool
  reg.registerTool(ToolDefinition(
    name: "delegate_task",
    description: "Delegate a complex subtask or research to an isolated background subagent, returning a concise summary report without cluttering main context.",
    parameters: @[
      ToolParam(name: "task", paramType: "string", description: "Detailed description of the task for the subagent", required: true),
      ToolParam(name: "model", paramType: "string", description: "Optional model override for the subagent", required: false)
    ],
    isPython: false,
    handler: proc(args: JsonNode): string =
      let task = args.getOrDefault("task").getStr("")
      let model = args.getOrDefault("model").getStr("")
      return delegateTaskTool(task, model)
  ))

  # 16. OpenCode AI Query Tool (Direct access to Gemini, DeepSeek, GLM, etc. without API keys)
  reg.registerTool(ToolDefinition(
    name: "opencode_query",
    description: "Query any AI model connected to local OpenCode (e.g. google/gemini-2.5-flash, opencode/deepseek-v4.1-flash-free, opencode/glm-5.3-flash-free) headlessly without API keys.",
    parameters: @[
      ToolParam(name: "prompt", paramType: "string", description: "The prompt or query to send to the model", required: true),
      ToolParam(name: "model", paramType: "string", description: "Target OpenCode model (default 'google/gemini-2.5-flash')", required: false)
    ],
    isPython: false,
    handler: proc(args: JsonNode): string =
      let prompt = args.getOrDefault("prompt").getStr("")
      let model = args.getOrDefault("model").getStr("")
      return opencodeQueryTool(model, prompt)
  ))

  # 17. OpenCode AI Models List Tool
  reg.registerTool(ToolDefinition(
    name: "opencode_models",
    description: "List all AI models available through the local OpenCode installation.",
    parameters: @[],
    isPython: false,
    handler: proc(args: JsonNode): string =
      return opencodeModelsTool()
  ))

  # 18. NVIDIA Build NIM Query Tool
  reg.registerTool(ToolDefinition(
    name: "nvidia_query",
    description: "Query enterprise AI models hosted on NVIDIA Build / NIM (e.g. meta/llama-3.2-90b-vision-instruct, nvidia/nemotron-3-nano-omni-30b-a3b-reasoning, deepseek-ai/deepseek-v4.1-flash).",
    parameters: @[
      ToolParam(name: "prompt", paramType: "string", description: "The prompt or query to send to the NVIDIA model", required: true),
      ToolParam(name: "model", paramType: "string", description: "Target NVIDIA model (default 'meta/llama-3.2-90b-vision-instruct')", required: false)
    ],
    isPython: false,
    handler: proc(args: JsonNode): string =
      let prompt = args.getOrDefault("prompt").getStr("")
      let model = args.getOrDefault("model").getStr("")
      return nvidiaQueryTool(model, prompt)
  ))

  # 19. NVIDIA Build NIM Models List Tool
  reg.registerTool(ToolDefinition(
    name: "nvidia_models",
    description: "List all 80+ AI models available through NVIDIA Build / NIM API.",
    parameters: @[],
    isPython: false,
    handler: proc(args: JsonNode): string =
      return nvidiaModelsTool()
  ))

  # 20. MBVM-DB Smart Context Slice Tool (90-99% Token Reduction)
  reg.registerTool(ToolDefinition(
    name: "mbvm_slice",
    description: "Extract a precise AST/call-graph subgraph slice of a symbol or term from an MBVM database in microseconds (99% token reduction over raw files).",
    parameters: @[
      ToolParam(name: "target_path", paramType: "string", description: "Path to .mbvm8k2 / .mbvmdb database or source directory", required: true),
      ToolParam(name: "symbol", paramType: "string", description: "Symbol or term name to slice", required: true),
      ToolParam(name: "depth", paramType: "integer", description: "Call graph traversal depth (default 1)", required: false)
    ],
    isPython: false,
    handler: proc(args: JsonNode): string =
      let tp = args.getOrDefault("target_path").getStr(".")
      let sym = args.getOrDefault("symbol").getStr("")
      let depth = args.getOrDefault("depth").getInt(1)
      return mbvmSliceTool(tp, sym, depth)
  ))

  # 21. MBVM-DB Slice Budget Tool
  reg.registerTool(ToolDefinition(
    name: "mbvm_slice_budget",
    description: "Extract an AST/call-graph slice respecting a strict maximum token ceiling.",
    parameters: @[
      ToolParam(name: "target_path", paramType: "string", description: "Path to .mbvm8k2 / .mbvmdb database or source directory", required: true),
      ToolParam(name: "symbol", paramType: "string", description: "Symbol name to slice", required: true),
      ToolParam(name: "budget_tokens", paramType: "integer", description: "Maximum token budget (default 500)", required: false)
    ],
    isPython: false,
    handler: proc(args: JsonNode): string =
      let tp = args.getOrDefault("target_path").getStr(".")
      let sym = args.getOrDefault("symbol").getStr("")
      let budget = args.getOrDefault("budget_tokens").getInt(500)
      return mbvmSliceBudgetTool(tp, sym, budget)
  ))

  # 22. MBVM-DB Inspect Tool
  reg.registerTool(ToolDefinition(
    name: "mbvm_inspect",
    description: "Inspect header, section index, symbol count, and CRC32 integrity of an MBVM database.",
    parameters: @[
      ToolParam(name: "target_path", paramType: "string", description: "Path to .mbvm8k2 / .mbvmdb file (default 'codebase.mbvm8k2')", required: false)
    ],
    isPython: false,
    handler: proc(args: JsonNode): string =
      let tp = args.getOrDefault("target_path").getStr("")
      return mbvmInspectTool(tp)
  ))

  # 23. MBVM-DB Build / Index Tool
  reg.registerTool(ToolDefinition(
    name: "mbvm_build",
    description: "Index and compile an entire codebase directory into a fast binary MBVM database.",
    parameters: @[
      ToolParam(name: "dir_path", paramType: "string", description: "Directory to ingest (default '.')", required: false),
      ToolParam(name: "output_file", paramType: "string", description: "Target database output path (default 'codebase.mbvm8k2')", required: false)
    ],
    isPython: false,
    handler: proc(args: JsonNode): string =
      let dp = args.getOrDefault("dir_path").getStr(".")
      let ofile = args.getOrDefault("output_file").getStr("codebase.mbvm8k2")
      return mbvmBuildTool(dp, ofile)
  ))

  # Read-only defaults that may run in parallel in executeTools.
  # Only these plain implementations are dispatched to worker
  # threads; every other tool (and any later custom registration
  # under one of these names, whose parallelKind defaults to
  # pkNone) runs serially through its handler.
  for (name, kind) in [("read_file", pkReadFile),
                       ("list_directory", pkListDirectory),
                       ("search_files", pkSearchFiles),
                       ("fetch_url", pkFetchUrl),
                       ("skill_search", pkSkillSearch),
                       ("mbvm_slice", pkMbvmSlice),
                       ("mbvm_slice_budget", pkMbvmSliceBudget),
                       ("mbvm_inspect", pkMbvmInspect)]:
    if reg.tools.hasKey(name):
      var def = reg.tools[name]
      def.parallelKind = kind
      reg.tools[name] = def
