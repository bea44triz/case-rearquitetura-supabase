-- =====================================================================
-- MODELO DE DADOS · ERP central em Supabase/PostgreSQL · v1
-- Case de portfólio (dados, empresa e fornecedores anonimizados).
-- Rascunho validado sintaticamente com o parser do PostgreSQL 17.
--
-- CONVENÇÕES
--  * nomes em português, snake_case, tabelas no plural
--  * PK: id uuid; legado_id guarda o id antigo (bigint/text) para conciliar
--  * FK: <entidade>_id;   empresa: empresa_id uuid (substitui empresa_slug)
--  * dinheiro: numeric(18,2) em reais (o sistema legado gravava centavos em bigint)
--  * taxa/percentual: numeric(12,8) como fração (1,5% = 0.015)
--  * data de calendário: date; instante: timestamptz; competência: date (dia 1)
--  * sim/não: boolean; situação: text + CHECK
--  * toda tabela: criado_em, atualizado_em (trigger), criado_por quando houver
--  * rastreio de origem: origem, origem_id, lote_id (ingest.lotes)
--  * arquivos: só caminho no Storage (nunca bytea)
--  * RLS ligado em tudo; só o schema api é exposto à Data API
-- =====================================================================

create extension if not exists pgcrypto with schema extensions;
create extension if not exists citext   with schema extensions;

create schema if not exists private;      -- funções auxiliares (security definer)
create schema if not exists acesso;       -- usuários internos, empresas, permissões
create schema if not exists cadastro;     -- pessoas (clientes, fornecedores), contas bancárias
create schema if not exists ingest;       -- entrada: lotes e registros brutos (arquivos, APIs, planilhas, parceiros)
create schema if not exists financeiro;   -- contas, lançamentos, baixas, movimentos
create schema if not exists investimentos;-- produtos, cotas, cálculos e rendimentos mensais
create schema if not exists emprestimos;  -- empréstimos privados 
create schema if not exists contratos;    -- contratos, signatários, eventos (internos + plataforma de assinatura)
create schema if not exists comercial;    -- produtos, leads, campanhas
create schema if not exists crm;          -- pipeline, tarefas, conversas (mantido)
create schema if not exists consorcio;    -- operação de consórcio da administradora parceira
create schema if not exists juridico;     -- casos, pedidos (mantido, sem bytea)
create schema if not exists operacao;     -- tarefas, chamados, jornada, central
create schema if not exists compras;      -- orçamentos e cotações
create schema if not exists integracao;   -- execuções, cursores, erros, mapa de ids externos
create schema if not exists audit;        -- trilha de alterações
create schema if not exists publicacao;   -- snapshots publicados para o App dos clientes
create schema if not exists api;          -- ÚNICO exposto: views security_invoker e RPCs do Portal

-- ---------------------------------------------------------------------
-- utilitário: atualizado_em automático
-- ---------------------------------------------------------------------
create or replace function private.tocar_atualizado_em() returns trigger
language plpgsql set search_path = '' as $$
begin new.atualizado_em := now(); return new; end $$;

-- =====================================================================
-- ACESSO  (unifica 4 cadastros de usuários legados)
-- =====================================================================
create table acesso.empresas (
  id            uuid primary key default gen_random_uuid(),
  slug          text not null unique,              -- slug legado
  nome          text not null,
  documento     text unique,                       -- CNPJ
  tipo          text,
  modulos       text[] not null default '{}',
  tema          text,
  logo_caminho  text,                              -- Storage
  ordem         int,
  ativa         boolean not null default true,
  criado_em     timestamptz not null default now(),
  atualizado_em timestamptz not null default now()
);

create table acesso.usuarios (
  id            uuid primary key default gen_random_uuid(),
  auth_user_id  uuid unique references auth.users(id),   -- login Supabase (alvo)
  legado_id     bigint unique,                     -- id do sistema legado
  nome          text not null,
  email         extensions.citext not null unique,
  perfil        text not null check (perfil in ('admin','gestor','colaborador','comercial','juridico','financeiro','leitura')),
  gestor_id     uuid references acesso.usuarios(id),
  cargo         text,
  equipe        text,
  pode_ver_dados_pessoais boolean not null default false,
  pode_ver_valores        boolean not null default false,
  ativo         boolean not null default true,
  ultimo_login_em timestamptz,
  criado_em     timestamptz not null default now(),
  atualizado_em timestamptz not null default now()
  -- senha própria do sistema legado NÃO vem para cá: migra para Supabase Auth
);

create table acesso.permissoes (
  usuario_id  uuid not null references acesso.usuarios(id) on delete cascade,
  empresa_id  uuid not null references acesso.empresas(id) on delete cascade,
  modulo      text not null,                       -- financeiro, compras, operacao, crm, juridico...
  pode_ler    boolean not null default true,
  pode_gravar boolean not null default false,
  pode_excluir boolean not null default false,
  primary key (usuario_id, empresa_id, modulo)
);

-- =====================================================================
-- CADASTRO  (pessoa única: unifica 6 cadastros legados de clientes, fornecedores e tomadores)
-- =====================================================================
create table cadastro.pessoas (
  id               uuid primary key default gen_random_uuid(),  -- = id global de cliente
  tipo_pessoa      text not null check (tipo_pessoa in ('PF','PJ')),
  documento        text unique,                    -- CPF/CNPJ só dígitos
  nome             text not null,
  nome_fantasia    text,
  email            extensions.citext,
  telefone         text,                           -- E.164
  data_nascimento  date,
  nacionalidade    text,
  estado_civil     text,
  profissao        text,
  rg               text,
  situacao         text not null default 'ativo' check (situacao in ('ativo','inativo','em_validacao')),
  qualidade_cadastro text,
  observacoes      text,
  criado_em        timestamptz not null default now(),
  atualizado_em    timestamptz not null default now()
);
create index on cadastro.pessoas (email);

create table cadastro.papeis (                     -- a mesma pessoa pode ser cliente, fornecedor, investidor...
  pessoa_id  uuid not null references cadastro.pessoas(id) on delete cascade,
  empresa_id uuid not null references acesso.empresas(id),
  papel      text not null check (papel in ('cliente','fornecedor','investidor','tomador','consorciado','parte_juridica','lead')),
  desde      date,
  ativo      boolean not null default true,
  primary key (pessoa_id, empresa_id, papel)
);

create table cadastro.enderecos (
  id          uuid primary key default gen_random_uuid(),
  pessoa_id   uuid not null references cadastro.pessoas(id) on delete cascade,
  cep text, logradouro text, numero text, complemento text, bairro text, cidade text, uf char(2),
  principal   boolean not null default true,
  criado_em   timestamptz not null default now()
);

create table cadastro.contas_bancarias (           -- dados de pagamento de clientes/fornecedores
  id               uuid primary key default gen_random_uuid(),
  pessoa_id        uuid not null references cadastro.pessoas(id) on delete cascade,
  banco_codigo text, banco_nome text, agencia text, agencia_dv text,
  conta text, conta_dv text, conta_tipo text,
  titular_nome text, titular_documento text,
  pix_tipo text, pix_chave text,
  principal        boolean not null default true,
  criado_em        timestamptz not null default now(),
  atualizado_em    timestamptz not null default now()
);

create table cadastro.identificadores (            -- identificadores por sistema de origem
  id               uuid primary key default gen_random_uuid(),
  pessoa_id        uuid not null references cadastro.pessoas(id) on delete cascade,
  sistema_origem   text not null,                  -- erp, contabil, contratos, consorcio, app
  tipo             text not null,                  -- id, cpf, email, telefone, codigo_cliente
  valor            text not null,
  confianca        text,
  ativo            boolean not null default true,
  criado_em        timestamptz not null default now(),
  unique (sistema_origem, tipo, valor)
);

-- =====================================================================
-- INGEST  (toda entrada passa aqui antes dos domínios)
-- =====================================================================
create table ingest.lotes (
  id            uuid primary key default gen_random_uuid(),
  fonte         text not null,                     -- arquivo, api_contabil, contratos, consorcio, csv_manual, automacao, app_erp
  descricao     text,
  arquivo_caminho text,                            -- Storage: importacoes/...
  hash_conteudo text,                              -- evita importar o mesmo arquivo 2x
  competencia   date,
  situacao      text not null default 'recebido' check (situacao in ('recebido','validando','rejeitado','aplicado','revertido')),
  linhas_lidas int, linhas_aplicadas int, linhas_rejeitadas int,
  operador_id   uuid references acesso.usuarios(id),
  recebido_em   timestamptz not null default now(),
  aplicado_em   timestamptz,
  unique (fonte, hash_conteudo)
);

create table ingest.registros (
  id            uuid primary key default gen_random_uuid(),
  lote_id       uuid not null references ingest.lotes(id) on delete cascade,
  tabela_destino text not null,
  chave_natural text not null,                     -- ex: cpf|produto|competencia
  payload       jsonb not null,
  situacao      text not null default 'pendente' check (situacao in ('pendente','aplicado','rejeitado','ignorado')),
  erro          text,
  unique (lote_id, tabela_destino, chave_natural)
);

-- =====================================================================
-- FINANCEIRO  (valores convertidos de centavos para reais)
-- =====================================================================
create table financeiro.contas (                   -- contas bancárias/caixa da EMPRESA
  id            uuid primary key default gen_random_uuid(),
  legado_id     bigint,
  empresa_id    uuid not null references acesso.empresas(id),
  nome          text not null,
  tipo          text not null,                     -- corrente, poupanca, caixa, investimento, cartao
  banco text, agencia text, numero text,
  saldo_inicial numeric(18,2) not null default 0,
  data_saldo_inicial date,
  considerada_no_saldo boolean not null default true,
  cor           text,
  ativa         boolean not null default true,
  criado_em     timestamptz not null default now(),
  atualizado_em timestamptz not null default now()
);

create table financeiro.categorias (
  id         uuid primary key default gen_random_uuid(),
  legado_id  bigint,
  empresa_id uuid not null references acesso.empresas(id),
  tipo       text not null check (tipo in ('receita','despesa')),
  nome       text not null,
  grupo_dre  text,
  ordem      int,
  ativa      boolean not null default true,
  unique (empresa_id, tipo, nome)
);

create table financeiro.centros_custo (
  id         uuid primary key default gen_random_uuid(),
  legado_id  bigint,
  empresa_id uuid not null references acesso.empresas(id),
  nome       text not null,
  ativo      boolean not null default true,
  unique (empresa_id, nome)
);

create table financeiro.lancamentos (              -- títulos a pagar/receber
  id              uuid primary key default gen_random_uuid(),
  legado_id       bigint,
  empresa_id      uuid not null references acesso.empresas(id),
  tipo            text not null check (tipo in ('receber','pagar')),
  descricao       text not null,
  pessoa_id       uuid references cadastro.pessoas(id),
  categoria_id    uuid references financeiro.categorias(id),
  centro_custo_id uuid references financeiro.centros_custo(id),
  conta_id        uuid references financeiro.contas(id),
  valor           numeric(18,2) not null check (valor >= 0),
  competencia     date,
  vencimento      date not null,
  forma_pagamento text,
  documento       text,
  natureza_custo  text,
  grupo_parcelas  uuid,                            -- liga parcelas da mesma compra
  parcela         int, parcelas int,
  repeticao       text,
  previsao        boolean not null default false,
  observacoes     text,
  cancelado_em    timestamptz,
  origem          text not null default 'manual',  -- manual, api_contabil, orcamento, emprestimo, investimento
  origem_id       text,
  lote_id         uuid references ingest.lotes(id),
  criado_por      uuid references acesso.usuarios(id),
  criado_em       timestamptz not null default now(),
  atualizado_em   timestamptz not null default now()
);
create index on financeiro.lancamentos (empresa_id, vencimento) where cancelado_em is null;
create index on financeiro.lancamentos (pessoa_id);

create table financeiro.rateios (
  id              uuid primary key default gen_random_uuid(),
  lancamento_id   uuid not null references financeiro.lancamentos(id) on delete cascade,
  categoria_id    uuid references financeiro.categorias(id),
  centro_custo_id uuid references financeiro.centros_custo(id),
  valor           numeric(18,2) not null
);

create table financeiro.movimentos (               -- extrato realizado
  id               uuid primary key default gen_random_uuid(),
  legado_id        bigint,
  empresa_id       uuid not null references acesso.empresas(id),
  conta_id         uuid not null references financeiro.contas(id),
  data             date not null,
  descricao        text,
  valor            numeric(18,2) not null,         -- + entrada / - saída
  categoria_id     uuid references financeiro.categorias(id),
  pessoa_id        uuid references cadastro.pessoas(id),
  conciliado       boolean not null default false,
  fitid            text,                           -- id do OFX
  origem           text not null default 'manual',
  lote_id          uuid references ingest.lotes(id),
  criado_por       uuid references acesso.usuarios(id),
  criado_em        timestamptz not null default now(),
  unique (conta_id, fitid)
);
create index on financeiro.movimentos (conta_id, data);

create table financeiro.baixas (                   -- pagamento/recebimento de um lançamento
  id            uuid primary key default gen_random_uuid(),
  legado_id     bigint,
  lancamento_id uuid not null references financeiro.lancamentos(id),
  conta_id      uuid not null references financeiro.contas(id),
  movimento_id  uuid references financeiro.movimentos(id),
  data          date not null,
  valor         numeric(18,2) not null,
  juros         numeric(18,2) not null default 0,
  desconto      numeric(18,2) not null default 0,
  criado_por    uuid references acesso.usuarios(id),
  criado_em     timestamptz not null default now()
);
create index on financeiro.baixas (lancamento_id);

create table financeiro.transferencias (
  id            uuid primary key default gen_random_uuid(),
  empresa_id    uuid not null references acesso.empresas(id),
  conta_origem_id  uuid not null references financeiro.contas(id),
  conta_destino_id uuid not null references financeiro.contas(id),
  data          date not null,
  valor         numeric(18,2) not null check (valor > 0),
  descricao     text,
  criado_em     timestamptz not null default now()
);

create table financeiro.anexos (
  id            uuid primary key default gen_random_uuid(),
  lancamento_id uuid not null references financeiro.lancamentos(id) on delete cascade,
  grupo text, nome text not null,
  caminho       text not null,                     -- Storage: financeiro/...
  tamanho_bytes bigint,
  criado_por    uuid references acesso.usuarios(id),
  criado_em     timestamptz not null default now()
);

-- =====================================================================
-- INVESTIMENTOS  (unifica cálculo interno e planilhas importadas num modelo só)
-- =====================================================================
create table investimentos.produtos (
  id            uuid primary key default gen_random_uuid(),
  codigo        text not null unique,              -- ex.: FUNDO_A, FUNDO_B, CARTEIRA_GERIDA
  nome          text not null,
  tipo          text not null check (tipo in ('cotas_fundo','carteira_gerida','participacao','outro')),
  empresa_id    uuid references acesso.empresas(id),
  taxa_mensal_padrao numeric(12,8),                
  dia_pagamento int, dia_inicio_apuracao int, dia_fim_apuracao int,
  ativo         boolean not null default true,
  criado_em     timestamptz not null default now()
);

create table investimentos.cotas (                 -- cotas e participações
  id              uuid primary key default gen_random_uuid(),
  legado_id       bigint,
  produto_id      uuid not null references investimentos.produtos(id),
  pessoa_id       uuid not null references cadastro.pessoas(id),
  contrato_id     uuid,                            -- fk para contratos.contratos (abaixo)
  numero          text,
  valor_aplicado  numeric(18,2) not null,
  percentual_participacao numeric(12,8),           -- EN/HC
  data_aquisicao  date not null,
  data_vencimento date,
  ultima_renovacao date,
  situacao        text not null check (situacao in ('pendente','ativa','resgate_solicitado','resgatada','inativa')),
  resgate_solicitado_em date, resgate_efetivo_em date,
  rende_ate_resgate boolean not null default true,
  observacoes     text,
  criado_em       timestamptz not null default now(),
  atualizado_em   timestamptz not null default now()
);
create index on investimentos.cotas (pessoa_id);

create table investimentos.competencias (          -- o "mês publicado"
  produto_id   uuid not null references investimentos.produtos(id),
  competencia  date not null check (extract(day from competencia) = 1),
  situacao     text not null default 'aberta' check (situacao in ('aberta','calculada','conferida','publicada','reaberta')),
  taxa_aplicada numeric(12,8),
  valor_a_distribuir numeric(18,2),                -- carteira gerida
  calculado_em timestamptz, conferido_por uuid references acesso.usuarios(id),
  publicado_em timestamptz, publicado_por uuid references acesso.usuarios(id),
  observacoes  text,
  primary key (produto_id, competencia)
);

create table investimentos.rendimentos_mensais (   -- fato único: 1 linha por cota x mês
  id                uuid primary key default gen_random_uuid(),
  produto_id        uuid not null,
  competencia       date not null,
  cota_id           uuid references investimentos.cotas(id),
  pessoa_id         uuid not null references cadastro.pessoas(id),
  periodo_inicio    date, periodo_fim date,
  dias_ativos       int, dias_periodo int,
  saldo_inicial     numeric(18,2),
  aportes           numeric(18,2) not null default 0,
  resgates          numeric(18,2) not null default 0,
  taxa_aplicada     numeric(12,8),
  rendimento_bruto  numeric(18,2) not null default 0,
  tarifas           numeric(18,2) not null default 0,
  taxa_gestao       numeric(18,2) not null default 0,
  rendimento_liquido numeric(18,2) not null default 0,
  saldo_final       numeric(18,2),
  saldo_bloqueado   numeric(18,2) not null default 0,
  detalhes          jsonb,
  origem            text not null,                 -- calculo_interno, carteira_gerida, planilha
  lote_id           uuid references ingest.lotes(id),
  criado_em         timestamptz not null default now(),
  foreign key (produto_id, competencia) references investimentos.competencias(produto_id, competencia),
  unique nulls not distinct (produto_id, competencia, pessoa_id, cota_id)   -- impede duplicar importação
);
create index on investimentos.rendimentos_mensais (pessoa_id, competencia);

-- =====================================================================
-- EMPRÉSTIMOS  
-- =====================================================================
create table emprestimos.emprestimos (
  id                 uuid primary key default gen_random_uuid(),
  legado_id          bigint,
  empresa_id         uuid not null references acesso.empresas(id),
  pessoa_id          uuid not null references cadastro.pessoas(id),
  contrato_id        uuid,
  numero             text unique,
  valor_original     numeric(18,2) not null,
  valor_contratado   numeric(18,2) not null,
  taxa_mensal        numeric(12,8), taxa_diaria numeric(12,8),
  tipo_juros         text, metodo_calculo text,
  data_inicio        date not null, primeiro_vencimento date, vencimento_final date,
  quantidade_parcelas int, valor_parcela numeric(18,2),
  situacao           text not null,
  repasse_lancamento_id uuid references financeiro.lancamentos(id),
  assinado_em        timestamptz,
  observacoes        text,
  criado_em          timestamptz not null default now(),
  atualizado_em      timestamptz not null default now()
);
create table emprestimos.parcelas (
  id               uuid primary key default gen_random_uuid(),
  emprestimo_id    uuid not null references emprestimos.emprestimos(id) on delete cascade,
  numero           int not null,
  vencimento       date not null,
  principal numeric(18,2), juros numeric(18,2), valor numeric(18,2) not null,
  encargos numeric(18,2) not null default 0, saldo_atualizado numeric(18,2),
  valor_pago numeric(18,2) not null default 0, pago_em date,
  situacao         text not null,
  lancamento_id    uuid references financeiro.lancamentos(id),
  unique (emprestimo_id, numero)
);
create table emprestimos.pagamentos (              -- une payments, amortizations, extensions
  id             uuid primary key default gen_random_uuid(),
  emprestimo_id  uuid not null references emprestimos.emprestimos(id) on delete cascade,
  parcela_id     uuid references emprestimos.parcelas(id),
  tipo           text not null check (tipo in ('pagamento','amortizacao','prorrogacao')),
  data           date not null,
  valor          numeric(18,2) not null,
  detalhes       jsonb,                            -- antes/depois, cronograma recalculado
  criado_em      timestamptz not null default now()
);

-- =====================================================================
-- CONTRATOS  (contratos internos + plataforma de assinatura)
-- =====================================================================
create table contratos.contratos (
  id               uuid primary key default gen_random_uuid(),
  legado_id        bigint,
  codigo           text unique,
  tipo             text not null,                  -- aquisicao_cotas, emprestimo, cessao_credito, servicos, consultoria...
  empresa_id       uuid references acesso.empresas(id),
  pessoa_id        uuid references cadastro.pessoas(id),
  produto_id       uuid references investimentos.produtos(id),
  dados            jsonb,
  documento_caminho text,                          -- Storage (PDF), não html em coluna
  hash_original text, hash_final text,
  situacao         text not null check (situacao in ('rascunho','enviado','assinado','concluido','cancelado','vencido')),
  data_inicio date, data_fim date, data_vencimento date,
  origem           text not null default 'erp',    -- erp, plataforma_contratos
  origem_id        text,
  enviado_em timestamptz, assinado_em timestamptz, concluido_em timestamptz,
  cancelado_em timestamptz, motivo_cancelamento text,
  criado_por       uuid references acesso.usuarios(id),
  criado_em        timestamptz not null default now(),
  atualizado_em    timestamptz not null default now(),
  unique (origem, origem_id)
);
create table contratos.signatarios (
  id           uuid primary key default gen_random_uuid(),
  contrato_id  uuid not null references contratos.contratos(id) on delete cascade,
  pessoa_id    uuid references cadastro.pessoas(id),
  papel text not null, ordem int, nome text, email extensions.citext, documento text,
  situacao text not null, tipo_assinatura text, assinatura_caminho text,
  ip inet, user_agent text, assinado_em timestamptz
);
create table contratos.eventos (
  id           uuid primary key default gen_random_uuid(),
  contrato_id  uuid not null references contratos.contratos(id) on delete cascade,
  tipo text not null, descricao text, ip inet, user_agent text,
  criado_em    timestamptz not null default now()
);
alter table investimentos.cotas add foreign key (contrato_id) references contratos.contratos(id);
alter table emprestimos.emprestimos add foreign key (contrato_id) references contratos.contratos(id);

-- =====================================================================
-- CONSÓRCIO  (dados da administradora parceira; nomes legíveis, sem acesso anônimo)
-- =====================================================================
create table consorcio.cotas (                     -- carteira de cotas
  id                 uuid primary key default gen_random_uuid(),
  numero_contrato    text not null unique,
  pessoa_id          uuid references cadastro.pessoas(id),
  grupo int not null, cota text not null,
  segmento text, produto text, situacao text,
  data_venda date, data_entrada date, data_ultimo_pagamento date,
  data_contemplacao date, data_cancelamento date, data_alienacao date,
  valor_credito numeric(18,2), valor_parcela numeric(18,2), valor_credito_contemplado numeric(18,2), valor_seguro numeric(18,2),
  taxa_administracao numeric(12,8), taxa_fundo_reserva numeric(12,8), taxa_flex numeric(12,8),
  prazo int, parcelas_pagas int, parcelas_antecipadas int, parcelas_emitidas int,
  dia_vencimento smallint, meio_pagamento text,
  contemplado boolean, alienado boolean, com_seguro boolean, flex boolean,
  vendedor_documento text, vendedor_nome text, parceiro_documento text, parceiro_nome text, origem_venda text,
  lote_id uuid references ingest.lotes(id),
  atualizado_em timestamptz not null default now()
);
create table consorcio.inadimplencias (            
  id uuid primary key default gen_random_uuid(),
  numero_contrato text not null references consorcio.cotas(numero_contrato),
  parcelas_pagas int, parcelas_atraso int, valor_atraso numeric(18,2),
  primeira_ocorrencia date, ultima_ocorrencia date, ativa boolean not null default true
);
create table consorcio.grupos (                    
  numero int primary key, segmento text, prazo_meses int, vagas int, consorciados int,
  dia_vencimento smallint, perc_embutido numeric(12,8), perc_fundo_reserva numeric(12,8), perc_seguro numeric(12,8),
  tipo_sorteio text, tipo_seguro text, tipo_grupo text,
  proxima_assembleia_numero int, proxima_assembleia_em timestamptz,
  regras jsonb, taxas_administracao jsonb, disponivel boolean, atualizado_em timestamptz not null default now()
);
create table consorcio.assembleias_resultados (    -- maior tabela do banco: particionada
  id bigint generated always as identity,
  data_geracao date not null, grupo int not null, assembleia int not null, segmento text,
  data_assembleia date, tipo_lance text, contemplados int,
  perc_menor_lance numeric(12,8), perc_media_lance numeric(12,8), perc_maior_lance numeric(12,8),
  lances_ofertados int, valor_contemplado numeric(18,2),
  primary key (data_geracao, id)
) partition by range (data_geracao);              -- partição mensal + política de retenção
-- demais: ofertas, lances, campanhas e log de mensagens seguem o mesmo padrão

-- =====================================================================
-- COMERCIAL / CRM / JURÍDICO / OPERAÇÃO / COMPRAS
-- Já seguiam o padrão (uuid, timestamptz) no legado: migração quase 1:1,
-- trocando id global de cliente -> pessoa_id e textos de empresa/autor -> FKs.
-- Integrações: execuções, cursores e erros genéricos por fonte; credenciais no Vault.
-- =====================================================================

create table audit.alteracoes (
  id          bigint generated always as identity primary key,
  tabela      text not null,
  registro_id text not null,
  acao        text not null check (acao in ('insert','update','delete')),
  antes       jsonb,
  depois      jsonb,
  usuario_id  uuid,
  ocorrido_em timestamptz not null default now()
);

-- =====================================================================
-- PUBLICAÇÃO PARA O APP DOS CLIENTES
-- O app de clientes lê SÓ isto, por função de servidor que filtra pela pessoa logada.
-- Se o App ficar em projeto separado, esta view é o contrato do push (v1).
-- =====================================================================
create view publicacao.rendimentos_v1 with (security_invoker = true) as
select r.pessoa_id, p.email, pr.codigo as produto, pr.nome as produto_nome, r.competencia,
       r.saldo_inicial, r.aportes, r.resgates, r.rendimento_liquido, r.saldo_final,
       c.publicado_em
from investimentos.rendimentos_mensais r
join investimentos.competencias c on c.produto_id = r.produto_id and c.competencia = r.competencia
join investimentos.produtos pr on pr.id = r.produto_id
join cadastro.pessoas p on p.id = r.pessoa_id
where c.situacao = 'publicada';

-- =====================================================================
-- Gatilhos atualizado_em e RLS (aplicar a todas as tabelas no script final)
-- =====================================================================
do $$ declare r record; begin
  for r in select table_schema s, table_name t from information_schema.columns
           where column_name = 'atualizado_em'
             and table_schema in ('acesso','cadastro','financeiro','investimentos','emprestimos','contratos','consorcio') loop
    execute format('create trigger tg_atualizado_em before update on %I.%I for each row execute function private.tocar_atualizado_em()', r.s, r.t);
  end loop;
  for r in select schemaname s, tablename t from pg_tables
           where schemaname in ('acesso','cadastro','ingest','financeiro','investimentos','emprestimos','contratos','consorcio','audit') loop
    execute format('alter table %I.%I enable row level security', r.s, r.t);
  end loop;
end $$;
