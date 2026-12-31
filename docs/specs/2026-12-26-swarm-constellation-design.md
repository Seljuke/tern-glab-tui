# Design: Swarm Constelação (omp Work)

**Data:** 2026-12-26  
**Status:** design — sem implementação de produto neste documento  
**Escopo:** modo de execução Swarm no plugin Tern GitLab (`tern-glab-tui`), com extensão omp e painel de constelação  
**Versões mínimas testadas nos spikes:** omp **19.8.14**, Tern **1.0.4**. Abaixo disso: o plugin deve recusar o modo Swarm com mensagem clara (API em falta), nunca um meio-swarm silencioso.

---

## Por quê

O usuário escolhe Swarm no Work (issue ou MR), vê o loading familiar e, na **mesma aba nova**, o agente omp à esquerda e uma **constelação** à direita: estrelas (agentes) e linhas (dependências) que acendem conforme o trabalho avança.  
O grafo **comanda** a execução — só nasce quem o plano permite e só fica “pronto” quem passou nos checks — em vez de só ilustrar o que o lead já fez.  
Hoje o modo só injeta a palavra `workflowz` no prompt; não há plano obrigatório, nem gate, nem painel.  
Este design fecha o circuito: extensão no omp + arquivo de estado + constelação SVG ao vivo.

---

## 1. Objetivos e não-objetivos

### Objetivos

- Swarm como fluxo multiagente real (DAG + gate + saída estruturada), não só palavra-chave.
- Sempre **nova aba** (loading incluso); depois: agente à esquerda com foco, constelação à direita (~40%).
- Constelação viva e legível (sólido aceso = done, pontilhado = esperando, etc.); motion para quando nada roda.
- Manter invariantes de segurança do `AGENTS.md` (prompt só com host/iid validados; sem tokens nem texto livre do GitLab no prompt ou no estado do swarm).

### Não-objetivos

- Reabrir o painel de constelação depois de fechado.
- Swarm para agentes que não sejam omp Work (issue/MR).
- Refazer a animação de loading ASCII **dentro** do SVG da constelação.
- Triagem jevify de arquivos de MR antes da review.
- Substituir o skill `gitlab-panel` ou o bloco de loading atual.

### O que contaria como falha mesmo “funcionando”

- Estrelas `done` sem evidência aceitável (yield mentiroso ou arquivos inventados).
- Dependente rodando antes do predecessor estar `done`.
- Texto GitLab (título, descrição, labels) no prompt, no arquivo de estado ou em logs.
- Swarm a silenciar APIs em falta e a “meio-funcionar”.
- Esgotar a quota do usuário com retries infinitos.
- Constelação que só muda entre passos congelados (rejeitada pelo usuário).
- Animação que **parece congelada** ou que **salta poucos frames por segundo** na janela real do usuário (motion deve ser suave e informativa, ou parar de propósito quando idle).

---

## 2. Como funciona hoje

| Peça | Comportamento atual |
|------|---------------------|
| Picker | Work omp: modo (`default` / `vibe` / `orchestrate` / `ultrathink` / `swarm`) e depois modelo. |
| Loading | Respeita `agent_placement` (nova aba ou split). Preparação no host; constelação ASCII no bloco de loading. |
| Take | Janela pede o take ao host → prompt montado → agente sobe com o prompt. Modelo não default reescreve a linha omp com `--model`. |
| Prompt Swarm | Só a linha **`workflowz`**. Skills, notes e URL validada — **sem** extensão, **sem** DAG, **sem** painel extra. |
| Escopo | Só omp Work issue/MR. |

**Conclusão:** Swarm hoje é **instrução ao agente**. Não há plugin de swarm nem gate real. Por isso o trabalho fica **dentro do próprio plugin** + extensão omp.

---

## 3. Abordagens consideradas

| Abordagem | Prós | Contras | Decisão |
|-----------|------|---------|---------|
| **A. Extensão omp + estado em arquivo + painel nativo** | Gate no lead; `task` real; resultados estruturados; um omp | Precisa de APIs omp; host define paths | **Escolhida** |
| **B. Prompt pede um arquivo de plano, sem enforcement** | Zero extensão | O lead pode ignorar; sem gate; estrelas não confiáveis. **Não** é o status quo: o modo atual **não pede plano nenhum** — só `workflowz`. | Rejeitada |
| **C. Plugin lança um omp por agente** | Controle total do layout | Sem grafo compartilhado natural; custo e UX piores | Rejeitada |

A extensão ganhou porque os spikes provaram gate, yield estruturado, handoff e judge **dentro** de um único lead omp.

---

## 4. Lançamento (plugin)

### Tab e layout

- Swarm **sempre** abre em **nova aba**, incluindo o loading — **independente** de `agent_placement`. O tab GitLab fica como estava.
- Depois do loading: **agente à esquerda com foco**, **constelação à direita (~40%)**, mesmo tab.
- Se o painel de constelação falhar ao abrir: o agente **roda na mesma**; toast explica a falha.

### Comando omp

- Só omp Work (issue/MR), como hoje.
- A linha de comando ganha:
  - `--extension <tern.plugin.dir>/omp/swarm/index.ts` (artefato **dentro** do mesmo plugin instalado)
  - `--swarm-state <tern.plugin.data>/swarm/<launch-id>.json`
- Paths vêm da **metade host** via **`tern.plugin.dir`** / **`tern.plugin.data`** (sessões remotas rodam no host). Quoting sobrevive a espaços. `--profile` e `--model` continuam. **Extensões do usuário permanecem ligadas** (não forçar `--no-extensions`).
- **Provado** (spike): flag `--swarm-state` com espaços + `--profile` + `--model`; corrida real **sem** `--no-extensions` concluiu DAG de 2 nós.

### Prompt

- Remover a linha `workflowz`.
- Uma linha fixa (EN):

  > `Run this as a swarm: declare the plan with swarm_plan before starting any agent.`

- Nenhum texto GitLab no prompt além do que `AGENTS.md` já permite.

### Distribuição (um plugin, um install)

Swarm **não** é plugin separado nem passo extra no omp: vive em **`tern-glab-tui`** (`omp/swarm/` + bloco constelação no mesmo `plugin.toml`). Instalar/atualizar/remover o GitLab plugin **é** instalar/atualizar/remover Swarm. **Nada** é escrito em `~/.omp` para empacotar a extensão; remover o plugin remove Swarm.

**Fatos de install (sandbox, 2026-12-27):** `tern plugin install` (path local ou checkout git local) **copia a árvore inteira** do pacote para `<config>/plugins/<id>` — não só ficheiros do manifest. Pastas/`*.ts` **não listados** no `plugin.toml` (ex. `omp/swarm/index.ts`, `omp/swarm/logic/x.ts`, `unlisted_dir/`) **chegam**. Update/`--force` **substitui** o diretório do pacote (estado em `plugin-data` permanece). `tern plugin link` **não copia**: escreve `<id>.path` e carrega do diretório fonte. Git remoto (`github.com/…`, `https://…`) = mesma cópia após clone (rede; não exercitado offline). Sem registry oficial.

---

## 5. Execução (extensão omp)

### Plano

- Ferramenta `swarm_plan` com nós `{ id, title, needs, accept }` (`accept`: **1–5** checks sim/não).
- **No máximo 24 nós** **[call: 24 — nosso]**. O plano pode crescer; nós já **started** são imutáveis.

### Gate

- Recusa com razão acionável: sem plano; id não planejado; `needs` não `done`; spawn via eval/workpool/agent.
- Reserva no spawn; `running` só quando o subagente **de fato** arranca; `agentId` cru (`FailN-2`).
- Ids únicos **case-insensitive**.
- **No máximo 3 tries** por nó **[proven no spike atualizado]**: depois o gate pede ao lead parar e explicar o bloqueio, ou planejar um nó substituto (protege quota).

### Resultado estruturado

- Override **só de sessão** de structured task results + schema estrito injetado em cada item `task` (cobre scout/reviewer se o lead os escolher).
- Schema: `outcome`, `summary`, `checks[]`, `files[]` com `{ path, change: "added"|"modified"|"deleted" }`, `handoff`.
- **Provado:** override + yield em evento de progresso e no JSON **irmão** do arquivo de sessão; F-run e handoff HoA→HoB.

### Done

- `done` = `outcome === "done"` **e** cada accept com `passed: true` e evidence não vazia **e** `files[]` consistentes com o disco:
  - `added` / `modified` → arquivo existe  
  - `deleted` → arquivo **não** existe  
- **Não** varrer paths em texto livre do accept (um check “`old.ts` já não existe” não deve exigir o path presente).
- Ler resultado **só** do payload do evento ou do JSON ao lado do arquivo de sessão (path absoluto da sessão + `<agentId>.json`) — **nunca** path relativo solto no repo (**fix no spike:** não ler `Tests.json` no checkout).
- Fim de processo ≠ sucesso: a estrela segue o accept **[proven]**.

### Judge (segunda opinião) **[call: 5 s timeout, limiar 0.5, fail-open — nosso]**

- **Ligado por padrão**; timeout **5 s**; uma pergunta sim/não por accept; score **&lt; 0.5** rejeita com `note`.
- Se indisponível ou atrasado: **vale o veredito determinístico** — judge em falta **nunca** bloqueia o swarm.
- **Não** meter `jevify` no prompt. A notice instalada diz, entre outras coisas:

  > *NEVER hand-scan the bulk or delegate scanning to subagents. Judge classifies; you read only flagged items.*  
  > *Rubric first, data second* / bulk ≥ ~20 itens homogêneos via `judge_batch`.

  Isso **conflita** com um lead de construção. Em vez disso: accept determinístico + judge nativo da extensão sobre a evidence de cada check.  
  **Provado:** backend `stencil/jev-1.16.0`, latência **~290–700 ms**; evidence falsa → score baixo; honesta → ~0.98–0.99.

### Arestas

- Dependentes recebem handoff **limitado** + ponteiros `agent://…` **[provado:** token `SECRET42` do produtor ao consumidor]**.

### API em falta

- Mensagem clara no **painel** e ao **lead**; nunca meio-swarm silencioso. Abaixo de omp 19.8.14 / Tern 1.0.4 (mínimos testados): recusar Swarm de forma explícita até validar de novo.

---

## 6. Arquivo de estado

- Path: `<dados-do-plugin>/swarm/<launch-id>.json`, permissões privadas, write **atômico**, tamanho e taxa limitados.
- Só o que se desenha: `id`, `title`, `needs`, `state`, tempos, `tokens`, `tool`, `agentId`, `tries`, `note`, `checks` passed/total — **sem** results completos.
- Texto do modelo **não confiável**: sanitizar no write e de novo no read.
- Congelar pela **heartbeat** do arquivo: enquanto a sessão omp vive, a extensão renova `updatedAt` a cada **5 s** (`ctx.setInterval`; omp limpa no shutdown). Reader (painel): `ended` **ou** `now − updatedAt > 20 s` ⇒ parado — congela motion, `running`/`checking` viram `stopped` no desenho, header no tempo do **último beat**. Se os beats voltam (ex.: laptop acordou), vivo de novo. Cobre kill, crash, restart do Tern e mensagem perdida **sem** mapear pane e **sem** segundo escritor no arquivo. Shutdown limpo ainda pode gravar `ended=true`.
- Reabrir o Tern: redesenhar a partir do arquivo.
- Limpeza de arquivos velhos **[call: 7 dias — nosso]**.

---

## 7. Painel constelação (SVG ao vivo)

Referência visual (mock aprovado):  
[`docs/specs/2026-12-26-swarm-constellation-mock.png`](./2026-12-26-swarm-constellation-mock.png)

**Técnica decidida** (spike em protótipo local, `run_proof.sh` → PROOF OK):

1. **Header** = nó de **texto UI normal** acima do desenho (`role=sky-hdr` no spike) — **não** entra no SVG de motion.
2. Abaixo: **duas imagens SVG empilhadas**, overlay com regra **no surface do plugin** (ex. `[data-surface='plugin.…'] .sf-col.gap-none > .sf-image:last-child { position:absolute; … }`). Roles sozinhas não bastam.

| Camada | API spike | Conteúdo | Quando reconstrói |
|--------|-----------|----------|-------------------|
| **`art`** | `sky.build_art` | linhas, estrelas, dust, beads, cometas | só quando mudam **estado**, **grafo** ou **tamanho** |
| **`text`** | `sky.build_text` | **só labels** (não o header) | no máx. **1×/s** enquanto algo `running`/`checking`; **não** remonta art |

**Regra dura (com causa):** **nunca** `style=` nem `<style>` **dentro** do markup SVG. O Tern então **rebaixa** a imagem a um **quadro estático** — a stylesheet do plugin **não** alcança classes → sem cores de tema, sem motion. **Só classes** + `plugin/styles.css`.

**Motion / CSS:**

- **`animation-delay` em segundos literais** (ex. `-0.1167s`), **sem `calc()`** (calc quebra/anula regras).
- **24 phase classes** `ph-0`…`ph-23` — continuidade de órbita/pulso **através** de rebuild de art (atraso pré-computado por fase).
- Luz viajante, desenho de linha e cometa: **`pathLength="100"`** + animação de **dash offset** (ex. bead `stroke-dasharray: 5 95`, offset 100→0). **Sem** variáveis CSS por elemento.
- Cores só via **theme tokens** (`var(--ok)`, `var(--accent)`, `var(--t1)`, `var(--bad)`, …) — **sem hex literal** no markup gerado.
- Labels: **knock-out outline** (halo legível sobre linhas); **nomes sempre** até **12** agentes.
- **Luau nunca desenha frames** nem recria SVG em timer de animação.
- **Reduce Motion:** como o resto do Tern (omite/desliga classes de motion).

Referência: protótipo local/plugin — `lib/layout.luau`, `lib/labels.luau`, `lib/sky_svg.luau`, `styles.css`; prova `run_proof.sh`.

### Header (uma linha — texto UI, não SVG)

Formato e cores de estado, por exemplo:

`2/6 done  2 running  04:12`

- **Sem plano ainda:** `Drawing the plan` sobre céu vazio (sem nós falsos).
- **Parado** (`ended` ou heartbeat stale): céu congelado + tempo no header = **último beat**.
- **Error:** a mensagem de erro **no lugar** do grafo (não um grafo inventado).

### Linhas (só dois estilos)

- **Sólida acesa** — dependência já `done`.
- **Pontilhada cinza** — ainda esperando.
- Quando a dependência completa, a linha **desenha-se** até o sólido.
- Nas linhas que alimentam um agente `running`, um **pulso de luz lento** percorre a aresta.

### Segunda linha do label (por estado)

| Estado | Subtítulo |
|--------|-----------|
| **pending** | `waits for N` (N = deps ainda não done) |
| **running** | `0m48 · npm test` (tempo + tool); retry: `try 2 · edit` |
| **checking** | `checking 2/3` |
| **done** | `1m12 · 18k` (duração · tokens) |
| **failed** | motivo curto (`note`) |
| **aborted** | `stopped` |

### Estrelas

| Estado | Aparência |
|--------|-----------|
| **pending** | oca, pequena |
| **running** | ponto + **um** anel fino “respirando” + ponto em órbita |
| **checking** | ponto + anel fino + **arco a fechar** (sem ponto em órbita) |
| **done** | ponto **preenchido**, glow suave, **sem** anel; **um burst** no instante em que completa |
| **failed** | cor de erro (`--bad`), anel **quebrado** |
| **aborted** | apagada / `stopped` |

### Hover e densidade

- **Tern não mostra tooltips de `title` em SVG.** O motivo de falha (e tries) fica na **segunda linha do label** da estrela no painel; o atributo `title` no SVG é só acessibilidade / leitores, não hover do usuário.
- Hover (quando existir no harness): id, título, estado, tries, agentId, note, checks, tokens — não depender disso para a falha.
- **≤ 12** agentes: **sempre** label com nome (knock-out); **> 12**: menos labels fixos (focais + extremos); resto no label/hover se houver.
- Pane estreito/baixo: labels mais curtos; drop de subtítulo antes de dropar o nome; **zero** colisões label×label / label×star nas fixtures medidas (ver §10).
- Temas Tern apenas.

### Guardas automáticas (obrigatórias no E2E / grupo 34)

- Nenhum **ParseError** de stylesheet do plugin.
- SVG **montado live** (`swarm-art` / `.sf-img-svg`), não quadro estático.
- Dois samples de motion **diferem** com **zero** rebuild de art no intervalo.
- Markup gerado: **sem** `style=`, **sem** `<style>`, **sem** cor literal (hex).
- Layout: **0** colisões nos graphs 1 / 6 / 12 e fan **1-10-1** em **três** tamanhos de pane (spike: `failures = 0`).
- `artRebuilds` acompanha mudanças de estado (não tick de animação).

### Suavidade na janela real

**Medido no sandbox Tern (spike):** tema dark/light (tokens no grafo), layout 0 colisões (1, 6, 12, fan 1-10-1 × 3 panes), motion-at Δ≈7k entre ticks sem rebuild de art, `artRebuilds` estável alinhado a mudanças de estado.  
**Ainda julgamento do usuário:** suavidade na **janela real** dele (demo do spike antes do build).  
Fallback se falhar aí: céu texto do loading (`view_loading` / `constellation_ansi`) ~**60 fps**.

---

## 8. Segurança

**Invariantes AGENTS.md:** host trusted registry; tokens só via `glab` em RAM; prompt só inputs validados; publicação do painel sem tokens/títulos/bodies.

**Novo:** código nosso dentro do omp só no modo Swarm; arquivo de estado sem tokens/GitLab/results completos; sanitização dupla; trust registry intocado.

---

## 9. Verificação (para o builder)

| Camada | O quê |
|--------|--------|
| Unit | Grafo (ciclo, needs, case-id, max 24, tries≤3); accept (outcome, checks, files added/modified/**deleted** vs disco); sanitização; leitura só ao lado da sessão |
| Layout | Checker de overlap de labels |
| E2E | fake omp + picker Swarm → nova aba → arquivo de estado → constelação; cancel do loading |
| Real barato | Uma corrida omp `@smol` 2 nós (já feita no spike F) |

---

## 10. Evidência dos spikes

| Afirmação | Status |
|-----------|--------|
| Gate bloqueia unplanned / needs / eval | **Provado** |
| Structured override + yield + JSON irmão da sessão | **Provado** |
| Retry `Name-2`/`Name-3` + unlock dependente | **Provado** |
| Handoff consumido pelo filho | **Provado** |
| Judge extensão, ~0.3–0.7 s, stencil/jev | **Provado** |
| F-run sem `--no-extensions`, plan first | **Provado** |
| `files[].change` **deleted** consistente com disco | **Provado** (spike atualizado) |
| Teto de **3 tries** no gate | **Provado** (spike atualizado) |
| Leitura de resultado só path absoluto da sessão (sem relativo no repo) | **Provado** (spike atualizado) |
| `workflowz` / jevify no prompt ajudam a construir | **Provado negativo** |
| SVG live: classes only; `style=`/`calc()` matam motion | **Provado** (spike `run_proof.sh`) |
| Header texto UI + art/text stack com overlay no surface | **Provado** (spike) |
| Phase `ph-0..23` delays literais; `pathLength=100` bead/draw | **Provado** (spike) |
| Layout 0 colisões 1/6/12 + fan 1-10-1 × 3 panes | **Provado** (`layout_audit.md`, failures=0) |
| Motion samples diferem sem art rebuild; theme tokens dark/light | **Provado** (spike) |
| Suavidade na janela real do usuário | **Ainda julgamento do usuário** (demo antes do build) |
| Heartbeat `updatedAt` 5 s; freeze reader se stale > 20 s (kill-9) | **Provado** (spike `swarm2.ts`) |

---

## 11. Deixado ao builder

- Empacotar extensão em `<plugin>/omp/swarm/…`; paths via `tern.plugin.dir` / `tern.plugin.data` (install/link provados).
- Integrar lançamento (forçar tab Swarm, split 60–40, flags na linha omp).
- Watch/poll do arquivo de estado no bloco; freeze pela regra de heartbeat (sem exit-do-pane / register).
- Portar técnica visual do spike (`sky_svg` / CSS / guards do `run_proof.sh`) para o plugin de produto.
- Testes unit + e2e fake; uma corrida real barata como evidência final.

---

## 12. Possíveis próximos passos (fora de escopo)

- Jevify triage de diffs de MR antes de review.
- Reabrir constelação fechada.
- Motion de loading reutilizada no SVG (só se o visual pedir).
