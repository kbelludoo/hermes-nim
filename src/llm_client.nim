import std/[httpclient, json, strutils, os, uri]
import types
import tools/opencode

type
  Transport* = proc(client: HttpClient, url: string, verb: HttpMethod,
                    payload: string): tuple[code: HttpCode, body: string]
  LLMClient* = ref object
    config*: AgentConfig
    httpClient*: HttpClient

const localAttempts* = 1

proc sendRequest(client: HttpClient, url: string, verb: HttpMethod,
                 payload: string): tuple[code: HttpCode, body: string] =
  let response = client.request(url, httpMethod = verb, body = payload)
  result = (response.code, response.body)

func isLocalHttp(url: string): bool =
  let target = parseUri(url)
  target.scheme == "http" and target.hostname == "127.0.0.1"

proc newLLMClient*(config: AgentConfig): LLMClient =
  new(result)
  result.config = config
  if isLocalHttp(config.baseUrl):
    result.httpClient = newHttpClient(timeout = 30_000, maxRedirects = 0)
  else:
    result.httpClient = newHttpClient(timeout = 120_000)

proc createChatCompletion*(client: LLMClient, messages: seq[Message], tools: seq[JsonNode] = @[],
                           transport: Transport = sendRequest): LLMResponse =
  # OpenCode Headless Execution Seam
  if client.config.baseUrl == "opencode":
    let prompt = formatConversationForPrompt(messages, tools)
    let rawOutput = queryOpenCode(client.config.model, prompt)

    var res = LLMResponse()
    res.promptTokens = max(1, prompt.len div 4)
    res.completionTokens = max(1, rawOutput.len div 4)
    res.totalTokens = res.promptTokens + res.completionTokens
    res.finishReason = "stop"

    if rawOutput.startsWith("OpenCode Error (") or rawOutput.startsWith("Error:"):
      res.content = rawOutput
      return res

    let (cleanText, toolCalls) = extractToolCallFromText(rawOutput)
    res.content = cleanText
    res.toolCalls = toolCalls
    return res

  var endpoint = client.config.baseUrl.strip()
  if endpoint.endsWith("/"):
    endpoint = endpoint[0 .. ^2]
  if not endpoint.endsWith("/chat/completions"):
    endpoint &= "/chat/completions"

  var reqBody = newJObject()
  reqBody["model"] = %client.config.model
  reqBody["temperature"] = %client.config.temperature
  reqBody["max_tokens"] = %client.config.maxTokens

  var msgsArr = newJArray()
  for m in messages:
    msgsArr.add(m.toJson())
  reqBody["messages"] = msgsArr

  if tools.len > 0:
    var toolsArr = newJArray()
    for t in tools:
      toolsArr.add(t)
    reqBody["tools"] = toolsArr

  let payload = $reqBody

  var headers = newHttpHeaders({
    "Content-Type": "application/json",
    "User-Agent": "Hermes-Agent-Nim/1.0"
  })
  if client.config.apiKey.len > 0 and client.config.apiKey != "ollama":
    headers["Authorization"] = "Bearer " & client.config.apiKey

  # Retry loop with exponential backoff for rate limits or transient errors
  let local = isLocalHttp(endpoint)
  var retries = if local: localAttempts - 1 else: 3
  var delayMs = 1000
  var rawResponse = ""
  var statusCode = Http200

  while retries >= 0:
    try:
      client.httpClient.headers = headers
      let resp = transport(client.httpClient, endpoint, HttpPost, payload)
      statusCode = resp.code
      rawResponse = resp.body

      if resp.code == Http200:
        break
      elif resp.code == Http429 or resp.code.int >= 500:
        if retries == 0:
          raise newException(IOError, "API returned status " & $resp.code & ": " & rawResponse)
        sleep(delayMs)
        delayMs *= 2
        dec(retries)
      else:
        raise newException(IOError, "API error (" & $resp.code & "): " & rawResponse)
    except CatchableError as e:
      if retries == 0:
        if local:
          let target = parseUri(endpoint)
          let address = "http://127.0.0.1" & (if target.port.len > 0: ":" & target.port else: "")
          let reason = if statusCode != Http200: $statusCode else: "connection failed"
          raise newException(IOError, "POST " & address & target.path & " failed (" &
            reason & ", " & $localAttempts & " attempt)")
        raise e
      sleep(delayMs)
      delayMs *= 2
      dec(retries)

  # Parse response JSON
  let root = parseJson(rawResponse)
  
  if root.hasKey("error"):
    let errNode = root["error"]
    let msg = if errNode.hasKey("message"): errNode["message"].getStr() else: $errNode
    raise newException(IOError, "LLM API Error: " & msg)

  var res = LLMResponse()
  
  if root.hasKey("usage"):
    let u = root["usage"]
    res.promptTokens = u.getOrDefault("prompt_tokens").getInt(0)
    res.completionTokens = u.getOrDefault("completion_tokens").getInt(0)
    res.totalTokens = u.getOrDefault("total_tokens").getInt(0)

  if root.hasKey("choices") and root["choices"].len > 0:
    let choice = root["choices"][0]
    res.finishReason = choice.getOrDefault("finish_reason").getStr("stop")
    
    if choice.hasKey("message"):
      let msgObj = choice["message"]
      if msgObj.hasKey("content") and msgObj["content"].kind == JString:
        res.content = msgObj["content"].getStr()
      if res.content.len == 0 and msgObj.hasKey("reasoning_content") and msgObj["reasoning_content"].kind == JString:
        res.content = msgObj["reasoning_content"].getStr()
      
      if msgObj.hasKey("tool_calls") and msgObj["tool_calls"].kind == JArray:
        for tc in msgObj["tool_calls"]:
          var call = ToolCall()
          call.id = tc.getOrDefault("id").getStr("")
          if tc.hasKey("function"):
            let fn = tc["function"]
            call.functionName = fn.getOrDefault("name").getStr("")
            if fn.hasKey("arguments"):
              if fn["arguments"].kind == JString:
                call.arguments = fn["arguments"].getStr()
              else:
                call.arguments = $fn["arguments"]
          res.toolCalls.add(call)

  return res
