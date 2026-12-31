# Design: Swarm workflow — triagem, quadro e revisão final

**Data:** 2026-12-28
**Status:** design — sem implementação neste documento
**Base:** estende `docs/specs/2026-12-27-swarm-multi-issue-design.md`. Regras de `swarm_plan` estendidas (subconjunto triado, nós `verify-only`); isolamento e worktrees retidos.
**Versões:** omp ≥ 19.8.14, Tern ≥ 1.0.4.

---

## Por quê

Marcar várias issues e lançar um Swarm sem verificar o estado real do GitLab duplica trabalho já feito, retoma branches alheias ou move o quadro por chute. Este design separa **preflight determinístico** (antes de qualquer worktree), **escrita no quadro** (só no primeiro início real de implementação) e **revisão final unificada** (só o orquestrador principal).

## 1. Objetivos, não-objetivos, anti-objetivos

### Objetivos

- Verificar, antes do trabalho, issues marcadas contra branches e MRs existentes.
- Trabalhar só o que for utilizável; relatar o resto sem omiti-lo.
- Mover no quadro só issues efetivamente em implementação, para uma coluna/label de “fazendo” existente e inequívoca.
- Produzir, ao final, um relatório unificado por branch, com evidência, sobreposições e ordem sugerida de integração.

### Não-objetivos

- Commit, push, abertura de MR, merge ou resume de trabalho existente, sem pedido explícito posterior.
- Criar coluna/label, renomear, remover labels não relacionadas ou rebaixar regressivamente uma issue.
- Sandbox total do shell; daemon novo; credenciais fora do host/Tern.

### Anti-objetivos

- Issue omitida em silêncio; branch/MR fraco tratado como prova; escrita no quadro por picker de modelo, preparo, investigação ou verify.
- Sucesso “oficial” confundido com nó `done` ou sessão interrompida.

## 2. Seams existentes (âncoras)

- `plugin/lib/gitlab.luau`: cliente REST v4 host-only, com trusted-host e pin (`check_pin_for_api_path`); toda leitura/escrita nova passa por ele. O cliente ainda não tem `closed_by`/`related_merge_requests` nem o caminho de quadro — são acréscimos deste design, não premissas. GraphQL, quando usado, é restrito a operações fixas (§3.1, §5), checadas no host sob o mesmo trusted/pin, sem mutação genérica nem bypass de pin.
- Host no `take` (`plugin/host.luau`, `plugin/lib/state.luau:2610/:2640`): monta `swarm_issues` e o prompt; preflight roda no host, **após a escolha de modelo e antes de prep e do primeiro worktree** (clone não é work e pode já ter ocorrido).
- `omp/swarm/index.ts`: gate `swarm_plan` (main session). `omp/swarm/logic/lifecycle.ts` valida `agent`/`try` por nó; `deterministicAccept`/juiz são por nó. O Swarm continua 2..24 issues selecionadas; a triagem pode reduzir o subconjunto utilizável.
- Escrita no quadro: mailbox limitada de lead (§5), separada do draw JSON mutável. O lead é fonte de *pedido*, não autoridade; o host revalida tudo.

## 3. Preflight: evidência e precedência

Preflight roda por issue marcada, na ordem abaixo. **Primeiro desfecho aplicável vence**; evidência fraca nunca vira prova. Só relações explícitas e validadas contam.

**Prioridade (sem ambiguidade):** incompletude/contradição primeiro; depois sinal positivo mais forte; nenhum campo diz “solved” no preflight.

1. **Incompleto/conflitante → `held`.** Busca incompleta, erro, ambiguidade ou sinais contraditórios (ex.: trabalho vivo e fix mesclado) → `held`, sem worktree nem worker. Nomes de branch candidatos nunca são prova.
2. **Provisional verify-only.** Só metadados: MR mesclado em `GET /projects/:id/issues/:issue_iid/closed_by`, do mesmo projeto, alvo = **default branch atual** (via `get_project`). Isso seleciona apenas verificação provisória, **não** confirma correção. O verify real, read-only, roda contra a default buscada **após** o launch; revert ou resultado ausente → `blocked`, nunca promoção automática a implementação.
3. **Trabalho existente confirmado.** MR aberto em `related_merge_requests` (ou `closingMergeRequests`, §3.1), ou branch confirmada por relação estruturada → *existing work*; **nunca** retomado, duplicado ou tocado. Issue fora do plano de implementação.
4. **Mesclado fora da default → `held`.** Integração não confirmada; sem relação de fechamento → também `held`.
5. **Elegível.** Só após varreduras completas sem 1–4: MR fechado sem merge **não** é fix; sozinho, com varreduras completas e nenhum link vivo, vira elegível.

“Completo” = consultas estruturadas suportadas consumidas até o fim, dentro de paginação finita e timeout: ausência de evidência após consulta completa não é prova universal de inexistência fora do escopo consultado. **Falha global** = trusted-host/pin, ou autenticação/identidade/default/read no nível do projeto: launch inteiro parado, sem escrita. Erro de **uma** issue, relação de branch não suportada ou exaustão de varredura limitada → só essa issue `held`. Relação não suportada globalmente e com segurança → nenhum elegível, relatório, sem spawn. Credenciais vêm do perfil existente do host/Tern (sem novo mecanismo).

### 3.1 Relação issue↔branch (apenas estruturada)

- Padrões canônicos REST: `closed_by` e `related_merge_requests` ([GitLab API: Issues](https://docs.gitlab.com/api/issues/)).
- Branches relacionadas: GraphQL `WorkItem.features.development.relatedBranches(first, after)` — conexão oficial (`nodes { name comparePath }`, `pageInfo`; `widgets` está deprecado desde 19.7) ([GraphQL reference](https://docs.gitlab.com/api/graphql/reference/objects/)) — ou, se o host confirmar suporte, o campo REST documentado `related_branches` (capability-gated); nunca hardcodar endpoint/forma privada. Sem caminho estruturado confirmado, a branch é “não comprovada” → `held`, não inferida de nome.
- Prefixos de branch do projeto (configuração documentada) só orientam a leitura, nunca provam vínculo.
- `closed_by` usa as credenciais do perfil existente; fine-grained com escopo de leitura de work item é um meio possível, não pré-requisito ([GitLab fine-grained tokens](https://docs.gitlab.com/auth/tokens/fine_grained_access_tokens_rest/)); sem permissão efetiva, desfecho é `held`.

## 4. Zero, uma ou várias utilizáveis; retentativas e replans

- **Zero utilizáveis:** relatório de triagem e parada; sem worktree, worker ou escrita no quadro. Marcas excluídas são preservadas (ver §6).
- **Uma utilizável após triagem:** permanece neste fluxo Swarm (não volta ao modo single-issue). Se for verify-only, plano só-`verify`; senão, plano normal com branch própria. Lead = **menor iid elegível**.
- **Várias:** plano agrupado como no design anterior; held/existentes fora do plano e no relatório final.
- **Retentativas e replans:** preflight é refeito do zero em cada `take`; resultado anterior não é cache de verdade. Replan do `swarm_plan` não repete preflight nem reescreve o quadro, exceto um `implement` novo para uma issue ainda não transicionada (§5).

## 5. Transição para “fazendo”: só no primeiro início real

Gatilho único: início real de implementação de um nó `implement`. **Não** disparam: picker de modelo, início do orquestrador, reserva/pedido de spawn, investigação, verify ou qualquer etapa anterior.

- Só issues com `implement` **efetivamente iniciado** entram na transição. O restante (held, verify-only, existing work) é pulado e reportado.
- Destino: **uma** coluna/label existente, única e inequívoca, de Doing/In Progress/Fazendo. Fontes: Boards de projeto existentes ([GitLab API: Boards](https://docs.gitlab.com/api/boards/)); Boards de grupo aplicáveis **somente** se não houver pin ativo e o quadro for aplicável ao projeto ([GitLab API: Group Boards](https://docs.gitlab.com/api/group_boards/)), sempre no mesmo escopo trusted.
- **Preferido: label-backed.** Mutação só por GraphQL `workItemUpdate(input: WorkItemUpdateInput!)` com `labelsWidget: { addLabelIds, removeLabelIds }` por **ID global existente** ([input objects](https://docs.gitlab.com/api/graphql/reference/input_objects/), [mutations](https://docs.gitlab.com/api/graphql/reference/mutations/)). Erros vêm no payload: tratar como falha, sem retry que crie label e sem fallback para `add_labels` por string do REST (cria label ausente). Preserve labels não relacionadas; remova **apenas** o predecessor conhecido atual, nunca `Done` nem estado manual posterior. Sem predecessor **positivamente conhecido** (backlog/ready reconhecido no mesmo quadro/workflow; backlog não rotulado conhecido pode só adicionar) → nenhuma escrita.
- **Status-backed (só se suportado):** `statusWidget: { status: <WorkItemsStatusesStatusID> }`, ID existente, transição conhecida e compatível; experimental desde o GitLab 17.11. Sem mapeamento ID-only verificado, ou sem suporte confirmado → **no-write/report**, nunca fallback por nome. Destino ausente quando há múltiplos candidatos label **ou** status igualmente elegíveis e distintos → nenhuma escrita, com feedback; colapsa só IDs de destino/workflow idênticos.
- Leitura fresca de membership/labels antes de cada escrita; transição a partir de predecessor conhecido no mesmo quadro/workflow. Estado desconhecido, `Done`/review ou estado manual posterior → nenhuma escrita. Labels não relacionadas intactas. Sem CAS de servidor documentado: nunca sobrescrever estado posterior observado na leitura fresca; re-ler após a escrita e reportar divergência em vez de rollback. Não afirmar atomicidade remota.
- Erros de quadro por issue são reportados e não bloqueiam implementação nem outras transições válidas; writes não se alargam para fora do subconjunto permitido.

### 5.1 Mailbox tipada do launch (única via de escrita)

- Evento fonte: `task:subagent:lifecycle` status `started` do main da extensão, com nó `implement` **exatamente registrado** e atual. Mailbox separada do draw JSON: conjunto **monotônico** de iids implementáveis com start confirmado (máx. 24), snapshot atômico, caminho pequeno e fixo derivado do launch. Sem strings arbitrárias como autoridade, sem rede/front-end, sem credencial.
- Host registra a propriedade no `agent_started` confirmado; só subset/projeto/pin aprovados; uma tentativa por iid, não destrutiva; TTL limitado; limpeza em fechamento de origem, unload ou terminal explícito após drain. Sinal cooperativo de mesmo usuário, não sandbox. Saída inválida/timeout nunca escreve. Status assíncrono de escrita no relatório final é opcional quando o host da UI reporta de forma confiável.

## 6. Mapeamento, lead e verify-only

- Só o subconjunto tipado elegível+verifyOnly (sem títulos, texto livre ou URLs do GitLab no prompt/flags/estado) entra no mapeamento branch/tarefa e é validado pelas duas metades. Marcas excluídas (held, existing work) são **preservadas**; host sem nenhum trabalho elegível devolve resumo e não faz spawn. Lead = menor iid elegível, mesmo que seja 1.
- `verify-only` avalia default/base **em isolamento**, sem duplicar trabalho de implementação: worktree própria vinculada à **default buscada** (read-only), sem `implement`, sem escrita no quadro e sem “piggyback” em branch existente e suja de elegível.
- O gate de implementação rejeita iids verify-only/held/existing-work em nós `implement`; `swarm_plan` recusado por isso segue as regras atuais de rejeição (sem criar worktrees).

## 7. Revisão final unificada

Aplica-se a **todo launch Swarm real** (multi-mark, single-issue e MR), sempre com o mesmo gate final — sem triagem nem quadro nos modos single-issue/MR. `swarm_finalize` é main-only; estado oficial de runtime `pending|ready|blocked`, independente do teardown, com enum limitado opcional no draw (sem texto de resultado nem autoridade). `ready` só pelo **escopo admitido** (elegível + verify-only triados), com terminais/checks relevantes presentes e snapshot atual read-only do diff (base/head corretos por issue/MR; sem checkout de main/suja). Política de MR: nenhum MR aberto, commit, push ou merge automático — o relatório final apenas descreve o MR a abrir. Tentativas falhadas superadas não bloqueiam; obrigações aceitas não resolvidas bloqueiam. A revisão final é **só do orquestrador principal**, após todos os nós relevantes terminarem ou pararem: relatório unificado com evidência por branch, mudanças reais feitas, sobreposições de arquivos entre branches e ordem recomendada de integração. Conflitos cross-branch desconhecidos são **blockers**; sobreposição exige disposição estruturada do orquestrador e evidência; integração não verificada bloqueia `ready`. Relatório parcial inclui disposições de held/existing; `ready` só pelo escopo efetivamente admitido. Veredito oficial vinculado ao plano/resultados atuais e snapshot atual do diff; limpar em mudança relevante. O caminho Work comum (sem Swarm) é não afetado.

## 8. Alternativas

| | | |
| --- | --- | --- |
| A | Prompt-only (lead decide e escreve) | Não determinístico; lead é fonte não confiável para escrita. |
| **B** | Plugin determinístico + módulo do orquestrador | **Escolhida:** host valida/escreve; `swarm_plan` e lifecycle seguem como âncoras. |
| C | Auto-merge entre branches | Fora de escopo: integração é decisão humana, com ordem sugerida. |

## Decisões deste design (não fatos confirmados)

1. Preflight por issue, precedência §3, falha parcial → `held`; falha global → parada.  
2. Uma utilizável após triagem continua no fluxo Swarm; lead = menor iid elegível.  
3. Transição só no primeiro `implement` real; deduplicada por launch; destino único/inequívoco ou nenhuma escrita.  
4. Consolidação final para **todos** os launches Swarm (single-issue/MR com vários nós incluídos); triagem/quadro só no multi-mark.  
5. Label-backed preferido via `workItemUpdate` por ID global existente; status-backed só com ID verificado e suporte confirmado; `add_labels` por string proibido.  
6. GraphQL restrito a operações fixas checadas no host (mesmo projeto/workItem: `fullPath`/iid); `related_branches` REST só com capability check; sem caminho estruturado confirmado, `held`.
