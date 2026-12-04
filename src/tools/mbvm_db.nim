import std/[os, osproc, strutils]
import ../utils

proc findMbvmDbExe*(): string =
  let envExe = getEnv("MBVM_DB_EXE")
  if envExe.len > 0 and fileExists(envExe):
    return envExe

  let knownPaths = [
    "C:\\Users\\kbell\\Downloads\\mbvm-db\\mbvm.exe",
    "C:\\Users\\kbell\\Downloads\\mbvm-db\\mbvm-db.exe",
    "C:\\Users\\kbell\\Downloads\\cli-master-rules-main\\src\\mbvm.exe",
    getHomeDir() / "Downloads" / "mbvm-db" / "mbvm.exe",
    getHomeDir() / "Downloads" / "mbvm-db" / "mbvm-db.exe",
    getCurrentDir() / "mbvm.exe",
    getCurrentDir() / "mbvm-db.exe",
    getCurrentDir() / "src" / "mbvm.exe"
  ]
  for kp in knownPaths:
    if fileExists(kp):
      return kp

  for name in ["mbvm", "mbvm.exe", "mbvm-db", "mbvm-db.exe"]:
    let fromPath = findExe(name)
    if fromPath.len > 0: return fromPath
  return ""

proc resolveDbPath*(targetPath: string): string =
  let p = targetPath.strip()
  if p.len > 0 and (p.endsWith(".mbvm8k2") or p.endsWith(".mbvmdb")) and fileExists(p):
    return p

  if p.len > 0 and (dirExists(p) or p == "."):
    for cand in [p / "codebase.mbvm8k2", p / "codebase.mbvmdb", p / "sample_project.mbvm8k2"]:
      if fileExists(cand): return cand

  for cand in [
    getCurrentDir() / "codebase.mbvm8k2",
    getCurrentDir() / "codebase.mbvmdb",
    "C:\\Users\\kbell\\Downloads\\mbvm-db\\codebase.mbvm8k2",
    "C:\\Users\\kbell\\Downloads\\mbvm-db\\sample_project.mbvm8k2"
  ]:
    if fileExists(cand): return cand
  return ""

proc mbvmSliceTool*(targetPath: string, symbol: string, depth: int = 1): string =
  let exe = findMbvmDbExe()
  if exe.len == 0:
    return "Error: mbvm-db executable not found. Configure MBVM_DB_EXE or ensure C:\\Users\\kbell\\Downloads\\mbvm-db\\mbvm.exe exists."

  let db = resolveDbPath(targetPath)
  try:
    let cmd = if db.len > 0:
                quoteShell(exe) & " slice " & quoteShell(db) & " " & quoteShell(symbol) & " " & $depth
              else:
                quoteShell(exe) & " slice " & quoteShell(symbol) & " " & $depth
    let (output, exitCode) = execCmdEx(cmd)
    if exitCode != 0:
      return "mbvm-db error (code " & $exitCode & "):\n" & output
    return truncateOutput(output.strip(), 10000)
  except CatchableError as e:
    return "Failed to run mbvm-db slice: " & e.msg

proc mbvmSliceBudgetTool*(targetPath: string, symbol: string, budgetTokens: int = 500): string =
  let exe = findMbvmDbExe()
  if exe.len == 0:
    return "Error: mbvm-db executable not found."

  let db = resolveDbPath(targetPath)
  try:
    let cmd = if db.len > 0:
                quoteShell(exe) & " slice-budget " & quoteShell(db) & " " & quoteShell(symbol) & " " & $budgetTokens
              else:
                quoteShell(exe) & " slice-budget " & quoteShell(symbol) & " " & $budgetTokens
    let (output, exitCode) = execCmdEx(cmd)
    if exitCode != 0:
      return "mbvm-db error (code " & $exitCode & "):\n" & output
    return truncateOutput(output.strip(), 10000)
  except CatchableError as e:
    return "Failed to run mbvm-db slice-budget: " & e.msg

proc mbvmInspectTool*(targetPath: string = ""): string =
  let exe = findMbvmDbExe()
  if exe.len == 0:
    return "Error: mbvm-db executable not found."

  var target = resolveDbPath(targetPath)
  if target.len == 0:
    target = "codebase.mbvm8k2"
    if not fileExists(target):
      target = "C:\\Users\\kbell\\Downloads\\mbvm-db\\codebase.mbvm8k2"
    if not fileExists(target):
      target = "codebase.mbvmdb"
    if not fileExists(target):
      target = "C:\\Users\\kbell\\Downloads\\mbvm-db\\codebase.mbvmdb"

  try:
    # Try 'dump' first (for mbvm.exe v2.2), fallback to 'inspect'
    var cmd = quoteShell(exe) & " dump " & quoteShell(target)
    var (output, exitCode) = execCmdEx(cmd)
    if exitCode != 0 and "desconhecido" in output.toLowerAscii():
      cmd = quoteShell(exe) & " inspect " & quoteShell(target)
      (output, exitCode) = execCmdEx(cmd)
    if exitCode != 0:
      return "mbvm-db error:\n" & output
    return output.strip()
  except CatchableError as e:
    return "Failed to inspect mbvm-db: " & e.msg

proc mbvmBuildTool*(dirPath: string = ".", outputFile: string = "codebase.mbvm8k2"): string =
  let exe = findMbvmDbExe()
  if exe.len == 0:
    return "Error: mbvm-db executable not found."

  try:
    let cmd = quoteShell(exe) & " build " & quoteShell(dirPath) & " -o " & quoteShell(outputFile)
    let (output, exitCode) = execCmdEx(cmd)
    if exitCode != 0:
      return "mbvm-db build error:\n" & output
    return "Successfully indexed codebase into " & outputFile & ":\n" & output.strip()
  except CatchableError as e:
    return "Failed to build mbvm-db: " & e.msg

proc mbvmIngestConversationTool*(transcriptPath: string, outputFile: string = "conversation.mbvmdb"): string =
  let exe = findMbvmDbExe()
  if exe.len == 0:
    return "Error: mbvm-db executable not found."
  if transcriptPath.len == 0 or not fileExists(transcriptPath):
    return "Error: transcript file not found: " & transcriptPath
  try:
    let cmd = quoteShell(exe) & " ingest-conversation " & quoteShell(transcriptPath) & " -o " & quoteShell(outputFile)
    let (output, exitCode) = execCmdEx(cmd)
    if exitCode != 0:
      return "mbvm-db ingest-conversation error:\n" & output
    return "Successfully ingested conversation into " & outputFile & ":\n" & output.strip()
  except CatchableError as e:
    return "Failed to ingest conversation: " & e.msg
