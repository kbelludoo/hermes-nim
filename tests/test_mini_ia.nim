import std/[unittest, os, strutils]
import ../src/mini_ia

suite "mini IA Hermes":
  test "empacotamento ternario sem erro":
    let bytes = novaMiniIaHermes().pesosEmpacotados()
    check bytes.len == 2
    check desempacotarTernario(bytes, 10) ==
      @[-1, -1, -1, 0, 1, -1, -1, 1, -1, 0]
  test "sem dados mantem padrao atual":
    let a = novaMiniIaHermes().ajustar(MedidasHermes())
    check a.podaMaxChars == 100_000
    check a.manterMensagens == 10
  test "memoria alta poda mais, dentro do limite":
    let a = novaMiniIaHermes().ajustar(MedidasHermes(
      memoriaMb: 60.0, contextoChars: 100_000, turnos: 30))
    check a.podaMaxChars >= 20_000
    check a.podaMaxChars < 100_000
    check a.manterMensagens >= 6
  test "aprendizado muda a saida":
    var ia = novaMiniIaHermes()
    let m = MedidasHermes(memoriaMb: 45.0, contextoChars: 80_000)
    let antes = ia.ajustar(m).podaMaxChars
    ia.aprender(m, saida = 0, funcionou = true)
    ia.aprender(m, saida = 0, funcionou = true)
    check ia.ajustar(m).podaMaxChars != antes
  test "log persistente: aprender grava e carregar retoma":
    let log = getTempDir() / "mini_ia_log_test_hermes-nim.log"
    removeFile(log)
    var ia = carregarMiniIaHermes(log)  # ausente = iniciais, sem crash
    check ia.pesos == novaMiniIaHermes().pesos
    let m = MedidasHermes(memoriaMb: 50.0, contextoChars: 100_000, turnos: 30)
    ia.aprender(m, saida = 0, funcionou = true)
    ia.aprender(m, saida = 0, funcionou = true)
    let conteudo = readFile(log)
    check conteudo.contains("ts=")
    check conteudo.contains("entradas=")
    check conteudo.contains("ajuste=0")
    check conteudo.contains("resultado=bom")
    check conteudo.contains("pesos=")
    let retomada = carregarMiniIaHermes(log)
    check retomada.pesos == ia.pesos
    check retomada.ajustar(m).podaMaxChars == ia.ajustar(m).podaMaxChars
    writeFile(log, conteudo & "linha corrompida pesos=zz\n")
    check carregarMiniIaHermes(log).pesos == ia.pesos
    removeFile(log)
  test "API explicita de treino persiste resultado informado":
    let log = getTempDir() / "mini_ia_loop_hermes.log"
    removeFile(log)
    var ia = carregarMiniIaHermes(log)
    let m = MedidasHermes(memoriaMb: 50.0, contextoChars: 100_000, turnos: 30)
    discard ia.ajustar(m)  # exercita a API, nao o loop real
    ia.aprender(m, saida = 0, funcionou = true)  # rotulo fornecido pelo teste
    let conteudo = readFile(log)
    check conteudo.contains("ajuste=0")
    check conteudo.contains("resultado=bom")
    check carregarMiniIaHermes(log).pesos == ia.pesos
    removeFile(log)
