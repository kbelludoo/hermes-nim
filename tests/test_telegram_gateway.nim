import std/[unittest, json, strutils, httpclient, monotimes, times]
import ../src/gateway/telegram

suite "Hermes Telegram Gateway — Resiliência & Anti-BusyLoop":
  test "extractRetryAfterSec extrai retry_after de payload 429 do Telegram":
    let body429 = """{"ok":false,"error_code":429,"description":"Too Many Requests: retry after 37","parameters":{"retry_after":37}}"""
    check extractRetryAfterSec(body429) == 37
    check extractRetryAfterSec("not json") == 0
    check extractRetryAfterSec("") == 0
    check extractRetryAfterSec("""{"ok":false}""") == 0

  test "computePollBackoffMs aplica backoff exponencial e respeita retry_after":
    check computePollBackoffMs(0) == 0
    check computePollBackoffMs(1) == 2_000
    check computePollBackoffMs(2) == 4_000
    check computePollBackoffMs(3) == 8_000
    check computePollBackoffMs(4) == 16_000
    check computePollBackoffMs(5) == 30_000
    check computePollBackoffMs(99) == 30_000
    check computePollBackoffMs(1, retryAfterSec = 45) == 45_000
    check computePollBackoffMs(1, retryAfterSec = 999) == 120_000
    check computePollBackoffMs(1, retryAfterSec = high(int)) == 120_000

  test "splitTelegramMessage fatia mensagens longas abaixo do limite do Telegram":
    check splitTelegramMessage("").len == 0
    check splitTelegramMessage("oi") == @["oi"]
    var big = ""
    for i in 1..200:
      big.add("linha de log numero " & $i & " com conteudo relevante\n")
    let chunks = splitTelegramMessage(big, 500)
    check chunks.len > 1
    for c in chunks:
      check c.len <= 500

    let oneLongLine = repeat('a', 1200)
    let hardChunks = splitTelegramMessage(oneLongLine, 500)
    check hardChunks.len == 3
    check hardChunks[0].len == 500
    check hardChunks[1].len == 500
    check hardChunks[2].len == 200

  test "parseTelegramUpdate valida e rejeita payloads malformados com segurança":
    check not parseTelegramUpdate(nil).valid
    check not parseTelegramUpdate(%*{"update_id": 1}).valid
    check not parseTelegramUpdate(%*{"update_id": 2, "message": {"chat": {"id": 0}, "text": "ola"}}).valid
    check not parseTelegramUpdate(%*{"update_id": 3, "message": {"chat": {"id": 123}, "text": "   "}}).valid

    let validNode = %*{
      "update_id": 42,
      "message": {
        "chat": {"id": 1129361331},
        "from": {"first_name": "Kbell"},
        "text": "  /status  "
      }
    }
    let parsed = parseTelegramUpdate(validNode)
    check parsed.valid
    check parsed.updateId == 42
    check parsed.chatId == "1129361331"
    check parsed.fromUser == "Kbell"
    check parsed.text == "/status"

  test "resetClient recria HttpClient limpo e zera contador de polls":
    let bot = newTelegramBot("fake:token", "12345")
    bot.pollsSinceRefresh = 49
    bot.resetClient()
    check bot.client != nil
    check bot.pollsSinceRefresh == 0
    bot.client.close()

  test "splitTelegramMessage preserva fronteiras UTF-8 em linhas longas":
    let emojiLine = repeat("⚡", 40) # 120 bytes (3 bytes cada)
    let chunks = splitTelegramMessage(emojiLine, 64)
    check chunks.len >= 2
    var reassembled = ""
    for c in chunks:
      check c.len <= 64
      check c.len mod 3 == 0
      reassembled.add(c)
    check reassembled == emojiLine

  test "interruptibleSleepMs interrompe imediatamente quando shutdown e solicitado":
    requestTelegramShutdown()
    defer: resetTelegramShutdown()
    let t0 = getMonoTime()
    interruptibleSleepMs(30_000)
    check inMilliseconds(getMonoTime() - t0) < 500
