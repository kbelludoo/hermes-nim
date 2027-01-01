## Mini IA especialista somente do Hermes: nao conversa (quem
## conversa e o agente), so ajusta parametros internos do Hermes
## -- teto de poda de contexto e quantas mensagens manter -- a
## partir de memoria, tamanho do contexto, turnos, erros de
## ferramenta e latencia do modelo. Sempre Nim, sem ferramenta
## Python. Pesos ternarios -1/0/+1 (1,58 bit), 5 por byte.
import std/math
when not defined(js):
  import std/[os, strutils, times, json]
  when compileOption("threads"):
    import std/locks
    var observationLock: Lock
    initLock(observationLock)

const Entradas = 5
const Saidas = 2

type
  MedidasHermes* = object
    memoriaMb*: float
    contextoChars*: int
    turnos*: int
    errosFerramenta*: int
    latenciaModeloMs*: int
  AjusteHermes* = object
    podaMaxChars*: int       ## 20_000..100_000 (clamp)
    manterMensagens*: int    ## 6..20 (clamp)
  MiniIaHermes* = object
    pesos*: array[Saidas, array[Entradas, int]]
    logPath*: string  ## "" = sem log; carregar* usa mini_ia.log

proc novaMiniIaHermes*(): MiniIaHermes =
  ## Linha 0 = poda, linha 1 = mensagens a manter.
  ## Colunas: memoria, contexto, turnos, erros, latencia.
  result.pesos = [[-1, -1, -1, 0, 1],
                  [-1, -1, 1, -1, 0]]

proc normalizar(m: MedidasHermes): array[Entradas, float] =
  result[0] = clamp(m.memoriaMb / 50.0, 0.0, 1.0)
  result[1] = clamp(m.contextoChars.float / 100_000.0, 0.0, 1.0)
  result[2] = clamp(m.turnos.float / 30.0, 0.0, 1.0)
  result[3] = clamp(m.errosFerramenta.float / 5.0, 0.0, 1.0)
  result[4] = clamp(m.latenciaModeloMs.float / 10_000.0, 0.0, 1.0)

proc pontuar(ia: MiniIaHermes, saida: int,
             x: array[Entradas, float]): float =
  for i in 0 ..< Entradas:
    case ia.pesos[saida][i]
    of 1: result += x[i]
    of -1: result -= x[i]
    else: discard

proc ajustar*(ia: MiniIaHermes, m: MedidasHermes): AjusteHermes =
  let x = normalizar(m)
  result.podaMaxChars = clamp(
    100_000 + int(round(pontuar(ia, 0, x) * 30_000.0)),
    20_000, 100_000)
  result.manterMensagens = clamp(
    10 + int(round(pontuar(ia, 1, x) * 4.0)), 6, 20)

proc registrarLog*(ia: MiniIaHermes, m: MedidasHermes, saida: int, funcionou: bool)

proc aprender*(ia: var MiniIaHermes, m: MedidasHermes, saida: int,
               funcionou: bool) =
  if saida < 0 or saida >= Saidas: return
  let x = normalizar(m)
  let passo = if funcionou: 1 else: -1
  for i in 0 ..< Entradas:
    if x[i] >= 0.5:
      ia.pesos[saida][i] = clamp(ia.pesos[saida][i] + passo, -1, 1)
  ia.registrarLog(m, saida, funcionou)

proc empacotarTernario*(pesos: openArray[int]): seq[byte] =
  var i = 0
  while i < pesos.len:
    var valor = 0
    var potencia = 1
    for j in 0 ..< 5:
      if i + j < pesos.len:
        valor += (clamp(pesos[i + j], -1, 1) + 1) * potencia
      potencia *= 3
    result.add(byte(valor))
    i += 5

proc desempacotarTernario*(bytes: openArray[byte],
                           quantidade: int): seq[int] =
  for b in bytes:
    var valor = int(b)
    for _ in 0 ..< 5:
      if result.len >= quantidade: return
      result.add(valor mod 3 - 1)
      valor = valor div 3

proc pesosEmpacotados*(ia: MiniIaHermes): seq[byte] =
  var todos: seq[int]
  for s in 0 ..< Saidas:
    for i in 0 ..< Entradas: todos.add(ia.pesos[s][i])
  empacotarTernario(todos)

## --- Log persistente ---
## Ao aprender, anexa uma linha legivel em mini_ia.log (caminho
## em logPath) para IA ou programador ler depois; ao carregar,
## retoma os pesos da ultima linha valida, entao reiniciar nao
## perde o que ela coletou. Formato da linha:
## ts=<epoch> entradas=<csv normalizado> ajuste=<saida>
## resultado=bom|ruim pesos=<hex ternario empacotado>
## Sem segredo: so medidas normalizadas do proprio programa.
const LogPadrao* = "mini_ia.log"

when defined(js):
  proc registrarLog*(ia: MiniIaHermes, m: MedidasHermes, saida: int,
                     funcionou: bool) = discard
  proc carregarMiniIaHermes*(logPath = LogPadrao): MiniIaHermes =
    novaMiniIaHermes()
else:
  proc pesosHex(ia: MiniIaHermes): string =
    for b in ia.pesosEmpacotados():
      result.add(toHex(int(b), 2).toLowerAscii())

  proc registrarLog*(ia: MiniIaHermes, m: MedidasHermes, saida: int,
                     funcionou: bool) =
    if ia.logPath.len == 0: return
    var csv: seq[string]
    for v in normalizar(m):
      csv.add(formatFloat(v, ffDecimal, 3))
    let linha = "ts=" & $int(epochTime()) &
      " entradas=" & csv.join(",") &
      " ajuste=" & $saida &
      " resultado=" & (if funcionou: "bom" else: "ruim") &
      " pesos=" & ia.pesosHex() & "\n"
    try:
      let f = open(ia.logPath, fmAppend)
      f.write(linha)
      f.close()
    except CatchableError:
      discard  # log nunca derruba o programa

  proc carregarMiniIaHermes*(logPath = LogPadrao): MiniIaHermes =
    ## Ausente ou corrompido = pesos iniciais, sem crash.
    result = novaMiniIaHermes()
    result.logPath = logPath
    if not fileExists(logPath): return
    try:
      for linha in lines(logPath):
        let i = linha.rfind(" pesos=")
        if i < 0: continue
        let hex = linha[i + 7 .. ^1].strip()
        if hex.len != ((Saidas * Entradas + 4) div 5) * 2: continue
        var bytes: seq[byte]
        var ok = true
        for j in countup(0, hex.len - 2, 2):
          try:
            bytes.add(byte(parseHexInt(hex[j .. j + 1])))
          except ValueError:
            ok = false
            break
        if not ok: continue
        let pesos = desempacotarTernario(bytes, Saidas * Entradas)
        if pesos.len != Saidas * Entradas: continue
        var k = 0
        for s in 0 ..< Saidas:
          for e in 0 ..< Entradas:
            result.pesos[s][e] = pesos[k]
            inc k
    except CatchableError:
      discard


when not defined(js):
  proc registrarObservacaoHermes*(home: string, m: MedidasHermes,
      pressure: bool, cap, charsAfter: int, latencyMs: int64,
      llmReturned: bool) =
    ## The request returning does not measure answer quality or a causal
    ## benefit from pruning. No reward is assigned, even when bytes fell.
    if home.len == 0: return
    let reduced = pressure and charsAfter < m.contextoChars
    let event = %*{
      "schema": 1, "project": "hermes-nim", "event": "model_observation",
      "ts": epochTime(), "turn": m.turnos,
      "memory_mb": (if m.memoriaMb > 0: %m.memoriaMb else: newJNull()),
      "chars_before": m.contextoChars, "chars_after": charsAfter,
      "pressure": pressure, "suggested_cap": (if pressure: %cap else: newJNull()),
      "pruning_applied": reduced, "action_applied": reduced,
      "latency_ms": latencyMs.float, "llm_returned": llmReturned,
      "reward": newJNull()
    }
    let line = $event & "\n"
    const MaxLogBytes = 16 * 1024 * 1024
    when compileOption("threads"):
      acquire(observationLock)
      defer: release(observationLock)
    try:
      createDir(home)
      let path = home / "mini_ia.observations.jsonl"
      if symlinkExists(path) or dirExists(path): return
      let size = if fileExists(path): getFileSize(path) else: 0
      if size > MaxLogBytes - line.len: return
      var f: File
      if open(f, path, fmAppend):
        defer: f.close()
        f.write(line)
    except IOError, OSError:
      discard
