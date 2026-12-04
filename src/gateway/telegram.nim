import std/[os, httpclient, json, strutils, tables, monotimes, times]
when defined(posix):
  import std/posix
import ../types, ../utils, ../agent

const
  MaxPollBackoffMs* = 30_000
  BasePollBackoffMs* = 2_000
  MaxPollsBeforeRefresh* = 50
  MinFastLoopGuardMs* = 250

type
  TelegramApiError* = object of CatchableError
    statusCode*: int
    retryAfterSec*: int

  TelegramBot* = ref object
    token*: string
    allowedChatId*: string
    client*: HttpClient
    lastUpdateId*: int64
    consecutiveErrors*: int
    pollsSinceRefresh*: int

var gTelegramStopRequested {.volatile.} = false

proc requestTelegramShutdown*() {.noconv.} =
  gTelegramStopRequested = true

proc resetTelegramShutdown*() =
  gTelegramStopRequested = false

when defined(posix):
  proc handlePosixStop(sig: cint) {.noconv.} =
    discard sig
    gTelegramStopRequested = true

proc installShutdownHooks*() =
  gTelegramStopRequested = false
  setControlCHook(requestTelegramShutdown)
  when defined(posix):
    discard signal(SIGTERM, handlePosixStop)
    discard signal(SIGINT, handlePosixStop)

proc interruptibleSleepMs*(totalMs: int) =
  var remaining = totalMs
  while remaining > 0 and not gTelegramStopRequested:
    let step = min(remaining, 200)
    sleep(step)
    remaining -= step

proc extractRetryAfterSec*(errorBody: string): int =
  if errorBody.len == 0:
    return 0
  try:
    let parsed = parseJson(errorBody)
    if parsed.kind == JObject and parsed.hasKey("parameters"):
      let params = parsed["parameters"]
      if params.kind == JObject and params.hasKey("retry_after"):
        let ra = params["retry_after"].getInt(0)
        if ra > 0:
          return ra
  except CatchableError:
    discard
  return 0

func computePollBackoffMs*(consecutiveErrors: int, retryAfterSec: int = 0): int =
  if retryAfterSec > 0:
    return min(retryAfterSec, 120) * 1000
  if consecutiveErrors <= 0:
    return 0
  let shift = min(consecutiveErrors - 1, 4)
  let delay = BasePollBackoffMs shl shift
  return min(delay, MaxPollBackoffMs)

func splitTelegramMessage*(text: string, maxLen: int = 3900): seq[string] =
  let safeMax = if maxLen < 64: 64 else: maxLen
  if text.len == 0:
    return @[]
  if text.len <= safeMax:
    return @[text]

  var parts: seq[string] = @[]
  var current = ""
  for line in text.splitLines():
    if current.len + line.len + 1 > safeMax:
      if current.len > 0:
        parts.add(current)
        current = ""
    if line.len > safeMax:
      var i = 0
      while i < line.len:
        var nextEnd = min(line.len, i + safeMax)
        if nextEnd < line.len:
          while nextEnd > i and (ord(line[nextEnd]) and 0xC0) == 0x80:
            dec(nextEnd)
          if nextEnd == i:
            nextEnd = min(line.len, i + safeMax)
        let chunk = line[i ..< nextEnd]
        parts.add(chunk)
        i = nextEnd
    else:
      if current.len > 0:
        current.add("\n")
      current.add(line)

  if current.len > 0:
    parts.add(current)
  return parts

func parseTelegramUpdate*(u: JsonNode): tuple[valid: bool, updateId: int64, chatId: string, text: string, fromUser: string] =
  result = (false, 0'i64, "", "", "User")
  if u.isNil or u.kind != JObject:
    return
  result.updateId = u.getOrDefault("update_id").getBiggestInt(0)
  if not u.hasKey("message") or u["message"].kind != JObject:
    return
  let msg = u["message"]
  if not msg.hasKey("text") or not msg.hasKey("chat"):
    return
  if msg["text"].kind != JString or msg["chat"].kind != JObject:
    return
  let cid = msg["chat"].getOrDefault("id").getBiggestInt(0)
  if cid == 0:
    return
  result.chatId = $cid
  result.text = msg["text"].getStr().strip()
  if msg.hasKey("from") and msg["from"].kind == JObject:
    result.fromUser = msg["from"].getOrDefault("first_name").getStr("User")
  result.valid = result.text.len > 0

proc logLine(msg: string) =
  echo msg
  try:
    stdout.flushFile()
  except CatchableError:
    discard

proc resetClient*(bot: TelegramBot) =
  if bot.client != nil:
    try:
      bot.client.close()
    except CatchableError:
      discard
  bot.client = newHttpClient(timeout = 35_000)
  bot.pollsSinceRefresh = 0

proc newTelegramBot*(token: string, allowedChatId: string): TelegramBot =
  new(result)
  result.token = token
  result.allowedChatId = allowedChatId
  result.client = newHttpClient(timeout = 35_000)
  result.lastUpdateId = 0
  result.consecutiveErrors = 0
  result.pollsSinceRefresh = 0

proc apiCall(bot: TelegramBot, methodStr: string, bodyJson: JsonNode = nil): JsonNode =
  if bot.client == nil:
    bot.resetClient()
  let url = "https://api.telegram.org/bot" & bot.token & "/" & methodStr
  let headers = newHttpHeaders({
    "Content-Type": "application/json",
    "User-Agent": "Hermes-Nim-Telegram/2.0",
    "Connection": "close"
  })
  bot.client.headers = headers

  let payload = if bodyJson != nil: $bodyJson else: ""
  var resp: Response
  try:
    resp = bot.client.request(
      url,
      httpMethod = (if bodyJson != nil: HttpPost else: HttpGet),
      body = payload
    )
  except CatchableError as e:
    bot.resetClient()
    var apiErr = newException(TelegramApiError, "Transport error on " & methodStr & ": " & e.msg)
    apiErr.statusCode = 0
    apiErr.retryAfterSec = 0
    raise apiErr

  if resp.code != Http200:
    let bodyText = resp.body
    let codeInt = resp.code.int
    let retrySec = extractRetryAfterSec(bodyText)
    if codeInt >= 500 or codeInt == 409 or codeInt == 429:
      bot.resetClient()
    var apiErr = newException(
      TelegramApiError,
      "Telegram API error (" & $resp.code & "): " & bodyText
    )
    apiErr.statusCode = codeInt
    apiErr.retryAfterSec = retrySec
    raise apiErr

  return parseJson(resp.body)

proc getMe*(bot: TelegramBot): string =
  try:
    let res = bot.apiCall("getMe")
    if res.hasKey("result") and res["result"].hasKey("username"):
      return res["result"]["username"].getStr()
  except CatchableError as e:
    logLine("Warning: getMe failed: " & e.msg)
  return "UnknownBot"

proc sendChatAction*(bot: TelegramBot, chatId: string, action: string = "typing") =
  try:
    var body = newJObject()
    body["chat_id"] = %chatId
    body["action"] = %action
    discard bot.apiCall("sendChatAction", body)
  except CatchableError:
    discard

proc sendMessage*(bot: TelegramBot, chatId: string, text: string, parseMode: string = "") =
  let chunks = splitTelegramMessage(text, 3900)
  for chunk in chunks:
    try:
      var body = newJObject()
      body["chat_id"] = %chatId
      body["text"] = %chunk
      if parseMode.len > 0:
        body["parse_mode"] = %parseMode
      discard bot.apiCall("sendMessage", body)
    except TelegramApiError as e:
      if e.statusCode == 429 or parseMode.len == 0:
        logLine("Error sending Telegram message: " & e.msg)
        continue
      bot.resetClient()
      try:
        var fallback = newJObject()
        fallback["chat_id"] = %chatId
        fallback["text"] = %chunk
        discard bot.apiCall("sendMessage", fallback)
      except CatchableError as e2:
        logLine("Error sending Telegram message (plain fallback): " & e2.msg)
    except CatchableError as e:
      bot.resetClient()
      if parseMode.len == 0:
        logLine("Error sending Telegram message: " & e.msg)
        continue
      try:
        var fallback = newJObject()
        fallback["chat_id"] = %chatId
        fallback["text"] = %chunk
        discard bot.apiCall("sendMessage", fallback)
      except CatchableError as e2:
        logLine("Error sending Telegram message (plain fallback): " & e2.msg)

proc pollUpdates*(bot: TelegramBot): seq[JsonNode] =
  result = @[]
  if bot.pollsSinceRefresh >= MaxPollsBeforeRefresh:
    bot.resetClient()
  inc(bot.pollsSinceRefresh)

  var body = newJObject()
  body["timeout"] = %25
  if bot.lastUpdateId > 0:
    body["offset"] = %(bot.lastUpdateId + 1)

  let started = getMonoTime()
  try:
    let res = bot.apiCall("getUpdates", body)
    bot.consecutiveErrors = 0
    if res.hasKey("result") and res["result"].kind == JArray:
      for u in res["result"]:
        let updateId = u.getOrDefault("update_id").getBiggestInt(0)
        if updateId > bot.lastUpdateId:
          bot.lastUpdateId = updateId
        result.add(u)
    let elapsedMs = inMilliseconds(getMonoTime() - started)
    if result.len == 0 and elapsedMs < MinFastLoopGuardMs:
      interruptibleSleepMs(MinFastLoopGuardMs)
  except TelegramApiError as e:
    inc(bot.consecutiveErrors)
    bot.resetClient()
    let waitMs =
      if e.statusCode == 409:
        max(15_000, computePollBackoffMs(bot.consecutiveErrors))
      else:
        computePollBackoffMs(bot.consecutiveErrors, e.retryAfterSec)
    logLine("Polling warning (err #" & $bot.consecutiveErrors & ", backoff " & $waitMs & "ms): " & e.msg)
    interruptibleSleepMs(waitMs)
  except CatchableError as e:
    inc(bot.consecutiveErrors)
    bot.resetClient()
    let waitMs = computePollBackoffMs(bot.consecutiveErrors)
    logLine("Polling warning (err #" & $bot.consecutiveErrors & ", backoff " & $waitMs & "ms): " & e.msg)
    interruptibleSleepMs(waitMs)

proc startTelegramGateway*(bot: TelegramBot, agent: AIAgent) =
  installShutdownHooks()
  let botUsername = bot.getMe()
  let memMB = getResidentMemoryMB()
  logLine(colorize("╔════════════════════════════════════════════════════════════════╗", AnsiCyan))
  logLine(colorize("║       HERMES AGENT — Telegram Gateway (Nim Native)             ║", AnsiBold & AnsiCyan))
  logLine(colorize("║  Bot: @" & botUsername.alignLeft(20) & " RAM: " & formatFloat(memMB, ffDecimal, 2) & " MB (Ceiling: < 50MB) ║", AnsiGreen))
  logLine(colorize("╚════════════════════════════════════════════════════════════════╝", AnsiCyan))
  logLine("Listening for messages from authorized chat: " & (if bot.allowedChatId.len > 0: bot.allowedChatId else: "ALL (Public)"))
  logLine("Ready. Press Ctrl+C to stop.\n")

  if bot.allowedChatId.len > 0:
    bot.sendMessage(bot.allowedChatId, "⚡ *Hermes Agent Online* (Nim Native Core)\n• RAM: `" & formatFloat(memMB, ffDecimal, 2) & " MB`\n• Modelo: `" & agent.config.model & "`\nEnvie uma mensagem para começar.", "Markdown")

  while not gTelegramStopRequested:
    let updates = bot.pollUpdates()
    if gTelegramStopRequested:
      break
    for u in updates:
      if gTelegramStopRequested:
        break
      try:
        let parsed = parseTelegramUpdate(u)
        if not parsed.valid:
          continue

        let chatId = parsed.chatId
        let text = parsed.text
        let fromUser = parsed.fromUser

        # Access Control Check
        if bot.allowedChatId.len > 0 and chatId != bot.allowedChatId:
          logLine("🔒 [Telegram] Ignorando mensagem de chat não autorizado: " & chatId)
          bot.sendMessage(chatId, "⛔ Acesso restrito. Este bot é privado.")
          continue

        logLine("[Telegram] Recebido de " & fromUser & " (" & chatId & "): " & text)

        # Slash Commands
        if text == "/start" or text == "/help":
          let helpText = "⚡ *Hermes Agent (Nim Native)*\n\n" &
            "Comandos disponíveis:\n" &
            "• `/status` ou `/stats` - Exibe consumo de RAM e tokens\n" &
            "• `/clear` - Limpa o histórico da conversa\n" &
            "• `/tools` - Lista ferramentas nativas e do navegador\n" &
            "• `/model <nome>` - Altera o modelo de LLM ativo\n\n" &
            "Ou simplesmente envie sua dúvida ou tarefa para executar!"
          bot.sendMessage(chatId, helpText, "Markdown")
          continue

        if text == "/clear":
          if agent.messages.len > 0:
            let sysMsg = agent.messages[0]
            agent.messages = @[sysMsg]
          bot.sendMessage(chatId, "🧹 *Histórico de conversa limpo com sucesso.*", "Markdown")
          continue

        if text == "/stats" or text == "/status" or text.toLowerAscii().contains("memoria") or text.toLowerAscii().contains("ram"):
          let curMem = getResidentMemoryMB()
          let statsText = "🧠 *Hermes Agent Performance Stats*\n\n" &
            "• *Memória RAM Residente:* `" & formatFloat(curMem, ffDecimal, 2) & " MB`\n" &
            "• *Teto de Memória:* `50.00 MB`\n" &
            "• *Mensagens no Contexto:* `" & $agent.messages.len & "`\n" &
            "• *Tokens Consumidos:* `" & $(agent.totalPromptTokens + agent.totalCompletionTokens) & "`\n" &
            "• *Modelo Ativo:* `" & agent.config.model & "`"
          bot.sendMessage(chatId, statsText, "Markdown")
          continue

        if text == "/tools":
          var toolList = "🛠️ *Ferramentas Disponíveis no Hermes:*\n\n"
          for name, def in agent.registry.tools:
            toolList &= "• `" & name & "`: " & def.description & "\n"
          bot.sendMessage(chatId, toolList, "Markdown")
          continue

        if text.startsWith("/model"):
          let parts = text.splitWhitespace()
          if parts.len >= 2:
            agent.config.model = parts[1]
            agent.client.config.model = parts[1]
            bot.sendMessage(chatId, "✅ Modelo alternado para: `" & parts[1] & "`", "Markdown")
          else:
            bot.sendMessage(chatId, "Uso: `/model <nome-do-modelo>`", "Markdown")
          continue

        # Normal Prompt -> Run Conversation with Agent
        bot.sendChatAction(chatId, "typing")

        let answer = agent.runConversation(text, proc(chunk: string) =
          if chunk.contains("► Executing tool:"):
            bot.sendChatAction(chatId, "typing")
            let cleanTool = chunk.replace("\e[0m", "").replace("\e[1m", "").replace("\e[36m", "").replace("\e[2m", "").strip()
            bot.sendMessage(chatId, "⚙️ " & cleanTool)
        )

        if answer.len > 0:
          bot.sendMessage(chatId, answer)
      except CatchableError as e:
        logLine("Error handling Telegram update: " & e.msg)

  if bot.client != nil:
    try:
      bot.client.close()
    except CatchableError:
      discard
  logLine("Hermes Telegram Gateway stopped cleanly.")
