# tern-glab-tui

Um painel GitLab nativo do Tern: navegue, revise e gerencie merge requests, pipelines e issues sem sair do terminal, e abra o agente padrão do Tern direto de uma issue ou de um MR.

![Swarm no Tern: o orquestrador recebe o parecer do juiz enquanto as outras frentes continuam trabalhando.](docs/images/swarm-goal-flow.webp)

[Como acompanhar o Swarm](#swarm) · [Painel de uma issue e agente na worktree](docs/images/tern-glab-plugin.png)

## Exemplo

1. Abra o bloco GitLab (`Alt+Shift+Cmd+G`). A lista de MRs detecta o repositório a partir do `origin` do pane atual.
2. Selecione uma issue e pressione `t`: o plugin prepara (ou reutiliza) a worktree `…/issue-<iid>` e abre o agente com `Work on <url> ` digitado, **sem enviar**. Worktree nova nasce em `issue/<iid>`; se a pasta já existir como worktree deste checkout, ela é reutilizada na branch em que estiver.
3. Ou `Shift+T` / **Work with agent**: com `omp`, escolhe modo de execução e modelo; o prompt pode pedir `skill://…` no topo. A pasta da worktree continua `issue-<iid>`; a branch de uma worktree **nova** pode ser um slug do prep (ex. `fix/login-timeout`) ou `issue/<iid>`.
4. Em um MR, `Shift+T` / **Review with agent** revisa o head (`refs/merge-requests/<iid>/head`) sem worktree de issue nem troca de branch; mesmo fluxo de modo, modelo e skills (sem nomear branch).

## Início rápido

### Pré-requisitos

- **Tern** 0.9.51 ou mais recente.
- **`glab` CLI** autenticado no seu GitLab (veja [Autenticação](#autenticação)).
- **Git** disponível no host para detectar repositórios, buscar referências e preparar os checkouts dos agentes.
- Para usar `t` e `Shift+T`, um agente padrão configurado nas opções de agentes do Tern.
- Para **Swarm**, omp ≥ 19.8.14 e Tern ≥ 1.0.4. Os comandos dos workers requerem Linux com `/usr/bin/bwrap` (Bubblewrap) e namespaces de usuário habilitados. O [fluxo interativo](#swarm) usa o navegador integrado do Tern no desktop Linux local e requer `/usr/bin/node` com suporte às permissões descritas abaixo.

### Instalar

**Pacote pronto:** extraia o pacote, entre na pasta que contém `plugin.toml` e execute `tern plugin link .` e `tern plugin list`. O visualizador já vem compilado em `omp/swarm/viewer/dist`. Ao escolher **Swarm**, o plugin inicia o serviço local por conta própria, sem instalar dependências, buscar recursos externos ou exigir Bun. Isso vale para o visualizador, não para o acesso ao GitLab ou aos provedores de modelos.

**Código-fonte:** clone o branch `dev` e vincule o plugin. Para incluir o fluxo interativo, compile o visualizador na primeira instalação e depois de mudanças nele:

```sh
git clone https://github.com/Seljuke/tern-glab-tui.git
(cd tern-glab-tui/omp/swarm/viewer && bun install --frozen-lockfile --ignore-scripts && bun run build)
tern plugin link ./tern-glab-tui
tern plugin list
```

Confirme em `tern plugin list` que `tern-glab-tui` aparece com status `ready` e sem problemas. O repositório e o ID usado nos comandos do Tern são `tern-glab-tui`. Para recarregar:

```sh
tern plugin reload tern-glab-tui
tern plugin list
```

### Abrir

- Paleta de comandos: **GitLab: Open**
- Atalho: `Alt+Shift+Cmd+G`

## O que faz

- **Merge requests:** lista com filtros de estado (`Open`, `Merged`, `Closed`, `All`) e de escopo, busca, ordenação e paginação; detalhe com as abas **Overview**, **Changes**, **Commits** e **Pipelines**, diff unificado ou lado a lado, comentários inline, aprovação, merge com confirmação de SHA, squash e rebase.
- **Issues:** lista e detalhe com comentários e fechamento/reabertura.
- **Pipelines:** lista e detalhe, com ações de Retry/Cancel por job e log do job em gaveta.
- **Links clicáveis:** `Cmd+Click` (macOS) ou `Ctrl+Click` (Windows/Linux) em links de MR, issue, pipeline ou job abre o item em um novo bloco GitLab; `Shift+Click` abre no navegador.
- **Agente:** `t` abre o agente padrão do Tern com um rascunho pronto; `Shift+T` envia um prompt completo (detalhes abaixo).
- **Estado visível:** cada painel aberto publica em `kv.json` a lista ou o item em exibição e os filtros de estado e escopo, sem tokens, títulos, corpos, diretório de trabalho nem texto livre de busca. Em sessão instalada o arquivo fica em `plugin-data/tern-glab-tui/` sob o estado do Tern (`$XDG_STATE_HOME/tern` ou `$TERN_CONFIG_DIR`); em `tern serve`/`shot` com `plugins load` fica num diretório temporário exclusivo da execução (sob o `TMPDIR` isolado do processo). A leitura por agentes de terceiros ainda não foi verificada de ponta a ponta; veja [Skill do painel](#skill-do-painel).

## Autenticação

Autentique o `glab` no host do GitLab:

```sh
glab auth login --hostname gitlab.example.com
```

O plugin descobre os hosts HTTPS configurados no `config.yml` do `glab` e resolve o token sob demanda, mantendo-o apenas na memória do host daemon. Tokens nunca são gravados no armazenamento do plugin nem nos logs, e hosts não configurados são recusados sem chamadas de rede. Se o painel mostrar `No configured glab host found`, rode o comando acima e tente de novo.

## Atalhos

| Tecla | Ação |
| --- | --- |
| `j` / `k` ou `↓` / `↑` | Mover a seleção |
| `Enter` / `o` | Abrir a issue ou o MR selecionado |
| `t` | Abrir no agente padrão, com rascunho não enviado (`Work on <url> ` em issues; `Review <url> ` em MRs). Com duas ou mais issues marcadas, inicia o Swarm |
| `Shift+T` / `T` | Work/Review com agente (omp: modo + modelo; issue: worktree `issue-<iid>`). Com duas ou mais issues marcadas, inicia o Swarm |
| `Space` | Na lista de issues: marcar ou desmarcar a linha e ir para a próxima |
| `a` | Na lista de issues: marcar ou desmarcar todas as issues da página |
| `r` | Atualizar a lista ou o detalhe |
| `,` | Configurações (host, layout de diff, quebra de linha, notas de sistema, auto-refresh) |
| `Esc` | Voltar à lista ou fechar a camada aberta. Na lista de issues, limpar a busca e depois as marcas |

No detalhe do MR, `1`–`4` alternam entre **Overview**, **Changes**, **Commits** e **Pipelines**; `a` aprova ou remove a aprovação, `c` abre um comentário, `m` abre o diálogo de merge e `d` alterna Draft/Ready.

Os botões **Open in agent** e **Work with agent** / **Review with agent** fazem a mesma coisa que `t` e `Shift+T`, respectivamente.

## Agente, modo e modelo

`t` e `Shift+T` usam o agente padrão do Tern (comando vazio = `omp`). O rascunho (`t`) **não** pede modo nem modelo.

Com **omp**, **Work/Review** (`Shift+T`) pede, nesta ordem:

1. **Modo de execução:** Default, Vibe, Orchestrate, Ultrathink ou **Swarm**. Default não muda o prompt; Vibe o prefixa com `/vibe `; Orchestrate e Ultrathink acrescentam a linha `orchestrate` ou `ultrathink`; o Swarm está descrito abaixo.
2. **Modelo:** o seletor consulta os modelos de chat disponíveis no perfil do omp. Digite o nome do provedor ou do modelo para buscar no catálogo inteiro. Em catálogos grandes, você também pode navegar por provedor. Na OpenRouter, aparecem apenas modelos com preço pago confirmado. No Swarm, escolha primeiro o modelo do orquestrador e depois o dos workers.

Ao escolher um modelo, o plugin solicita o maior esforço de raciocínio que o catálogo anuncia para ele. Cada escolha vale só para aquele lançamento. O omp ainda pode limitar o esforço dos workers pelo perfil e pelo esforço do agente pai. **Use default model** mantém a configuração do omp. Sem níveis anunciados, o plugin não inventa um nível. Se o modelo de worker não puder ser usado, o omp registra a substituição no log.

`Esc` (ou dismiss) em qualquer dos dois cancela — nenhum agente abre. Sem catálogo, o seletor fica só com **Use default model** e avisa. Agentes que não são omp pulam modo, modelo e skills (e **não** podem escolher Swarm).

### Swarm

Escolha **Swarm** para acompanhar uma issue, um conjunto de issues ou uma revisão de MR em uma nova aba. O **orquestrador** trabalha na CLI à esquerda. À direita, o painel mostra o objetivo, as frentes, as etapas do plano, os agentes que de fato começaram e a revisão final. O Swarm requer **omp ≥ 19.8.14** e **Tern ≥ 1.0.4**. A extensão do omp vem com o plugin.

Compare a mesma frente [quando o orquestrador recebe uma ressalva do juiz](docs/images/swarm-goal-flow-judge.png) e [quando ele inicia outra rodada](docs/images/swarm-goal-flow-replan.png).

**Como ler o fluxo.** Cada trilha colorida representa uma frente de trabalho. Siga as setas do objetivo até a revisão final. Um ponto une as linhas; uma pequena ponte indica que elas se cruzam sem conexão. Os agentes aparecem sob a etapa em curso, com os subagentes recuados. O retorno tracejado em âmbar aguarda uma decisão do orquestrador. Quando ele pede nova rodada, a linha fica contínua. **R2** indica a segunda rodada.

- Clique em uma etapa para ver as issues, as dependências, os agentes e o histórico de decisões. **Detalhes** ou `i` abre o resumo; `Esc` fecha. O painel não exibe prompts, caminhos nem o conteúdo dos resultados.
- Arraste o mapa ou use a roda para deslocá-lo. Ajuste o zoom com `+` e `−` e clique na porcentagem para restaurar o enquadramento automático. Com o mapa em foco, `↑` / `↓` percorrem as etapas, `←` / `→` mudam de frente e `Home` / `End` vão ao objetivo ou à revisão final.
- **Ativos**, **na fila** e **observados** contam agentes da execução, não etapas do plano. O painel conta também os agentes que só aparecem nos detalhes. Se faltarem dados, indica observação parcial; uma parada sem confirmação não é sucesso.
- Prevalecem `task.maxConcurrency` e `task.maxRecursionDepth` do perfil do omp. Concorrência `0` não impõe teto; profundidade `0` desativa a recursão e um valor negativo não a limita. O plugin não força um máximo de seis, não altera esses ajustes nem deduz capacidade do número de threads. Quando o omp não expõe um limite, ele é desconhecido.

**Onde funciona.** No desktop Linux local, o **React Flow** abre em um painel integrado do Tern à direita da CLI, sem tirar o foco dela. Isso funciona mesmo que você prefira abrir links no navegador padrão. Se mudar de painel durante a abertura, o plugin respeita sua escolha. O fluxo mostra **Aguardando o orquestrador** enquanto o omp inicia e acompanha o planejamento assim que recebe os primeiros dados. Não há limite de duração do planejamento enquanto as atualizações continuam.

O serviço local lê apenas os quatro arquivos do visualizador e a projeção desta execução. Requer `/usr/bin/node` com `--permission`, `--allow-net` e `--allow-fs-read`. O pacote pronto não exige Bun, CDN nem navegador externo. O acesso é de leitura, pela interface de loopback, com autorização de uso único. Não compartilhe o endereço.

**F5** no painel recarrega o React Flow e reconecta à mesma execução, inclusive enquanto o orquestrador inicia. O painel volta a mostrar o último estado recebido e acompanha as próximas atualizações. Se o Tern recarregar o plugin durante o trabalho, o painel já conectado mantém o endereço e a CLI. A nova instância tem 15 segundos para confirmar a mesma janela, o painel e a execução; sem confirmação, o serviço local encerra.

**Recuperar o painel.** Depois que a CLI iniciou e foi confirmada, você pode fechar a aba do GitLab sem perder o fluxo. Fechar o gráfico também não interrompe o Swarm. Para abri-lo de novo, foque a CLI original e escolha **GitLab: Reabrir fluxo do Swarm** na paleta. O comando só aparece nessa CLI, com a execução autorizada e o gráfico fechado.

Após 20 segundos sem atualizações, o gráfico conserva a última leitura até receber dados válidos. Se o serviço cair, o plugin tenta restabelecer a conexão uma vez no mesmo painel. Se não conseguir, feche apenas o gráfico e use o atalho na CLI. Quando falta o registro de uma versão anterior, o plugin só pode recuperar uma CLI local gerenciada se confirmar o vínculo da execução com o painel e o checkout. Sem autorização ou sem Node compatível, a CLI continua disponível. Após o encerramento, o relatório final fica na CLI.

#### Comandos dos workers

Cada comando de shell de um worker e de seus descendentes enxerga os próprios processos, a worktree atribuída, ferramentas do sistema e temporários privados. Sem isolamento, o comando não é executado no host. Tarefas de leitura não recebem permissão para editar a worktree. Se o canal privado que confirma essas permissões não puder ser criado nem em outro diretório temporário, o Swarm informa o problema antes de distribuir o trabalho.

Mantenha o servidor de teste e a verificação no mesmo comando. Guarde o PID do filho que iniciou e encerre só esse processo. Se a porta estiver ocupada, escolha outra. O Swarm recusa comandos comuns de limpeza indiscriminada, como matar processos por nome ou limpar o Docker inteiro.

A internet e o Docker local continuam disponíveis. Cada worktree tem um nome de projeto Compose próprio por padrão. O daemon Docker é compartilhado: use apenas contêineres criados para a tarefa, sem montar outras pastas nem remover volumes existentes. **É uma proteção contra acidentes, não uma barreira contra código hostil.** O Docker ainda pode acessar recursos do host.

#### Como o Swarm decide se terminou

O **orquestrador** lê as issues ou o MR e as regras do projeto, monta o plano com `swarm_plan` e distribui as etapas prontas com `task`. Aceitar um plano não inicia agentes. Se o plano mudar, só as etapas que ainda não começaram são trocadas.

Os **agentes** fazem cada etapa e entregam o resultado. Um agente que cai é iniciado de novo, até três vezes.

O **juiz** lê cada resultado e dá um parecer só para o orquestrador; o agente não fica sabendo. O que ele avalia depende do papel:

- **Revisão de MR:** o Swarm revisa o código de outra pessoa. O juiz verifica, área por área, se o revisor fez a análise e se a conclusão se sustenta. Achar um defeito grave é bom trabalho. Não ter rodado testes não conta contra o revisor, porque a revisão é feita por leitura. As áreas são comportamento, quem chama, contratos, erros, segurança, concorrência, testes e padrões, e todas precisam de um revisor.
- **Investigar e verificar:** o juiz avalia a análise, não o código que ela descreve. Dizer que a mudança está errada é o resultado da verificação, não uma falha dela.
- **Implementar:** o juiz avalia se o trabalho foi terminado, se a abordagem está certa e se respeita a regra do projeto indicada pelo orquestrador.

Quando o juiz aponta algo, ou quando o próprio agente relata um problema, o painel mostra **Aguarda decisão** e o orquestrador resolve com `swarm_decide`: **refazer**, explicando ao agente o que mudar, ou **aceitar**, com um motivo que vai para o relatório. As outras frentes continuam. Cada etapa tem até quatro rodadas; na última, o orquestrador termina o que falta e aceita. O juiz nunca bloqueia o Swarm: se ele não responder, a decisão também vai para o orquestrador.

Durante o trabalho, o orquestrador recebe os avisos junto com os resultados dos agentes. Se estiver ocioso, recebe um único aviso com as pendências novas. Aceitar uma etapa ou pedir que seja refeita não deixa mensagens da rodada anterior na fila do chat.

A **revisão final** é do orquestrador, com `swarm_finalize`:

- Em issues, cada branch é isolada, com seus próprios commits. O plugin não compara o SHA de uma branch com o de outra. Ele faz um merge de teste das branches no Git, em arquivos temporários, e confere se alguma mudou depois de verificada.
- Em MRs, ele lista os arquivos alterados que nenhum revisor leu.
- Cada ponto em aberto é resolvido ou mantido com um motivo no relatório.

O provedor do juiz recebe o identificador da etapa e o relato do agente. Em issues, recebe também o objetivo, os critérios e, para quem implementa, a regra do projeto. O plugin remove caminhos, trechos de código e credenciais reconhecíveis antes de enviar, e nunca envia o diff, os arquivos nem a conversa.

Cancelar não desfaz edições nem permite retomar a execução cancelada. O plugin não faz commit, push, abertura de MR ou merge automaticamente.

#### Várias issues de uma vez

Na lista de issues, marque de 2 a 24 issues do mesmo projeto e inicie um Swarm só para todas:

- `Space` marca ou desmarca a linha e desce para a próxima. Clicar no quadrado (`□` / `■`) marca sem mudar a seleção.
- `a` marca ou desmarca todas as issues da página.
- `Esc` limpa a busca; sem busca ativa, limpa as marcas.
- Com duas marcas ou mais, o botão **Swarm N issues**, o item de menu **Swarm N marked issues**, `t` e `Shift+T` iniciam o Swarm. Com uma marca só, `t` e `Shift+T` trabalham naquela issue, como sempre.

As marcas continuam quando você muda de página, busca, atualiza a lista ou abre uma issue. Quando o líder abre, só as issues admitidas perdem a marca; as retidas e as que já têm trabalho em andamento continuam marcadas. Se ninguém abrir ou você cancelar, as marcas ficam. Trocar de repositório ou host ou recarregar o plugin limpa as marcas.

Depois da escolha dos modelos, o plugin consulta o GitLab antes de preparar o agente ou criar a primeira worktree. Das 2 a 24 issues marcadas, nenhuma, uma ou várias podem entrar no Swarm. Se nenhuma entrar, o aviso agrupa os números das issues por motivo. O plugin não abre agente, não cria worktree nem altera o quadro. Se só uma for admitida, ela continua no fluxo Swarm.

Uma issue aberta pode entrar para investigação se os únicos vínculos forem menções em MRs já encerrados, sem MR de fechamento, MR aberto ou branch relacionada. Antes de implementar, o líder confere se a correção já está no `dev` ou em um MR anterior. Uma menção não comprova a correção. Evidência incompleta ou conflitante retém a issue; trabalho em andamento confirmado não é retomado nem duplicado.

O líder agrupa as issues admitidas para implementação. Cada grupo tem branch e pasta próprias, `<checkout>.worktrees/issue-<menor número do grupo>`, e passa por investigação, implementação e verificação. Um MR de fechamento mesclado no `dev` do mesmo projeto é evidência provisória: a issue entra só para verificação, em uma worktree própria, em modo detached no `dev` recém-buscado. Isso não comprova a correção, não autoriza implementar e não altera o quadro.

A atualização do quadro é opcional: só pode ocorrer no primeiro início confirmado de uma etapa de implementação, nunca ao abrir o líder, investigar ou verificar. A issue só muda para uma coluna **Fazendo** existente quando o destino é inequívoco e o estado anterior foi confirmado no mesmo quadro aplicável. A transição preserva outras labels e não cria labels nem colunas. Sem mapeamento verificado para uma coluna por status, com estado posterior ou se a transição não for segura, o quadro fica como está e o trabalho pode seguir.

Cada frente mostra a evolução das etapas do grupo. O resumo do fluxo lista as dependências entre etapas, inclusive as verificações que aguardam outra frente.

### Swarm em chats avulsos do omp

A mesma extensão do Swarm pode ser ligada ao omp como plugin local para oferecer o comando `/swarm` em qualquer chat, fora do painel do Tern. Ao carregar este plugin Tern (inclusive logo após `tern plugin link` ou `tern plugin install`), o host executa uma vez `omp plugin link <pasta-do-plugin>/omp/swarm` e guarda o alvo no `kv`; se o `omp` não estiver no `PATH` ou o link falhar, rode manualmente:

```sh
omp plugin link ./omp/swarm
```

- `/swarm` (ou `/swarm on`) ativa o modo Swarm no checkout Git atual, na branch atual, sem criar worktree; o estado temporário fica em diretório privado e é removido ao sair.
- Fora de um repositório Git, `/swarm` procura repositórios Git nos diretórios filhos diretos e cria em diretório temporário um workspace com um checkout por repositório (clones locais dos commits atuais, sem alterar os originais). O líder recebe no system prompt e na notificação os caminhos temporários, e os workers recebem o mesmo caminho na tarefa; tudo é removido em `/swarm off`.
- `/swarm <pedido>` ativa e já envia o pedido. Você pode colar uma captura junto com o texto: o líder consegue ler a imagem antes de planejar e os agentes da tarefa podem consultá-la sem acesso à sua pasta de anexos.
- Em um chat local do Tern no desktop Linux, o **fluxo do Swarm** abre ao lado do chat, inclusive com checkouts temporários. O foco continua na CLI. Fechar o painel não cancela o trabalho; para abri-lo de novo, use **GitLab: Reabrir fluxo do Swarm** na paleta do chat. Fora do Tern ou sem o visualizador, o modo continua na CLI.
- `/swarm off` (ou `/swarm` de novo) encerra o modo e libera o visualizador. Guarde antes as mudanças que quiser manter nos checkouts temporários.
- Precisa de um repositório Git no diretório atual ou em um diretório filho direto; dentro de um repositório, recusa HEAD destacado. Também recusa entrar com modos plan, vibe, precise ou goal ativos.
- O líder recebe as instruções do Swarm no system prompt a cada turno e os workers compartilham o checkout (ou workspace temporário), com um escritor por vez. Não faz commit, push, MR, comentário, aprovação ou merge sem pedido.
- Sem as flags do painel (`--swarm-state`, `--swarm-launch`, `--swarm-issues` etc.), a extensão fica inerte em chats normais: não bloqueia ferramentas nem mostra erro. O fluxo Swarm lançado pelo painel Tern continua igual.

Limites:

- Precisa do omp. Com outro agente, nada inicia e as marcas ficam.
- O plano admite até 72 etapas no fluxo com triagem e 24 para uma issue isolada ou um MR. Esses números não limitam a quantidade de agentes simultâneos. O painel detalha até 128 tentativas físicas e indica o que ficou de fora quando a projeção atinge o limite de 192 KiB.
- Cada worker atua na pasta do próprio grupo. A autorização para editar é da etapa de implementação em andamento e não passa de uma frente a outra.

Ainda no omp, o plugin lista skills instaladas (`omp skill list --json`, honrando `--profile` do comando do agente quando houver) e uma chamada local ao `@smol` pode escolher até quatro. O prompt de trabalho inclui perto do topo `Before anything else, read and follow these skills: skill://…` (keyword de modo, se houver, vem antes). Se essa chamada não devolver ids instalados, entram as skills padrão que existirem no catálogo (issues: `systematic-debugging` e `test-driven-development`; MRs: `requesting-code-review`); sem nenhuma, a linha some. Em issues a mesma chamada pode propor a branch (`fix|feat|chore|docs|refactor`/`slug`); em MRs só skills.

Todo prompt de trabalho montado pelo plugin (issue/MR, líderes do Swarm e o prompt multi-issue) traz também a referência do `glab` CLI gerada a partir do binário instalado (`plugin/lib/glab_cli_docs.luau`): comandos de MR, issue, CI, pipeline, API e repositório com uso, flags e descrição curta, receitas do fluxo de revisão (por exemplo `glab mr note draft create` e `glab mr note draft publish <iid> --repo <repo> -m "resumo" --reviewer-state requested_changes`) e a instrução de rodar `glab <comando> --help` para o help completo. Workers do Swarm recebem a referência somente leitura permitida pelo broker (`omp/swarm/logic/glab_cli_docs.ts`) e podem rodar `glab help <comando>` pelo broker para ler a documentação de qualquer comando. Depois de atualizar o `glab`, regenere com `python3 scripts/generate-glab-cli-docs.py`.

**Privacidade:** título e descrição (só o que o painel já carregou, truncados) e a lista de skills candidatas **não** entram no prompt do agente. São fornecidos pela entrada padrão ao `omp` local, que os envia ao provedor configurado para `@smol` (respeitando `--profile`). Com várias issues entram só os títulos, sem descrição. Notas de projeto usam outra chamada a `@smol` só com fatos do repositório, sem texto do GitLab. O visualizador local não muda esse envio.

A posição do agente segue a preferência do Tern. O bloco **Preparing agent** mostra o progresso em uma constelação ASCII animada pelo host (estrelas = etapas); o agente só abre depois que a animação chega na última estrela (Checkout e cada etapa ≥1 s, chegada do Agent ~0,8 s; nenhuma estrela começa pronta). Fechar o bloco cancela e nenhum agente abre. Em `Shift+T`, o prompt também pede resposta no idioma do Tern.

## Worktrees e checkouts

- **Rascunho e Work comum de issue (sem Swarm):** `<checkout>.worktrees/issue-<iid>`. Uma worktree nova parte da branch padrão do GitLab após `git fetch` (se o fetch falhar, usa a ref remota já local e avisa no prompt de trabalho).
- **Gitflow só para worktrees de issues do plugin em modo Swarm:** a base de toda worktree nova é o `dev` remoto verificado do projeto, nunca PRD nem a branch padrão como alternativa. Se não der para verificar `dev`, o Swarm para sem alterar worktrees existentes. A verificação sem implementação exige `dev` recém-buscado e uma worktree detached separada.
- **Branch (só worktree nova):**
  - `t`, agente não-omp, ou slug inválido/ausente do prep → `issue/<iid>`.
  - `Shift+T` com omp e slug válido (`fix|feat|chore|docs|refactor` + slug `a-z0-9`/hífens simples, 3–40 chars) → essa branch; se o nome já existir no repositório, tenta o mesmo slug com sufixo `-<iid>` (ainda ≤40), senão `issue/<iid>`.
  - Worktree de implementação **já registrada** neste checkout: quando aceita, é reutilizada na branch atual, mesmo com outro slug do prep ou com `t`. HEAD detached e a branch padrão não servem para esse reúso; no Swarm, branches de produção também não servem. O plugin não redefine nem troca a branch para forçar o reúso.
- **Falha ao preparar a worktree:** o aviso identifica a issue e a etapa que falhou, sem expor caminhos nem a saída do Git. Se o Git não conseguiu gravar um arquivo, confira o espaço disponível e as permissões no local do checkout antes de tentar de novo.
- **MRs:** checkout do projeto (pode ser o do painel), sem nova worktree; a revisão usa a base e o head do MR, não a regra `dev` das issues Swarm.
- **Localização:** o plugin respeita o caminho escolhido e o diretório do painel. Depois procura um checkout persistente nos recentes, em outros painéis e numa busca limitada na pasta pessoal, antes de recorrer ao cache. Valida o host e o projeto do remote; um caminho fora do painel pode exigir confirmação. Uma busca incompleta não autoriza trocar o checkout lembrado.
- **Cache privado:** sem checkout local escolhido, o plugin pode reutilizar um clone conhecido ou clonar o histórico completo em `~/.tern-glab/managed/<id>/repo`, com as worktrees em `repo.worktrees/` ao lado. Se faltar espaço, cota ou permissão, corrija o problema ou escolha um checkout local; não há novo clone em `/tmp`. Se um clone temporário anterior estiver limpo e verificado, o Git pode aproveitar objetos locais para baixar menos dados. A nova cópia é independente. O plugin **não apaga o clone antigo**.
- **Clones demorados:** o painel mostra a etapa, o tempo decorrido e o progresso informado pelo Git. O clone pode durar mais de 10 minutos: só é interrompido por inatividade após 10 minutos sem progresso. **Cancel clone** cancela a tentativa sem desmarcar as issues. Se houver uma falha, o motivo fica no painel até você dispensar o aviso, trocar de projeto ou tentar de novo. A nova tentativa é manual.

### Quando o cache pode ser removido

Com o plugin ativo, o host verifica uma unidade registrada por vez, em segundo plano e sem buscar dados na rede. Só pode remover o clone **após mais de 48 horas de inatividade**. Conta o horário mais recente entre o último uso confirmado e as modificações de toda a unidade, inclusive arquivos aninhados, metadados Git e todas as worktrees. Consultar o cache não reinicia o prazo. Com 48 horas exatas, ele fica.

Uma sessão aberta, pendente ou sem encerramento confirmado protege a unidade, mesmo após reiniciar o Tern. Alterações locais, arquivos ignorados ou não rastreados, stash, histórico sem publicação comprovada, links e dúvidas sobre propriedade ou datas também impedem a limpeza. Clones anteriores ao registro de uso e publicação não passam a ser elegíveis com um novo fetch. Se o sistema não oferecer as verificações necessárias de montagem e movimentação sem cópia, o cache permanece. Não conte com a limpeza para liberar espaço imediatamente.

Se a limpeza for interrompida, o plugin não a retoma nem inicia o agente na unidade afetada. Use outro checkout persistente. Antes de qualquer limpeza manual, encerre as sessões e confirme que ninguém está usando o clone. Faça uma cópia do que restou em `~/.tern-glab/managed/` e, se houver quarentena, em `~/.tern-glab/control/`. Confira as worktrees, branches, stash e reflogs; exporte commits e copie também arquivos locais e ignorados para fora do cache. Só remova a unidade identificada depois de verificar a recuperação. Não apague o cache inteiro nem o clone temporário antigo por causa desse aviso.

## Skill do painel

Para agentes que precisam ver o painel aberto, instale a skill `gitlab-panel` no diretório de skills compartilhado:

```sh
cp -r skills/gitlab-panel ~/.agents/skills/gitlab-panel
```

Rode a partir do diretório instalado do plugin ou de um clone. Alguns agentes usam outro diretório de skills; copie a pasta para lá.

Limitação: a skill descreve onde ler `kv.json` (instalado vs headless) e o fallback pela interface, mas **agentes de terceiros** consumindo o painel ainda não foram verificados de ponta a ponta. Se a skill não conseguir ler o painel, use `tern capture` no painel GitLab ativo (ou `tern ctl --control <socket> tree` / `state` no serve headless), ou abra uma issue em https://github.com/Seljuke/tern-glab-tui/issues.

## Configuração

Altere as opções interativamente com `,` (host entre os configurados no `glab`, layout de diff, quebra de linha, visibilidade de notas de sistema e intervalo de auto-refresh).

Variáveis de ambiente opcionais no host daemon:

- `TERN_GLAB_HOST`: hostname preferido entre os configurados no `glab`.
- `TERN_GLAB_PIN_PROJECT` / `TERN_GLAB_PIN_PROJECT_ID`: restringe o plugin a um único projeto (caminho e, opcionalmente, ID numérico).
- `TERN_GLAB_DISABLE_RECENTS=1`: desativa as sugestões de repositórios recentes.
- `TERN_GLAB_DISABLE_OMP_SWARM_INSTALL=1`: não tenta instalar o comando `/swarm` no omp ao carregar o plugin Tern.

## Diagnóstico

- **"No configured glab host found"** ou **"glab CLI not found"**: autentique com `glab auth login --hostname gitlab.example.com` e recarregue o plugin com `tern plugin reload <id>`, usando o ID exibido por `tern plugin list`.
- **`tern plugin list` sem `ready`**: recarregue com `tern plugin reload <id>` e confira se o Tern é 0.9.51 ou mais recente.
- **Seletor de modelo só com "Use default model"**: a lista de modelos não pôde ser carregada; o lançamento continua com o modelo padrão, sem erro.
- **Checkout temporário sumiu**: ele é criado em diretório temporário e pode desaparecer ao reiniciar; salve o trabalho não enviado.
- **Prompt sem a linha de skills**: agente não-omp, listagem/`@smol` de prep sem ids instalados, ou nenhuma skill padrão presente no catálogo; o lançamento segue.
- **"… exists but is not a registered worktree of this checkout"**: a pasta `issue-<iid>` existe, mas não é worktree registrada deste checkout. Use-a direto no agente, ou salve o trabalho e faça `git worktree remove <pasta>` (ou apague se não for worktree git).

## Desenvolvimento local

Vincule o checkout a partir da raiz do repositório:

```sh
tern plugin link .
tern plugin list
```

Depois de editar, recarregue com `tern plugin reload tern-glab-tui` e confira em `tern plugin list` o status `ready`, sem problemas.

### Testes E2E isolados

O harness usa um servidor GitLab mock em loopback e agentes falsos, sem depender de credenciais ou instâncias reais. Requer Tern, Bash, Git, Python 3, `curl` e `jq` disponíveis no `PATH`. O grupo `54-56`, incluído na execução padrão (`all`), também requer `bun` no `PATH` ou `BUN_BIN` com o caminho absoluto do executável. Execute a partir da raiz do repositório:

```sh
bash scripts/test-e2e.sh
```

No Linux, os testes usam `tern serve`, sem janela visível; no macOS, abrem uma janela isolada com endpoint de controle próprio. O harness isola `HOME`, os diretórios XDG, a configuração do Git e os dados do Tern em uma sandbox temporária.

Para investigar apenas um grupo, use `E2E_GROUPS`:

| Valor | Cobertura |
| --- | --- |
| `all` (padrão) | Todos os cenários |
| `22-26` | Rascunhos e prompts de agentes, troca de agente e segurança dos lançamentos |
| `27-31` | Descoberta e clone de checkouts, falhas e publicação/captura do painel |
| `32-33` | Modo/modelo, skills, worktree/branch de issue, cancelamento, expiração (cenários 32–34), troca de `agent_command`, catálogo indisponível |
| `53` | Regressão focada: recusa tardia do Swarm mantém o painel apto a tentar de novo após restaurar a extensão |
| `54-56` | Triagem do Swarm, verificação sem implementação em `dev`, retentativa e transição de quadro |

```sh
E2E_GROUPS=32-33 bash scripts/test-e2e.sh
```

Para preservar a sandbox e as capturas após a execução, use `E2E_KEEP_SANDBOX=1`; o harness informa o caminho da sandbox. `TERN_BIN` permite escolher outro executável do Tern.

**Cuidado:** em comandos manuais de automação, use sempre `tern ctl --control <socket-da-sandbox> ...`. Sem `--control`, o comando atua na janela real do usuário. Para consultar a API, use `tern docs`; não passe `--help` aos subcomandos de `tern ctl`, pois ele pode ser interpretado como um valor de configuração.

### Fluxo do Swarm no desktop Linux

O teste gráfico usa o desktop real do Tern (1.0.6 ou posterior), daemon e WebKitGTK em um compositor Weston privado, sem acessar sua sessão. São necessários o Node com as permissões descritas acima, `weston` com Pixman, `/usr/bin/dbus-daemon`, Git, Bash, Python 3 com Pillow e Bun para executar o SDK de teste. `tern serve` sozinho não comprova o funcionamento do navegador. Para testar apenas o início lento com oito issues e cinco agentes ativos, defina `SWARM_GUI_CASE=eight`.

Use `SWARM_GUI_CASE=chat` para testar `/swarm` em um chat avulso. Os cenários `standalone` e `standalone-external` testam outra situação: a abertura pelo painel do GitLab no Tern sem daemon.

Para testar o código-fonte, primeiro [compile o visualizador](#instalar). Para testar um pacote pronto, defina `SWARM_GUI_PACKAGE` com o caminho absoluto para a pasta extraída que contém `plugin.toml`. Da raiz do checkout:

```sh
SWARM_TEST_ZOD=/caminho/para/omptype/src/zod.ts \
SWARM_GUI_EVIDENCE="$(mktemp -d)" \
bash scripts/test-swarm-goal-gui.sh
```

`SWARM_TEST_ZOD` aponta para o módulo de schemas de uma cópia isolada de `@oh-my-pi/omptype`. `TERN_BIN` e `BUN_BIN` selecionam os executáveis. `SWARM_GUI_EVIDENCE` é opcional; use o caminho absoluto de uma pasta privada vazia (permissão `0700`) para guardar medições, capturas e registros de diagnóstico sem dados sensíveis. Com `SWARM_GUI_FRAMES=1`, o teste também grava uma sequência de imagens durante uma revisão recusada. Não há chamadas ao GitLab, modelos ou agentes reais.

## Licença

MIT. Veja [LICENSE](LICENSE).

## Problemas

Abra uma issue no repositório: https://github.com/Seljuke/tern-glab-tui/issues

