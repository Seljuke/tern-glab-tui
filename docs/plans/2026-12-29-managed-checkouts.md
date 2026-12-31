# Managed Checkouts Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Priorizar checkouts persistentes e limpar apenas clones criados pelo plugin, descartáveis e inativos há mais de 48 h.

**Architecture:** O host reserva uma unidade privada na home por clone e valida propriedade com registro e marcador. O mesmo gate protege seleção, sessões e limpeza; a manutenção em segundo plano só apaga uma unidade com inventário completo e prova de publicação registrada antes da varredura.

**Tech Stack:** Luau do host, `tern.kv`, `tern.fs`, `tern.process`, Git e ferramentas locais já usadas pelo plugin; `find`/`stat` GNU ou BSD na inspeção. Sem nova dependência no produto.

**Spec:** `docs/specs/2026-12-29-managed-checkouts-design.md`.

## Global Constraints

- Preservar alterações do usuário e o estado da configuração; não adicionar rede implícita. Usar fixtures locais e `TMPDIR=/var/tmp` nas verificações, sem sondar a home real.
- Clones novos apenas em `$HOME/.tern-glab/managed/<id-único>/{repo,repo.worktrees}`; falha de home não cai em `/tmp`, `$TMPDIR` ou `/var/tmp`. Legado intocado. Manter checks trusted-host/pin, confirmações por caminho, DEV só no Swarm, verify-only, MR/Work e diagnósticos de cancelamento/retake.
- `agora − último mtime significativo > 172.800 s`, nunca criação/atime; tempo futuro ou prova incompleta não elimina. Nenhuma exclusão por simples origem de caminho, idade ou atraso de confirmação. Varredura restrita ao registro, serial e limitada; launch tem prioridade.
- Implementar tarefas em sequência, pois compartilham o host e o registro. Revisar os riscos marcados e executar os checks focados de integração, não a suíte inteira.

## Review Focus

1. Sessão aberta após reinício sem observação conclusiva: lease preservada mesmo após 48 h (T2).
2. Ref de outro remoto ou editada localmente parece publicada: não concede descarte; reflog exclusivo também bloqueia (T3).
3. Parada após o primeiro worktree removido: relançamento e nova limpeza recusam a unidade; nada sobrescreve sobras (T4).
4. Nó aninhado em worktree ou `.git` tem mtime recente apesar de raiz antiga: manter, mesmo para clone limpo (T4).
5. Cache legado lembrado e checkout persistente descoberto coexistem: priorizar o persistente e não adotar o legado como unidade gerenciada (T1).

---

### Tarefa 1: Reserva privada, registro e descoberta persistente primeiro

**Review:** per-task — segurança e risco de perda de dados (identidade/proveniência de armazenamento)

**Arquivos:** criar `plugin/lib/managed_checkout.luau`; modificar `plugin/host.luau`, `plugin/lib/temporary_checkout.luau` e `scripts/test-e2e.sh` (cenários de checkout de `27-31` e função `workflow_temp_storage`, casos `55e–r`). Manter a inspeção do legado, retirar seu alocador/fallback temporário inoperante.

**Interfaces:** `type Unit = { id: string, host: string, project: string, root: string, deviceId: string, inode: string }`; `reserve(home: string, host: string, project: string, live: () -> boolean, cb: (Unit?, string?) -> ()): ()`; `register(unit: Unit, previousRepo: string?, cb: (boolean, string?) -> ()): ()`; `lookup(host: string, project: string, cb: (Unit?, string?) -> ()): ()`; `repo_path(unit: Unit): string`. `lookup` só entrega unidade após a validação de identidade em disco. Razões incluem `home_unavailable`, `identity_unknown`, `registry_conflict`; `root` é a unidade, não `repo`.

- [ ] Migrar `27–31`: substituir prefixos/contagens `tmp/tern-gitlab.*`, `demo-repo` do clone automático e aviso de desaparecimento no reinício por raiz `.tern-glab/managed/<id>/repo`, worktree irmão e aviso de cache/inatividade. Caso 27 exige que descoberta persistente validada vença o cache lembrado, mantendo confirmação e zero unidade nova; `.tern-glab` não é redescoberta como projeto persistente. Caso 28 verifica uma unidade e reutilização. Casos 29/29b verificam limpeza da reserva exata em erro, cancelamento/fechamento e sucesso posterior; sem afrouxar trust/pin, aprovações, sigilo de token ou caminhos explícitos nos demais casos.
- [ ] Migrar `55e–r` sem apagar casos ou substituir trabalho real por sucesso simulado. Manter as fixtures com remoto local, worktree/HEAD em DEV, preflight, erros tipados, marcas e zero mutação de quadro antes de start real; conferir no checkout legado registro, refs, HEAD, worktrees e conteúdo antes/depois. Trocar só as premissas antigas de armazenamento:
  - **55e/f/m:** retirar `TMPDIR` versus `/var/tmp`, `blocked`/`secondary`, `.write-probe` de volume alternativo e texto «No writable temporary storage» como sinais de êxito. Sem espaço na home, mesmo com tmp gravável, não há launch, registro novo nem fallback; depois de restaurar escrita, há uma unidade privada na home. Legado descartável só muda o registro para a home após nova validação; fixture de preferência prova que candidatos tmp não são usados para novas alocações.
  - **55g–l:** continuar recusando substituição para untracked, commit não publicado, diretório sobrando, worktree vinculado e edição mascarada por `assume-unchanged`/`skip-worktree`. Estado/conteúdo do legado e marks permanecem; nenhuma unidade substituta é publicada.
  - **55n:** segurar a segunda inspeção depois do clone na home; cancelar, liberar callback tardio durante retry e confirmar registro antigo, zero board write e só a reserva cancelada removida. O retry ainda funciona, sem ser tocado pelo callback antigo.
  - **55o–r:** probe pequeno passa mas o `worktree add` falha, deixando a ref em DEV sem checkout; primeiro take informa erro certo, devolve o painel, guarda marks e não abre agente nem tenta outro local. Só um novo take explícito pode selecionar uma unidade na home se o erro for de escrita e o legado for descartável (55o); legado ocupado (55p), home sem espaço (55q) ou falha não relacionada a escrita (55r) não autorizam troca nem backoff para tmp. Preservar reuso seguro do original gravável quando o fluxo o permitir e verificar reuso da nova unidade no clique seguinte de 55o, sem duplicar reservas nem mudanças no quadro.
- [ ] Reservar a unidade por `mktemp -d` sob raiz privada criada com `0700`, conferindo caminho físico, dono, ausência de links e identidade dispositivo/inode. Usar `stat` GNU/BSD via argv e um teste efetivo de escrita. Marcador tem ID, identidade do diretório e binding host/projeto fora do Git; registro persistente separado em `tern.kv`, gravado só após sucesso e validação. Serializar atualizações do índice com `mkdir` exclusivo em diretório de controle privado; conflito não sobrescreve registro. Falha/cancelamento nunca limpa reserva de outro launch.
- [ ] Em `find_checkout`, manter seleção explícita/confirmada, verificar recentes/painéis/disco antes da entrada cacheada e podar `~/.tern-glab` e descendentes em `search_disk`. Reutilizar `validate_checkout`/aprovações. Trocar mapeamento legado só após clone novo validado e rechecagem guardada; quando faltar prova, não abandonar o legado. Invalidar descoberta não é autorização de remoção. Ajustar avisos ao cache na home, sem caminhos/saída Git bruta em erros de infraestrutura.
- [ ] Verificar `TMPDIR=/var/tmp E2E_GROUPS=27-31 bash scripts/test-e2e.sh` e `TMPDIR=/var/tmp E2E_GROUPS=54-56 bash scripts/test-e2e.sh` → exit 0, incluindo todos os casos `55e–r`; confiança, marks, retake, erros de escrita e proteção do legado continuam observáveis.

### Tarefa 2: Lease de execução e reserva exclusiva de limpeza

**Review:** per-task — concorrência e dados persistidos (restart, posse e corrida com launch)

**Arquivos:** modificar `plugin/lib/managed_checkout.luau`, `plugin/{host,window}.luau`; criar `tests/managed_checkout_check/{run.sh,plugin.toml,plugin/host.luau}`. Reusar o padrão sandbox de `tests/issue_worktree_dev_check/run.sh`, sem usar o daemon real do usuário.

**Interfaces:** `type OwnerState = "active" | "closed" | "unknown"`; `type Done = (boolean, string?) -> ()`; `type Release = (Done) -> ()`; `begin_use(unit: Unit, launch: string, originPane: number, done: Done): ()`; `bind_agent(unit: Unit, launch: string, agentPane: number, done: Done): ()`; `end_use(unit: Unit, launch: string, observed: OwnerState, done: Done): ()`; `with_unit_lock(unit: Unit, acquired: (Release?, string?) -> ()): ()`. `mkdir` e liberação via `tern.process` informam resultado pelo callback, uma vez, sem retorno síncrono de sucesso. `Done(true, nil)` de lease exige persistência concluída. Guardar pane de origem e, quando confirmado, pane do agente; `end_use` aceita só encerramento confirmado.

- [ ] Criar `leases_survive_restart_and_unknown_ownership`: persistir leases `pending` e `active`, reiniciar estado do host, avançar relógio em 72 h e simular inventário indisponível ou vínculo incerto; o callback de `end_use(...,"unknown", done)` entrega `false` nas duas e mantém as leases. Pane divergente não solta; fim correlato solta e atualiza uso real. Segurar o `mkdir` na fixture para garantir que nenhum preparo começa antes do callback de aquisição, que falha de aquisição não libera uso e que limpeza concorrente não entra com launch protegido.
- [ ] Usar `mkdir` atômico para guarda curta por unidade, inclusive entre instâncias, sem espera em caminho de launch. Persistir lease antes do primeiro preparo/take que possa usar o clone; correlacionar mensagem `agent_started` ao launch/operação e ao **pane do agente**, separado do pane de origem usado pelo quadro. Liberar em cancelamento/falha positivamente encerrada ou `pane_exited` verificado no host; não liberar só porque picker expirou, pane de origem fechou ou plugin descarregou. Reconciliar na retomada só com evento correlato ou inventário confiável do mesmo host que prove ausência; estado `unknown` mantém proteção. Falha de liberar lock não autoriza expiração por tempo.
- [ ] Atualizar marcador só após preparo realmente aceito, start/pane associado ou fim confirmado; manutenção e falhas de confirmação não rejuvenescem. Em conflito anterior à exclusão, ceder ao launch; se exclusão já foi comprometida, a unidade não é lançável (T4).
- [ ] `TMPDIR=/var/tmp bash tests/managed_checkout_check/run.sh leases` → exit 0 e `PASS managed-checkout leases`. `TMPDIR=/var/tmp E2E_GROUPS=53 bash scripts/test-e2e.sh` → exit 0; retake/cancelamento do Swarm permanece funcional.

### Tarefa 3: Descarte somente com prova de publicação anterior

**Review:** per-task — segurança e risco de perda de dados (evidência de publicação)

**Arquivos:** criar `plugin/lib/checkout_disposal.luau`; modificar `plugin/lib/{issue_worktree,managed_checkout,temporary_checkout}.luau`, `plugin/host.luau` e a fixture `tests/managed_checkout_check/` de T2.

**Interfaces:** `type Published = { origin: string, tips: {string}, tags: {[string]: string} }`; `record_published(unit: Unit, snapshot: Published, done: Done): ()` (feed interno de clone/fetch confiável); `inspect(unit: Unit, published: Published?, cb: (DisposalProof?, string?) -> ()): ()`; `type DisposalProof = { worktrees: {string}, gitIdentity: string }`. T4 usa a prova, não a lista bruta do Git. Só trocar a referência do legado após revisão guardada contra a prova do clone novo; legado não entra no registro gerenciado.

- [ ] Adicionar `trusted_origin_only_and_local_history_preserved` com bare repo local e binding de fixture explícito: ref de outro remoto, rewrite/rebind, ref remota localmente editada, tag diferente, HEAD de worktree exclusivo, stash ou reflog-only exclusivo/ilegível → sem `DisposalProof`. Clone limpo de `origin` com worktree sem commits exclusivos → prova. Flags do índice, arquivos ignorados/untracked, operação pendente, timeout e saída truncada → manter. Conferir que a inspeção não invoca rede.
- [ ] Gravar OIDs em registro do host imediatamente após o clone inicial validado; é a primeira busca de `origin`. Ao aproveitar `fetch_source` existente, gravar só o objeto da branch buscada com sucesso, lendo a entrada correspondente de `FETCH_HEAD` e conferindo com o tracking ref, depois de validar `origin` primário efetivo antes/depois (trusted host/projeto, sem rewrite ou substituição). Sem adicionar fetch ou alterar refspec. Se não puder atribuir o fetch, não acrescentar prova. Em mudança de origem efetiva, reter a unidade; nunca inferir publicação de refs atuais.
- [ ] Inspecionar com `git_argv`, locks opcionais desligados e sem lazy fetch, replace objects ou fsmonitor. Em cada worktree comparar top-level e Git comum; conferir `status --porcelain` incluindo ignorados e índice normal. Inventariar refs, HEADs e OIDs relevantes nos reflogs (inclusive worktrees), comparar alcançabilidade somente aos OIDs preservados do fetch confiável e tags à relação comprovada. Omitir autorização em histórico incompleto/ambíguo; stash pode ser rejeitado conservadoramente. Não executar um comando baseado em texto de ref/caminho não validado.
- [ ] `TMPDIR=/var/tmp bash tests/managed_checkout_check/run.sh disposal` → exit 0 e `PASS managed-checkout disposal`. `TMPDIR=/var/tmp bash tests/issue_worktree_dev_check/run.sh` → exit 0; cenários DEV, verify-only e `checkout_write` preservados.

### Tarefa 4: Varredura limitada e limpeza interrompida

**Review:** per-task — concorrência e operação destrutiva (revalidação e recuperação sem perda de dados)

**Arquivos:** criar `plugin/lib/checkout_cleanup.luau`; modificar `plugin/lib/managed_checkout.luau`, `plugin/host.luau`, fixture `tests/managed_checkout_check/`, `README.md` e `AGENTS.md`.

**Interfaces:** `old_enough(now_s: number, latest_mtime_s: number): boolean`; `inspect_mtime(unit: Unit, cb: (number?, string?) -> ()): ()`; `sweep_one(now_s: number, cb: ("kept" | "removed" | "interrupted", string?) -> ()): ()`; persistir `status = "ready" | "pruning" | "interrupted"` no registro antes do primeiro efeito destrutivo. Registro com `pruning` sem execução ativa é interrompido, não um trabalho pendente para retomar.

- [ ] Adicionar `age_boundary_includes_nested_and_git_metadata` com `now=1_800_000_000`: `old_enough(now, now-172800) == false`, `old_enough(now, now-172801) == true`, `old_enough(now, now+1) == false`. Em unidade limpa elegível, fixar todos os mtimes em `now-172801`, inclusive o marcador; alterar **só** o mtime de arquivo rastreado já existente `repo.worktrees/issue-1/src/sub/file.txt` para `now-60`, sem mudar bytes ou mtimes dos pais. Conferir pais intactos, `inspect_mtime == now-60` e varredura mantém a unidade. Restaurar o mtime antigo, rodar duas leituras de descoberta/validação e provar que marcador e máximo continuam em `now-172801` e a unidade elegível é removida. Cobrir separadamente `.git/index` recente, lease pendente, alias, hardlink e mount distinto (fixture de identidade), dono/marcador/volume inválidos.
- [ ] Adicionar `partial_removal_never_resumes_or_relaunches`: injetar interrupção após remover primeiro worktree/antes do principal e recarregar; estado interrompido, zero novas remoções/launches na unidade, conteúdo restante intacto. Nova unidade só se inspeção independente ainda verificar o restante e as etapas já concluídas; com prova insuficiente, orientação manual. Injetar entrada nova ou troca de identidade depois da prova; não tocar nessa entrada.
- [ ] Agendar uma unidade registrada por rodada ociosa, com timeout e orçamento; inspecionar `find -P`/`stat` no volume da unidade e inventário delimitado por NUL, inclusive Git/worktrees e marcador, sem percorrer a home. GNU/BSD por plataforma, falha de recurso/unidade inesperada → manter. Sob a guarda de T2, repetir identidade/proteção, idade e prova T3 antes de gravar `pruning`. Depois remover apenas cada worktree esperado via `git worktree remove` sem `--force`, com nova conferência do restante; aceitar só alterações Git esperadas da própria remoção, não mtime novo de trabalho externo.
- [ ] Para o principal já sem vínculos, mover para nome privado reservado no mesmo volume por rename, sem sobrescrever; revalidar inode e inventário naquela raiz. Remover **só** entradas comparadas a esse inventário, sem recursão por caminho arbitrário: `find -P -xdev` em diretório confirmado, operações por nome local via `-execdir` (PATH absoluto), arquivo com identidade rechecável e diretórios via `rmdir` vazio, de baixo para cima. Não usar `rm -rf` ou `find -delete` contra árvore não conferida. Qualquer mudança, erro, impossibilidade de ancorar ou de coordenar → parar, preservar e marcar interrompido; incluir identidade e posição de quarentena para não adotar o restante. Dar baixa só após confirmar remoção inteira. Sem retomada automática de uma exclusão interrompida.
- [ ] Atualizar README (pt-BR): localização do cache, preferência persistente, 48 h de inatividade, casos em que o cache permanece e orientação para recuperar/exportar trabalho antes de limpeza manual. Em AGENTS (EN), substituir contrato tmp anterior pela precedência, registro/marcador, leases, prova de publicação, limpeza interrompida e diagnósticos. Remover orientação obsoleta sem sugerir remover diretórios em uso ou o legado automaticamente.
- [ ] No join, executar os checks abaixo em Tern real **isolado** (HOME/XDG/socket dedicados, remoto/agent de fixture), sem tocar no daemon do usuário. Todos devem sair 0; fixture nova imprime `PASS managed-checkout leases`, `PASS managed-checkout disposal` e `PASS managed-checkout cleanup`; E2E `54-56` mantém todos os casos `55e–r` e seus efeitos observáveis. Validar também pacote em sessão limpa pelo cenário 48 do grupo `41-48`: carregamento/ativação do pacote copiado, painel disponível e o launch Swarm do pacote funcionando; não aceitar apenas import de módulo ou parser.

```sh
for group in 22-26 27-31 49-52 53 54-56 41-48; do
  TMPDIR=/var/tmp E2E_GROUPS="$group" bash scripts/test-e2e.sh || exit 1
done
TMPDIR=/var/tmp bash tests/issue_worktree_dev_check/run.sh || exit 1
TMPDIR=/var/tmp bash tests/board_io_check/run.sh || exit 1
for scope in leases disposal cleanup; do
  TMPDIR=/var/tmp bash tests/managed_checkout_check/run.sh "$scope" || exit 1
done
```

## Autorrevisão e handback

T1 fecha localização e descoberta e migra os casos de armazenamento, sem perder cobertura de efeitos; T2 fecha a autoridade de uso inclusive após restart; T3 é a única prova de publicação; T4 é o único caminho destrutivo e revalida as duas guardas. Os cinco casos adversos têm testes focados. O join confirma os fluxos de launch, a ativação do pacote e os casos de recuperação. Nenhum caminho apaga o legado ou força prova pelo remoto; onde não houver as guardas, registrar a limitação e preservar o cache.
