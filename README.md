# Hermes Agent — Ultra-Lean Native Edition (Nim + MBVM-DB + AI-Rust-Browser + OpenCode AI)

Reescrita completa e de alta performance do **Hermes Agent em Nim**, com integração nativa ao **MBVM-DB** (motor de grafo de código e slicing inteligente com -93% de tokens), ao **AI-Rust-Browser** (navegador headless MCP) e suporte direto às **IAs Headless do OpenCode CLI** (Google Gemini 2.5 Flash, DeepSeek Flash Free, GLM, etc. sem precisar abrir interface gráfica).

Projetado especificamente para operar com consumo de memória ultra-baixo: **estritamente abaixo do limite de 50 MB de RAM** (típico: **~5.8 MB a 12.3 MB**).

---

## 🏛️ Destaques da Arquitetura

1. **IAs do OpenCode Headless Sem Abrir Aplicativo**:
   - Conexão direta às IAs autenticadas do OpenCode CLI (`google/gemini-2.5-flash`, `opencode/deepseek-v4.1-flash-free`, `opencode/glm-5.3-flash-free`) via subprocesso transiente e stream JSON.
   - **Zero chave de API necessária**: utiliza as contas conectadas no OpenCode ou modelos gratuitos instantaneamente.
   - Ao terminar a resposta, o processo encerra imediatamente e a memória RAM do Hermes permanece em **~5.8 MB**.
2. **MBVM-DB no lugar de bancos genéricos**:
   - Ao invés de carregar dezenas de milhares de tokens de arquivos brutos, o agente usa o **MBVM-DB** (`mbvm-db.exe`) para extrair fatias subgrafo exatas em torno de símbolos (`mbvm_slice`, `mbvm_slice_budget`).
   - Redução de contexto de **mais de 90% dos tokens**, permitindo que modelos trabalhem mais rápido e com muito mais precisão.
3. **AI-Rust-Browser Integrado via MCP**:
   - Automação web real sem o consumo de 1 GB do Google Chrome. O motor em Rust opera em **~6.5 MiB de RAM**.
4. **Persistência de Sessões (`--resume`)**:
   - Salva todo o histórico de mensagens e ferramentas por sessão (`~/.hermes/sessions/`). Permite retomar conversas anteriores (`hermes --resume last` ou `hermes --resume <id>`).
5. **Sistema de Habilidades (Skills / `SKILL.md`)**:
   - Escaneia e injeta automaticamente instruções de habilidades especializadas (`skills_list`, `skill_view`).
6. **Agendador de Tarefas em Segundo Plano (Cron Jobs)**:
   - Permite agendar tarefas periódicas em minutos/horas (`cron_add`, `cron_list`, `cron_remove`).
7. **Modo de Segurança e Aprovação Humana (YOLO mode)**:
   - Pausa e solicita confirmação antes de rodar comandos destrutivos no terminal (`rm -rf`, `del /f`, `git reset --hard`), a menos que a flag `--yolo` esteja ativa.
8. **Subagentes / Delegação de Tarefas**:
   - Ferramenta `delegate_task` que executa subtarefas em um agente isolado em background, retornando apenas o relatório final sem poluir a conversa principal.
9. **Gateway do Telegram 24/7**:
   - Bot pessoal para conversar de qualquer lugar pelo celular com streaming de ferramentas ao vivo.

---

## 📊 Medições Reais de Memória (Benchmarks no Windows x64)

| Componente / Modo | Limite Requisitado | Memória Real Medida |
| :--- | :---: | :---: |
| **Hermes Nim Core (32 Ferramentas Ativas)** | < 50.0 MB | **5.82 MB** |
| **Execução com NVIDIA Build (Llama 3.2 90B)** | < 50.0 MB | **5.85 MB** |
| **Execução com OpenCode AI (Gemini 2.5 Flash)** | < 50.0 MB | **5.82 MB** |
| **AI-Rust-Browser MCP (Navegação Headless)** | < 50.0 MB | **~6.50 MiB** |
| **Pilha Completa (Hermes + Browser + MBVM Graph)** | < 50.0 MB | **~12.34 MB** |
| **Original Python + Chrome + Heavy SQLite** | < 50.0 MB | **650+ MB** |

---

## 🛠️ As 32 Ferramentas Integradas

### 1. Marketplace Comunitário de Habilidades (GitOps descentralizado estilo Obsidian):
- **`skill_search`**: O agente pesquisa habilidades comunitárias em catálogo descentralizado no GitHub.
- **`skill_install`**: O agente baixa e instala uma habilidade comunitária (`SKILL.md`) autonomamente.
- **`skills_list`**: Lista todas as habilidades locais carregadas no ambiente.
- **`skill_view`**: Inspeciona e lê instruções de um `SKILL.md` específico.

### 2. Ferramentas de IA OpenCode Headless:
- **`opencode_query`**: Consulta qualquer modelo do OpenCode (Google Gemini, DeepSeek Flash, GLM, etc.) diretamente sem precisar abrir o app gráfico.
- **`opencode_models`**: Lista em tempo real todos os modelos de IA disponíveis na máquina.

### 3. Ferramentas do NVIDIA Build / NIM API (80+ Modelos Enterprise):
- **`nvidia_query`**: Consulta direta a modelos massivos de IA corporativa na nuvem NVIDIA (Llama 3.2 90B Vision, Nemotron-3 Reasoning, Gemma 3 12B, Mixtral 8x22B, etc.).
- **`nvidia_models`**: Lista em tempo real os mais de 80 modelos de inferência rápida disponíveis na sua chave NVIDIA.

### 4. Ferramentas do MBVM-DB (Grafo de Código & Slicing Nativo Nim):
- **`mbvm_slice`**: Extrai subgrafo inteligente em torno de um símbolo (função, struct, interface) com -93% de tokens.
- **`mbvm_slice_budget`**: Extrai fatia de código com teto estrito de tokens e penalização de ruído.
- **`mbvm_inspect`**: Inspeciona arquivos, símbolos e status do arquivo binário `.mbvmdb`.
- **`mbvm_build`**: Indexa um diretório ou repositório inteiro em formato `.mbvmdb`.

### 5. Ferramentas do AI-Rust-Browser (Navegação Web):
- **`browser_navigate`**: Abre qualquer URL com renderização semântica.
- **`browser_snapshot`**: Captura a página em Markdown otimizado com marcadores `#ref:N`.
- **`browser_click`**: Clica em botões e links pelo identificador de referência.
- **`browser_type`**: Digita textos em campos de formulário e inputs.
- **`browser_search`**: Busca rápida na web pelo motor do Rust Browser.

### 6. Ferramentas Nativas do Sistema:
- **`terminal`**: Executa comandos shell no sistema (com proteção de aprovação/segurança).
- **`read_file`**: Lê arquivos com suporte a paginação de linhas.
- **`write_file`**: Cria ou sobrescreve arquivos.
- **`edit_file`**: Substituição atômica de strings (patching de código).
- **`list_directory`**: Lista arquivos, diretórios e tamanhos.
- **`search_files`**: Busca recursiva por nome ou conteúdo textual.
- **`fetch_url`**: Download simples de páginas web com extração de texto.
- **`memory_save`**: Salva informações de longo prazo em memória persistente.
- **`memory_recall`**: Recupera dados da memória de longo prazo.

### 7. Agendamento em Segundo Plano e Subagentes:
- **`cron_add`**: Agenda uma instrução periódica em segundo plano.
- **`cron_list`**: Lista tarefas cron ativas.
- **`cron_remove`**: Remove uma tarefa cron agendada.
- **`delegate_task`**: Dispara um subagente isolado para tarefas complexas.
- **`execute_python`**: **Desligado por padrão** (diretriz do usuário: sempre Nim e ferramentas nativas). Só é registrado com a exceção explicitamente aprovada `--allow-python`, para impossibilidade provada em Nim; sem a flag, a ferramenta nem aparece para o modelo, chamada direta é recusada, Python pelo terminal é bloqueado e `--eval-py` exige a mesma flag.

---

## 🚀 Como Usar

### Roteador local 9router-nim

Com o roteador em execução, use `.\bin\hermes.exe --router -p "oi"`.
O Hermes envia um POST para `http://127.0.0.1:20128/v1/chat/completions`
com o modelo `free`, sem chave e sem depender do OpenCode.
Use `--url` e `--model` para substituir os padrões. Qualquer uma dessas
opções desativa a detecção automática do OpenCode.

### 1. Usar com as IAs do OpenCode (Sem chaves de API):
```cmd
:: Listar todos os modelos do OpenCode disponíveis no seu PC
.\bin\hermes.exe --list-opencode-models

:: Executar com Google Gemini 2.5 Flash (usando sua conta Google conectada)
.\bin\hermes.exe --opencode -p "Explique a diferenca entre structs e classes"

:: Executar com DeepSeek V4.1 Flash Gratuito
.\bin\hermes.exe --opencode-model opencode/deepseek-v4.1-flash-free -p "Qual a capital do Japao?"

:: Iniciar REPL interativo com OpenCode
.\bin\hermes.exe --opencode
```

### 2. Usar com o NVIDIA Build / NIM API (80+ Modelos Enterprise):
```cmd
:: Listar mais de 80 modelos disponíveis (Llama 3.2 90B, Nemotron-3 Reasoning, Gemma 3, etc.)
.\bin\hermes.exe --list-nvidia-models

:: Executar com o modelo padrao NVIDIA (Meta Llama 3.2 90B Vision Instruct)
.\bin\hermes.exe --nvidia -p "Analise as vantagens de performance de Nim frente a Go"

:: Executar com modelo de raciocinio profundo da NVIDIA
.\bin\hermes.exe --nvidia-model nvidia/nemotron-3-nano-omni-30b-a3b-reasoning -p "Resolva este problema de logica passo a passo"

:: Iniciar REPL interativo conectado a nuvem NVIDIA
.\bin\hermes.exe --nvidia
```

### 3. Catálogo Descentralizado de Habilidades (GitOps estilo Obsidian):
```cmd
:: Listar habilidades da comunidade disponíveis no catálogo GitHub
.\bin\hermes.exe --list-community-skills

:: Pesquisar habilidades por palavra-chave (ex: docker, git, python)
.\bin\hermes.exe --search-skills docker

:: Instalar uma habilidade comunitária diretamente para ~/.hermes/skills/
.\bin\hermes.exe --install-skill docker-compose

:: Desinstalar habilidade
.\bin\hermes.exe --uninstall-skill docker-compose
```

### 4. Modo Interativo (REPL):
```cmd
.\bin\hermes.exe
```

Comandos Slash disponíveis no terminal:
- `/nvidia` — Lista modelos da NVIDIA Build NIM ou alterna para modelo (`/nvidia meta/llama-3.2-90b-vision-instruct`).
- `/opencode` — Lista modelos ou alterna para IA do OpenCode (`/opencode google/gemini-2.5-flash`).
- `/skills` — Lista habilidades instaladas locais.
- `/skills catalog` — Explora o catálogo de habilidades da comunidade.
- `/skills search <termo>` — Pesquisa habilidades no repositório descentralizado.
- `/skills install <id>` — Instala e recarrega uma nova habilidade sem reiniciar o agente.
- `/stats` — Medição de RAM (<50MB) e consumo de tokens.
- `/sessions` — Lista sessões anteriores salvas.
- `/cron` — Exibe tarefas recorrentes ativas.
- `/mbvm` — Inspeciona o status do MBVM-DB e grafo em memória.
- `/yolo` — Alterna o modo de segurança de comandos.
- `/tools` — Lista todas as 32 ferramentas registradas.
- `/model <nome>` — Troca de modelo de IA.
- `/clear` — Limpa o contexto da conversa.

### 5. Retomar Conversa Anterior (`--resume`):
```cmd
.\bin\hermes.exe --resume last
```

### 6. Listar Sessões Salvas:
```cmd
.\bin\hermes.exe --list-sessions
```

### 7. Modo Telegram Gateway (24/7):
```cmd
.\bin\hermes.exe --telegram
```

### 8. Modo YOLO (Sem pedir confirmação para comandos):
```cmd
.\bin\hermes.exe --yolo
```

## Fatia 2 — Sessões e busca local

Use `hermes --search-sessions "termo"` para ver até 20 sessões, da mais recente
à mais antiga, com ID, data e trecho de até 80 caracteres. O Hermes mantém os
JSONs em `sessions/` e importa sessões antigas para `state.db` na pasta do
Hermes. A busca usa FTS5 quando disponível e LIKE nos demais casos.
Sem SQLite, gravação, leitura e busca continuam pelo JSON.

## Mini IA especialista (1,58 bit)

`src/mini_ia.nim` é uma mini IA que entende somente do Hermes: não conversa e usa só Nim. A partir de memória, tamanho do contexto, turnos, erros de ferramenta e latência do modelo, ela ajusta o teto de poda de contexto (limite 20.000–100.000 caracteres; na poda por memória alta, 20.000–60.000) e quantas mensagens manter (limite 6–20). Pesos ternários -1/0/+1 empacotados 5 por byte; sem dados, mantém o padrão atual (100.000 / 10).

**Coleta automática no loop:** cada chamada ao modelo registra um evento JSONL
schema 1 em `<hermesHome>/mini_ia.observations.jsonl`, mesmo sem pressão de memória.
São registrados apenas RSS (nulo se indisponível), turno, caracteres antes/depois
da possível poda no loop, limite sugerido (nulo sem pressão), redução efetiva,
latência e se a chamada retornou ou lançou erro. Não inclui texto, URLs,
modelo, sessão, ferramentas ou credenciais. O log é local, limitado a 16 MiB,
sem apagar histórico; falhas de log não impedem o agente de funcionar.
A escrita é serializada dentro do processo; múltiplos processos independentes
devem usar diretórios distintos. A poda inicial normal continua igual.

A resposta do modelo não prova qualidade nem benefício causal da poda:
`reward=null` sempre. O loop usa pesos padrão em vez dos pesos antigos
treinados com esse sinal ambíguo. O antigo `mini_ia.log` permanece intacto;
a API explícita de aprendizagem continua disponível para experimentos com
resultado validado. O ajuste de mensagens é apenas sugerido pela mini IA,
não aplicado no loop atual.


