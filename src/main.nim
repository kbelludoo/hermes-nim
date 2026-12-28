import std/[parseopt, strutils, os]
import types, utils, config, agent, cli, sessions, catalog, tools/python_bridge, tools/opencode, tools/nvidia, gateway/telegram

proc printUsage() =
  echo """
Hermes Agent (Ultra-Lean Native Edition in Nim + MBVM-DB + AI-Rust-Browser)
Guaranteed Memory Footprint: < 50 MB RAM (Typical resident: ~6-12 MB)

Usage:
  hermes_nim [options]

Options:
  -p, --prompt <text>         Run a one-shot query and exit
  -m, --model <name>          Override model name (e.g. gpt-4o-mini, google/gemini-2.5-flash)
  -k, --key <api_key>         Override LLM API Key
  -u, --url <endpoint>        Override OpenAI-compatible base URL
  --router                    Use local 9router-nim (http://127.0.0.1:20128/v1, model free, no key)
  --opencode                  Use OpenCode headless AI models (Gemini, DeepSeek, etc. without API keys)
  --opencode-model <model>    Select specific OpenCode model (e.g. google/gemini-2.5-flash)
  --list-opencode-models      List all AI models available through local OpenCode
  --nvidia                    Use NVIDIA Build NIM models (Llama 3.2 90B, Nemotron, DeepSeek, etc.)
  --nvidia-model <model>      Select specific NVIDIA model (default: meta/llama-3.2-90b-vision-instruct)
  --list-nvidia-models        List all AI models available through NVIDIA Build / NIM API
  --list-community-skills     List all skills in the decentralized community catalog
  --search-skills <query>     Search for community skills by keyword
  --install-skill <skill_id>  Install a community skill to ~/.hermes/skills/<skill_id>
  --uninstall-skill <id>      Uninstall an installed community skill
  -t, --telegram              Run as interactive Telegram Bot Gateway daemon
  -r, --resume [id|last]      Resume a previous saved session
  --list-sessions             List all saved conversation sessions
  --search-sessions "term"    Search messages in up to 20 recent sessions
  --yolo                      Auto-approve all terminal commands without confirmation
  --allow-python              EXCEPTION ONLY: enable execute_python/python_worker.
                              Default is Nim always; use only when the user
                              explicitly approves Python after proven impossibility.
  --slice <db> <symbol>       Extract an MBVM-DB code slice directly and exit
  --eval-py <code>            Run Python code via the lean micro-worker and exit
                              (requires --allow-python)
  --stats                     Show current process memory footprint
  -h, --help                  Show this help message

Without options, launches the interactive chat REPL.
"""

proc main() =
  var prompt = ""
  var modelOverride = ""
  var keyOverride = ""
  var urlOverride = ""
  var evalPy = ""
  var resumeId = ""
  var showStatsOnly = false
  var runTelegram = false
  var listSessionsOnly = false
  var searchTerm = ""
  var listOpenCodeOnly = false
  var listNvidiaOnly = false
  var useNvidiaFlag = false
  var listCommunitySkillsOnly = false
  var searchSkillsQuery = ""
  var installSkillId = ""
  var uninstallSkillId = ""
  var useOpenCodeFlag = false
  var useRouter = false
  var yoloFlag = false
  var allowPythonFlag = false
  var sliceDb = ""
  var sliceSymbol = ""

  var p = initOptParser()
  while true:
    p.next()
    case p.kind
    of cmdEnd: break
    of cmdShortOption, cmdLongOption:
      let k = p.key.toLowerAscii()
      var v = p.val
      if v.len == 0 and k notin ["stats", "t", "telegram", "yolo", "allow-python", "list-sessions", "router", "opencode", "list-opencode-models", "nvidia", "list-nvidia-models", "list-community-skills", "h", "help"]:
        p.next()
        if p.kind == cmdArgument:
          v = p.key

      case k
      of "p", "prompt":
        prompt = v
      of "m", "model":
        modelOverride = v
      of "k", "key":
        keyOverride = v
      of "u", "url":
        urlOverride = v
      of "router":
        useRouter = true
      of "opencode":
        useOpenCodeFlag = true
      of "opencode-model":
        useOpenCodeFlag = true
        modelOverride = v
      of "list-opencode-models":
        listOpenCodeOnly = true
      of "nvidia":
        useNvidiaFlag = true
      of "nvidia-model":
        useNvidiaFlag = true
        modelOverride = v
      of "list-nvidia-models":
        listNvidiaOnly = true
      of "list-community-skills":
        listCommunitySkillsOnly = true
      of "search-skills":
        searchSkillsQuery = v
      of "install-skill":
        installSkillId = v
      of "uninstall-skill":
        uninstallSkillId = v
      of "t", "telegram":
        runTelegram = true
      of "r", "resume":
        resumeId = if v.len > 0: v else: "last"
      of "search-sessions":
        searchTerm = v.strip()
        if searchTerm.len == 0: quit("--search-sessions requires a search term", 1)
      of "list-sessions":
        listSessionsOnly = true
      of "yolo":
        yoloFlag = true
      of "allow-python":
        case v.toLowerAscii()
        of "", "true", "1", "yes":
          allowPythonFlag = true
        of "false", "0", "no":
          allowPythonFlag = false
        else:
          echo "Unknown value for --allow-python: ", v
          quit(1)
      of "eval-py":
        evalPy = v
      of "stats":
        showStatsOnly = true
      of "h", "help":
        printUsage()
        quit(0)
      else:
        echo "Unknown option: --", p.key
        quit(1)
    of cmdArgument:
      if prompt.len == 0:
        prompt = p.key
      else:
        prompt &= " " & p.key

  if searchTerm.len > 0:
    for hit in searchSessions(getHermesHome(), searchTerm):
      echo hit.id, "  ", hit.updated, "  ", hit.snippet
    quit(0)

  if showStatsOnly:
    let memMB = getResidentMemoryMB()
    echo "Current Process Working Set (RAM): ", formatFloat(memMB, ffDecimal, 2), " MB"
    quit(0)

  if listOpenCodeOnly:
    echo colorize("Available OpenCode Headless AI Models:", AnsiCyan)
    let models = listOpenCodeModels()
    for m in models:
      echo "  • " & m
    quit(0)

  if listNvidiaOnly:
    echo colorize("Available NVIDIA Build NIM Enterprise AI Models:", AnsiCyan)
    let models = listNvidiaModels()
    for m in models:
      echo "  • " & m
    quit(0)

  if useRouter and (useOpenCodeFlag or useNvidiaFlag or
                    urlOverride == "opencode" or keyOverride.len > 0):
    quit("--router cannot be combined with OpenCode, NVIDIA or --key", 1)
  if useNvidiaFlag:
    if modelOverride.len == 0:
      modelOverride = DefaultNvidiaModel
    urlOverride = DefaultNvidiaBaseUrl
    keyOverride = getNvidiaApiKey()

  var cfg = loadConfig(modelOverride, keyOverride, urlOverride, useOpenCodeFlag, useRouter, allowPythonFlag)
  if yoloFlag:
    cfg.yoloMode = true

  if listCommunitySkillsOnly:
    let cat = fetchCommunitySkills()
    echo colorize("Hermes Community Skills Catalog (" & $cat.len & " skills available):", AnsiBold & AnsiCyan)
    for s in cat:
      echo "  • " & colorize(s.id, AnsiBold) & " (" & s.category & ") by @" & s.author
      echo "    " & s.description
      echo "    Install with: hermes_nim --install-skill " & s.id
    quit(0)

  if searchSkillsQuery.len > 0:
    let cat = fetchCommunitySkills()
    let matches = searchCommunitySkills(cat, searchSkillsQuery)
    if matches.len == 0:
      echo colorize("No community skills found matching '" & searchSkillsQuery & "'.", AnsiYellow)
    else:
      echo colorize("Matching Community Skills (" & $matches.len & "):", AnsiBold & AnsiCyan)
      for s in matches:
        echo "  • " & colorize(s.id, AnsiBold) & " - " & s.name & " (" & s.category & ")"
        echo "    " & s.description
        echo "    Install with: hermes_nim --install-skill " & s.id
    quit(0)

  if installSkillId.len > 0:
    echo colorize("Installing community skill '" & installSkillId & "'...", AnsiCyan)
    let (ok, msg) = installCommunitySkill(installSkillId, cfg.hermesHome)
    if ok:
      echo colorize("✓ " & msg, AnsiGreen)
      quit(0)
    else:
      echo colorize("✗ " & msg, AnsiRed)
      quit(1)

  if uninstallSkillId.len > 0:
    let (ok, msg) = uninstallCommunitySkill(uninstallSkillId, cfg.hermesHome)
    if ok:
      echo colorize("✓ " & msg, AnsiGreen)
      quit(0)
    else:
      echo colorize("✗ " & msg, AnsiRed)
      quit(1)

  if listSessionsOnly:
    let sl = listSessions(cfg.hermesHome)
    echo "Saved Sessions in " & cfg.hermesHome & "/sessions (" & $sl.len & "):"
    for s in sl:
      echo "  • [" & s.id & "] " & s.updated & " (" & $s.messageCount & " msgs) - " & s.preview
    quit(0)

  if evalPy.len > 0:
    if not allowPythonFlag:
      quit("--eval-py is disabled by default (Nim always). " &
           "Python requires the explicitly approved exception: --allow-python", 1)
    let appDir = getAppDir()
    var wScript = appDir / ".." / "python_worker" / "tool_runner.py"
    if not fileExists(wScript):
      wScript = appDir / "python_worker" / "tool_runner.py"
    if not fileExists(wScript):
      wScript = getCurrentDir() / "python_worker" / "tool_runner.py"
    let outPy = runPythonCode(cfg.pythonPath, wScript, evalPy)
    echo outPy
    quit(0)

  # Check if resuming session
  var existingSessionId = ""
  var existingMessages: seq[Message] = @[]
  if resumeId.len > 0:
    let (found, id, msgs) = loadSession(cfg.hermesHome, resumeId)
    if found:
      existingSessionId = id
      existingMessages = msgs
      echo colorize("✓ Resumed session: ", AnsiGreen) & id & " (" & $msgs.len & " messages)"
    else:
      echo colorize("Warning: Session '" & resumeId & "' not found. Starting new session.", AnsiYellow)

  let ag = newAIAgent(cfg, existingSessionId, existingMessages)

  # Check if Telegram Gateway mode requested
  if runTelegram:
    let (tgToken, tgChatId) = loadTelegramCredentials()
    if tgToken.len == 0:
      echo colorize("Error: TELEGRAM_TOKEN not found in environment or .secrets.json.", AnsiRed)
      echo "Define it in your .env file or .secrets.json: TELEGRAM_TOKEN=123456:ABC-DEF..."
      quit(1)
    let bot = newTelegramBot(tgToken, tgChatId)
    startTelegramGateway(bot, ag)
    quit(0)

  if prompt.len > 0:
    let res = ag.runConversation(prompt, proc(chunk: string) =
      stdout.write(chunk)
      stdout.flushFile()
    )
    echo ""
    quit(0)
  else:
    startRepl(ag)

when isMainModule:
  main()
