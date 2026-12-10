# Case: rearquitetura de um ambiente Supabase

Diagnóstico e redesenho do backend de uma holding de serviços financeiros (investimentos, consórcio, crédito privado e jurídico) que rodava no plano gratuito do Supabase.

**Veja o case:** abra `index.html` no navegador ou acesse pelo GitHub Pages.

## O problema

- Produção no plano gratuito: sem backup automático e sujeita a pausa.
- Dados de carteira de clientes legíveis pela chave pública, por causa de views `SECURITY DEFINER` com grant para `anon`.
- Três sincronizações entre projetos copiando os mesmos dados, e duas fontes produzindo o mesmo número de rendimento.
- Um ERP legado com datas em texto, dinheiro em centavos `bigint` e arquivos dentro do banco.

## O que foi feito

1. **Auditoria somente leitura**: catálogo do PostgreSQL, `pg_stat_statements`, advisors, código das Edge Functions, jobs do `pg_cron` e logs da API.
2. **Contenção em duas etapas**: primeiro o que não quebrava o front-end, depois a parte condicionada à mudança para uma leitura feita no servidor.
3. **Três arquiteturas comparadas** por uma banca (DBA, segurança/LGPD, DevOps/custo), com notas.
4. **Modelo de dados do ERP central**: 18 schemas por área, entrada única (`ingest`), cadastro único de pessoas, fato mensal de rendimentos com ciclo de publicação e um único schema exposto.
5. **Plano em fases** com critério de saída e rollback em cada etapa.

## Arquivos

| Arquivo | Conteúdo |
|---|---|
| `index.html` | O case completo, com diagramas, achados, opções, modelo, convenções, plano e custos |
| `modelo.sql` | DDL do ERP central (PostgreSQL 17 / Supabase), 66 comandos validados com o parser do PostgreSQL |

## Stack

Supabase (PostgreSQL 17, PostgREST, Auth, Storage, Edge Functions, pg_cron, pg_net, Vault).

## Sobre a anonimização

Nomes da empresa, de produtos e de fornecedores, identificadores de projeto e números do negócio foram removidos ou arredondados. Nenhum dado de cliente foi incluído.
